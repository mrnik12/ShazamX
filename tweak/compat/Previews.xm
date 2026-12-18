#import "Compatibility.h"
#import <UIKit/UIKit.h>
#import <CoreData/CoreData.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioSession.h>
#import <MessageUI/MessageUI.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

@interface SHTagResultMO : NSManagedObject
- (NSString *)displayTitle;
- (NSString *)artistString;
- (NSString *)title;
- (NSString *)artist;
@end

@interface SHTagResultManager : NSObject
@property(readonly, nonatomic) SHTagResultMO *tagResult;
@end

@interface SHAudioStreamer : NSObject
- (BOOL)isIdle;
- (BOOL)isPlaying;
@end

@interface SHPreviewTrackView : UIView
@property(retain, nonatomic) NSURL *previewLink;
- (SHAudioStreamer *)audioStreamer;
- (NSTimer *)streamingTimer;
- (void)stopTimer;
- (void)startPlaying;
- (void)stopPlaying;
@end

@interface LSPreviewProgressView : UIView
- (void)setProgress:(float)progress;
- (void)setBufferProgress:(double)progress;
@end

@interface SHTagResultCardPreviewTrackView_iPhone : SHPreviewTrackView
- (NSURL *)previewURL;
- (void)setPreviewURL:(NSURL *)url;
- (void)setIsPlaying:(BOOL)playing;
- (void)updatePlaybackView;
- (LSPreviewProgressView *)progressView;
- (UIImageView *)playButtonImageView;
- (UIImageView *)stopButtonImageView;
@end

@interface SHTagResultCardStandalonePreviewButton : SHPreviewTrackView
- (void)setPreviewURL:(NSURL *)url;
- (BOOL)isPlaying;
- (void)configureWithPreviewLink:(NSURL *)link forTrackId:(id)trackId matchCategory:(id)category;
@end

@interface SHTagResultDefaultTrackView_iPhone : UIView
@property(readonly, nonatomic) SHPreviewTrackView *previewTrackView;
@property(readonly, nonatomic) UIImageView *albumArtImageView;
@end

@class SHTagResultCardTrackDetailView_iPhone;

@interface SHTagResultCardTrackView_iPhone : SHTagResultDefaultTrackView_iPhone
@property(readonly, nonatomic) SHTagResultCardTrackDetailView_iPhone *trackDetailView;
@end

@interface SHTagResultCardTrackDetailView_iPhone : UIView
@property(retain, nonatomic) SHPreviewTrackView *previewTrackView;
@property(readonly, nonatomic) UIView *iTunesView;
- (instancetype)initWithFrame:(CGRect)frame tagResult:(SHTagResultMO *)result;
- (void)setViewPositionBasedOnConfig;
- (void)recalculateBoundsHeight;
@end

@interface SHDefaultTagResultDetail : UIView
@property(readonly, nonatomic) SHPreviewTrackView *previewButton;
@end

@interface SHTagResultViewController_iPhone : UIViewController
@property(readonly, nonatomic) UITableView *tableView;
@property(readonly, nonatomic) SHTagResultDefaultTrackView_iPhone *trackResultTableHeaderView;
@property(readonly, nonatomic) id tagResult;
@end

@interface SHTagResultDefaultParentViewController_iPhone : UIViewController
@property(readonly, nonatomic) UITableView *tableView;
@property(readonly, nonatomic) id tagResult;
@property(readonly, nonatomic) SHTagResultDefaultTrackView_iPhone *trackResultTableHeaderView;
@end

@interface SHTagResultCardParentViewController_iPhone : SHTagResultDefaultParentViewController_iPhone
@end

@interface SHShareTableViewCell_iPhone : UITableViewCell
@end

static BOOL LSClassic511;
static BOOL LSModern;
static BOOL LSModernPad;
static id LSConfiguringResult;
static BOOL LSNeedsPreview;
static char LSLookupKey;
static char LSModernLookupKey;
static char LSModernResultKey;
static char LSModernPreviewKey;
static char LSSharingKey;
static SHAudioStreamer *LSSpeakerStreamer;
static SHPreviewTrackView *LSClassicPlayingView;
static SHTagResultCardPreviewTrackView_iPhone *LSClassicCard;
static AVAudioPlayer *LSClassicPlayer;
static NSTimer *LSClassicTimer;
static NSTimeInterval LSClassicDeadline;
static BOOL LSClassicSpeaker;

static BOOL LSPreviewsEnabled(void) {
    id enabled = [[NSDictionary dictionaryWithContentsOfFile:
        @"/var/mobile/Library/Preferences/org.legacyshazam.settings.plist"] objectForKey:@"Enabled"];
    return ![enabled isKindOfClass:[NSNumber class]] || [enabled boolValue];
}

static NSString *LSNormalized(NSString *value) {
    NSString *folded = [value stringByFoldingWithOptions:NSDiacriticInsensitiveSearch | NSCaseInsensitiveSearch
                                                locale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US"] autorelease]];
    NSMutableString *normalized = [NSMutableString string];
    NSCharacterSet *letters = [NSCharacterSet alphanumericCharacterSet];
    BOOL space = NO;
    for (NSUInteger i = 0; i < folded.length; i++) {
        unichar character = [folded characterAtIndex:i];
        if ([letters characterIsMember:character]) {
            if (space && normalized.length) [normalized appendString:@" "];
            [normalized appendFormat:@"%C", character];
            space = NO;
        } else if (character != '\'' && character != 0x2019) {
            space = YES;
        }
    }
    return normalized;
}

static NSURL *LSAppleAudioURL(id value) {
    if (![value isKindOfClass:[NSString class]] || ![value length]) return nil;
    NSURL *url = [NSURL URLWithString:value];
    NSString *host = url.host.lowercaseString;
    if (![url.scheme.lowercaseString isEqualToString:@"https"] ||
        ![host hasSuffix:@".itunes.apple.com"] || url.user || url.password) return nil;
    return url;
}

static BOOL LSHasVersionWords(NSString *title) {
    NSSet *words = [NSSet setWithArray:[title componentsSeparatedByString:@" "]];
    return [words intersectsSet:[NSSet setWithArray:@[@"mix", @"mixes", @"remix", @"remixes",
        @"edit", @"edits", @"version", @"versions", @"live", @"acoustic", @"instrumental",
        @"extended", @"karaoke", @"sped", @"slowed"]]];
}

static NSInteger LSPreviewReleaseRank(NSDictionary *entry, NSString *collection) {
    id albumArtist = entry[@"collectionArtistId"];
    if (([albumArtist isKindOfClass:[NSNumber class]] && ![albumArtist isEqual:entry[@"artistId"]]) ||
        [entry[@"collectionArtistName"] isEqual:@"Various Artists"]) return 1;

    NSString *words = [NSString stringWithFormat:@" %@ ", collection ?: @""];
    for (NSString *label in @[@" best of ", @" the essential ", @" greatest hits ", @" the collection ",
                              @" super hits ", @" years of ", @" in the mix ", @" starcollection "]) {
        if ([words rangeOfString:label].location != NSNotFound) return 1;
    }
    // Prefer the artist's standard album to alternate cuts billed under the same song title.
    if ([entry[@"trackCount"] isKindOfClass:[NSNumber class]] && [entry[@"trackCount"] integerValue] >= 7) {
        return [collection hasSuffix:@" special edition"] || [collection hasSuffix:@" deluxe edition"] ||
            [collection hasSuffix:@" expanded edition"] ? 3 : 4;
    }
    return 2;
}

static BOOL LSRemasterOf(NSString *candidate, NSString *title) {
    if (![candidate hasPrefix:[title stringByAppendingString:@" "]]) return NO;
    NSString *suffix = [candidate substringFromIndex:title.length + 1];
    return [suffix rangeOfString:@"^(?:[12][0-9]{3} )?remaster(?:ed)?(?: version)?(?: [12][0-9]{3})?$"
                         options:NSRegularExpressionSearch].location != NSNotFound;
}

static NSURL *LSSelectPreview(NSArray *results, NSString *title, NSString *artist, NSNumber *artistID,
                              NSDictionary *releaseDates, NSMutableDictionary *knownLengths) {
    if (![results isKindOfClass:[NSArray class]]) return nil;
    NSString *targetTitle = LSNormalized(title);
    NSString *targetArtist = LSNormalized(artist);
    if (!targetTitle.length || !targetArtist.length) return nil;
    NSString *titlePrefix = [targetTitle stringByAppendingString:@" "];
    NSString *singleName = [targetTitle stringByAppendingString:@" single"];
    NSString *radioTitle = [targetTitle stringByAppendingString:@" radio edit"];
    NSURL *exact = nil;
    NSURL *radioSingle = nil;
    NSInteger bestRank = 0;
    NSString *bestDay = nil;
    NSInteger shortest = NSIntegerMax;
    NSInteger longest = 0;
    for (id entry in results) {
        if (![entry isKindOfClass:[NSDictionary class]] || ![@"song" isEqual:entry[@"kind"]] ||
            ![entry[@"trackName"] isKindOfClass:[NSString class]] ||
            ![entry[@"artistName"] isKindOfClass:[NSString class]] ||
            !(artistID ? [artistID isEqual:entry[@"artistId"]] :
                [LSNormalized(entry[@"artistName"]) isEqualToString:targetArtist])) continue;
        NSURL *url = LSAppleAudioURL(entry[@"previewUrl"]);
        if (!url) continue;
        NSString *candidate = LSNormalized(entry[@"trackName"]);
        NSString *collection = [entry[@"collectionName"] isKindOfClass:[NSString class]]
            ? LSNormalized(entry[@"collectionName"]) : nil;
        NSString *collectionWords = [NSString stringWithFormat:@" %@ ", collection ?: @""];
        if ([collectionWords rangeOfString:@" dj mix "].location != NSNotFound ||
            [collectionWords rangeOfString:@" continuous mix "].location != NSNotFound) continue;
        BOOL exactTitle = [candidate isEqualToString:targetTitle];
        if (exactTitle || (!LSHasVersionWords(targetTitle) && LSRemasterOf(candidate, targetTitle))) {
            // A catalog can omit a mix qualifier from the track title and put it on the release.
            if ([collection hasPrefix:titlePrefix]) {
                NSString *qualifier = [collection substringFromIndex:targetTitle.length + 1];
                if (LSHasVersionWords(qualifier) && !LSRemasterOf(collection, targetTitle)) continue;
            }
            NSInteger rank = LSPreviewReleaseRank(entry, collection);
            id collectionID = entry[@"collectionId"];
            id durationValue = entry[@"trackTimeMillis"];
            NSInteger milliseconds = [durationValue isKindOfClass:[NSNumber class]] ? [durationValue integerValue] : 0;
            if (rank >= 2 && milliseconds > 0 && [collectionID isKindOfClass:[NSNumber class]]) {
                knownLengths[collectionID] = durationValue;
            }
            if (rank >= 3 && [collection isEqualToString:targetTitle]) rank = 5;
            if (rank < bestRank) continue;
            id date = [collectionID isKindOfClass:[NSNumber class]] ? releaseDates[collectionID] : nil;
            if (!date) date = entry[@"releaseDate"];
            NSString *day = [date isKindOfClass:[NSString class]] && [date length] >= 10
                ? [date substringToIndex:10] : @"9999-12-31";
            NSComparisonResult order = bestDay ? [day compare:bestDay] : NSOrderedSame;
            if (rank == bestRank && order == NSOrderedDescending) continue;
            if (rank > bestRank || order == NSOrderedAscending) {
                bestRank = rank;
                bestDay = day;
                exact = url;
                shortest = NSIntegerMax;
                longest = 0;
            }
            if (milliseconds > 0) {
                shortest = MIN(shortest, milliseconds);
                longest = MAX(longest, milliseconds);
            }
        } else if (!radioSingle && [candidate isEqualToString:radioTitle] && !LSHasVersionWords(targetTitle) &&
                   [collection isEqualToString:singleName]) {
            // Some unqualified singles list their recording as Radio Edit in the track metadata.
            radioSingle = url;
        }
    }
    if (exact) return longest - shortest > 15000 ? nil : exact;
    return radioSingle;
}

typedef void (^LSPreviewCompletion)(NSURL *url, BOOL requestFailed);
typedef void (^LSCatalogCompletion)(NSArray *results);
typedef void (^LSRecordingCompletion)(NSURL *preview);

static void LSRequestCatalog(NSURL *url, NSTimeInterval timeout, LSCatalogCompletion completion) {
    NSURLRequest *request = [NSURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    [NSURLConnection sendAsynchronousRequest:request queue:[NSOperationQueue mainQueue]
        completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
            BOOL ok = !error && [response isKindOfClass:[NSHTTPURLResponse class]] &&
                [(NSHTTPURLResponse *)response statusCode] == 200 && data.length;
            id body = ok ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            id results = [body isKindOfClass:[NSDictionary class]] ? body[@"results"] : nil;
            completion([results isKindOfClass:[NSArray class]] ? results : nil);
        }];
}

static void LSSearchCatalog(NSString *term, NSString *entity, NSString *country, LSCatalogCompletion completion) {
    NSString *encoded = [(NSString *)CFURLCreateStringByAddingPercentEscapes(kCFAllocatorDefault,
        (CFStringRef)term, NULL, CFSTR(" !\"#$%&'()*+,/:;=?@[]"), kCFStringEncodingUTF8) autorelease];
    if (!encoded) {
        completion(nil);
        return;
    }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"https://itunes.apple.com/search?entity=%@&limit=50&country=%@&term=%@", entity, country, encoded]];
    LSRequestCatalog(url, 9, completion);
}

static void LSResolveRecording(NSArray *results, NSString *title, NSString *artist, NSString *country,
                               NSNumber *artistID, LSRecordingCompletion completion) {
    NSMutableDictionary *lengths = [NSMutableDictionary dictionary];
    NSURL *preview = LSSelectPreview(results, title, artist, artistID, nil, lengths);
    NSArray *durations = [[lengths allValues] sortedArrayUsingSelector:@selector(compare:)];
    if (durations.count < 2 || [[durations lastObject] integerValue] - [durations[0] integerValue] <= 15000) {
        completion(preview);
        return;
    }

    // Track dates often refer to the original recording even on a much later compilation.
    NSMutableArray *ids = [NSMutableArray arrayWithCapacity:lengths.count];
    for (NSNumber *collectionID in lengths) [ids addObject:collectionID.stringValue];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"https://itunes.apple.com/lookup?country=%@&id=%@", country, [ids componentsJoinedByString:@","]]];
    LSRequestCatalog(url, 5, ^(NSArray *collections) {
        NSMutableDictionary *dates = [NSMutableDictionary dictionary];
        for (id collection in collections) {
            if ([collection isKindOfClass:[NSDictionary class]] &&
                [collection[@"collectionId"] isKindOfClass:[NSNumber class]] &&
                [collection[@"releaseDate"] isKindOfClass:[NSString class]]) {
                dates[collection[@"collectionId"]] = collection[@"releaseDate"];
            }
        }
        NSURL *resolved = dates.count == lengths.count
            ? LSSelectPreview(results, title, artist, artistID, dates, nil) : preview;
        completion(resolved);
    });
}

static void LSFindPreview(NSString *title, NSString *artist, NSString *country, LSPreviewCompletion completion) {
    NSString *term = [NSString stringWithFormat:@"%@ %@", artist, title];
    void (^finish)(NSURL *, BOOL) = ^(NSURL *preview, BOOL requestFailed) {
        if (!preview && ![country isEqualToString:@"US"]) {
            LSFindPreview(title, artist, @"US", completion);
            return;
        }
        completion(preview, requestFailed);
    };
    LSSearchCatalog(term, @"song", country, ^(NSArray *results) {
        if (!results) {
            finish(nil, YES);
            return;
        }
        LSResolveRecording(results, title, artist, country, nil, ^(NSURL *preview) {
            if (preview) {
                finish(preview, NO);
                return;
            }
            // Apple's song credits sometimes use a translated name for the same artist ID.
            NSString *targetArtist = LSNormalized(artist);
            LSSearchCatalog(artist, @"musicArtist", country, ^(NSArray *artists) {
                NSNumber *artistID = nil;
                for (id entry in artists) {
                    if (![entry isKindOfClass:[NSDictionary class]] ||
                        ![entry[@"artistName"] isKindOfClass:[NSString class]] ||
                        ![entry[@"artistId"] isKindOfClass:[NSNumber class]] ||
                        ![LSNormalized(entry[@"artistName"]) isEqualToString:targetArtist]) continue;
                    if (artistID && ![artistID isEqual:entry[@"artistId"]]) {
                        finish(nil, NO);
                        return;
                    }
                    artistID = entry[@"artistId"];
                }
                if (artistID) {
                    LSResolveRecording(results, title, artist, country, artistID, ^(NSURL *resolved) {
                        finish(resolved, NO);
                    });
                }
                else finish(nil, NO);
            });
        });
    });
}

@interface LSPreviewLookup : NSObject
@property(copy, nonatomic) NSString *title;
@property(copy, nonatomic) NSString *artist;
@property(retain, nonatomic) NSURL *shazamLink;
@property(retain, nonatomic) NSURL *url;
@property(retain, nonatomic) NSData *previewAudio;
@property(assign, nonatomic) NSUInteger request;
@property(assign, nonatomic) BOOL loading;
@property(assign, nonatomic) BOOL playWhenReady;
@end

@implementation LSPreviewLookup
- (void)dealloc {
    [_artist release];
    [_title release];
    [_url release];
    [_previewAudio release];
    [_shazamLink release];
    [super dealloc];
}
@end

static SHTagResultMO *LSPreviewRecord(id result) {
    if ([result isKindOfClass:NSClassFromString(@"SHTagResultManager")]) {
        return [(SHTagResultManager *)result tagResult];
    }
    return [result isKindOfClass:NSClassFromString(@"SHTagResultMO")] ? result : nil;
}

static LSPreviewLookup *LSLookupForResult(id result) {
    if (!LSPreviewsEnabled()) return nil;
    SHTagResultMO *record = LSPreviewRecord(result);
    if (!record) return nil;
    NSDictionary *attributes = record.entity.attributesByName;
    // Fresh relay matches and saved tags share these fields. Display titles can include subtitles.
    NSString *title = attributes[@"name"] ? [record valueForKey:@"name"] : nil;
    NSString *artist = attributes[@"cachedArtistString"] ? [record valueForKey:@"cachedArtistString"] : nil;
    if (![title isKindOfClass:[NSString class]] || !title.length) {
        title = LSModern ? [result title] : [result displayTitle];
    }
    if (![artist isKindOfClass:[NSString class]] || !artist.length) {
        NSString *subtitle = attributes[@"subtitle"] ? [record valueForKey:@"subtitle"] : nil;
        artist = LSModernPad ? subtitle : nil;
        SEL artistSelector = LSModern ? @selector(artist) : @selector(artistString);
        if ((![artist isKindOfClass:[NSString class]] || !artist.length) && [result respondsToSelector:artistSelector]) {
            artist = [result performSelector:artistSelector];
            if (![artist isKindOfClass:[NSString class]] || !artist.length) artist = subtitle;
        }
    }
    if (![title isKindOfClass:[NSString class]] || !title.length ||
        ![artist isKindOfClass:[NSString class]] || !artist.length) return nil;
    if (LSModern) {
        // A saved tag can append the artist to the title. Preserve actual version qualifiers.
        NSString *suffix = [NSString stringWithFormat:@" (%@)", artist];
        NSRange duplicate = [title rangeOfString:suffix
            options:NSCaseInsensitiveSearch | NSAnchoredSearch | NSBackwardsSearch];
        if (duplicate.location != NSNotFound && duplicate.location > 0) {
            title = [title substringToIndex:duplicate.location];
        }
    }
    LSPreviewLookup *lookup = [[[LSPreviewLookup alloc] init] autorelease];
    lookup.title = title;
    lookup.artist = artist;
    // Original Shazam tags can carry a catalog ID. Relay-created tags may lack one.
    id trackID = attributes[@"trackId"] ? [record valueForKey:@"trackId"] : nil;
    NSString *trackNumber = [trackID isKindOfClass:[NSNumber class]] ? [trackID stringValue]
        : ([trackID isKindOfClass:[NSString class]] ? trackID : nil);
    if (trackNumber.length && [trackNumber longLongValue] > 0 &&
        [trackNumber rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789"]
            invertedSet]].location == NSNotFound) {
        lookup.shazamLink = [NSURL URLWithString:[@"https://www.shazam.com/track/" stringByAppendingString:trackNumber]];
    }
    return lookup;
}

static NSURL *LSPlaceholderURL(void) {
    return [NSURL URLWithString:@"shazamx-preview://lookup"];
}

static UIImage *LSShareArtwork(UITableView *table) {
    UIView *header = table.tableHeaderView;
    if ([header respondsToSelector:@selector(albumArtImageView)]) {
        return [(SHTagResultDefaultTrackView_iPhone *)header albumArtImageView].image;
    }
    // The iOS 7 relay result places its cover directly in a plain header.
    if (LSModern && [header class] == [UIView class]) {
        for (UIView *view in header.subviews) {
            if ([view isKindOfClass:[UIImageView class]] &&
                CGSizeEqualToSize(view.bounds.size, CGSizeMake(144, 144))) {
                return [(UIImageView *)view image];
            }
        }
    }
    return nil;
}

static NSURL *LSShareTrackLink(NSArray *results, LSPreviewLookup *track) {
    NSString *title = LSNormalized(track.title);
    NSString *artist = LSNormalized(track.artist);
    NSURL *match = nil;
    for (id entry in results) {
        if (![entry isKindOfClass:[NSDictionary class]] || ![@"song" isEqual:entry[@"kind"]] ||
            ![entry[@"trackName"] isKindOfClass:[NSString class]] ||
            ![entry[@"artistName"] isKindOfClass:[NSString class]] ||
            ![entry[@"trackViewUrl"] isKindOfClass:[NSString class]] ||
            ![LSNormalized(entry[@"trackName"]) isEqualToString:title] ||
            ![LSNormalized(entry[@"artistName"]) isEqualToString:artist]) continue;

        NSURL *url = [NSURL URLWithString:entry[@"trackViewUrl"]];
        NSString *host = url.host.lowercaseString;
        if (![url.scheme.lowercaseString isEqualToString:@"https"] ||
            !([host isEqualToString:@"music.apple.com"] || [host isEqualToString:@"itunes.apple.com"]) ||
            url.user || url.password) continue;
        if (match && ![match isEqual:url]) return nil;
        match = url;
    }
    return match;
}

static char LSSharePopoverKey;
static char LSClassicShareDelegateKey;

static void LSCopyShareMessage(NSString *message) {
    [UIPasteboard generalPasteboard].string = message;
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:@"Copied to Clipboard"
        message:nil delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
    [alert show];
}

@interface LSClassicShareSheet : NSObject <UIActionSheetDelegate, MFMailComposeViewControllerDelegate> {
    UIViewController *_screen;
    NSString *_message;
    NSInteger _copyIndex;
    NSInteger _mailIndex;
}
+ (void)showFromScreen:(UIViewController *)screen message:(NSString *)message;
@end

@implementation LSClassicShareSheet
+ (void)showFromScreen:(UIViewController *)screen message:(NSString *)message {
    UIWindow *window = screen.view.window;
    if (!window || window.hidden) return;

    LSClassicShareSheet *handler = [[[self alloc] init] autorelease];
    handler->_screen = [screen retain];
    handler->_message = [message copy];

    Class mail = NSClassFromString(@"MFMailComposeViewController");
    BOOL canMail = [mail canSendMail];
    UIActionSheet *sheet = [[[UIActionSheet alloc] initWithTitle:@"Share" delegate:handler
        cancelButtonTitle:@"Cancel" destructiveButtonTitle:nil
        otherButtonTitles:@"Copy to Clipboard", canMail ? @"Email" : nil, nil] autorelease];
    handler->_copyIndex = sheet.firstOtherButtonIndex;
    handler->_mailIndex = canMail ? handler->_copyIndex + 1 : NSNotFound;

    objc_setAssociatedObject(sheet, &LSClassicShareDelegateKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(screen, &LSSharingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // The result can sit inside a tab bar or in a separate window for a fresh match.
    [sheet showInView:window];
}

- (void)actionSheet:(UIActionSheet *)sheet didDismissWithButtonIndex:(NSInteger)index {
    UIViewController *screen = [_screen autorelease];
    _screen = nil;
    objc_setAssociatedObject(screen, &LSSharingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (index == sheet.cancelButtonIndex) return;
    if (index == _copyIndex) {
        LSCopyShareMessage(_message);
    } else if (index == _mailIndex && screen.view.window && !screen.presentedViewController) {
        Class mail = NSClassFromString(@"MFMailComposeViewController");
        MFMailComposeViewController *composer = [mail canSendMail] ? [[[mail alloc] init] autorelease] : nil;
        if (!composer) {
            LSCopyShareMessage(_message);
            return;
        }
        composer.mailComposeDelegate = self;
        [composer setSubject:@"Discovered with Shazam"];
        [composer setMessageBody:_message isHTML:NO];
        objc_setAssociatedObject(composer, &LSClassicShareDelegateKey, self, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [screen presentViewController:composer animated:YES completion:nil];
    }
}

- (void)mailComposeController:(MFMailComposeViewController *)controller
          didFinishWithResult:(MFMailComposeResult)result error:(NSError *)error {
    [controller dismissViewControllerAnimated:YES completion:nil];
}

- (void)dealloc {
    [_screen release];
    [_message release];
    [super dealloc];
}
@end

static BOOL LSShareResultFromAnchor(UIViewController *screen, id result, UIView *anchor, UIImage *tabletArtwork) {
    LSPreviewLookup *track = LSLookupForResult(result);
    if (!track || !screen.view.window) return NO;
    if (screen.presentedViewController || objc_getAssociatedObject(screen, &LSSharingKey)) return YES;

    UINavigationController *navigation = screen.navigationController;
    UITableView *table = anchor ? nil : LSModern ? [(SHTagResultViewController_iPhone *)screen tableView]
        : [(SHTagResultDefaultParentViewController_iPhone *)screen tableView];
    UIImage *artwork = anchor ? tabletArtwork : LSShareArtwork(table);
    NSString *term = [NSString stringWithFormat:@"%@ %@", track.artist, track.title];
    NSString *encoded = [(NSString *)CFURLCreateStringByAddingPercentEscapes(kCFAllocatorDefault,
        (CFStringRef)term, NULL, CFSTR(" !\"#$%&'()*+,/:;=?@[]"), kCFStringEncodingUTF8) autorelease];
    NSString *country = [[[NSLocale currentLocale] objectForKey:NSLocaleCountryCode] uppercaseString] ?: @"US";
    NSURL *lookup = encoded ? [NSURL URLWithString:[NSString stringWithFormat:
        @"https://itunes.apple.com/search?entity=song&limit=50&country=%@&term=%@", country, encoded]] : nil;
    NSURL *search = encoded ? [NSURL URLWithString:[NSString stringWithFormat:
        @"https://music.apple.com/%@/search?term=%@", country.lowercaseString, encoded]] : nil;

    objc_setAssociatedObject(screen, &LSSharingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LSCatalogCompletion showShareSheet = ^(NSArray *results) {
        objc_setAssociatedObject(screen, &LSSharingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!screen.view.window || screen.view.window.hidden || screen.presentedViewController ||
            (!anchor && (screen.navigationController != navigation || (navigation && navigation.topViewController != screen)))) return;
        if (anchor && anchor.window != screen.view.window) return;

        NSURL *trackLink = track.shazamLink ?: LSShareTrackLink(results, track);
        NSString *message = [NSString stringWithFormat:@"I just used Shazam to discover %@ by %@.", track.title, track.artist];
        if (!trackLink && search) message = [message stringByAppendingString:@"\nFind on Apple Music"];
        NSMutableArray *items = [NSMutableArray arrayWithObject:message];
        if (trackLink || search) [items addObject:trackLink ?: search];
        if (artwork) [items addObject:artwork];
        Class activity = NSClassFromString(@"UIActivityViewController");
        if (!activity) {
            NSURL *link = trackLink ?: search;
            NSString *shareText = link
                ? [NSString stringWithFormat:@"%@\n%@", message, link.absoluteString] : message;
            if (LSClassic511) [LSClassicShareSheet showFromScreen:screen message:shareText];
            else LSCopyShareMessage(shareText);
            return;
        }
        UIViewController *sheet = [[[activity alloc]
            initWithActivityItems:items applicationActivities:nil] autorelease];
        if (anchor) {
            UIPopoverController *existing = objc_getAssociatedObject(screen, &LSSharePopoverKey);
            if (existing.popoverVisible) return;
            UIPopoverController *popover = [[[UIPopoverController alloc] initWithContentViewController:sheet] autorelease];
            objc_setAssociatedObject(screen, &LSSharePopoverKey, popover, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [popover presentPopoverFromRect:anchor.bounds inView:anchor
                permittedArrowDirections:UIPopoverArrowDirectionAny animated:YES];
        } else {
            [screen presentViewController:sheet animated:YES completion:nil];
        }
    };
    if (!track.shazamLink && lookup) LSRequestCatalog(lookup, 3, showShareSheet);
    else showShareSheet(nil);
    return YES;
}

static BOOL LSShareResult(UIViewController *screen, id result) {
    return LSShareResultFromAnchor(screen, result, nil, nil);
}

static BOOL LSStockShareInView(UIView *view, UIViewController *screen) {
    if (!view || view.hidden || view.alpha <= 0.01) return NO;
    if ([view isKindOfClass:NSClassFromString(@"SHShareTableViewCell_iPhone")]) return YES;
    if ([view isKindOfClass:[UIControl class]]) {
        NSArray *actions = [(UIControl *)view actionsForTarget:screen forControlEvent:UIControlEventTouchUpInside];
        if ([actions containsObject:NSStringFromSelector(@selector(shareAction:))]) return YES;
    }
    for (UIView *child in view.subviews) {
        if (LSStockShareInView(child, screen)) return YES;
    }
    return NO;
}

static void LSUpdateShareButton(UIViewController *screen, id result) {
    UINavigationItem *item = screen.navigationItem;
    NSMutableArray *buttons = [NSMutableArray arrayWithArray:item.rightBarButtonItems ?: @[]];
    UIBarButtonItem *fallback = nil;
    BOOL stockShare = LSStockShareInView(screen.view, screen);
    for (UIBarButtonItem *button in buttons) {
        if (button.target == screen && button.action == @selector(shazamXShareTag:)) fallback = button;
        if (button.target == screen && button.action == @selector(shareAction:)) stockShare = YES;
    }

    if (!stockShare && LSLookupForResult(result)) {
        if (fallback) return;
        fallback = [[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
            target:screen action:@selector(shazamXShareTag:)] autorelease];
        [buttons addObject:fallback];
    } else {
        if (!fallback) return;
        [buttons removeObjectIdenticalTo:fallback];
    }
    item.rightBarButtonItems = buttons;
}

static BOOL LSShareFromStockCell(UIView *cell) {
    for (UIResponder *responder = cell.nextResponder; responder; responder = responder.nextResponder) {
        if ([responder isKindOfClass:NSClassFromString(@"SHTagResultViewController_iPhone")]) {
            SHTagResultViewController_iPhone *screen = (id)responder;
            return LSShareResult(screen, screen.tagResult);
        }
    }
    return NO;
}

static BOOL LSReserveStockButton(id result) {
    if (!result || result != LSConfiguringResult) return NO;
    LSNeedsPreview = YES;
    return YES;
}

static void LSBindPreview(SHPreviewTrackView *view, LSPreviewLookup *lookup) {
    if (!view) return;
    LSPreviewLookup *boundLookup = (LSClassic511 || LSNeedsPreview) ? lookup : nil;
    if (view == LSClassicCard) {
        LSPreviewLookup *previous = objc_getAssociatedObject(view, &LSLookupKey);
        if ([previous.title isEqualToString:boundLookup.title] &&
            [previous.artist isEqualToString:boundLookup.artist]) {
            view.hidden = NO;
            return;
        }
        [view stopPlaying];
    }
    objc_setAssociatedObject(view, &LSLookupKey, boundLookup, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (boundLookup) {
        if (LSClassic511) {
            if (!view.previewLink) view.previewLink = LSPlaceholderURL();
            if ([view isKindOfClass:NSClassFromString(@"SHTagResultCardPreviewTrackView_iPhone")]) {
                SHTagResultCardPreviewTrackView_iPhone *card = (SHTagResultCardPreviewTrackView_iPhone *)view;
                if (![card previewURL]) [card setPreviewURL:LSPlaceholderURL()];
            }
        }
        view.hidden = NO;
    }
}

static BOOL LSResolvePreviewLink(SHPreviewTrackView *view, BOOL playWhenReady);

static void LSBindClassic511ResultPreview(SHTagResultDefaultParentViewController_iPhone *screen, id result) {
    SHTagResultDefaultTrackView_iPhone *header = screen.trackResultTableHeaderView;
    UIView *visibleHeader = screen.tableView.tableHeaderView;
    if (!header || !visibleHeader || (header != visibleHeader && ![header isDescendantOfView:visibleHeader])) return;
    SHTagResultCardTrackDetailView_iPhone *detail = [header respondsToSelector:@selector(trackDetailView)]
        ? [(SHTagResultCardTrackView_iPhone *)header trackDetailView] : nil;
    SHPreviewTrackView *preview = [detail previewTrackView] ?: [header previewTrackView];
    LSPreviewLookup *lookup = objc_getAssociatedObject(preview, &LSLookupKey) ?: LSLookupForResult(result);
    LSBindPreview(preview, lookup);
    if (preview.window && [UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
        LSResolvePreviewLink(preview, NO);
    }
    [detail setNeedsLayout];
    [header setNeedsLayout];
}

static void LSFinishLookup(LSPreviewLookup *lookup) {
    lookup.loading = NO;
    lookup.playWhenReady = NO;
    lookup.request++;
}

static void LSShowPreviewError(NSString *message) {
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:@"Preview unavailable"
        message:message delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
    [alert show];
}

static BOOL LSResolvePreviewLink(SHPreviewTrackView *view, BOOL playWhenReady) {
    LSPreviewLookup *lookup = objc_getAssociatedObject(view, &LSLookupKey);
    if (!lookup) return NO;
    if (!LSPreviewsEnabled() || !view.window) return YES;
    if (lookup.url) return NO;
    if (playWhenReady) lookup.playWhenReady = YES;
    if (lookup.loading) return YES;

    lookup.loading = YES;
    NSUInteger request = ++lookup.request;

    NSString *country = [[[NSLocale currentLocale] objectForKey:NSLocaleCountryCode] uppercaseString];
    if (country.length != 2 || [country rangeOfCharacterFromSet:
        [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ"] invertedSet]].location != NSNotFound) {
        country = @"US";
    }
    LSFindPreview(lookup.title, lookup.artist, country, ^(NSURL *url, BOOL requestFailed) {
        if (lookup.request != request || objc_getAssociatedObject(view, &LSLookupKey) != lookup) return;
        BOOL shouldPlay = lookup.playWhenReady;
        LSFinishLookup(lookup);
        if (!view.window || !LSPreviewsEnabled() ||
            [UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
        if (!url) {
            if (!shouldPlay) return;
            if (view == LSClassicCard) [view stopPlaying];
            LSShowPreviewError(requestFailed ? @"Couldn't reach iTunes. Try again when you're online."
                                            : @"iTunes has no preview for this version of the song.");
            return;
        }
        lookup.url = url;
        if ([view respondsToSelector:@selector(setPreviewURL:)]) {
            [(SHTagResultCardPreviewTrackView_iPhone *)view setPreviewURL:url];
        } else {
            view.previewLink = url;
        }
        if (shouldPlay) [view startPlaying];
    });
    return YES;
}

static BOOL LSDeferPlayback(SHPreviewTrackView *view) {
    return LSResolvePreviewLink(view, YES);
}

static AVAudioSessionCategoryOptions LSPreviewAudioOptions(AVAudioSession *session) {
    if ([session respondsToSelector:@selector(categoryOptions)]) return session.categoryOptions;
    UInt32 speaker = 0;
    UInt32 size = sizeof(speaker);
    OSStatus status = AudioSessionGetProperty(kAudioSessionProperty_OverrideCategoryDefaultToSpeaker,
        &size, &speaker);
    return status == noErr && speaker ? AVAudioSessionCategoryOptionDefaultToSpeaker : 0;
}

static BOOL LSSetPreviewAudioOptions(AVAudioSession *session, AVAudioSessionCategoryOptions options) {
    if ([session respondsToSelector:@selector(setCategory:withOptions:error:)]) {
        return [session setCategory:AVAudioSessionCategoryPlayAndRecord withOptions:options error:NULL];
    }
    // iOS 5 can change the built-in default while leaving headphones and Bluetooth available.
    UInt32 speaker = (options & AVAudioSessionCategoryOptionDefaultToSpeaker) != 0;
    return AudioSessionSetProperty(kAudioSessionProperty_OverrideCategoryDefaultToSpeaker,
        sizeof(speaker), &speaker) == noErr;
}

static void LSUseSpeakerForPreview(SHPreviewTrackView *view) {
    LSPreviewLookup *lookup = objc_getAssociatedObject(view, &LSLookupKey);
    if (!lookup.url) return;
    SHAudioStreamer *streamer = [view audioStreamer];
    if (!streamer || (LSSpeakerStreamer && LSSpeakerStreamer != streamer)) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionCategoryOptions options = LSPreviewAudioOptions(session);
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
        !(options & AVAudioSessionCategoryOptionDefaultToSpeaker) &&
        LSSetPreviewAudioOptions(session, (options | AVAudioSessionCategoryOptionDefaultToSpeaker))) {
        if (!LSSpeakerStreamer) LSSpeakerStreamer = [streamer retain];
    }
}

static void LSRestorePreviewRouteIfIdle(SHAudioStreamer *streamer) {
    if (!streamer || streamer != LSSpeakerStreamer || ![streamer isIdle]) return;
    LSSpeakerStreamer = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionCategoryOptions options = LSPreviewAudioOptions(session);
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
        (options & AVAudioSessionCategoryOptionDefaultToSpeaker)) {
        LSSetPreviewAudioOptions(session, (options & ~AVAudioSessionCategoryOptionDefaultToSpeaker));
    }
    [streamer release];
}

static BOOL LSBeginClassicPreview(SHPreviewTrackView *view) {
    LSPreviewLookup *lookup = objc_getAssociatedObject(view, &LSLookupKey);
    if (!lookup) return YES;
    if (LSClassicPlayingView == view) return NO;
    [LSClassicPlayingView stopPlaying];
    [LSClassicPlayingView release];
    LSClassicPlayingView = [view retain];
    LSUseSpeakerForPreview(view);
    return YES;
}

static void LSFinishClassicPreviewIfIdle(SHAudioStreamer *streamer) {
    if (!streamer || ![streamer isIdle]) return;
    LSRestorePreviewRouteIfIdle(streamer);
    if (streamer == [LSClassicPlayingView audioStreamer]) {
        SHPreviewTrackView *view = LSClassicPlayingView;
        LSClassicPlayingView = nil;
        [view stopTimer];
        [view release];
    }
}

static void LSUpdateClassicCardPlayback(SHTagResultCardPreviewTrackView_iPhone *view, BOOL playing) {
    if (LSClassic511) {
        // Build 557 derives its icons from the legacy streamer. ShazamX plays the downloaded clip separately.
        [view playButtonImageView].hidden = playing;
        [view stopButtonImageView].hidden = !playing;
        if (!playing) {
            [[view progressView] setProgress:0];
            [[view progressView] setBufferProgress:0];
        }
    } else {
        [view setIsPlaying:playing];
        [view updatePlaybackView];
    }
}

static void LSCloseClassicCard(void) {
    SHTagResultCardPreviewTrackView_iPhone *view = LSClassicCard;
    if (!view) return;
    LSClassicCard = nil;
    LSFinishLookup(objc_getAssociatedObject(view, &LSLookupKey));
    [LSClassicTimer invalidate];
    LSClassicTimer = nil;
    [LSClassicPlayer stop];
    [LSClassicPlayer release];
    LSClassicPlayer = nil;

    if (LSClassicSpeaker) {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        if ([session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
            LSSetPreviewAudioOptions(session, (LSPreviewAudioOptions(session) & ~AVAudioSessionCategoryOptionDefaultToSpeaker));
        }
        LSClassicSpeaker = NO;
    }
    LSUpdateClassicCardPlayback(view, NO);
    view.accessibilityLabel = @"Play preview";
    [view release];
}

static void LSLoadPreviewAudio(NSURL *url, void (^completion)(NSData *)) {
    NSURLRequest *request = [NSURLRequest requestWithURL:url
        cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:15.0];
    [NSURLConnection sendAsynchronousRequest:request queue:[NSOperationQueue mainQueue]
        completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
            BOOL valid = !error && [response isKindOfClass:[NSHTTPURLResponse class]] &&
                [(NSHTTPURLResponse *)response statusCode] == 200 && data.length && data.length <= 8 * 1024 * 1024;
            completion(valid ? data : nil);
        }];
}

static void LSDownloadClassicPreview(SHTagResultCardPreviewTrackView_iPhone *view, LSPreviewLookup *lookup) {
    // A successful lookup re-enters startPlaying once to download the resolved clip.
    lookup.loading = YES;
    NSUInteger requestID = ++lookup.request;
    LSClassicDeadline = [NSProcessInfo processInfo].systemUptime + 15.0;
    void (^playClip)(NSData *) = ^(NSData *data) {
            if (view != LSClassicCard || lookup.request != requestID) return;
            LSFinishLookup(lookup);
            if (!view.window || !LSPreviewsEnabled() ||
                [UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
                LSCloseClassicCard();
                return;
            }
            if (data.length) LSClassicPlayer = [[AVAudioPlayer alloc] initWithData:data error:NULL];
            if (LSClassicPlayer) {
                AVAudioSession *session = [AVAudioSession sharedInstance];
                AVAudioSessionCategoryOptions options = LSPreviewAudioOptions(session);
                if ([session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
                    !(options & AVAudioSessionCategoryOptionDefaultToSpeaker)) {
                    LSClassicSpeaker = LSSetPreviewAudioOptions(session, (options | AVAudioSessionCategoryOptionDefaultToSpeaker));
                }
                if ([LSClassicPlayer play]) {
                    if (LSClassic511) lookup.previewAudio = data;
                    [[view progressView] setBufferProgress:1.0f];
                    view.accessibilityLabel = @"Stop preview";
                    return;
                }
            }
            lookup.previewAudio = nil;
            lookup.url = nil;
            LSCloseClassicCard();
            LSShowPreviewError(@"Couldn't play this preview. Tap Play to try again.");
        };
    if (lookup.previewAudio) playClip(lookup.previewAudio);
    else LSLoadPreviewAudio(lookup.url, playClip);
}

%group SharedPreviews
%hook SHTagResultDefaultTrackView_iPhone
+ (CGFloat)heightForTagResult:(id)result {
    id previous = LSConfiguringResult;
    BOOL needed = LSNeedsPreview;
    LSConfiguringResult = LSLookupForResult(result) ? LSPreviewRecord(result) : nil;
    CGFloat height = %orig;
    LSConfiguringResult = previous;
    LSNeedsPreview = needed;
    return height;
}

- (void)configureWithTag:(SHTagResultMO *)result {
    LSPreviewLookup *lookup = LSLookupForResult(result);
    id previous = LSConfiguringResult;
    BOOL needed = LSNeedsPreview;
    LSConfiguringResult = lookup ? LSPreviewRecord(result) : nil;
    LSNeedsPreview = NO;
    %orig;
    LSBindPreview(self.previewTrackView, lookup);
    LSConfiguringResult = previous;
    LSNeedsPreview = needed;
}
%end

%hook SHTagResultCardTrackDetailView_iPhone
- (id)initWithFrame:(CGRect)frame tagResult:(SHTagResultMO *)result {
    LSPreviewLookup *lookup = LSLookupForResult(result);
    id previous = LSConfiguringResult;
    BOOL needed = LSNeedsPreview;
    LSConfiguringResult = lookup ? LSPreviewRecord(result) : nil;
    LSNeedsPreview = NO;
    id detail = %orig;
    LSBindPreview([detail previewTrackView], lookup);
    LSConfiguringResult = previous;
    LSNeedsPreview = needed;
    return detail;
}
%end

%hook SHPreviewTrackView
- (void)startPlaying {
    if (LSDeferPlayback(self)) return;
    if (!LSModern && !LSBeginClassicPreview(self)) return;
    %orig;
    if (!LSModern) {
        if (LSClassic511) LSUseSpeakerForPreview(self);
        LSFinishClassicPreviewIfIdle([self audioStreamer]);
    }
}

- (void)stopPlaying {
    LSPreviewLookup *lookup = objc_getAssociatedObject(self, &LSLookupKey);
    if (lookup.loading) LSFinishLookup(lookup);
    if (!LSModern && lookup && LSClassicPlayingView != self) return;
    %orig;
}

- (void)startTimer {
    if (!LSModern && objc_getAssociatedObject(self, &LSLookupKey) &&
        [[self streamingTimer] isValid]) return;
    %orig;
}

- (void)updateProgressView {
    if (!LSModern && objc_getAssociatedObject(self, &LSLookupKey) &&
        (LSClassicPlayingView != self || ![[self audioStreamer] isPlaying])) return;
    %orig;
}

- (void)didMoveToWindow {
    %orig;
    LSPreviewLookup *lookup = objc_getAssociatedObject(self, &LSLookupKey);
    if (!self.window && lookup && (lookup.loading || LSClassicPlayingView == self || LSClassicCard == self)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.window && objc_getAssociatedObject(self, &LSLookupKey) == lookup) {
                [self stopPlaying];
            }
        });
    }
}
%end
%end

%group ClassicPreviews
%hook SHTagResultDefaultParentViewController_iPhone
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (LSClassic511) LSBindClassic511ResultPreview(self, self.tagResult);
    LSUpdateShareButton(self, self.tagResult);
}

%new
- (void)shazamXShareTag:(id)sender {
    LSShareResult(self, self.tagResult);
}
%end

%hook SHTagResultCardParentViewController_iPhone
- (void)shareAction:(id)sender {
    if (!LSShareResult(self, self.tagResult)) %orig;
}
%end

%hook SHAudioStreamer
- (void)mainThreadStateNotification {
    %orig;
    LSFinishClassicPreviewIfIdle(self);
}
%end

%hook SHTagResultMO
- (NSURL *)previewURL {
    return LSReserveStockButton(self) ? LSPlaceholderURL() : %orig;
}

%end

%hook SHDefaultTagResultDetail
- (void)configureWithTagResult:(SHTagResultMO *)result {
    LSPreviewLookup *lookup = LSLookupForResult(result);
    id previous = LSConfiguringResult;
    BOOL needed = LSNeedsPreview;
    LSConfiguringResult = lookup ? result : nil;
    LSNeedsPreview = NO;
    %orig;
    LSBindPreview(self.previewButton, lookup);
    LSConfiguringResult = previous;
    LSNeedsPreview = needed;
}
%end

%hook SHTagResultCardPreviewTrackView_iPhone
- (void)buttonPressAction:(id)sender {
    if (!objc_getAssociatedObject(self, &LSLookupKey)) {
        %orig;
        return;
    }
    if (LSClassicCard == self) [self stopPlaying];
    else [self startPlaying];
}

- (void)startPlaying {
    LSPreviewLookup *lookup = objc_getAssociatedObject(self, &LSLookupKey);
    if (!lookup) {
        %orig;
        return;
    }
    if (!self.window || !LSPreviewsEnabled() || (lookup.loading && (!LSClassic511 || lookup.url)) ||
        (LSClassicCard == self && LSClassicPlayer)) return;
    if (LSClassicCard != self) {
        LSCloseClassicCard();
        [LSClassicPlayingView stopPlaying];
        LSClassicCard = [self retain];
        LSClassicDeadline = [NSProcessInfo processInfo].systemUptime + 40.0;
        [self stopTimer];
        LSUpdateClassicCardPlayback(self, YES);
        [[self progressView] setProgress:0.0f];
        [[self progressView] setBufferProgress:0.0f];
        self.accessibilityLabel = @"Cancel loading preview";
        LSClassicTimer = [NSTimer timerWithTimeInterval:0.2 target:self
            selector:@selector(shazamXUpdateClassicPreview:) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:LSClassicTimer forMode:NSRunLoopCommonModes];
    }
    if (!LSDeferPlayback(self)) LSDownloadClassicPreview(self, lookup);
}

- (void)stopPlaying {
    if (LSClassicCard == self) LSCloseClassicCard();
    else if (!objc_getAssociatedObject(self, &LSLookupKey)) %orig;
}

- (void)updatePlaybackView {
    if (LSClassic511 && objc_getAssociatedObject(self, &LSLookupKey)) {
        LSUpdateClassicCardPlayback(self, LSClassicCard == self);
        return;
    }
    %orig;
}

- (void)playbackStateChanged:(NSNotification *)notification {
    if (!objc_getAssociatedObject(self, &LSLookupKey)) %orig;
}

%new
- (void)shazamXUpdateClassicPreview:(NSTimer *)timer {
    if (timer != LSClassicTimer || self != LSClassicCard) return;
    if (!self.window || [UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        LSCloseClassicCard();
        return;
    }
    if (LSClassicPlayer) {
        if ([LSClassicPlayer isPlaying] && LSClassicPlayer.duration > 0) {
            [[self progressView] setProgress:(float)(LSClassicPlayer.currentTime / LSClassicPlayer.duration)];
        } else {
            LSCloseClassicCard();
        }
    } else if ([NSProcessInfo processInfo].systemUptime >= LSClassicDeadline) {
        LSCloseClassicCard();
        LSShowPreviewError(@"The preview took too long to load. Tap Play to try again.");
    }
}
%end
%end

%group Classic511PreviewLayout
%hook SHTagResultDefaultParentViewController_iPhone
- (void)configureTableView:(id)result reloadData:(BOOL)reload {
    id previous = LSConfiguringResult;
    BOOL needed = LSNeedsPreview;
    LSConfiguringResult = LSLookupForResult(result) ? LSPreviewRecord(result) : nil;
    LSNeedsPreview = NO;
    @try {
        %orig;
    } @finally {
        LSConfiguringResult = previous;
        LSNeedsPreview = needed;
    }
    LSBindClassic511ResultPreview(self, result);
}
%end
%end

static void LSBindModernTable(UITableView *table, id result) {
    LSPreviewLookup *lookup = LSLookupForResult(result);
    objc_setAssociatedObject(table, &LSModernLookupKey, lookup, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(table, &LSModernResultKey, lookup ? result : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void LSSetUpCardPreview(UITableView *table, SHTagResultCardTrackDetailView_iPhone *detail) {
    LSPreviewLookup *lookup = objc_getAssociatedObject(table, &LSModernLookupKey);
    if (!detail || !lookup) return;

    SHPreviewTrackView *previous = objc_getAssociatedObject(table, &LSModernPreviewKey);
    SHPreviewTrackView *preview = detail.previewTrackView;
    if (preview && previous == preview) return;
    if (!preview) {
        Class previewClass = NSClassFromString(@"SHTagResultCardStandalonePreviewButton");
        preview = [[[previewClass alloc] initWithFrame:CGRectMake(0, 0, 44, 44)] autorelease];
        if (!preview) return;
        [(SHTagResultCardStandalonePreviewButton *)preview configureWithPreviewLink:LSPlaceholderURL()
            forTrackId:nil matchCategory:nil];
        detail.previewTrackView = preview;
    }
    if (previous) [previous stopPlaying];
    objc_setAssociatedObject(preview, &LSLookupKey, lookup, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(table, &LSModernPreviewKey, preview, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (preview.superview != detail) [detail addSubview:preview];
    preview.hidden = NO;
    [detail setViewPositionBasedOnConfig];
    [detail recalculateBoundsHeight];
    [detail setNeedsLayout];
    [detail layoutIfNeeded];
}

%group ModernPreviews
%hook SHShareTableViewCell_iPhone
- (void)firstShare:(id)sender {
    if (!LSShareFromStockCell(self)) %orig;
}

- (void)secondShare:(id)sender {
    if (!LSShareFromStockCell(self)) %orig;
}

- (void)thirdShare:(id)sender {
    if (!LSShareFromStockCell(self)) %orig;
}

- (void)moreShareAction:(id)sender {
    if (!LSShareFromStockCell(self)) %orig;
}
%end

%hook SHTagResultMO
- (NSURL *)previewURL {
    NSURL *url = %orig;
    return url ?: (LSReserveStockButton(self) ? LSPlaceholderURL() : nil);
}
%end

%hook SHTagResultCardStandalonePreviewButton
- (void)startPlaying {
    if (LSDeferPlayback(self)) return;
    LSUseSpeakerForPreview(self);
    %orig;
    LSUseSpeakerForPreview(self);
}

- (void)stopPlaying {
    LSPreviewLookup *lookup = objc_getAssociatedObject(self, &LSLookupKey);
    if (lookup.loading) LSFinishLookup(lookup);
    %orig;
    LSRestorePreviewRouteIfIdle([self audioStreamer]);
}

- (void)playbackStateChanged:(id)notification {
    %orig;
    LSRestorePreviewRouteIfIdle([self audioStreamer]);
}

- (void)buttonPressAction:(id)sender {
    LSPreviewLookup *lookup = objc_getAssociatedObject(self, &LSLookupKey);
    if (lookup.loading) {
        LSFinishLookup(lookup);
        return;
    }
    if (lookup && !lookup.url && LSDeferPlayback(self)) return;
    %orig;
}
%end

%hook SHTagResultViewController_iPhone
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    LSBindModernTable(self.tableView, self.tagResult);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    LSUpdateShareButton(self, self.tagResult);
    if (self.navigationItem.leftBarButtonItem.action == @selector(closePreview)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isViewLoaded || !self.view.window ||
            self.navigationController.topViewController != self) return;
        UITableView *table = self.tableView;
        SHTagResultCardTrackView_iPhone *header = (id)table.tableHeaderView;
        if (![header respondsToSelector:@selector(trackDetailView)]) return;
        SHTagResultCardTrackDetailView_iPhone *detail = (id)header.trackDetailView;
        LSSetUpCardPreview(table, detail);

        // Keep the header tall enough for the native details before the first table row.
        if (!detail.superview) return;
        CGRect frame = header.frame;
        CGFloat detailBottom = CGRectGetMaxY([detail convertRect:detail.bounds toView:header]);
        if (detailBottom > CGRectGetHeight(frame)) {
            frame.size.height = ceil(detailBottom);
            header.frame = frame;
            table.tableHeaderView = header;
        }
    });
}

- (void)viewWillDisappear:(BOOL)animated {
    SHTagResultCardStandalonePreviewButton *addedPreview = objc_getAssociatedObject(self.tableView, &LSModernPreviewKey);
    if (addedPreview) [addedPreview stopPlaying];
    SHTagResultDefaultTrackView_iPhone *header = self.trackResultTableHeaderView;
    SHPreviewTrackView *preview = header.previewTrackView;
    if (objc_getAssociatedObject(preview, &LSLookupKey)) [preview stopPlaying];
    if ([header respondsToSelector:@selector(trackDetailView)]) {
        SHTagResultCardTrackDetailView_iPhone *detail = (id)[(SHTagResultCardTrackView_iPhone *)header trackDetailView];
        SHPreviewTrackView *cardPreview = detail.previewTrackView;
        if (cardPreview != preview && objc_getAssociatedObject(cardPreview, &LSLookupKey)) [cardPreview stopPlaying];
    }
    %orig;
}

%new
- (void)shazamXShareTag:(id)sender {
    LSShareResult(self, self.tagResult);
}

- (void)configureTableView:(id)result reloadData:(BOOL)reload {
    %orig;
    LSBindModernTable(self.tableView, self.tagResult ?: result);
}
%end

%hook UITableView
- (void)setTableHeaderView:(UIView *)header {
    LSPreviewLookup *lookup = objc_getAssociatedObject(self, &LSModernLookupKey);
    if (lookup && [header class] == [UIView class] && header.subviews.count == 1) {
        UIView *cover = [header.subviews objectAtIndex:0];
        if ([cover isKindOfClass:[UIImageView class]] &&
            CGSizeEqualToSize(cover.bounds.size, CGSizeMake(144, 144))) {
            // The fresh-match cover is supplied by the relay. Give its native
            // detail card room below the cover so its controls cannot overlap the rows.
            SHTagResultMO *result = objc_getAssociatedObject(self, &LSModernResultKey);
            Class detailClass = NSClassFromString(@"SHTagResultCardTrackDetailView_iPhone");
            CGRect frame = header.frame;
            CGFloat coverHeight = CGRectGetHeight(frame);
            SHTagResultCardTrackDetailView_iPhone *detail = [[[detailClass alloc]
                initWithFrame:CGRectMake(0, coverHeight, CGRectGetWidth(frame), 60)
                tagResult:result] autorelease];
            if (detail) {
                detail.autoresizingMask = UIViewAutoresizingFlexibleWidth;
                [header addSubview:detail];
                LSSetUpCardPreview(self, detail);
                // Keep the purchase view in the native layout so the play slot stays put.
                detail.iTunesView.alpha = 0.0;
                detail.iTunesView.userInteractionEnabled = NO;
                detail.iTunesView.accessibilityElementsHidden = YES;
                frame.size.height = coverHeight + MAX(60, CGRectGetHeight(detail.bounds));
                header.frame = frame;
            }
        }
    }
    %orig;
}
%end
%end

@interface SHPreviewButton : UIView
- (UIButton *)playButton;
- (void)playButtonPressed:(id)sender;
- (void)showNotPlayingState;
- (void)showPlayingState;
- (void)showWaitingToPlayState;
@end

@interface SHTagResultTrackViewController_iPad : UIViewController
- (id)tagResult;
- (SHPreviewButton *)playButtonView;
- (UIImageView *)resultMediaAlbumArtImageView;
@end

@interface LSTabletPreview : NSObject <AVAudioPlayerDelegate> {
    AVAudioPlayer *_player;
    SHPreviewButton *_button;
    NSUInteger _request;
}
- (void)toggleButton:(SHPreviewButton *)button lookup:(LSPreviewLookup *)lookup;
- (void)stopButton:(SHPreviewButton *)button;
@end

@implementation LSTabletPreview
- (id)init {
    self = [super init];
    if (self) {
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(applicationWillResign:)
            name:UIApplicationWillResignActiveNotification object:nil];
    }
    return self;
}

- (void)stopButton:(SHPreviewButton *)button {
    if (!_button || (button && button != _button)) return;
    ++_request;
    _player.delegate = nil;
    [_player stop];
    [_player release];
    _player = nil;
    [_button showNotPlayingState];
    [_button release];
    _button = nil;
}

- (void)applicationWillResign:(NSNotification *)notification { [self stopButton:nil]; }

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)success {
    if (_player == player) [self stopButton:nil];
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    if (_player == player) [self stopButton:nil];
}

- (void)toggleButton:(SHPreviewButton *)button lookup:(LSPreviewLookup *)lookup {
    BOOL wasActive = _button == button;
    [self stopButton:nil];
    if (wasActive || !button.window) return;
    _button = [button retain];
    NSUInteger request = ++_request;
    [button showWaitingToPlayState];

    void (^loadClip)(NSURL *, BOOL) = ^(NSURL *url, BOOL requestFailed) {
        if (request != _request) return;
        if (!url || !button.window) {
            [self stopButton:button];
            if (button.window) LSShowPreviewError(requestFailed
                ? @"Couldn't reach iTunes. Try again when you're online."
                : @"iTunes has no preview for this version of the song.");
            return;
        }
        lookup.url = url;
        LSLoadPreviewAudio(url, ^(NSData *data) {
            if (request != _request) return;
            if (!button.window) {
                [self stopButton:button];
                return;
            }
            if (data.length) _player = [[AVAudioPlayer alloc] initWithData:data error:NULL];
            _player.delegate = self;
            if ([_player play]) {
                [button showPlayingState];
            } else {
                lookup.url = nil;
                [self stopButton:button];
                LSShowPreviewError(@"Couldn't play this preview. Tap Play to try again.");
            }
        });
    };
    if (lookup.url) loadClip(lookup.url, NO);
    else {
        NSString *country = [[[NSLocale currentLocale] objectForKey:NSLocaleCountryCode] uppercaseString];
        LSFindPreview(lookup.title, lookup.artist, country.length == 2 ? country : @"US", loadClip);
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopButton:nil];
    [super dealloc];
}
@end

static LSTabletPreview *LSPadPreview;

%group TabletPreviews
%hook SHTagResultTrackViewController_iPad
- (void)viewDidLayoutSubviews {
    %orig;
    SHPreviewButton *button = [self playButtonView];
    if (!button) return;
    LSPreviewLookup *lookup = LSLookupForResult([self tagResult]);
    LSPreviewLookup *previous = objc_getAssociatedObject(button, &LSLookupKey);
    if (![previous.title isEqualToString:lookup.title] || ![previous.artist isEqualToString:lookup.artist]) {
        if (button) [LSPadPreview stopButton:button];
        objc_setAssociatedObject(button, &LSLookupKey, lookup, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (button && lookup && LSPreviewsEnabled()) {
        button.hidden = NO;
        button.playButton.enabled = YES;
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    SHPreviewButton *button = [self playButtonView];
    if (button) [LSPadPreview stopButton:button];
    %orig;
}

- (void)shareButtonPressed:(id)sender {
    UIView *anchor = [sender isKindOfClass:[UIView class]] ? sender : self.view;
    if (!LSPreviewsEnabled() || !LSShareResultFromAnchor(self, [self tagResult],
        anchor, [self resultMediaAlbumArtImageView].image)) %orig;
}
%end

%hook SHPreviewButton
- (void)playButtonPressed:(id)sender {
    LSPreviewLookup *lookup = objc_getAssociatedObject(self, &LSLookupKey);
    if (!lookup || !LSPreviewsEnabled()) {
        %orig;
        return;
    }
    if (!LSPadPreview) LSPadPreview = [[LSTabletPreview alloc] init];
    [LSPadPreview toggleButton:self lookup:lookup];
}
%end
%end

%ctor {
    LSClassic511 = LSMatchesShazam(@"5.1.1", @"557");
    BOOL classic = LSClassic511 || LSMatchesShazam(@"5.5.1", @"572");
    LSModern = LSMatchesShazam(@"7.2.0", @"741");
    if (!classic && !LSModern) return;
    LSInstallFoundationCompatibility();
    LSModernPad = LSModern && UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad;
    if (!LSModernPad) %init(SharedPreviews);
    if (classic) {
        %init(ClassicPreviews);
        if (LSClassic511) %init(Classic511PreviewLayout);
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification
            object:nil queue:nil usingBlock:^(NSNotification *notification) {
                LSCloseClassicCard();
            }];
    } else if (LSModernPad) {
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:nil usingBlock:^(NSNotification *notification) {
                static BOOL installed;
                if (installed) return;
                installed = YES;
                %init(TabletPreviews);
            }];
    } else {
        %init(ModernPreviews);
    }
}
