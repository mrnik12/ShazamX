#import "Compatibility.h"
#import <CoreData/CoreData.h>
#import <AudioToolbox/AudioToolbox.h>
#import <QuartzCore/QuartzCore.h>
#import <CommonCrypto/CommonDigest.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <netinet/in.h>
#import <objc/runtime.h>

static BOOL LSShazam511;
static BOOL LSShazam720;
static BOOL LSShazam720Pad;
static NSUncaughtExceptionHandler *LSPreviousExceptionHandler;

static NSString *LSQueuedTagTitle(void) {
    return LSShazam511 ? @"Unsubmitted Tags" : @"Pending Tags";
}

static void LSWriteTabletException(NSException *exception) {
    @autoreleasepool {
        NSString *report = [NSString stringWithFormat:@"%@\n%@: %@\n\n%@\n", [NSDate date],
            exception.name, exception.reason, [exception.callStackSymbols componentsJoinedByString:@"\n"]];
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/ShazamX-LastException.txt"];
        [report writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
    if (LSPreviousExceptionHandler) LSPreviousExceptionHandler(exception);
}

@interface SHCoreDataHelper : NSObject
- (NSManagedObjectContext *)managedObjectContext;
- (BOOL)save:(NSError **)error;
@end

@interface SHTaggingDataManager : NSObject
- (SHCoreDataHelper *)coreDataHelper;
- (NSArray *)unsubmittedTags;
- (void)deleteTag:(NSManagedObject *)tag;
- (void)cacheTagCountData;
- (NSManagedObject *)saveTagWithTrackId:(id)trackId eventId:(id)eventId tagId:(NSString *)tagId;
@end

static SHTaggingDataManager *LSTagManager(void) {
    id delegate = [UIApplication sharedApplication].delegate;
    return [delegate respondsToSelector:@selector(taggingDataManager)]
        ? [delegate performSelector:@selector(taggingDataManager)] : nil;
}

static NSManagedObjectContext *LSHistoryContext(void) {
    SHTaggingDataManager *manager = LSTagManager();
    return [manager respondsToSelector:@selector(coreDataHelper)]
        ? [[manager coreDataHelper] managedObjectContext] : nil;
}

static void LSRefreshTagCount(void) {
    SHTaggingDataManager *manager = LSTagManager();
    if ([manager respondsToSelector:@selector(cacheTagCountData)]) {
        [manager cacheTagCountData];
    }
}

static void LSCopyMatchFields(NSManagedObject *preview, NSManagedObject *saved) {
    NSArray *fields = @[@"name", @"subtitle", @"cachedArtistString", @"type", @"date", @"completeResult",
                        @"albumArtData", @"albumArtThumbnailData"];
    NSDictionary *previewAttributes = preview.entity.attributesByName;
    NSDictionary *savedAttributes = saved.entity.attributesByName;
    for (NSString *key in fields) {
        if (previewAttributes[key] && savedAttributes[key]) {
            id value = [preview valueForKey:key];
            if (value) {
                [saved setValue:value forKey:key];
            }
        }
    }
}

static NSManagedObject *LSSaveMatch(NSManagedObject *preview, NSString *tagID) {
    NSManagedObjectContext *context = LSHistoryContext();
    if (!context) { return nil; }
    NSEntityDescription *tagEntity = [NSEntityDescription entityForName:@"SHAudioTagMO" inManagedObjectContext:context];
    NSEntityDescription *resultEntity = [NSEntityDescription entityForName:@"SHTagResultMO" inManagedObjectContext:context];
    if (!tagEntity || !resultEntity || ![[tagEntity relationshipsByName] objectForKey:@"tagResult"] ||
        ![[resultEntity attributesByName] objectForKey:@"isInUserTagList"]) {
        return nil;
    }

    NSManagedObject *tag = [[[NSClassFromString(tagEntity.managedObjectClassName) alloc] initWithEntity:tagEntity insertIntoManagedObjectContext:nil] autorelease];
    NSManagedObject *saved = [[[NSClassFromString(resultEntity.managedObjectClassName) alloc] initWithEntity:resultEntity insertIntoManagedObjectContext:nil] autorelease];
    LSCopyMatchFields(preview, saved);
    [saved setValue:@YES forKey:@"isInUserTagList"];
    [saved setValue:@YES forKey:@"viewed"];
    [tag setValue:[preview valueForKey:@"date"] forKey:@"date"];
    [tag setValue:@YES forKey:@"submitted"];
    [tag setValue:(tagID ?: LSCreateTagIdentifier()) forKey:@"tagId"];
    [context insertObject:saved];
    [context insertObject:tag];
    [tag setValue:saved forKey:@"tagResult"];
    NSManagedObject *legacyArtist = nil;
    if (LSShazam511 && [[preview valueForKey:@"subtitle"] length]) {
        // Build 557 derives artistString from SHArtistMO rather than a cached attribute.
        legacyArtist = [NSEntityDescription insertNewObjectForEntityForName:@"SHArtistMO"
            inManagedObjectContext:context];
        [legacyArtist setValue:[preview valueForKey:@"subtitle"] forKey:@"name"];
        [legacyArtist setValue:@0 forKey:@"order"];
        [legacyArtist setValue:saved forKey:@"tagResult"];
    }
    NSError *error = nil;
    if (![context save:&error]) {
        if (legacyArtist) [context deleteObject:legacyArtist];
        [context deleteObject:tag];
        if (saved.managedObjectContext && ![saved isDeleted]) {
            [context deleteObject:saved];
        }
        NSLog(@"[ShazamX] My Tags save failed: %@", error);
        return nil;
    }
    LSRefreshTagCount();
    return saved;
}


static NSString *LSRelayDiagnostic(NSURL *url, NSString *stage, NSError *error) {
    NSMutableArray *codes = [NSMutableArray array];
    for (NSError *cause = error; [cause isKindOfClass:[NSError class]] && codes.count < 4;
         cause = [cause.userInfo objectForKey:NSUnderlyingErrorKey]) {
        NSMutableString *entry = [NSMutableString stringWithFormat:@"%@ %ld", cause.domain, (long)cause.code];
        id domain = [cause.userInfo objectForKey:@"_kCFStreamErrorDomainKey"];
        id code = [cause.userInfo objectForKey:@"_kCFStreamErrorCodeKey"];
        if ([domain isKindOfClass:[NSNumber class]] && [code isKindOfClass:[NSNumber class]]) {
            [entry appendFormat:@" (stream %@/%@)", domain, code];
        }
        [codes addObject:entry];
    }
    return [NSString stringWithFormat:@"%@ %@ failed.\n%@\n%@", url.host, stage,
        [codes componentsJoinedByString:@" ? "], error.localizedDescription];
}

@interface NSData (LSFlatBase64)
- (NSString *)base64EncodedStringWithOptions:(NSUInteger)options;
@end

typedef void (^LSRelayCompletion)(NSURLResponse *, NSData *, NSError *);

@interface LSRelayWebRequest : NSObject <UIWebViewDelegate> {
    UIWebView *_web;
    NSURLRequest *_request;
    NSURL *_healthURL;
    LSRelayCompletion _completion;
    NSDate *_deadline;
    BOOL _submitted;
    BOOL _finishing;
}
- (id)initWithRequest:(NSURLRequest *)request completion:(LSRelayCompletion)completion;
- (void)start;
- (void)cancel;
@end

@implementation LSRelayWebRequest
- (id)initWithRequest:(NSURLRequest *)request completion:(LSRelayCompletion)completion {
    self = [super init];
    if (self) {
        _request = [request copy];
        _completion = [completion copy];
        _deadline = [[NSDate dateWithTimeIntervalSinceNow:request.timeoutInterval] retain];
        _web = [[UIWebView alloc] initWithFrame:CGRectMake(0, 0, 1, 1)];
        _web.delegate = self;
        _healthURL = [[[NSURL URLWithString:@"/health" relativeToURL:request.URL] absoluteURL] retain];
    }
    return self;
}

- (void)start {
    [_web loadRequest:[NSURLRequest requestWithURL:_healthURL
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:_request.timeoutInterval]];
    [self poll];
}

- (void)dealloc {
    _web.delegate = nil;
    [_web release];
    [_request release];
    [_healthURL release];
    [_completion release];
    [_deadline release];
    [super dealloc];
}

- (void)cancel {
    LSRelayCompletion completion = _completion;
    _completion = nil;
    _web.delegate = nil;
    if (_submitted && [_request.HTTPMethod isEqualToString:@"POST"]) {
        [_web stringByEvaluatingJavaScriptFromString:
            @"var x=window.__shazamxUpload;if(x&&x.readyState<4)x.abort();window.__shazamxUpload=null;"];
    }
    [_web stopLoading];
    [completion release];
}

- (void)deliverStatus:(NSInteger)status data:(NSData *)data error:(NSError *)error {
    if (!_completion) {
        return;
    }
    [self retain];
    LSRelayCompletion completion = _completion;
    _completion = nil;
    [self cancel];
    NSHTTPURLResponse *response = status ? [[[NSHTTPURLResponse alloc] initWithURL:_request.URL
        statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:nil] autorelease] : nil;
    completion(response, data, error);
    [completion release];
    [self release];
}

- (void)finishStatus:(NSInteger)status data:(NSData *)data error:(NSError *)error {
    if (!_completion || _finishing) return;
    _finishing = YES;
    // Let UIWebView leave its delegate callback before starting another request or presenting a result.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self deliverStatus:status data:data error:error];
    });
}

- (void)failWithCode:(NSInteger)code description:(NSString *)description {
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:code
        userInfo:@{NSLocalizedDescriptionKey: description}];
    [self finishStatus:0 data:nil error:error];
}

- (BOOL)webView:(UIWebView *)view shouldStartLoadWithRequest:(NSURLRequest *)request
 navigationType:(UIWebViewNavigationType)type {
    return [request.URL.absoluteString isEqualToString:_healthURL.absoluteString];
}

- (void)webView:(UIWebView *)view didFailLoadWithError:(NSError *)error {
    if (error.code != NSURLErrorCancelled) {
        [self finishStatus:0 data:nil error:error];
    }
}

- (void)webViewDidFinishLoad:(UIWebView *)view {
    if (!_completion || _submitted ||
        ![[view stringByEvaluatingJavaScriptFromString:@"location.href"]
          isEqualToString:_healthURL.absoluteString]) {
        return;
    }
    _submitted = YES;
    if ([_request.HTTPMethod isEqualToString:@"GET"]) {
        NSString *body = [view stringByEvaluatingJavaScriptFromString:@"document.body.textContent"];
        NSData *data = [body dataUsingEncoding:NSUTF8StringEncoding];
        id payload = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        NSInteger status = [payload isKindOfClass:[NSDictionary class]] && [[payload objectForKey:@"ok"] isEqual:@YES] ? 200 : 503;
        [self finishStatus:status data:data error:nil];
        return;
    }
    NSString *base64 = [_request.HTTPBody base64EncodedStringWithOptions:0];
    NSString *script = [NSString stringWithFormat:
        @"(function(){window.__shazamxResult=null;try{"
         "var x=window.__shazamxUpload=new XMLHttpRequest(),b=atob('%@'),a=new Uint8Array(b.length);"
         "for(var i=0;i<b.length;i++)a[i]=b.charCodeAt(i);"
         "x.open('POST','/recognize',true);x.timeout=45000;"
         "x.setRequestHeader('Content-Type','audio/wav');"
         "x.onload=function(){window.__shazamxResult=JSON.stringify([x.status,x.responseText]);};"
         "var sent=0;x.upload.onprogress=function(e){sent=e.loaded;};"
         "x.onerror=function(){window.__shazamxResult=JSON.stringify([0,'No HTTP response. Upload progress: '+sent+'/'+a.length+' bytes.']);};"
         "x.ontimeout=function(){window.__shazamxResult=JSON.stringify([-1,'The relay did not reply to the recording within 45 seconds.']);};"
         "x.send(new Blob([a.buffer],{type:'audio/wav'}));}catch(e){window.__shazamxResult=JSON.stringify([0,'WebKit upload: '+e.name]);}})()",
        base64];
    [view stringByEvaluatingJavaScriptFromString:script];
}

- (void)poll {
    if (!_completion) {
        return;
    }
    if ([_deadline timeIntervalSinceNow] <= 0) {
        [self failWithCode:NSURLErrorTimedOut description:@"WebKit did not receive a relay response in time."];
        return;
    }
    if (_submitted) {
        NSString *value = [_web stringByEvaluatingJavaScriptFromString:@"window.__shazamxResult || ''"];
        NSData *json = [value dataUsingEncoding:NSUTF8StringEncoding];
        id result = json.length ? [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] : nil;
        if ([result isKindOfClass:[NSArray class]] && [result count] == 2 &&
            [[result objectAtIndex:0] isKindOfClass:[NSNumber class]] &&
            [[result objectAtIndex:1] isKindOfClass:[NSString class]]) {
            NSInteger status = [[result objectAtIndex:0] integerValue];
            if (status > 0) {
                [self finishStatus:status data:[[result objectAtIndex:1] dataUsingEncoding:NSUTF8StringEncoding] error:nil];
            } else {
                [self failWithCode:(status == -1 ? NSURLErrorTimedOut : NSURLErrorCannotConnectToHost)
                                   description:[result objectAtIndex:1]];
            }
            return;
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 8), dispatch_get_main_queue(), ^{
        [self poll];
    });
}
@end

static BOOL LSRelayUsesWebKit(NSURLRequest *request) {
    NSURL *url = request.URL;
    return LSShazam720 && !LSShazam720Pad && [url.scheme isEqualToString:@"https"] &&
        [url.host isEqualToString:@"legacy-shazam-relay.onrender.com"] &&
        ([url.path isEqualToString:@"/health"] || [url.path isEqualToString:@"/recognize"]) &&
        ![request valueForHTTPHeaderField:@"X-Relay-Token"];
}

static char FixtureMarker;
static NSDictionary *LSPreferences(void);

@interface SHTagResultDefaultTrackView_iPhone : UIView
- (NSManagedObject *)tagResult;
- (UIImageView *)albumArtImageView;
@end

static UIImageView *LSResultArtworkView(UIView *view) {
    if ([view isKindOfClass:%c(SHTagResultDefaultTrackView_iPhone)] &&
        [view respondsToSelector:@selector(albumArtImageView)]) {
        return [(SHTagResultDefaultTrackView_iPhone *)view albumArtImageView];
    }
    for (UIView *child in view.subviews) {
        UIImageView *artworkView = LSResultArtworkView(child);
        if (artworkView) {
            return artworkView;
        }
    }
    return nil;
}

// Keep relay artwork separate from the stock tag database and its image URLs.
static NSString *LS720CoverPath(NSString *title, NSString *artist, BOOL createDirectory) {
    if (![title isKindOfClass:[NSString class]] || !title.length ||
        ![artist isKindOfClass:[NSString class]] || !artist.length) {
        return nil;
    }
    NSData *identity = [NSJSONSerialization dataWithJSONObject:@[title, artist] options:0 error:NULL];
    if (!identity.length) {
        return nil;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(identity.bytes, (CC_LONG)identity.length, digest);
    NSMutableString *filename = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (NSUInteger i = 0; i < sizeof(digest); i++) {
        [filename appendFormat:@"%02x", digest[i]];
    }
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) lastObject];
    NSString *directory = [library stringByAppendingPathComponent:@"ShazamX Covers"];
    if (createDirectory && ![[NSFileManager defaultManager] createDirectoryAtPath:directory
        withIntermediateDirectories:YES attributes:nil error:NULL]) {
        return nil;
    }
    return [directory stringByAppendingPathComponent:filename];
}

static NSCache *LS720CoverCache(void) {
    static NSCache *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 24;
        cache.totalCostLimit = 4 * 1024 * 1024;
    });
    return cache;
}

static void LSStore720Cover(NSString *title, NSString *artist, NSData *cover) {
    NSString *path = LS720CoverPath(title, artist, YES);
    if (path && [cover writeToFile:path atomically:YES]) {
        [LS720CoverCache() removeObjectForKey:path];
        NSString *indexBase = LS720CoverPath(title, @"title-index", NO);
        NSString *indexPath = [indexBase stringByAppendingPathExtension:@"plist"];
        NSDictionary *previous = [NSDictionary dictionaryWithContentsOfFile:indexPath];
        // A title-only lookup is safe only while the cached title has one artist.
        NSString *indexedArtist = !previous || [previous[@"artist"] isEqualToString:artist] ? artist : @"";
        [@{@"artist": indexedArtist} writeToFile:indexPath atomically:YES];
    }
}

static unsigned char LSHexDigit(unsigned char digit) {
    if (digit >= '0' && digit <= '9') {
        return digit - '0';
    }
    if (digit >= 'a' && digit <= 'f') {
        return digit - 'a' + 10;
    }
    return 0xff;
}

static NSData *LSDecodeArtwork(id value) {
    if (![value isKindOfClass:[NSString class]]) {
        return nil;
    }
    NSData *hex = [value dataUsingEncoding:NSASCIIStringEncoding];
    if (!hex.length || hex.length > 512000 || hex.length % 2) {
        return nil;
    }
    const unsigned char *source = (const unsigned char *)hex.bytes;
    NSMutableData *image = [NSMutableData dataWithLength:hex.length / 2];
    unsigned char *destination = (unsigned char *)image.mutableBytes;
    for (NSUInteger i = 0; i < image.length; ++i) {
        unsigned char high = LSHexDigit(source[i * 2]);
        unsigned char low = LSHexDigit(source[i * 2 + 1]);
        if (high > 15 || low > 15) {
            return nil;
        }
        destination[i] = (high << 4) | low;
    }
    return [UIImage imageWithData:image] ? image : nil;
}


@interface SHTagResultViewController_iPhone : UIViewController
- (UITableView *)tableView;
- (NSManagedObject *)tagResult;
- (NSArray *)filteredAddOns;
@end

@interface SHAddOn : NSObject
- (NSString *)providerName;
@end

@interface SHDefaultUserInterfaceManager_iPhone : NSObject
- (id)tabBarController;
- (UIViewController *)tagListViewController;
- (SHTaggingDataManager *)taggingDataManager;
@end

@interface NSObject (LSShazamAppDelegate)
- (SHDefaultUserInterfaceManager_iPhone *)userInterfaceManager;
@end

@interface SHTagListTableViewCell_iPhone : UITableViewCell
- (id)tagResult;
- (UILabel *)trackArtistLabel;
- (UILabel *)trackTitleLabel;
@end

static UIImage *LS720CachedCover(id result, NSString *title, NSString **resolvedArtist) {
    NSString *artist = *resolvedArtist;
    if ([result isKindOfClass:[NSManagedObject class]]) {
        NSManagedObject *record = result;
        NSDictionary *attributes = record.entity.attributesByName;
        if (attributes[@"name"]) {
            title = [record valueForKey:@"name"] ?: title;
        }
        if (!artist.length && attributes[@"cachedArtistString"]) {
            artist = [record valueForKey:@"cachedArtistString"];
        }
        if (!artist.length && attributes[@"subtitle"]) {
            artist = [record valueForKey:@"subtitle"];
        }
    }
    if (!artist.length) {
        NSString *indexBase = LS720CoverPath(title, @"title-index", NO);
        NSDictionary *entry = indexBase ? [NSDictionary dictionaryWithContentsOfFile:
            [indexBase stringByAppendingPathExtension:@"plist"]] : nil;
        artist = entry[@"artist"];
    }

    NSString *path = LS720CoverPath(title, artist, NO);
    *resolvedArtist = artist;
    if (!path) {
        return nil;
    }

    NSCache *cache = LS720CoverCache();
    UIImage *cover = [cache objectForKey:path];
    if (!cover) {
        cover = [UIImage imageWithContentsOfFile:path];
        CGImageRef pixels = cover.CGImage;
        if (pixels) {
            uint64_t cost = (uint64_t)CGImageGetWidth(pixels) * CGImageGetHeight(pixels) * 4;
            if (cost <= cache.totalCostLimit) {
                [cache setObject:cover forKey:path cost:(NSUInteger)cost];
            }
        }
    }
    return cover;
}

@interface SHTagResultCardTrackView_iPhone : SHTagResultDefaultTrackView_iPhone
@end

@interface SHAddOnTableViewCell : UITableViewCell
// Available on iOS 7 and later. The tweak also builds against the iOS 6.1 SDK.
- (UIEdgeInsets)separatorInset;
- (void)setSeparatorInset:(UIEdgeInsets)insets;
@end

static char LS720ThumbnailKey;
static char LS720DetailCoverKey;
static char LS720DeleteIconVisibilityKey;
static char LS720DeleteSeparatorInsetKey;

static void LS720ApplyDetailCover(SHTagResultDefaultTrackView_iPhone *header) {
    UIImage *cover = objc_getAssociatedObject(header, &LS720DetailCoverKey);
    if (!cover) {
        return;
    }
    UIImageView *artwork = [header albumArtImageView];
    if (artwork.image != cover) {
        artwork.image = cover;
    }
}

static void LS720ConfigureDetailCover(SHTagResultDefaultTrackView_iPhone *header) {
    NSManagedObject *result = [header tagResult];
    UIImage *cover = nil;
    if ([result isKindOfClass:[NSManagedObject class]] && result.managedObjectContext && !result.isDeleted) {
        NSString *artist = nil;
        cover = LS720CachedCover(result, nil, &artist);
    }
    objc_setAssociatedObject(header, &LS720DetailCoverKey, cover, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (cover) {
        LS720ApplyDetailCover(header);
        [header setNeedsLayout];
    }
}

%group TagArtwork720
%hook SHTagListTableViewCell_iPhone
- (void)configureWithTag:(id)tag isEditing:(BOOL)editing showFavouriteButton:(BOOL)showFavourite
              indexPath:(NSIndexPath *)indexPath {
    %orig;
    UIImageView *thumbnail = objc_getAssociatedObject(self, &LS720ThumbnailKey);
    thumbnail.image = nil;
    thumbnail.hidden = YES;
    if (editing) {
        return;
    }

    UILabel *artistLabel = [self trackArtistLabel];
    NSString *artist = artistLabel.text;
    UIImage *cover = LS720CachedCover([self tagResult], [self trackTitleLabel].text, &artist);
    if (!cover) {
        return;
    }
    if (!thumbnail) {
        thumbnail = [[[UIImageView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)] autorelease];
        thumbnail.contentMode = UIViewContentModeScaleAspectFit;
        thumbnail.userInteractionEnabled = NO;
        [self.contentView addSubview:thumbnail];
        objc_setAssociatedObject(self, &LS720ThumbnailKey, thumbnail, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    thumbnail.image = cover;
    if (!artistLabel.text.length) {
        artistLabel.text = artist;
    }
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    %orig;
    UIImageView *thumbnail = objc_getAssociatedObject(self, &LS720ThumbnailKey);
    if (!thumbnail.image) {
        return;
    }
    UILabel *titleLabel = [self trackTitleLabel];
    if (!titleLabel.superview) {
        thumbnail.hidden = YES;
        return;
    }
    CGRect titleFrame = [titleLabel.superview convertRect:titleLabel.frame toView:self.contentView];
    CGFloat height = self.contentView.bounds.size.height;
    CGFloat side = floor(MIN(44, MIN(height - 8, titleFrame.origin.x - 16)));
    thumbnail.hidden = self.editing || side <= 0;
    if (!thumbnail.hidden) {
        thumbnail.frame = CGRectMake(8, floor((height - side) / 2), side, side);
    }
}

- (void)prepareForReuse {
    %orig;
    UIImageView *thumbnail = objc_getAssociatedObject(self, &LS720ThumbnailKey);
    thumbnail.image = nil;
    thumbnail.hidden = YES;
}
%end

%hook SHTagResultDefaultTrackView_iPhone
- (void)configureWithTag:(id)tag {
    %orig;
    LS720ConfigureDetailCover(self);
}

- (void)layoutSubviews {
    LS720ApplyDetailCover(self);
    %orig;
}
%end

// The card header implements its own configureWithTag: and creates its own image view.
%hook SHTagResultCardTrackView_iPhone
- (void)configureWithTag:(id)tag {
    %orig;
    LS720ConfigureDetailCover(self);
}
%end

%hook SHAddOnTableViewCell
- (void)configureWithAddOn:(SHAddOn *)action {
    NSNumber *previousVisibility = objc_getAssociatedObject(self, &LS720DeleteIconVisibilityKey);
    if (previousVisibility) {
        self.imageView.hidden = previousVisibility.boolValue;
    }
    NSValue *previousInset = objc_getAssociatedObject(self, &LS720DeleteSeparatorInsetKey);
    if (previousInset) {
        [self setSeparatorInset:previousInset.UIEdgeInsetsValue];
        objc_setAssociatedObject(self, &LS720DeleteSeparatorInsetKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    %orig;
    if ([[action providerName] isEqualToString:@"tag_delete"]) {
        previousVisibility = @(self.imageView.hidden);
        self.imageView.hidden = YES;
    } else {
        previousVisibility = nil;
    }
    objc_setAssociatedObject(self, &LS720DeleteIconVisibilityKey, previousVisibility, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    %orig;
    if (!objc_getAssociatedObject(self, &LS720DeleteIconVisibilityKey)) {
        return;
    }

    UILabel *label = self.textLabel;
    CGRect frame = label.frame;
    CGFloat leadingInset = 15.0;
    if (CGRectGetMinX(frame) > leadingInset) {
        frame.size.width = CGRectGetMaxX(frame) - leadingInset;
        frame.origin.x = leadingInset;
        label.frame = frame;
    }
    if ([self respondsToSelector:@selector(setSeparatorInset:)]) {
        UIEdgeInsets inset = [self separatorInset];
        if (!UIEdgeInsetsEqualToEdgeInsets(inset, UIEdgeInsetsZero)) {
            if (!objc_getAssociatedObject(self, &LS720DeleteSeparatorInsetKey)) {
                objc_setAssociatedObject(self, &LS720DeleteSeparatorInsetKey,
                    [NSValue valueWithUIEdgeInsets:inset], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [self setSeparatorInset:UIEdgeInsetsZero];
        }
    }
}
%end
%end

@interface SHTagResultDefaultParentViewController_iPhone : UIViewController
- (id)initWithTagResult:(NSManagedObject *)result;
@end

%group ClassicResult
%hook SHTagResultMO

- (NSString *)displayTitle {
    if (objc_getAssociatedObject(self, &FixtureMarker)) {
        return [objc_getAssociatedObject(self, &FixtureMarker) objectForKey:@"title"];
    }
    return %orig;
}

- (NSString *)artistString {
    if (objc_getAssociatedObject(self, &FixtureMarker)) {
        return [objc_getAssociatedObject(self, &FixtureMarker) objectForKey:@"artist"];
    }
    return %orig;
}

%end

%end

static char LSRelayResultPresenterKey;
static char LSRelayResultSavedKey;

@interface LSResultPresenter : NSObject {
    UIWindow *_previewWindow;
    UIWindow *_previousWindow;
}
- (void)addRelayResultToMyTags:(SHTagResultViewController_iPhone *)screen;
+ (void)showTitle:(NSString *)title artist:(NSString *)artist artwork:(NSData *)artwork artworkURL:(NSURL *)artworkURL;
- (void)openTitle:(NSString *)title artist:(NSString *)artist artwork:(NSData *)artwork artworkURL:(NSURL *)artworkURL;
@end

static NSManagedObject *LSBuildRelayResult(NSEntityDescription *entity, Class resultClass, NSString *title,
                                           NSString *artist, NSData *art, NSDate *date) {
    NSManagedObject *result = [[[resultClass alloc] initWithEntity:entity insertIntoManagedObjectContext:nil] autorelease];
    [result setValue:title forKey:@"name"];
    [result setValue:artist forKey:@"subtitle"];
    if ([entity.attributesByName objectForKey:@"cachedArtistString"]) [result setValue:artist forKey:@"cachedArtistString"];
    [result setValue:@"music" forKey:@"type"];
    [result setValue:date forKey:@"date"];
    [result setValue:@YES forKey:@"completeResult"];
    if ((!LSShazam720 || LSShazam720Pad) && art.length) {
        for (NSString *key in @[@"albumArtData", @"albumArtThumbnailData"]) {
            if (entity.attributesByName[key]) {
                [result setValue:art forKey:key];
            }
        }
    }
    return result;
}

@interface SHTagResultViewController_iPad : UIViewController
- (id)initWithTagResult:(NSManagedObject *)result modal:(BOOL)modal;
- (void)reloadData;
@end

static void LSPresentPadResult(UIViewController *host, UIViewController *screen) {
    [screen view];
    screen.navigationItem.leftBarButtonItem = [[[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:screen
        action:@selector(shazamXCloseTabletResult)] autorelease];
    UINavigationController *navigation = [[[UINavigationController alloc]
        initWithRootViewController:screen] autorelease];
    [host presentViewController:navigation animated:YES completion:nil];
}

@implementation LSResultPresenter

- (void)closePreview {
    _previewWindow.hidden = YES;
    [_previousWindow makeKeyWindow];
    [_previewWindow release];
    _previewWindow = nil;
    [_previousWindow release];
    _previousWindow = nil;
}

static BOOL LSSaveRelayMatch720(NSManagedObject *preview, SHTaggingDataManager *manager, NSString *tagID, NSError **error) {
    if (!preview || ![manager respondsToSelector:@selector(saveTagWithTrackId:eventId:tagId:)]) {
        return NO;
    }
    SHCoreDataHelper *store = [manager coreDataHelper];
    if (![store respondsToSelector:@selector(save:)]) {
        return NO;
    }

    // A relay match has a local tag ID, but no native Shazam track or event ID.
    NSManagedObject *saved = [manager saveTagWithTrackId:nil eventId:nil tagId:(tagID ?: LSCreateTagIdentifier())];
    NSManagedObjectContext *context = saved.managedObjectContext;
    if (!context) {
        return NO;
    }
    NSManagedObject *tag = [saved valueForKey:@"audioTag"];
    LSCopyMatchFields(preview, saved);
    if (tagID && tag.entity.attributesByName[@"date"]) {
        [tag setValue:[preview valueForKey:@"date"] forKey:@"date"];
    }
    [saved setValue:@YES forKey:@"wasAddedToMyTags"];
    if (LSShazam720Pad) [saved setValue:@YES forKey:@"isFavourite"];
    if ([store save:error]) {
        if ([manager respondsToSelector:@selector(cacheTagCountData)]) {
            [manager cacheTagCountData];
        }
        return YES;
    }
    if (tag.managedObjectContext == context) {
        [context deleteObject:tag];
    }
    if (saved.managedObjectContext == context) {
        [context deleteObject:saved];
    }
    return NO;
}

- (void)addRelayResultToMyTags:(SHTagResultViewController_iPhone *)screen {
    if (!_previewWindow || screen.view.window != _previewWindow) {
        return;
    }

    id delegate = [UIApplication sharedApplication].delegate;
    SHDefaultUserInterfaceManager_iPhone *manager = [delegate respondsToSelector:@selector(userInterfaceManager)]
        ? [delegate userInterfaceManager] : nil;
    NSManagedObject *result = [screen tagResult];
    if (!objc_getAssociatedObject(screen, &LSRelayResultSavedKey)) {
        NSError *error = nil;
        SHTaggingDataManager *tagManager = LSTagManager();
        if (!tagManager && [manager respondsToSelector:@selector(taggingDataManager)]) {
            tagManager = [manager taggingDataManager];
        }
        if (!LSSaveRelayMatch720(result, tagManager, nil, &error)) {
            NSLog(@"[ShazamX] Native My Tags save failed: %@", error);
            screen.navigationItem.prompt = error.localizedDescription ?: @"Could not save to My Tags.";
            return;
        }
        objc_setAssociatedObject(screen, &LSRelayResultSavedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [result setValue:@YES forKey:@"wasAddedToMyTags"];
    }
    id tabs = [manager respondsToSelector:@selector(tabBarController)] ? [manager tabBarController] : nil;
    UIViewController *list = [manager respondsToSelector:@selector(tagListViewController)]
        ? [manager tagListViewController] : nil;
    if (!list || ![tabs respondsToSelector:@selector(setSelectedViewController:)]) {
        screen.navigationItem.prompt = @"Saved to My Tags.";
        return;
    }

    [self closePreview];
    [tabs setSelectedViewController:list];
    UINavigationController *navigation = [list isKindOfClass:[UINavigationController class]]
        ? (UINavigationController *)list : list.navigationController;
    [navigation popToRootViewControllerAnimated:NO];
}

+ (void)showTitle:(NSString *)title artist:(NSString *)artist artwork:(NSData *)artwork artworkURL:(NSURL *)artworkURL {
    static LSResultPresenter *presenter;
    if (!presenter) {
        presenter = [[LSResultPresenter alloc] init];
    }
    [presenter openTitle:title artist:artist artwork:artwork artworkURL:artworkURL];
}

- (void)presentTabletMatch:(NSManagedObject *)result artwork:(NSData *)artwork artworkURL:(NSURL *)artworkURL
                     title:(NSString *)title artist:(NSString *)artist {
    UIViewController *host = [UIApplication sharedApplication].keyWindow.rootViewController;
    while (host.presentedViewController) host = host.presentedViewController;
    Class controller = NSClassFromString(@"SHTagResultViewController_iPad");
    if (!host.view.window || ![controller instancesRespondToSelector:@selector(initWithTagResult:modal:)]) return;

    BOOL saved = LSSaveRelayMatch720(result, LSTagManager(), nil, NULL);
    if (saved) {
        [result setValue:@YES forKey:@"wasAddedToMyTags"];
        [result setValue:@YES forKey:@"isFavourite"];
    }
    UIViewController *screen = [[[controller alloc] initWithTagResult:result modal:YES] autorelease];
    if (!screen) return;
    if (!saved) screen.navigationItem.prompt = @"Could not save to Favorites.";
    if (artwork.length) LSStore720Cover(title, artist, artwork);
    LSPresentPadResult(host, screen);

    if (artworkURL && !artwork.length) {
        NSURLRequest *request = [NSURLRequest requestWithURL:artworkURL
            cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:12.0];
        [NSURLConnection sendAsynchronousRequest:request queue:[NSOperationQueue mainQueue]
            completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
                if (!error && data.length && [response isKindOfClass:[NSHTTPURLResponse class]] &&
                    [(NSHTTPURLResponse *)response statusCode] == 200) {
                    LSStore720Cover(title, artist, data);
                    if (screen.view.window) [(SHTagResultViewController_iPad *)screen reloadData];
                }
            }];
    }
}

- (void)openTitle:(NSString *)title artist:(NSString *)artist artwork:(NSData *)artwork artworkURL:(NSURL *)artworkURL {
    if (_previewWindow) {
        return;
    }
    @try {
        // The app version is fixed for this process. Keep the entity and its owning model alive.
        static NSManagedObjectModel *resultModel;
        static NSEntityDescription *resultEntity;
        if (!LSShazam511 && !resultModel) {
            NSURL *modelURL = [[NSBundle mainBundle]
                URLForResource:(LSShazam720 ? @"ShazamDataModel 7.2.0-0" : @"ShazamDataModel 5.5.1-0")
                withExtension:@"mom"
                subdirectory:@"ShazamDataModel.momd"];
            if (!modelURL) {
                [NSException raise:NSInternalInconsistencyException format:@"The Shazam data model was not found."];
            }
            NSManagedObjectModel *model = [[[NSManagedObjectModel alloc] initWithContentsOfURL:modelURL] autorelease];
            for (NSEntityDescription *entity in model.entities) {
                if ([entity.managedObjectClassName isEqualToString:@"SHTagResultMO"]) {
                    resultModel = [model retain];
                    resultEntity = entity;
                    break;
                }
            }
        }

        Class resultClass = %c(SHTagResultMO);
        Class controllerClass = LSShazam720 ? %c(SHTagResultViewController_iPhone)
            : %c(SHTagResultDefaultParentViewController_iPhone);
        if (LSShazam511) {
            resultEntity = [NSEntityDescription entityForName:@"SHTagResultMO" inManagedObjectContext:LSHistoryContext()];
        }
        if (!resultEntity) {
            [NSException raise:NSInternalInconsistencyException format:@"The Core Data model has no SHTagResultMO entity."];
        }
        if (!resultClass || !controllerClass) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"Missing runtime class: %@.",
                               !resultClass ? @"SHTagResultMO" : @"SHTagResultDefaultParentViewController_iPhone"];
        }

        NSManagedObject *result = LSBuildRelayResult(resultEntity, resultClass, title, artist, artwork, [NSDate date]);
        objc_setAssociatedObject(result, &FixtureMarker, @{@"title": title, @"artist": artist}, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        if (LSShazam720Pad) {
            [self presentTabletMatch:result artwork:artwork artworkURL:artworkURL title:title artist:artist];
            return;
        }

        SHTagResultDefaultParentViewController_iPhone *screen =
            [[[controllerClass alloc] initWithTagResult:result] autorelease];
        if (!screen) {
            [NSException raise:NSInternalInconsistencyException format:@"Shazam could not create its result screen."];
        }
        // Exercise the native screen before presenting so setup errors are visible.
        [screen view];
        if (LSShazam720) {
            screen.navigationItem.prompt = artist;
            objc_setAssociatedObject(screen, &LSRelayResultPresenterKey, self, OBJC_ASSOCIATION_ASSIGN);
        }
        screen.navigationItem.leftBarButtonItem = [[[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemDone
            target:self action:@selector(closePreview)] autorelease];
        UINavigationController *navigation =
            [[[UINavigationController alloc] initWithRootViewController:screen] autorelease];
        _previousWindow = [[UIApplication sharedApplication].keyWindow retain];
        _previewWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        _previewWindow.rootViewController = navigation;
        [_previewWindow makeKeyAndVisible];
        NSManagedObject *saved = LSShazam720 ? nil : LSSaveMatch(result, nil);
        if (!LSShazam720 && !saved) {
            screen.navigationItem.prompt = @"Could not save to My Tags.";
        }
        UIWindow *resultWindow = _previewWindow;
        void (^showCover)(NSData *) = ^(NSData *cover) {
            if (!LSShazam720 || !cover.length) {
                return;
            }
            LSStore720Cover(title, artist, cover);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2),
                           dispatch_get_main_queue(), ^{
                if (_previewWindow != resultWindow) {
                    return;
                }
                UIImage *image = [UIImage imageWithData:cover];
                if (!image) {
                    return;
                }
                SHTagResultViewController_iPhone *resultScreen = (SHTagResultViewController_iPhone *)screen;
                UITableView *table = [resultScreen tableView];
                if (!table) {
                    return;
                }
                // The stock header has incomplete geometry for a relay result.
                // Reserve the full cover height so the first action row starts below it.
                CGFloat width = table.bounds.size.width;
                UIView *header = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 164)] autorelease];
                UIImageView *coverView = [[[UIImageView alloc] initWithImage:image] autorelease];
                coverView.frame = CGRectMake((width - 144) / 2, 10, 144, 144);
                coverView.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                    UIViewAutoresizingFlexibleRightMargin;
                coverView.contentMode = UIViewContentModeScaleAspectFit;
                [header addSubview:coverView];
                table.tableHeaderView = header;
                coverView.alpha = 0;
                [UIView animateWithDuration:0.2 animations:^{ coverView.alpha = 1; }];
            });
        };
        showCover(artwork);
        if (artworkURL && (!LSShazam720 || !artwork.length)) {
            NSURLRequest *request = [NSURLRequest requestWithURL:artworkURL
                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12];
            [NSURLConnection sendAsynchronousRequest:request queue:[NSOperationQueue mainQueue]
                completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
                if (error || !data.length ||
                    ![response isKindOfClass:[NSHTTPURLResponse class]] ||
                    [(NSHTTPURLResponse *)response statusCode] != 200) {
                    return;
                }
                id payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                NSData *cover = [payload isKindOfClass:[NSDictionary class]]
                    ? LSDecodeArtwork([payload objectForKey:@"artwork"]) : nil;
                if (cover.length) {
                    NSManagedObjectContext *context = saved.managedObjectContext;
                    if (context && ![saved isDeleted]) {
                        [saved setValue:cover forKey:@"albumArtData"];
                        [saved setValue:cover forKey:@"albumArtThumbnailData"];
                        NSError *error = nil;
                        if (![context save:&error]) {
                            NSLog(@"[ShazamX] Could not save artwork: %@", error);
                        }
                    }
                    if (LSShazam720) {
                        showCover(cover);
                    } else if (_previewWindow == resultWindow) {
                        [result setValue:cover forKey:@"albumArtData"];
                        [result setValue:cover forKey:@"albumArtThumbnailData"];
                        LSResultArtworkView(screen.view).image = [UIImage imageWithData:cover];
                    }
                }
            }];
        }
    } @catch (NSException *exception) {
        if (_previewWindow) {
            [self closePreview];
        }
        if (LSShazam720) {
            NSLog(@"[ShazamX] Native 7.2.0 result screen: %@", exception.reason);
            UIAlertView *match = [[[UIAlertView alloc] initWithTitle:title message:artist
                delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
            [match show];
            return;
        }
        UIAlertView *error = [[[UIAlertView alloc] initWithTitle:@"Result preview unavailable"
            message:exception.reason delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
        [error show];
    }
}

@end

%group RelayAddToTags720
%hook SHTagResultViewController_iPhone
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    LSResultPresenter *presenter = objc_getAssociatedObject(self, &LSRelayResultPresenterKey);
    // Section 2 is the stock add-on list. Identify the action by its provider, independent of locale.
    if (presenter && table == [self tableView] && path.section == 2) {
        NSArray *actions = [self filteredAddOns];
        if (path.row < actions.count) {
            SHAddOn *action = [actions objectAtIndex:path.row];
            if ([action respondsToSelector:@selector(providerName)] &&
                [[action providerName] isEqualToString:@"tag_add"]) {
                [table deselectRowAtIndexPath:path animated:YES];
                [presenter addRelayResultToMyTags:self];
                return;
            }
        }
    }
    %orig;
}
%end
%end

#import <AVFoundation/AVFoundation.h>

#import <math.h>
#import <errno.h>
#import <CFNetwork/CFNetwork.h>

@class SHUnsubmittedTagView;

@interface SHTagButtonView_iPhone : UIView
- (SHUnsubmittedTagView *)unsubmittedTagView;
- (UIView *)audioReactiveView;
- (UIButton *)taggingButton;
- (UIImageView *)tagButtonBackgroundImageView;
- (void)startTaggingAnimation;
- (void)stopTaggingAnimation;
@end

@interface SHTagViewController_iPhone : UIViewController
- (SHUnsubmittedTagView *)unsubmittedTagView;
- (SHTagButtonView_iPhone *)taggingView;
- (UIButton *)cancelTaggingButton;
- (UIButton *)settingsButton;
- (UILabel *)taggingStatusLabel;
- (BOOL)startTaggingOnAppear;
- (void)setStartTaggingOnAppear:(BOOL)enabled;
- (void)taggingButtonPressed:(id)sender;
@end

// The native visualizer requests levels through these two methods.
enum { LSClassicBandCount = 4 };

@interface LSAnimationMeter : NSObject {
    float _level;
    float _bandFilters[LSClassicBandCount - 1][2];
    float _bandWeights[LSClassicBandCount];
    BOOL _hasPCM;
}
- (void)updateFromRecorder:(AVAudioRecorder *)recorder;
- (void)updateFromPCM:(const int16_t *)samples count:(NSUInteger)count;
- (float)spectrumLevelAtIndex:(NSUInteger)index;
- (BOOL)hasPCM;
- (float)levelForBand:(id)band;
- (float)trebleLevel;
@end

@implementation LSAnimationMeter

- (void)updateFromRecorder:(AVAudioRecorder *)recorder {
    float level = 0;
    if (recorder.isRecording) {
        [recorder updateMeters];
        float power = [recorder averagePowerForChannel:0];
        level = fminf(1.0f, fmaxf(0.0f, (power + 52.0f) / 46.0f));
    }
    // One broadband level drives every classic band, so limit its visual amplitude.
    level *= 0.60f;
    _level += (level - _level) * (level > _level ? 0.65f : 0.20f);
}

- (void)updateFromPCM:(const int16_t *)samples count:(NSUInteger)count {
    // Two cascaded low-pass stages at each crossover for 16 kHz microphone PCM.
    static const float coefficients[] = {0.1005f, 0.3138f, 0.6442f};
    float powers[LSClassicBandCount] = {};
    float broadbandPower = 0;
    for (NSUInteger i = 0; i < count; i++) {
        float input = samples[i] / 32768.0f;
        broadbandPower += input * input;
        float previous = 0;
        for (NSUInteger band = 0; band < LSClassicBandCount - 1; band++) {
            float *filter = _bandFilters[band];
            filter[0] += coefficients[band] * (input - filter[0]);
            filter[1] += coefficients[band] * (filter[0] - filter[1]);
            float component = filter[1] - previous;
            powers[band] += component * component;
            previous = filter[1];
        }
        float upper = input - previous;
        powers[LSClassicBandCount - 1] += upper * upper;
    }

    float decibels = 10.0f * log10f(fmaxf(1e-12f, broadbandPower / count));
    float level = 0.60f * fminf(1.0f, fmaxf(0.0f, (decibels + 52.0f) / 46.0f));
    _level += (level - _level) * (level > _level ? 0.65f : 0.20f);

    float amplitudes[LSClassicBandCount];
    float total = 0;
    for (NSUInteger band = 0; band < LSClassicBandCount; band++) {
        amplitudes[band] = sqrtf(powers[band]);
        total += amplitudes[band];
    }
    for (NSUInteger band = 0; band < LSClassicBandCount; band++) {
        float share = total > 0 ? amplitudes[band] / total : 0;
        float weight = fminf(1.6f, 0.35f + 2.6f * share);
        float previous = _bandWeights[band];
        _bandWeights[band] = _hasPCM ? previous + (weight - previous) *
            (weight > previous ? 0.60f : 0.30f) : weight;
    }
    _hasPCM = YES;
}

- (BOOL)hasPCM {
    return _hasPCM;
}

- (float)spectrumLevelAtIndex:(NSUInteger)index {
    return _hasPCM ? _level * _bandWeights[index] : _level;
}

- (float)levelForBand:(id)band {
    return _level;
}

- (float)trebleLevel {
    return _level;
}

@end

static id ActiveAnimationView;
static char LSPadRingMaskKey;
static char LSPadOriginalRingMaskKey;

static void LSClipTabletRing(SHTagButtonView_iPhone *dial, UIView *ring) {
    UIView *face = [dial tagButtonBackgroundImageView];
    if (!face.superview || CGRectIsEmpty(face.bounds)) face = [dial taggingButton];
    UIWindow *window = ring.window;
    if (!window || face.window != window) return;

    // Measure in window points so the renderer's local scale cannot inflate the cap.
    CGRect faceRect = [face convertRect:face.bounds toView:window];
    CGFloat diameter = MIN(CGRectGetWidth(faceRect), CGRectGetHeight(faceRect));
    if (diameter <= 0) return;
    CGFloat radius = diameter / 2.0f + MIN(12.0f, diameter * 0.12f);
    CGRect circle = CGRectMake(CGRectGetMidX(faceRect) - radius, CGRectGetMidY(faceRect) - radius,
        radius * 2, radius * 2);
    circle = [ring convertRect:circle fromView:window];
    circle = CGRectOffset(circle, -CGRectGetMinX(ring.bounds), -CGRectGetMinY(ring.bounds));

    CALayer *renderLayer = ring.layer;
    CAShapeLayer *mask = [CAShapeLayer layer];
    objc_setAssociatedObject(ring, &LSPadRingMaskKey, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(ring, &LSPadOriginalRingMaskKey, renderLayer.mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mask.frame = ring.bounds;
    mask.path = [UIBezierPath bezierPathWithOvalInRect:circle].CGPath;
    renderLayer.mask = mask;
    [CATransaction commit];
}

static void LSRestoreTabletRingMask(UIView *ring) {
    CALayer *mask = objc_getAssociatedObject(ring, &LSPadRingMaskKey);
    if (!mask) return;
    if (ring.layer.mask == mask) ring.layer.mask = objc_getAssociatedObject(ring, &LSPadOriginalRingMaskKey);
    objc_setAssociatedObject(ring, &LSPadRingMaskKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(ring, &LSPadOriginalRingMaskKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@interface LSTabletRingLayerState : NSObject {
    CALayer *_layer;
    CATransform3D _transform;
    float _opacity;
    BOOL _hidden;
    CGPathRef _path;
    NSDictionary *_animations;
}
- (id)initWithLayer:(CALayer *)layer;
- (void)restore;
@end

@implementation LSTabletRingLayerState
- (id)initWithLayer:(CALayer *)layer {
    self = [super init];
    if (self) {
        _layer = [layer retain];
        _transform = layer.transform;
        _opacity = layer.opacity;
        _hidden = layer.hidden;
        if ([layer isKindOfClass:[CAShapeLayer class]]) {
            CGPathRef path = [(CAShapeLayer *)layer path];
            if (path) _path = CGPathRetain(path);
        }
        NSMutableDictionary *animations = [NSMutableDictionary dictionary];
        for (NSString *key in layer.animationKeys) {
            CAAnimation *animation = [layer animationForKey:key];
            if (animation) [animations setObject:animation forKey:key];
        }
        _animations = [animations copy];
    }
    return self;
}

- (void)restore {
    for (NSString *key in _layer.animationKeys) {
        if ([_layer animationForKey:key] != [_animations objectForKey:key]) {
            [_layer removeAnimationForKey:key];
        }
    }
    _layer.transform = _transform;
    _layer.opacity = _opacity;
    _layer.hidden = _hidden;
    if ([_layer isKindOfClass:[CAShapeLayer class]]) [(CAShapeLayer *)_layer setPath:_path];
    for (NSString *key in _animations) {
        if (![_layer animationForKey:key]) [_layer addAnimation:[_animations objectForKey:key] forKey:key];
    }
}

- (void)dealloc {
    if (_path) CGPathRelease(_path);
    [_animations release];
    [_layer release];
    [super dealloc];
}
@end

static void LSCaptureTabletRingSublayers(CALayer *layer, NSMutableArray *states) {
    for (CALayer *child in layer.sublayers) {
        [states addObject:[[[LSTabletRingLayerState alloc] initWithLayer:child] autorelease]];
        LSCaptureTabletRingSublayers(child, states);
    }
}

static LSAnimationMeter *FrameMeter;


static NSDictionary *LSPreferences(void) {
    return [NSDictionary dictionaryWithContentsOfFile:
        @"/var/mobile/Library/Preferences/org.legacyshazam.settings.plist"];
}

static BOOL LSRecognitionEnabled(void) {
    id enabled = [LSPreferences() objectForKey:@"Enabled"];
    return ![enabled isKindOfClass:[NSNumber class]] || [enabled boolValue];
}

@interface SHAudioMetering : NSObject
- (id)initWithFrameSize:(int)frameSize sampleRate:(float)sampleRate;
- (void)performFFTOnAudioData:(int16_t *)samples size:(unsigned long)size;
- (unsigned int)fftFrameSize;
- (float)sampleRate;
@end

@interface SHTaggingAnimationView_PNG : UIView
- (id)pngLayer;
- (void)startRotationAnimation;
@end

@interface SHTaggingAnimationRingLayer_PNG : NSObject
- (SHAudioMetering *)audioMetering;
- (void)update;
- (NSArray *)layerArray;
@end

@interface SHTaggingAnimationView : UIView
- (NSArray *)rings;
@end

@interface SHTaggingAnimationRingLayer : CALayer
- (NSArray *)wedges;
@end

@interface SHTaggingAnimationWedgeLayer : CAShapeLayer
- (SHAudioMetering *)audioMetering;
- (float)currentScaleFromAudio;
- (void)setCurrentScaleFromAudio:(float)scale;
- (void)setAudioMetering:(SHAudioMetering *)meter;
- (BOOL)isTagging;
- (void)setIsTagging:(BOOL)tagging;
@end

enum {
    LSStockMeterSampleRate = 44100,
    LSPCMSampleRate = 16000,
    LSPCMFrameCount = 8 * LSPCMSampleRate,
    LSFFTFrameCount = 512
};

static char LSNativeMeterKey;

@interface LSRecognition : NSObject <AVAudioRecorderDelegate> {
    AVAudioRecorder *_recorder;
    NSString *_previousCategory;
    AVAudioSessionCategoryOptions _previousCategoryOptions;
    double _previousPreferredSampleRate;
    unsigned int _captureSampleRate;
    BOOL _busy;
    BOOL _waitingForRelay;
    NSUInteger _relayAttempt;
    LSRelayWebRequest *_relayWebRequest;
    NSData *_pendingRecording;
    UILabel *_statusLabel;
    NSString *_previousStatus;
    BOOL _statusWasHidden;
    CGFloat _statusAlpha;
    BOOL _statusWasChanged;
    BOOL _ownsStatusLabel;
    UIButton *_cancelButton;
    UIButton *_relayCancelButton;
    UIButton *_settingsButton;
    BOOL _settingsWasHidden;
    BOOL _cancelWasHidden;
    BOOL _cancelWasEnabled;
    CGFloat _cancelOriginalAlpha;
    SHTagButtonView_iPhone *_dial;
    LSAnimationMeter *_animationMeter;
    AudioQueueRef _pcmQueue;
    NSMutableData *_pcmRecording;
    NSUInteger _pcmCaptureID;
    BOOL _pcmFinishing;
    SHAudioMetering *_nativeMeter;
    SHAudioMetering *_wedgeMeter;
    NSArray *_wedgeMeterState;
    NSMutableData *_stockMeterBuffer;
    NSUInteger _stockMeterSamples;
    unsigned int _stockMeterRate;
    unsigned int _stockMeterPhase;
    int16_t _stockMeterPreviousSample;
    BOOL _stockMeterHasPreviousSample;
    SHTaggingAnimationRingLayer_PNG *_nativeRing;
    UIView *_tabletRingView;
    UIView *_tabletIdleRingView;
    NSArray *_tabletIdleRingLayers;
    BOOL _tabletIdleRingHidden;
}
- (void)startWithDial:(SHTagButtonView_iPhone *)dial cancelButton:(UIButton *)button statusLabel:(UILabel *)statusLabel
       settingsButton:(UIButton *)settingsButton hostView:(UIView *)hostView;
- (BOOL)cancelListening;
- (void)layoutTabletStatusForDial:(SHTagButtonView_iPhone *)dial;
- (void)submitAudio:(NSData *)audio relayURL:(NSURL *)relayURL attempt:(NSUInteger)attempt retryAvailable:(BOOL)retryAvailable;
- (void)waitForRelayWithAudio:(NSData *)audio relayURL:(NSURL *)relayURL deadline:(NSTimeInterval)deadline attempt:(NSUInteger)attempt;
- (LSAnimationMeter *)updateAnimationMeter;
- (void)receivePCMBuffer:(AudioQueueBufferRef)buffer fromQueue:(AudioQueueRef)queue;
- (void)submitFinishedRecording:(NSData *)audio;
- (void)deferAudio:(NSData *)audio;
@end

static void LSReceivePCM(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer,
                         const AudioTimeStamp *startTime, UInt32 packetCount,
                         const AudioStreamPacketDescription *packets) {
    [(LSRecognition *)context receivePCMBuffer:buffer fromQueue:queue];
}

static AudioStreamBasicDescription LSMonoPCMFormat(double rate) {
    AudioStreamBasicDescription format = {};
    format.mSampleRate = rate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = sizeof(int16_t);
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = sizeof(int16_t);
    format.mChannelsPerFrame = 1;
    format.mBitsPerChannel = 16;
    return format;
}

struct LSConverterInput {
    const int16_t *samples;
    UInt32 remaining;
};

static OSStatus LSReadConverterInput(AudioConverterRef converter, UInt32 *packets,
                                    AudioBufferList *buffers, AudioStreamPacketDescription **descriptions,
                                    void *context) {
    LSConverterInput *input = static_cast<LSConverterInput *>(context);
    *packets = MIN(*packets, input->remaining);
    buffers->mNumberBuffers = 1;
    buffers->mBuffers[0].mNumberChannels = 1;
    buffers->mBuffers[0].mDataByteSize = *packets * sizeof(int16_t);
    buffers->mBuffers[0].mData = const_cast<int16_t *>(input->samples);
    if (descriptions) {
        *descriptions = NULL;
    }
    input->samples += *packets;
    input->remaining -= *packets;
    return noErr;
}

static NSData *LSRelayPCM(NSData *samples, unsigned int inputRate) {
    if (inputRate == LSPCMSampleRate) {
        return samples;
    }
    AudioStreamBasicDescription inputFormat = LSMonoPCMFormat(inputRate);
    AudioStreamBasicDescription outputFormat = LSMonoPCMFormat(LSPCMSampleRate);
    AudioConverterRef converter = NULL;
    if (AudioConverterNew(&inputFormat, &outputFormat, &converter) != noErr) {
        return nil;
    }
    NSMutableData *output = [NSMutableData dataWithLength:LSPCMFrameCount * sizeof(int16_t)];
    AudioBufferList buffers = {1, {{1, (UInt32)output.length, output.mutableBytes}}};
    LSConverterInput input = {static_cast<const int16_t *>(samples.bytes),
                             (UInt32)(samples.length / sizeof(int16_t))};
    UInt32 frames = LSPCMFrameCount;
    OSStatus status = AudioConverterFillComplexBuffer(converter, LSReadConverterInput, &input,
                                                       &frames, &buffers, NULL);
    AudioConverterDispose(converter);
    if (status != noErr || !frames) {
        return nil;
    }
    output.length = frames * sizeof(int16_t);
    return output;
}

static NSData *LSWaveFromPCM(NSData *samples) {
    if (!samples.length) {
        return nil;
    }
    const uint32_t byteCount = (uint32_t)samples.length;
    // The capture format is signed 16-bit little-endian mono PCM on ARM.
    const uint32_t header[] = {
        0x46464952, 36 + byteCount, 0x45564157, 0x20746d66, 16,
        0x00010001, LSPCMSampleRate, 2 * LSPCMSampleRate, 0x00100002,
        0x61746164, byteCount
    };
    NSMutableData *wave = [NSMutableData dataWithCapacity:sizeof(header) + byteCount];
    [wave appendBytes:header length:sizeof(header)];
    [wave appendData:samples];
    return wave;
}

static NSData *LSShortRelayWAV(NSData *recording) {
    const unsigned char *bytes = (const unsigned char *)recording.bytes;
    NSUInteger length = recording.length;
    if (length < 12 || memcmp(bytes, "RIFF", 4) || memcmp(bytes + 8, "WAVE", 4)) {
        return nil;
    }
    for (NSUInteger offset = 12; offset + 8 <= length;) {
        uint32_t encodedSize;
        memcpy(&encodedSize, bytes + offset + 4, sizeof(encodedSize));
        NSUInteger chunkSize = CFSwapInt32LittleToHost(encodedSize);
        NSUInteger payload = offset + 8;
        if (chunkSize > length - payload) {
            return nil;
        }
        if (!memcmp(bytes + offset, "data", 4)) {
            // Keep the uploaded excerpt within the size proven on the device.
            const NSUInteger excerptSize = 120000;
            if (chunkSize < excerptSize || payload + excerptSize >= 128 * 1024) {
                return nil;
            }
            NSMutableData *excerpt = [NSMutableData dataWithBytes:bytes length:payload];
            NSUInteger start = chunkSize >= excerptSize + 64000 ? 64000 : 0;
            [excerpt appendBytes:bytes + payload + start
                         length:excerptSize];
            uint32_t riffSize = CFSwapInt32HostToLittle((uint32_t)excerpt.length - 8);
            uint32_t dataSize = CFSwapInt32HostToLittle((uint32_t)excerptSize);
            [excerpt replaceBytesInRange:NSMakeRange(4, 4) withBytes:&riffSize];
            [excerpt replaceBytesInRange:NSMakeRange(offset + 4, 4) withBytes:&dataSize];
            return excerpt;
        }
        offset = payload + chunkSize + (chunkSize & 1);
    }
    return nil;
}

static NSURL *LSRenderRelayURL(void) {
    return [NSURL URLWithString:@"https://legacy-shazam-relay.onrender.com/recognize"];
}

static NSData *LSRelayAudio(NSData *audio) {
    return LSShazam720 ? LSShortRelayWAV(audio) : audio;
}

static NSURLRequest *LSRecordingRequest(NSURL *url, NSData *audio, BOOL deferArtwork) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:(LSShazam720 ? 60 : 32)];
    request.HTTPMethod = @"POST";
    request.HTTPBody = audio;
    [request setValue:@"audio/wav" forHTTPHeaderField:@"Content-Type"];
    if (deferArtwork) {
        [request setValue:@"deferred" forHTTPHeaderField:@"X-ShazamX-Artwork"];
    }
    return request;
}

static SCNetworkReachabilityRef LSNetworkRoute(void) {
    struct sockaddr_in address = {};
    address.sin_len = sizeof(address);
    address.sin_family = AF_INET;
    return SCNetworkReachabilityCreateWithAddress(NULL, (struct sockaddr *)&address);
}

static BOOL LSHasNetworkRoute(SCNetworkReachabilityFlags flags) {
    return (flags & kSCNetworkReachabilityFlagsReachable) &&
        (!(flags & kSCNetworkReachabilityFlagsConnectionRequired) ||
         ((flags & (kSCNetworkReachabilityFlagsConnectionOnDemand | kSCNetworkReachabilityFlagsConnectionOnTraffic)) &&
          !(flags & kSCNetworkReachabilityFlagsInterventionRequired)));
}

static BOOL LSOfflineConnection(NSError *error) {
    for (NSUInteger depth = 0; error && depth < 4; depth++, error = error.userInfo[NSUnderlyingErrorKey]) {
        if (([error.domain isEqualToString:NSURLErrorDomain] ||
             [error.domain isEqualToString:(NSString *)kCFErrorDomainCFNetwork]) &&
            error.code == NSURLErrorNotConnectedToInternet) {
            return YES;
        }
        if ([error.domain isEqualToString:NSPOSIXErrorDomain] &&
            (error.code == ENETDOWN || error.code == ENETUNREACH)) {
            return YES;
        }
    }
    SCNetworkReachabilityRef route = LSNetworkRoute();
    SCNetworkReachabilityFlags flags = 0;
    BOOL offline = route && SCNetworkReachabilityGetFlags(route, &flags) && !LSHasNetworkRoute(flags);
    if (route) {
        CFRelease(route);
    }
    return offline;
}

@interface LSOfflineTags : NSObject {
    NSString *_directory;
    NSUInteger _count;
    NSUInteger _unmatched;
    NSUInteger _generation;
    BOOL _paused;
    BOOL _inFlight;
    NSString *_inFlightPath;
    NSTimer *_retryTimer;
    SCNetworkReachabilityRef _route;
    BOOL _monitoringRoute;
    LSRelayWebRequest *_webRequest;
}
- (NSUInteger)count;
- (NSArray *)recordings;
- (BOOL)isPaused;
- (BOOL)enqueueAudio:(NSData *)audio;
- (BOOL)deleteRecordingAtPath:(NSString *)path;
- (BOOL)clear;
- (void)pause;
- (void)resume;
- (void)retry;
@end

static LSOfflineTags *OfflineTags;
static NSHashTable *LSPendingViews;
static SHUnsubmittedTagView *LSTabletPendingView;
static char LSShowingRelayPendingKey;
static char LSPendingHiddenBeforeRecognitionKey;

@interface SHUnsubmittedTagView : UIView
- (void)setStatusFor:(unsigned int)count;
- (unsigned int)numberOfUnsubmitted;
- (void)showMatchView;
- (void)fadeMatchView;
@end

@interface SHUnsubmittedTagRingView : SHUnsubmittedTagView
@end

@interface SHUnsubmittedGroupSectionHeaderView : UIControl
+ (float)height;
- (void)setUnsubmittedCount:(int)count;
- (UIImageView *)disclosureImageView;
@end

@interface SHTagListViewController : UIViewController
- (unsigned int)unsubmittedTagCount;
- (void)setUnsubmittedTagBarCount:(unsigned int)count;
- (UITableView *)tableView;
- (SHUnsubmittedGroupSectionHeaderView *)unsubmittedGroupHeaderView;
- (BOOL)isUnsubmittedTagsSection:(unsigned int)section;
- (int)unsubmittedSectionState;
- (void)updateEmptyTagView;
- (NSFetchedResultsController *)fetchedResultsControllerForTableView:(UITableView *)table;
- (id)imageCache;
@end

static void LSScheduleClassicUnsubmittedRefresh(SHTagListViewController *list);

static BOOL LSShouldHidePendingView(SHUnsubmittedTagView *view) {
    if (![OfflineTags isPaused] || !LSRecognitionEnabled()) {
        return NO;
    }
    if (!objc_getAssociatedObject(view, &LSPendingHiddenBeforeRecognitionKey)) {
        objc_setAssociatedObject(view, &LSPendingHiddenBeforeRecognitionKey, @(view.hidden),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return YES;
}

static void LSRefreshPendingView(SHUnsubmittedTagView *view) {
    if (LSShouldHidePendingView(view)) {
        view.hidden = YES;
        return;
    }
    NSNumber *wasHidden = objc_getAssociatedObject(view, &LSPendingHiddenBeforeRecognitionKey);
    if (wasHidden) {
        view.hidden = wasHidden.boolValue;
        objc_setAssociatedObject(view, &LSPendingHiddenBeforeRecognitionKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!LSRecognitionEnabled()) {
        return;
    }
    unsigned int stockCount = [view numberOfUnsubmitted];
    BOOL wasShowing = objc_getAssociatedObject(view, &LSShowingRelayPendingKey) != nil;
    if ([OfflineTags count]) {
        objc_setAssociatedObject(view, &LSShowingRelayPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [view setStatusFor:stockCount];
        if (!wasShowing || view.hidden || view.alpha < 1) {
            view.hidden = NO;
            [view showMatchView];
        }
    } else if (!LSShazam720) {
        objc_setAssociatedObject(view, &LSShowingRelayPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.hidden = YES;
    } else if (wasShowing) {
        objc_setAssociatedObject(view, &LSShowingRelayPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [view setStatusFor:stockCount];
        if (!stockCount) {
            [view fadeMatchView];
        }
    }
}

static void LSRefreshPendingViews(void) {
    if (LSShazam511) {
        id delegate = [UIApplication sharedApplication].delegate;
        if ([delegate respondsToSelector:@selector(tagListViewController)]) {
            SHTagListViewController *list = [delegate performSelector:@selector(tagListViewController)];
            [list setUnsubmittedTagBarCount:[list unsubmittedTagCount]];
            LSScheduleClassicUnsubmittedRefresh(list);
        }
        return;
    }
    if (LSShazam720Pad) {
        SHUnsubmittedTagView *view = [[LSTabletPendingView retain] autorelease];
        if (view.window) LSRefreshPendingView(view);
        return;
    }
    for (SHUnsubmittedTagView *view in [LSPendingViews allObjects]) {
        LSRefreshPendingView(view);
    }
}

static void LSAttachPendingView(SHUnsubmittedTagView *view) {
    if (!LSPendingViews) {
        LSPendingViews = [[NSHashTable weakObjectsHashTable] retain];
    }
    if (view.superview) {
        [LSPendingViews addObject:view];
        if (LSShouldHidePendingView(view)) {
            view.hidden = YES;
        }
    } else {
        [LSPendingViews removeObject:view];
    }
}

static void LSRegisterPendingView(SHTagViewController_iPhone *controller) {
    if (LSShazam511) return;
    SHUnsubmittedTagView *view = [controller respondsToSelector:@selector(unsubmittedTagView)]
        ? [controller unsubmittedTagView] : nil;
    if (!view && !LSShazam720) {
        SHTagButtonView_iPhone *dial = [controller taggingView];
        if ([dial respondsToSelector:@selector(unsubmittedTagView)]) {
            view = [dial unsubmittedTagView];
        }
    }
    if ([view respondsToSelector:@selector(showMatchView)] &&
        [view respondsToSelector:@selector(setStatusFor:)]) {
        LSAttachPendingView(view);
    }
}

static void LSConnectionChanged(SCNetworkReachabilityRef route, SCNetworkReachabilityFlags flags, void *info) {
    if (LSHasNetworkRoute(flags)) {
        [(LSOfflineTags *)info retry];
    }
}

static BOOL LSCommitPendingMatch(NSDictionary *match, NSString *tagID, NSDate *date) {
    NSString *title = match[@"title"];
    NSString *artist = match[@"artist"];
    NSManagedObjectContext *context = LSHistoryContext();
    if (![title isKindOfClass:[NSString class]] || !title.length ||
        ![artist isKindOfClass:[NSString class]] || !artist.length || !context) {
        return NO;
    }
    NSEntityDescription *entity = [NSEntityDescription entityForName:@"SHTagResultMO" inManagedObjectContext:context];
    NSEntityDescription *tagEntity = [NSEntityDescription entityForName:@"SHAudioTagMO" inManagedObjectContext:context];
    Class resultClass = NSClassFromString(@"SHTagResultMO");
    if (!entity || !tagEntity.attributesByName[@"tagId"] || !resultClass) {
        return NO;
    }
    // A committed match keeps the same ID if the app stops before deleting its WAV.
    NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:@"SHAudioTagMO"];
    fetch.predicate = [NSPredicate predicateWithFormat:@"tagId == %@", tagID];
    fetch.fetchLimit = 1;
    NSUInteger existing = [context countForFetchRequest:fetch error:NULL];
    if (existing == NSNotFound) {
        return NO;
    }
    NSData *art = LSDecodeArtwork(match[@"artwork"]);
    if (LSShazam720 && art.length) {
        LSStore720Cover(title, artist, art);
    }
    if (!existing) {
        NSManagedObject *preview = LSBuildRelayResult(entity, resultClass, title, artist, art, date);
        BOOL saved = LSShazam720 ? LSSaveRelayMatch720(preview, LSTagManager(), tagID, NULL)
                                : LSSaveMatch(preview, tagID) != nil;
        if (!saved) {
            return NO;
        }
    }
    return YES;
}

@implementation LSOfflineTags

- (NSArray *)recordings {
    NSMutableArray *recordings = [NSMutableArray array];
    NSFileManager *files = [NSFileManager defaultManager];
    for (NSString *file in [files contentsOfDirectoryAtPath:_directory error:NULL]) {
        if (![file.pathExtension isEqualToString:@"wav"]) {
            continue;
        }
        NSString *path = [_directory stringByAppendingPathComponent:file];
        NSDictionary *attributes = [files attributesOfItemAtPath:path error:NULL];
        if ([attributes[NSFileType] isEqualToString:NSFileTypeRegular]) {
            [recordings addObject:@{@"path": path, @"date": attributes[NSFileModificationDate] ?: [NSDate date]}];
        }
    }
    [recordings sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"date" ascending:YES]]];
    return recordings;
}

- (id)init {
    self = [super init];
    if (self) {
        NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) lastObject];
        _directory = [[library stringByAppendingPathComponent:@"ShazamX Pending Recordings"] copy];
        _count = [self recordings].count;
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserver:self selector:@selector(becameActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [center addObserver:self selector:@selector(willResign:) name:UIApplicationWillResignActiveNotification object:nil];
    }
    return self;
}

- (NSUInteger)count {
    return _count;
}

- (void)updateCount {
    _count = [self recordings].count;
    if (!_paused) {
        LSRefreshPendingViews();
    }
}

- (BOOL)enqueueAudio:(NSData *)audio {
    if (!audio.length || _count >= 24 || !_directory) {
        return NO;
    }
    if (![[NSFileManager defaultManager] createDirectoryAtPath:_directory
        withIntermediateDirectories:YES attributes:nil error:NULL]) {
        return NO;
    }
    NSURL *directoryURL = [NSURL fileURLWithPath:_directory isDirectory:YES];
    if (&NSURLIsExcludedFromBackupKey && NSURLIsExcludedFromBackupKey) {
        [directoryURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL];
    }
    NSString *filename = [LSCreateTagIdentifier() stringByAppendingPathExtension:@"wav"];
    if (!filename || ![audio writeToFile:[_directory stringByAppendingPathComponent:filename] atomically:YES]) {
        return NO;
    }
    [self updateCount];
    return YES;
}

- (void)cancelRetry {
    ++_generation;
    _inFlight = NO;
    [_inFlightPath release];
    _inFlightPath = nil;
    [_webRequest cancel];
    [_webRequest release];
    _webRequest = nil;
    [_retryTimer invalidate];
    _retryTimer = nil;
}

- (BOOL)deleteRecordingAtPath:(NSString *)path {
    if (![[path stringByDeletingLastPathComponent] isEqualToString:_directory] ||
        ![path.pathExtension isEqualToString:@"wav"]) return NO;

    NSError *error = nil;
    BOOL removed = [[NSFileManager defaultManager] removeItemAtPath:path error:&error];
    if (!removed && !([error.domain isEqualToString:NSCocoaErrorDomain] &&
        (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError))) return NO;

    BOOL canceledRetry = [_inFlightPath isEqualToString:path];
    if (canceledRetry) [self cancelRetry];
    [self updateCount];
    if (canceledRetry) [self retry];
    return YES;
}

- (BOOL)clear {
    [self cancelRetry];
    _unmatched = 0;
    for (NSDictionary *entry in [self recordings]) {
        [[NSFileManager defaultManager] removeItemAtPath:entry[@"path"] error:NULL];
    }
    [self updateCount];
    return _count == 0;
}

- (void)becameActive:(NSNotification *)note {
    if (!_route) {
        _route = LSNetworkRoute();
        if (_route) {
            SCNetworkReachabilityContext context = {0, self, NULL, NULL, NULL};
            _monitoringRoute = SCNetworkReachabilitySetCallback(_route, LSConnectionChanged, &context) &&
                SCNetworkReachabilityScheduleWithRunLoop(_route, CFRunLoopGetMain(), kCFRunLoopCommonModes);
        }
    }
    [self updateCount];
    [self retry];
}

- (void)willResign:(NSNotification *)note {
    [self cancelRetry];
}

- (BOOL)isPaused {
    return _paused;
}

- (void)pause {
    _paused = YES;
    LSRefreshPendingViews();
    [_retryTimer invalidate];
    _retryTimer = nil;
}

- (void)resume {
    _paused = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!_paused) {
            LSRefreshPendingViews();
        }
        [self retry];
    });
}

- (void)retryTimerFired:(NSTimer *)timer {
    _retryTimer = nil;
    [self retry];
}

- (void)scheduleRetry {
    if (!_retryTimer) {
        _retryTimer = [NSTimer scheduledTimerWithTimeInterval:45 target:self
            selector:@selector(retryTimerFired:) userInfo:nil repeats:NO];
    }
}

- (void)reportUnmatched {
    if (!_unmatched) {
        return;
    }
    NSString *kind = LSShazam511 ? @"unsubmitted" : @"pending";
    NSString *message = _unmatched == 1 ? [NSString stringWithFormat:@"One %@ tag could not be matched.", kind]
        : [NSString stringWithFormat:@"%lu %@ tags could not be matched.", (unsigned long)_unmatched, kind];
    _unmatched = 0;
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:LSQueuedTagTitle() message:message
        delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
    [alert show];
}

- (void)retry {
    if (_paused || _inFlight || !LSRecognitionEnabled() ||
        [UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        return;
    }
    if (!_count) {
        [self reportUnmatched];
        return;
    }
    if (LSOfflineConnection(NULL)) {
        if (!_monitoringRoute) {
            [self scheduleRetry];
        }
        return;
    }
    [_retryTimer invalidate];
    _retryTimer = nil;
    NSArray *recordings = [self recordings];
    NSDictionary *entry = recordings.count ? recordings[0] : nil;
    NSString *path = entry[@"path"];
    if (!path) {
        [self updateCount];
        return;
    }
    NSData *audio = LSRelayAudio([NSData dataWithContentsOfFile:path]);
    if (!audio.length) {
        [self scheduleRetry];
        return;
    }
    NSURLRequest *request = LSRecordingRequest(LSRenderRelayURL(), audio, NO);
    _inFlight = YES;
    _inFlightPath = [path copy];
    NSUInteger generation = ++_generation;
    LSRelayCompletion completion = ^(NSURLResponse *response, NSData *data, NSError *error) {
        if (generation != _generation) {
            return;
        }
        [_webRequest release];
        _webRequest = nil;
        _inFlight = NO;
        [_inFlightPath release];
        _inFlightPath = nil;
        if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive || !LSRecognitionEnabled()) {
            return;
        }

        id match = !error && [response isKindOfClass:[NSHTTPURLResponse class]] &&
            [(NSHTTPURLResponse *)response statusCode] == 200 && data.length
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        id matched = [match isKindOfClass:[NSDictionary class]] ? match[@"matched"] : nil;
        if (![matched isKindOfClass:[NSNumber class]]) {
            [self scheduleRetry];
            return;
        }
        BOOL found = [matched boolValue];
        NSString *tagID = [[path lastPathComponent] stringByDeletingPathExtension];
        if (found && !LSCommitPendingMatch(match, tagID, entry[@"date"])) {
            [self scheduleRetry];
            return;
        }
        if (![[NSFileManager defaultManager] removeItemAtPath:path error:NULL]) {
            [self scheduleRetry];
            return;
        }
        if (!found) {
            _unmatched++;
        }
        [self updateCount];
        [self retry];
    };
    if (LSRelayUsesWebKit(request)) {
        _webRequest = [[LSRelayWebRequest alloc] initWithRequest:request completion:completion];
        [_webRequest start];
    } else {
        [NSURLConnection sendAsynchronousRequest:request queue:[NSOperationQueue mainQueue] completionHandler:completion];
    }
}
@end


@implementation LSRecognition

- (void)sendRecognitionRequest:(NSURLRequest *)request completion:(LSRelayCompletion)completion {
    if (!LSRelayUsesWebKit(request)) {
        if (LSShazam720Pad) NSLog(@"[ShazamX] Tablet relay %@ %@", request.HTTPMethod, request.URL.path);
        [NSURLConnection sendAsynchronousRequest:request queue:[NSOperationQueue mainQueue] completionHandler:completion];
        return;
    }
    LSRelayWebRequest *transfer = [[[LSRelayWebRequest alloc] initWithRequest:request
        completion:^(NSURLResponse *response, NSData *data, NSError *error) {
            [_relayWebRequest release];
            _relayWebRequest = nil;
            completion(response, data, error);
        }] autorelease];
    _relayWebRequest = [transfer retain];
    [transfer start];
}

- (void)showMessage:(NSString *)message {
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:@"ShazamX"
        message:message delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
    [alert show];
}

- (LSAnimationMeter *)updateAnimationMeter {
    if (!_pcmQueue && ![_animationMeter hasPCM]) {
        [_animationMeter updateFromRecorder:_recorder];
    }
    return _animationMeter;
}

- (void)startWedgeMeterForView:(SHTaggingAnimationView *)view {
    NSMutableArray *states = [NSMutableArray array];
    for (SHTaggingAnimationRingLayer *ring in [view rings]) {
        for (SHTaggingAnimationWedgeLayer *wedge in [ring wedges]) {
            SHAudioMetering *meter = [wedge audioMetering];
            if ([meter fftFrameSize] != LSFFTFrameCount || [meter sampleRate] != LSStockMeterSampleRate) {
                return;
            }
            [states addObject:@[wedge, meter, @([wedge isTagging])]];
        }
    }
    if (!states.count) {
        return;
    }
    _wedgeMeter = [[%c(SHAudioMetering) alloc] initWithFrameSize:LSFFTFrameCount
        sampleRate:LSStockMeterSampleRate];
    if (!_wedgeMeter) {
        return;
    }
    _wedgeMeterState = [states copy];
    for (NSArray *state in _wedgeMeterState) {
        SHTaggingAnimationWedgeLayer *wedge = [state objectAtIndex:0];
        [wedge setAudioMetering:_wedgeMeter];
        [wedge setIsTagging:YES];
    }
}

- (void)prepareStockMeterInput:(SHAudioMetering *)meter {
    NSUInteger frames = [meter fftFrameSize];
    _stockMeterRate = (unsigned int)[meter sampleRate];
    if (frames && frames <= 4096 && _stockMeterRate >= 8000 && _stockMeterRate <= 96000) {
        _stockMeterBuffer = [[NSMutableData alloc] initWithLength:frames * sizeof(int16_t)];
    }
    _stockMeterSamples = 0;
    _stockMeterPhase = 0;
    _stockMeterHasPreviousSample = NO;
}

- (void)displayPCMFrame:(int16_t *)frame {
    SHAudioMetering *meter = _wedgeMeter ?: _nativeMeter;
    int16_t *samples = static_cast<int16_t *>(_stockMeterBuffer.mutableBytes);
    NSUInteger frameSize = _stockMeterBuffer.length / sizeof(int16_t);
    if (!samples) {
        return;
    }
    if (_captureSampleRate == _stockMeterRate && frameSize == LSFFTFrameCount) {
        [meter performFFTOnAudioData:frame size:LSFFTFrameCount];
        return;
    }
    // Convert only when the device rate differs from the meter's format.
    for (NSUInteger i = 0; i < LSFFTFrameCount; i++) {
        int16_t next = frame[i];
        if (_stockMeterHasPreviousSample) {
            while (_stockMeterPhase < _stockMeterRate) {
                int32_t delta = (int32_t)next - _stockMeterPreviousSample;
                samples[_stockMeterSamples++] = (int16_t)(_stockMeterPreviousSample +
                    (int64_t)delta * _stockMeterPhase / _stockMeterRate);
                if (_stockMeterSamples == frameSize) {
                    [meter performFFTOnAudioData:samples size:frameSize];
                    _stockMeterSamples = 0;
                }
                _stockMeterPhase += _captureSampleRate;
            }
            _stockMeterPhase -= _stockMeterRate;
        }
        _stockMeterPreviousSample = next;
        _stockMeterHasPreviousSample = YES;
    }
}

- (void)stopAnimation {
    if (_nativeRing) {
        objc_setAssociatedObject(_nativeRing, &LSNativeMeterKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    ActiveAnimationView = nil;
    if (!LSShazam720Pad) [_dial stopTaggingAnimation];
    for (NSArray *state in _wedgeMeterState) {
        SHTaggingAnimationWedgeLayer *wedge = [state objectAtIndex:0];
        [wedge setAudioMetering:[state objectAtIndex:1]];
        [wedge setIsTagging:LSShazam720Pad ? NO : [[state objectAtIndex:2] boolValue]];
        if (LSShazam720Pad) [wedge setCurrentScaleFromAudio:0];
    }
    if (LSShazam720Pad) {
        [_dial stopTaggingAnimation];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (_tabletRingView) LSRestoreTabletRingMask(_tabletRingView);
        for (LSTabletRingLayerState *state in _tabletIdleRingLayers) [state restore];
        _tabletIdleRingView.hidden = _tabletIdleRingHidden;
        [CATransaction commit];
        [_tabletRingView release];
        _tabletRingView = nil;
        [_tabletIdleRingLayers release];
        _tabletIdleRingLayers = nil;
        [_tabletIdleRingView release];
        _tabletIdleRingView = nil;
    }
    [_wedgeMeterState release];
    _wedgeMeterState = nil;
    [_wedgeMeter release];
    _wedgeMeter = nil;
    if (LSShazam720 && !LSShazam720Pad) {
        SHTaggingAnimationView_PNG *ringView = (SHTaggingAnimationView_PNG *)[_dial audioReactiveView];
        ringView.hidden = YES;
        if ([ringView respondsToSelector:@selector(startRotationAnimation)]) {
            [ringView startRotationAnimation];
        }
    }

    [_nativeRing release];
    _nativeRing = nil;
    [_nativeMeter release];
    _nativeMeter = nil;
    [_stockMeterBuffer release];
    _stockMeterBuffer = nil;
    [_dial release];
    _dial = nil;
    [_animationMeter release];
    _animationMeter = nil;
}

- (void)prepareStatusLabel:(UILabel *)label hostView:(UIView *)hostView {
    if ((!LSShazam720 || LSShazam720Pad) && hostView && (!label.superview || label.bounds.size.width <= 0 ||
        label.bounds.size.height <= 0)) {
        CGRect bounds = hostView.bounds;
        UIView *ring = [_dial audioReactiveView];
        CGFloat top = bounds.size.height * 0.20f;
        if (ring.superview) {
            CGPoint center = [ring.superview convertPoint:ring.center toView:hostView];
            top = MAX(48.0f, MIN(top, center.y - 92.0f));
        }
        CGRect frame = LSShazam720Pad ? CGRectZero : CGRectMake(44, top,
            MAX(0.0f, bounds.size.width - 88), 32);
        label = [[[UILabel alloc] initWithFrame:frame] autorelease];
        label.backgroundColor = [UIColor clearColor];
        label.opaque = NO;
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont systemFontOfSize:22];
        label.textAlignment = NSTextAlignmentCenter;
        label.adjustsFontSizeToFitWidth = YES;
        label.userInteractionEnabled = NO;
        if (LSShazam720Pad) {
            label.font = [UIFont fontWithName:@"HelveticaNeue-Medium" size:17] ?: [UIFont systemFontOfSize:17];
            label.shadowColor = [UIColor colorWithWhite:0 alpha:0.48f];
            label.shadowOffset = CGSizeMake(0, 1);
            label.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
        } else {
            label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleBottomMargin;
        }
        [hostView addSubview:label];
        _ownsStatusLabel = YES;
    }

    _statusLabel = [label retain];
    _previousStatus = [_statusLabel.text copy];
    _statusWasHidden = _statusLabel.hidden;
    _statusAlpha = _statusLabel.alpha;
    _statusWasChanged = _statusLabel != nil;
}

- (void)layoutTabletStatusForDial:(SHTagButtonView_iPhone *)dial {
    UIView *hostView = _statusLabel.superview;
    if (!_ownsStatusLabel || !hostView.window || dial.window != hostView.window) return;

    UIView *button = [dial respondsToSelector:@selector(taggingButton)] ? [dial taggingButton] : nil;
    UIView *anchor = button.superview ? button : dial;
    CGRect dialFrame = [anchor convertRect:anchor.bounds toView:hostView];
    if (CGRectIsEmpty(dialFrame)) return;

    CGRect bounds = hostView.bounds;
    CGFloat center = CGRectGetMidX(dialFrame);
    CGFloat halfWidth = MIN(62.0f, MIN(center - CGRectGetMinX(bounds), CGRectGetMaxX(bounds) - center) - 4.0f);
    if (halfWidth <= 0) return;
    CGFloat radius = MIN(CGRectGetWidth(dialFrame), CGRectGetHeight(dialFrame)) * 0.70f;
    CGFloat height = 23.0f;
    CGFloat top = MAX(CGRectGetMinY(bounds) + 8.0f, CGRectGetMidY(dialFrame) - radius - height - 8.0f);
    CGRect frame = CGRectIntegral(CGRectMake(center - halfWidth, top, halfWidth * 2, height));
    if (!CGRectEqualToRect(frame, _statusLabel.frame)) _statusLabel.frame = frame;
}

- (void)restoreStatusLabel {
    if (_statusWasChanged) {
        _statusLabel.text = _previousStatus;
        _statusLabel.hidden = _statusWasHidden;
        _statusLabel.alpha = _statusAlpha;
        [_previousStatus release];
        _previousStatus = nil;
        _statusWasChanged = NO;
    }
}

- (void)showRecognitionPhase:(NSString *)phase {
    _statusLabel.text = phase;
    _statusLabel.hidden = NO;
    _statusLabel.alpha = 1;
}

- (void)finish {
    _waitingForRelay = NO;
    [_pendingRecording release];
    _pendingRecording = nil;
    [_relayWebRequest cancel];
    [_relayWebRequest release];
    _relayWebRequest = nil;
    [self stopAnimation];
    [self restoreStatusLabel];
    if (_ownsStatusLabel) {
        [_statusLabel removeFromSuperview];
        _ownsStatusLabel = NO;
    }
    [_statusLabel release];
    _statusLabel = nil;
    [self restoreCancelButton];
    _busy = NO;
    [OfflineTags resume];
    [[UIApplication sharedApplication] setNetworkActivityIndicatorVisible:NO];
}

- (void)cancelFromRelayButton:(UIButton *)sender {
    [self cancelListening];
}

- (void)revealCancelButton {
    if (LSShazam720Pad) return;
    if (LSShazam720) {
        if (!_relayCancelButton) {
            UIWindow *window = [UIApplication sharedApplication].keyWindow;
            if (!window) {
                return;
            }
            CGSize size = window.bounds.size;
            _relayCancelButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
            _relayCancelButton.frame = CGRectMake(size.width - 52, 24, 44, 44);
            if (_settingsButton.window == window) {
                CGPoint center = [_settingsButton.superview convertPoint:_settingsButton.center toView:window];
                _relayCancelButton.center = center;
            }
            _relayCancelButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                UIViewAutoresizingFlexibleBottomMargin;
            [_relayCancelButton setTitle:@"\u00d7" forState:UIControlStateNormal];
            [_relayCancelButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            _relayCancelButton.titleLabel.font = [UIFont systemFontOfSize:34];
            _relayCancelButton.accessibilityLabel = @"Cancel tagging";
            [_relayCancelButton addTarget:self action:@selector(cancelFromRelayButton:)
                forControlEvents:UIControlEventTouchUpInside];
            [window addSubview:_relayCancelButton];
        }
        _settingsButton.hidden = YES;
        _relayCancelButton.hidden = NO;
        _relayCancelButton.alpha = 1;
        _relayCancelButton.enabled = YES;
        [_relayCancelButton.superview bringSubviewToFront:_relayCancelButton];
        return;
    }
    _cancelButton.hidden = NO;
    _cancelButton.enabled = YES;
    _cancelButton.alpha = 1.0;
}

- (void)showCancelButton:(UIButton *)button {
    _cancelButton = [button retain];
    _cancelWasHidden = button.hidden;
    _cancelWasEnabled = button.enabled;
    _cancelOriginalAlpha = button.alpha;
    if (!LSShazam720) {
        [self revealCancelButton];
    }
}

- (void)restoreCancelButton {
    [_relayCancelButton removeFromSuperview];
    [_relayCancelButton release];
    _relayCancelButton = nil;
    _settingsButton.hidden = _settingsWasHidden;
    [_settingsButton release];
    _settingsButton = nil;
    _cancelButton.hidden = _cancelWasHidden;
    _cancelButton.enabled = _cancelWasEnabled;
    _cancelButton.alpha = _cancelOriginalAlpha;
    [_cancelButton release];
    _cancelButton = nil;
}

- (void)discardRecorder {
    _pcmCaptureID++;
    _pcmFinishing = NO;
    if (_pcmQueue) {
        AudioQueueRef queue = _pcmQueue;
        _pcmQueue = NULL;
        AudioQueueDispose(queue, true);
    }
    [_pcmRecording release];
    _pcmRecording = nil;

    NSURL *url = _recorder.url;
    if (url) {
        [[NSFileManager defaultManager] removeItemAtURL:url error:NULL];
    }
    _recorder.delegate = nil;
    [_recorder release];
    _recorder = nil;
    if (_previousCategory) {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        if (LSShazam720) {
            [session setCategory:_previousCategory withOptions:_previousCategoryOptions error:NULL];
            if (_previousPreferredSampleRate > 0) {
                [session setPreferredSampleRate:_previousPreferredSampleRate error:NULL];
            }
        } else {
            [session setCategory:_previousCategory error:NULL];
        }
        [_previousCategory release];
        _previousCategory = nil;
    }
}

- (BOOL)cancelListening {
    if (_waitingForRelay) {
        [self finish];
        return YES;
    }
    if (!_recorder && !_pcmQueue) {
        return NO;
    }
    _recorder.delegate = nil;
    [_recorder stop];
    [self discardRecorder];
    [self finish];
    return YES;
}

- (void)applicationWillResignActive:(NSNotification *)notification {
    [self cancelListening];
    [self stopAnimation];
}

- (BOOL)startPCMCapture {
    AudioStreamBasicDescription format = LSMonoPCMFormat(_captureSampleRate);
    OSStatus status = AudioQueueNewInput(&format, LSReceivePCM, self, CFRunLoopGetMain(),
                                         kCFRunLoopCommonModes, 0, &_pcmQueue);
    if (status != noErr) {
        return NO;
    }
    _pcmRecording = [[NSMutableData alloc] initWithCapacity:8 * _captureSampleRate * sizeof(int16_t)];
    for (NSUInteger i = 0; i < 3; i++) {
        AudioQueueBufferRef buffer = NULL;
        if (AudioQueueAllocateBuffer(_pcmQueue, LSFFTFrameCount * sizeof(int16_t), &buffer) != noErr ||
            AudioQueueEnqueueBuffer(_pcmQueue, buffer, 0, NULL) != noErr) {
            return NO;
        }
    }
    if (AudioQueueStart(_pcmQueue, NULL) != noErr) {
        return NO;
    }

    NSUInteger captureID = ++_pcmCaptureID;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 11 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (captureID == _pcmCaptureID && _pcmQueue && !_pcmFinishing) {
            [self discardRecorder];
            [self submitFinishedRecording:nil];
        }
    });
    return YES;
}

- (void)receivePCMBuffer:(AudioQueueBufferRef)buffer fromQueue:(AudioQueueRef)queue {
    if (queue != _pcmQueue || _pcmFinishing) {
        return;
    }
    const NSUInteger targetBytes = 8 * _captureSampleRate * sizeof(int16_t);
    const NSUInteger fftBytes = LSFFTFrameCount * sizeof(int16_t);
    NSUInteger oldLength = _pcmRecording.length;
    NSUInteger count = MIN(targetBytes - oldLength, buffer->mAudioDataByteSize);
    count -= count % sizeof(int16_t);
    [_pcmRecording appendBytes:buffer->mAudioData length:count];

    if (_stockMeterBuffer || _animationMeter) {
        for (NSUInteger start = oldLength - oldLength % fftBytes;
             start + fftBytes <= _pcmRecording.length; start += fftBytes) {
            int16_t frame[LSFFTFrameCount];
            [_pcmRecording getBytes:frame range:NSMakeRange(start, fftBytes)];
            if (_animationMeter) {
                [_animationMeter updateFromPCM:frame count:LSFFTFrameCount];
            } else {
                [self displayPCMFrame:frame];
            }
        }
    }

    BOOL complete = _pcmRecording.length == targetBytes;
    if (!complete && AudioQueueEnqueueBuffer(queue, buffer, 0, NULL) == noErr) {
        return;
    }
    _pcmFinishing = YES;
    NSUInteger captureID = _pcmCaptureID;
    // Dispose after this callback returns.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (captureID != _pcmCaptureID || queue != _pcmQueue) {
            return;
        }
        NSData *wave = complete ? LSWaveFromPCM(LSRelayPCM(_pcmRecording, _captureSampleRate)) : nil;
        [self discardRecorder];
        [self submitFinishedRecording:wave];
    });
}

- (void)startWithDial:(SHTagButtonView_iPhone *)dial cancelButton:(UIButton *)button statusLabel:(UILabel *)statusLabel
       settingsButton:(UIButton *)settingsButton hostView:(UIView *)hostView {
    if (_busy || [UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        return;
    }
    _busy = YES;
    [OfflineTags pause];
    AVAudioSession *session = [AVAudioSession sharedInstance];
    _previousCategory = [session.category copy];
    NSError *error = nil;
    BOOL recording = NO;
    NSString *category = LSShazam720 ? AVAudioSessionCategoryPlayAndRecord : AVAudioSessionCategoryRecord;
    _captureSampleRate = LSPCMSampleRate;
    if (LSShazam720) {
        _previousCategoryOptions = session.categoryOptions;
        _previousPreferredSampleRate = session.preferredSampleRate;
    }
    BOOL sessionReady = [session setCategory:category error:&error];
    if (sessionReady && LSShazam720) {
        [session setPreferredSampleRate:LSStockMeterSampleRate error:NULL];
    }
    if (sessionReady && [session setActive:YES error:&error]) {
        if (LSShazam720) {
            double activeRate = session.sampleRate;
            _captureSampleRate = activeRate >= 8000 && activeRate <= 96000
                ? (unsigned int)round(activeRate) : LSStockMeterSampleRate;
            NSLog(@"[ShazamX] Audio session rate %.0f Hz, capture %u Hz", activeRate, _captureSampleRate);
        }
        recording = [self startPCMCapture];
        if (!recording && !LSShazam720) {
            if (_pcmQueue) {
                AudioQueueDispose(_pcmQueue, true);
                _pcmQueue = NULL;
            }
            [_pcmRecording release];
            _pcmRecording = nil;
            NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                [[[NSProcessInfo processInfo] globallyUniqueString] stringByAppendingPathExtension:@"wav"]];
            NSURL *url = [NSURL fileURLWithPath:path];
            _recorder = [[AVAudioRecorder alloc] initWithURL:url settings:@{
                AVFormatIDKey: @(kAudioFormatLinearPCM),
                AVSampleRateKey: @16000,
                AVNumberOfChannelsKey: @1,
                AVLinearPCMBitDepthKey: @16,
                AVLinearPCMIsBigEndianKey: @NO,
                AVLinearPCMIsFloatKey: @NO
            } error:&error];
            _recorder.delegate = self;
            _recorder.meteringEnabled = YES;
            recording = [_recorder recordForDuration:8.0];
        }
    }
    if (!recording) {
        [self discardRecorder];
        [self finish];
        [self showMessage:error.localizedDescription ?: @"The microphone could not start."];
        return;
    }

    [self showCancelButton:button];
    _settingsButton = [settingsButton retain];
    _settingsWasHidden = settingsButton.hidden;
    _dial = [dial retain];
    [self prepareStatusLabel:statusLabel hostView:hostView];
    if (!LSShazam720 && _dial) {
        _animationMeter = [[LSAnimationMeter alloc] init];
    }
    UIView *animationView = [_dial audioReactiveView];
    if (LSShazam720Pad && animationView) {
        _tabletIdleRingView = [animationView retain];
        _tabletIdleRingHidden = animationView.hidden;
        NSMutableArray *states = [NSMutableArray array];
        LSCaptureTabletRingSublayers(animationView.layer, states);
        _tabletIdleRingLayers = [states copy];
    }
    ActiveAnimationView = animationView;
    if (LSShazam720) {
        animationView.hidden = NO;
    }
    [_dial startTaggingAnimation];
    ActiveAnimationView = [_dial audioReactiveView];
    if (LSShazam720Pad) {
        _tabletRingView = [ActiveAnimationView retain];
        LSClipTabletRing(_dial, _tabletRingView);
    }
    if (LSShazam720) {
        if ([ActiveAnimationView respondsToSelector:@selector(pngLayer)]) {
            SHTaggingAnimationView_PNG *ringView = (SHTaggingAnimationView_PNG *)ActiveAnimationView;
            id ring = [ringView pngLayer];
            if ([ring isKindOfClass:%c(SHTaggingAnimationRingLayer_PNG)]) {
                _nativeRing = [ring retain];
                SHAudioMetering *stockMeter = [_nativeRing audioMetering];
                unsigned int frames = [stockMeter fftFrameSize] ?: LSFFTFrameCount;
                float rate = [stockMeter sampleRate] ?: LSStockMeterSampleRate;
                _nativeMeter = [[%c(SHAudioMetering) alloc] initWithFrameSize:frames sampleRate:rate];

                objc_setAssociatedObject(_nativeRing, &LSNativeMeterKey, _nativeMeter, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        if ([ActiveAnimationView isMemberOfClass:%c(SHTaggingAnimationView)]) {
            [self startWedgeMeterForView:ActiveAnimationView];
        }
        [self prepareStockMeterInput:_wedgeMeter ?: _nativeMeter];
    }
    [self revealCancelButton];
    [self showRecognitionPhase:@"Listening..."];
    [[UIApplication sharedApplication] setNetworkActivityIndicatorVisible:YES];
}

- (void)audioRecorderDidFinishRecording:(AVAudioRecorder *)recorder successfully:(BOOL)success {
    if (recorder != _recorder) {
        return;
    }
    NSData *audio = success ? [NSData dataWithContentsOfURL:recorder.url] : nil;
    [self discardRecorder];
    [self submitFinishedRecording:audio];
}

- (void)deferAudio:(NSData *)audio {
    BOOL saved = [OfflineTags enqueueAudio:audio];
    [self finish];
    if (!saved) {
        [self showMessage:[NSString stringWithFormat:@"Could not save the recording to %@. The queue may be full.",
            LSQueuedTagTitle()]];
    }
}

- (void)submitFinishedRecording:(NSData *)audio {
    if (!audio.length) {
        [self finish];
        [self showMessage:@"No audio was recorded."];
        return;
    }

    if (LSShazam720Pad) NSLog(@"[ShazamX] Tablet capture finished (%lu bytes)", (unsigned long)audio.length);
    _pendingRecording = [audio retain];
    _waitingForRelay = YES;
    [self stopAnimation];
    [self revealCancelButton];
    [self showRecognitionPhase:@"Sending..."];
    NSUInteger attempt = ++_relayAttempt;
    NSURL *relayURL = LSRenderRelayURL();
    if (LSOfflineConnection(NULL)) {
        [self deferAudio:audio];
        return;
    }
    audio = LSRelayAudio(audio);
    if (!audio) {
        [self finish];
        [self showMessage:@"Could not prepare the recording for the selected relay."];
        return;
    }
    [self waitForRelayWithAudio:audio relayURL:relayURL
                       deadline:[NSProcessInfo processInfo].systemUptime + 78 attempt:attempt];
}

- (void)waitForRelayWithAudio:(NSData *)audio relayURL:(NSURL *)relayURL deadline:(NSTimeInterval)deadline attempt:(NSUInteger)attempt {
    if (!_waitingForRelay || attempt != _relayAttempt) {
        return;
    }
    NSTimeInterval remaining = deadline - [NSProcessInfo processInfo].systemUptime;
    if (remaining <= 0) {
        if (LSOfflineConnection(NULL)) {
            [self deferAudio:_pendingRecording];
            return;
        }
        [self finish];
        [self showMessage:[NSString stringWithFormat:@"%@ did not become ready. Try tagging again.", relayURL.host]];
        return;
    }

    NSURL *healthURL = [[NSURL URLWithString:@"/health" relativeToURL:relayURL] absoluteURL];
    NSURLRequest *request = [NSURLRequest requestWithURL:healthURL
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:MIN(12, remaining)];
    [self sendRecognitionRequest:request completion:^(NSURLResponse *response, NSData *data, NSError *error) {
        if (!_waitingForRelay || attempt != _relayAttempt) {
            return;
        }
        if (!LSRecognitionEnabled() || [UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
            [self finish];
            return;
        }
        if (LSOfflineConnection(error)) {
            [self deferAudio:_pendingRecording];
            return;
        }
        if ([error.domain isEqualToString:NSURLErrorDomain] &&
                (error.code == NSURLErrorSecureConnectionFailed ||
                 error.code == NSURLErrorServerCertificateUntrusted)) {
            [self finish];
            [self showMessage:LSShazam720 ? LSRelayDiagnostic(healthURL, @"GET /health", error) : error.localizedDescription];
            return;
        }
        id body = !error && data.length && [(NSHTTPURLResponse *)response statusCode] == 200
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if ([body isKindOfClass:[NSDictionary class]] && [[body objectForKey:@"ok"] isEqual:@YES]) {
            [self submitAudio:audio relayURL:relayURL attempt:attempt retryAvailable:NO];
            return;
        }
        [self showRecognitionPhase:@"Sending..."];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [self waitForRelayWithAudio:audio relayURL:relayURL deadline:deadline attempt:attempt];
        });
    }];
}


static BOOL LSConnectionWasReset(NSError *error) {
    for (NSError *cause = error; cause; cause = [cause.userInfo objectForKey:NSUnderlyingErrorKey]) {
        if (([cause.domain isEqualToString:NSPOSIXErrorDomain] && cause.code == ECONNRESET) ||
            (([cause.domain isEqualToString:NSURLErrorDomain] ||
              [cause.domain isEqualToString:(NSString *)kCFErrorDomainCFNetwork]) &&
             cause.code == NSURLErrorNetworkConnectionLost)) {
            return YES;
        }
    }
    return NO;
}

- (void)submitAudio:(NSData *)audio relayURL:(NSURL *)relayURL attempt:(NSUInteger)attempt retryAvailable:(BOOL)retryAvailable {
    NSURLRequest *request = LSRecordingRequest(relayURL, audio, !LSShazam720);
    [self sendRecognitionRequest:request completion:^(NSURLResponse *response, NSData *data, NSError *error) {
        if (!_waitingForRelay || attempt != _relayAttempt) {
            return;
        }
        if (!LSRecognitionEnabled() || [UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
            [self finish];
            return;
        }
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        if (error && LSOfflineConnection(error)) {
            [self deferAudio:_pendingRecording];
            return;
        }
        if (retryAvailable && (status == 503 || LSConnectionWasReset(error))) {
            [self showRecognitionPhase:@"Sending..."];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                if (!_waitingForRelay || attempt != _relayAttempt) {
                    return;
                }
                if (!LSRecognitionEnabled() || [UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
                    [self finish];
                    return;
                }
                [self submitAudio:audio relayURL:relayURL attempt:attempt retryAvailable:NO];
            });
            return;
        }
        if (LSConnectionWasReset(error)) {
            [self deferAudio:_pendingRecording];
            return;
        }
        [self finish];
        if (error) {
            [self showMessage:LSShazam720 ? LSRelayDiagnostic(relayURL, @"POST /recognize", error) :
                [NSString stringWithFormat:@"Could not contact the recognition server. %@", error.localizedDescription]];
            return;
        }
        id payload = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if (![payload isKindOfClass:[NSDictionary class]]) {
            [self showMessage:@"The recognition server returned an invalid response."];
            return;
        }
        NSString *detail = [payload objectForKey:@"detail"];
        if (status != 200) {
            [self showMessage:[detail isKindOfClass:[NSString class]] ? detail : @"Recognition failed."];
            return;
        }
        if (![[payload objectForKey:@"matched"] boolValue]) {
            [self showMessage:@"No match. Try again with the music closer to the phone."];
            return;
        }
        NSString *title = [payload objectForKey:@"title"];
        NSString *artist = [payload objectForKey:@"artist"];
        if (![title isKindOfClass:[NSString class]] || ![artist isKindOfClass:[NSString class]]) {
            [self showMessage:@"The relay returned an incomplete match."];
            return;
        }
        NSURL *artworkURL = nil;
        id ticket = [payload objectForKey:@"artworkTicket"];
        if ([ticket isKindOfClass:[NSString class]] && [ticket length] == 32 &&
            [ticket rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location == NSNotFound) {
            artworkURL = [[NSURL URLWithString:[@"/artwork/" stringByAppendingString:ticket]
                                  relativeToURL:relayURL] absoluteURL];
        }
        [LSResultPresenter showTitle:title artist:artist
                           artwork:LSDecodeArtwork([payload objectForKey:@"artwork"]) artworkURL:artworkURL];
    }];
}

@end

static LSRecognition *Recognition;

static char LSClassicSegmentMeterKey;

@interface LSClassicSegmentMeter : NSObject {
    float _gain;
    NSUInteger _bandIndex;
}
- (id)initWithGain:(float)gain bandIndex:(NSUInteger)index;
- (float)levelForBand:(id)band;
- (float)trebleLevel;
@end

@implementation LSClassicSegmentMeter
- (id)initWithGain:(float)gain bandIndex:(NSUInteger)index {
    self = [super init];
    if (self) {
        _gain = gain;
        _bandIndex = index;
    }
    return self;
}
- (float)levelForBand:(id)band {
    return fminf(1.0f, [FrameMeter spectrumLevelAtIndex:_bandIndex] * _gain);
}
- (float)trebleLevel {
    return fminf(1.0f, [FrameMeter spectrumLevelAtIndex:_bandIndex] * _gain);
}
@end

static void LSClassicCollectLayers(CALayer *layer, NSMutableArray *layers, NSUInteger depth) {
    if (layers.count > 21 || depth > 8) {
        return;
    }
    [layers addObject:layer];
    for (CALayer *child in layer.sublayers) {
        LSClassicCollectLayers(child, layers, depth + 1);
    }
}

static NSUInteger LSClassicCalibrateSegments(UIView *view) {
    // Preorder layer indices match the measured 5.5.1 Bezier layout.
    static const float gains[] = {
        0, 0, 4.2f, 0.55f, 5.0f, 5.0f, 4.4f, 0.18f, 0,
        3.3f, 3.5f, 2.8f, 3.5f, 3.3f, 3.4f, 3.0f, 3.5f, 3.5f, 3.2f, 0, 2.0f
    };
    // Spread adjacent arcs across different bands. The index order matches the traced renderer.
    static const NSUInteger bands[] = {
        0, 0, 0, 1, 1, 2, 0, 3, 0, 0, 1, 2, 3, 1, 2, 0, 3, 1, 0, 0, 2
    };
    NSMutableArray *layers = [NSMutableArray arrayWithCapacity:21];
    LSClassicCollectLayers(view.layer, layers, 0);
    if (layers.count != sizeof(gains) / sizeof(gains[0])) {
        return 0;
    }
    Class segmentClass = NSClassFromString(@"SHAudioVisualisationSegmentLayer");
    NSUInteger calibrated = 0;
    for (NSUInteger i = 0; i < layers.count; i++) {
        if (gains[i] > 0 && [[layers objectAtIndex:i] isKindOfClass:segmentClass]) {
            LSClassicSegmentMeter *meter = [[[LSClassicSegmentMeter alloc] initWithGain:gains[i] bandIndex:bands[i]] autorelease];
            objc_setAssociatedObject([layers objectAtIndex:i], &LSClassicSegmentMeterKey, meter,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            calibrated++;
        }
    }
    return calibrated;
}

static BOOL LSClassicHasCalibratedSegments;

%group ClassicUI
%hook SHTagButtonView_iPhone
- (void)startTaggingAnimation {
    %orig;
    UIView *view = [self audioReactiveView];
    LSClassicHasCalibratedSegments = LSRecognitionEnabled() &&
        [view isMemberOfClass:NSClassFromString(@"SHTaggingAnimationView_BezierPath")] &&
        LSClassicCalibrateSegments(view) > 0;
}
%end
%hook SHTaggingAnimationView_BezierPath
- (void)updateMetering {
    LSAnimationMeter *previousMeter = FrameMeter;
    FrameMeter = self == ActiveAnimationView ? [Recognition updateAnimationMeter] : nil;
    @try {
        %orig;
    } @finally {
        FrameMeter = previousMeter;
    }
}
%end

%hook SHTaggingAnimationView_PNG
- (void)updateMetering {
    LSAnimationMeter *previousMeter = FrameMeter;
    FrameMeter = self == ActiveAnimationView ? [Recognition updateAnimationMeter] : nil;
    @try {
        %orig;
    } @finally {
        FrameMeter = previousMeter;
    }
}
%end

%hook SHAudioVisualisationSegmentLayer
- (id)audioMetering {
    if (!FrameMeter) {
        return %orig;
    }
    id meter = LSClassicHasCalibratedSegments
        ? objc_getAssociatedObject(self, &LSClassicSegmentMeterKey) : nil;
    return meter ?: FrameMeter;
}
%end

%hook SHAudioVisualisationPNGLayer
- (id)audioMetering {
    return FrameMeter ?: %orig;
}
%end


%end

static char LSClassicUnsubmittedEntriesKey;
static char LSClassicUnsubmittedExpandedKey;
static char LSClassicUnsubmittedContainerKey;
static char LSClassicOriginalTableHeaderKey;
static char LSClassicUnsubmittedRefreshKey;
static const CGFloat LSClassicUnsubmittedRowHeight = 52.0f;
static char LSUnsubmittedDeleteTargetKey;

@interface LSUnsubmittedRecordingDelete : NSObject <UIAlertViewDelegate> {
    NSString *_path;
}
- (id)initWithPath:(NSString *)path;
- (void)confirmDelete;
@end

@implementation LSUnsubmittedRecordingDelete
- (id)initWithPath:(NSString *)path {
    self = [super init];
    if (self) _path = [path copy];
    return self;
}

- (void)confirmDelete {
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:@"Delete Unsubmitted Tag?"
        message:@"This recording will be removed from the queue."
        delegate:self cancelButtonTitle:@"Cancel" otherButtonTitles:@"Delete", nil] autorelease];
    objc_setAssociatedObject(alert, &LSUnsubmittedDeleteTargetKey, self, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [alert show];
}

- (void)alertView:(UIAlertView *)alert clickedButtonAtIndex:(NSInteger)index {
    if (index == alert.cancelButtonIndex || [OfflineTags deleteRecordingAtPath:_path]) return;
    UIAlertView *failure = [[[UIAlertView alloc] initWithTitle:@"Could Not Delete Unsubmitted Tag"
        message:nil delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
    [failure show];
}

- (void)dealloc {
    [_path release];
    [super dealloc];
}
@end

static NSArray *LSClassicUnsubmittedEntries(SHTagListViewController *list) {
    return objc_getAssociatedObject(list, &LSClassicUnsubmittedEntriesKey);
}

static UIView *LSClassicUnsubmittedHeader(SHUnsubmittedGroupSectionHeaderView *header,
                                          UIView *originalHeader, NSArray *entries, CGFloat width) {
    CGFloat originalHeight = originalHeader ? CGRectGetHeight(originalHeader.frame) : 0;
    CGFloat groupHeight = [%c(SHUnsubmittedGroupSectionHeaderView) height];
    CGFloat height = originalHeight + groupHeight + entries.count * LSClassicUnsubmittedRowHeight;
    UIView *container = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, width, height)] autorelease];
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    if (originalHeader) [container addSubview:originalHeader];
    header.frame = CGRectMake(0, originalHeight, width, groupHeight);
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [container addSubview:header];
    CGFloat top = originalHeight + groupHeight;
    for (NSDictionary *entry in entries) {
        UITableViewCell *row = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
            reuseIdentifier:nil] autorelease];
        row.frame = CGRectMake(0, top, width, LSClassicUnsubmittedRowHeight);
        row.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        row.selectionStyle = UITableViewCellSelectionStyleNone;
        row.backgroundColor = [UIColor colorWithWhite:0.18f alpha:1];
        row.textLabel.text = @"Unsubmitted tag";
        row.textLabel.textColor = [UIColor whiteColor];
        row.detailTextLabel.text = [NSDateFormatter localizedStringFromDate:entry[@"date"]
            dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle];
        row.detailTextLabel.textColor = [UIColor lightGrayColor];
        UIButton *deleteButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
        deleteButton.frame = CGRectMake(0, 0, 62, 32);
        [deleteButton setTitle:@"Delete" forState:UIControlStateNormal];
        LSUnsubmittedRecordingDelete *handler = [[[LSUnsubmittedRecordingDelete alloc]
            initWithPath:entry[@"path"]] autorelease];
        objc_setAssociatedObject(deleteButton, &LSUnsubmittedDeleteTargetKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [deleteButton addTarget:handler action:@selector(confirmDelete) forControlEvents:UIControlEventTouchUpInside];
        row.accessoryView = deleteButton;
        [container addSubview:row];
        top += LSClassicUnsubmittedRowHeight;
    }
    return container;
}

static void LSRefreshClassicUnsubmittedGroup(SHTagListViewController *list, BOOL force) {
    if (!list.isViewLoaded || ![list tableView].window) return;
    UITableView *table = [list tableView];
    NSArray *previous = LSClassicUnsubmittedEntries(list);
    NSArray *entries = LSRecognitionEnabled() && [OfflineTags count] ? [OfflineTags recordings] : nil;
    if (!previous.count && !entries.count) return;

    unsigned int nativeCount = [list unsubmittedTagCount];
    BOOL needsTableHeader = entries.count && !nativeCount;
    UIView *container = objc_getAssociatedObject(list, &LSClassicUnsubmittedContainerKey);
    BOOL hasTableHeader = container && table.tableHeaderView == container;
    BOOL entriesChanged = ![previous isEqualToArray:entries];
    if (entriesChanged) {
        objc_setAssociatedObject(list, &LSClassicUnsubmittedEntriesKey, entries, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (entries.count) {
        [[list unsubmittedGroupHeaderView] setUnsubmittedCount:(int)(nativeCount + entries.count)];
    } else {
        [[list unsubmittedGroupHeaderView] setUnsubmittedCount:(int)nativeCount];
        objc_setAssociatedObject(list, &LSClassicUnsubmittedExpandedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!entriesChanged && needsTableHeader == hasTableHeader && !force) return;

    UIView *originalHeader = hasTableHeader ? objc_getAssociatedObject(list, &LSClassicOriginalTableHeaderKey)
        : table.tableHeaderView;
    if (needsTableHeader) {
        if (originalHeader && !hasTableHeader) {
            originalHeader = [[originalHeader retain] autorelease];
            table.tableHeaderView = nil;
        }
        SHUnsubmittedGroupSectionHeaderView *header = [list unsubmittedGroupHeaderView];
        BOOL expanded = [objc_getAssociatedObject(list, &LSClassicUnsubmittedExpandedKey) boolValue];
        [header disclosureImageView].transform = expanded ? CGAffineTransformMakeRotation((CGFloat)M_PI_2)
            : CGAffineTransformIdentity;
        UIView *newHeader = LSClassicUnsubmittedHeader(header, originalHeader, expanded ? entries : nil,
            CGRectGetWidth(table.bounds));
        objc_setAssociatedObject(list, &LSClassicOriginalTableHeaderKey, originalHeader, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(list, &LSClassicUnsubmittedContainerKey, newHeader, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        table.tableHeaderView = newHeader;
    } else if (container) {
        if (hasTableHeader) {
            [originalHeader removeFromSuperview];
            table.tableHeaderView = originalHeader;
        }
        objc_setAssociatedObject(list, &LSClassicOriginalTableHeaderKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(list, &LSClassicUnsubmittedContainerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [list updateEmptyTagView];
    [table reloadData];
}

static void LSScheduleClassicUnsubmittedRefresh(SHTagListViewController *list) {
    if (!list.isViewLoaded || objc_getAssociatedObject(list, &LSClassicUnsubmittedRefreshKey)) return;
    objc_setAssociatedObject(list, &LSClassicUnsubmittedRefreshKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async(dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(list, &LSClassicUnsubmittedRefreshKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LSRefreshClassicUnsubmittedGroup(list, NO);
    });
}

%group OfflinePending511
%hook SHTagListViewController
- (void)setUnsubmittedTagBarCount:(unsigned int)count {
    unsigned int relayCount = LSRecognitionEnabled() ? (unsigned int)[OfflineTags count] : 0;
    %orig(count + relayCount);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    LSScheduleClassicUnsubmittedRefresh(self);
}

- (void)updateUnsubmittedTagCountIndicators {
    %orig;
    LSScheduleClassicUnsubmittedRefresh(self);
}

- (BOOL)myTagsListIsEmpty {
    if (LSRecognitionEnabled() && [OfflineTags count]) return NO;
    return %orig;
}

- (void)toggleBetweenExpandedAndCollapsedUnsubmittedTagViewStates {
    if ([self unsubmittedTagCount] || !LSClassicUnsubmittedEntries(self).count) {
        %orig;
        return;
    }
    BOOL expanded = [objc_getAssociatedObject(self, &LSClassicUnsubmittedExpandedKey) boolValue];
    objc_setAssociatedObject(self, &LSClassicUnsubmittedExpandedKey, @(!expanded), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async(dispatch_get_main_queue(), ^{ LSRefreshClassicUnsubmittedGroup(self, YES); });
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    UIView *header = %orig;
    NSArray *entries = LSClassicUnsubmittedEntries(self);
    if (!entries.count || ![self isUnsubmittedTagsSection:(unsigned int)section] ||
        ![header isKindOfClass:%c(SHUnsubmittedGroupSectionHeaderView)]) return header;
    SHUnsubmittedGroupSectionHeaderView *group = (SHUnsubmittedGroupSectionHeaderView *)header;
    [group setUnsubmittedCount:(int)([self unsubmittedTagCount] + entries.count)];
    return [self unsubmittedSectionState] == 3
        ? LSClassicUnsubmittedHeader(group, nil, entries, CGRectGetWidth(table.bounds)) : group;
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
    CGFloat height = %orig;
    if ([self unsubmittedSectionState] == 3 && [self isUnsubmittedTagsSection:(unsigned int)section]) {
        height += LSClassicUnsubmittedEntries(self).count * LSClassicUnsubmittedRowHeight;
    }
    return height;
}
%end
%end

%group OfflinePendingClassic
%hook SHUnsubmittedTagView
- (void)didMoveToSuperview {
    %orig;
    LSAttachPendingView(self);
    if (self.superview && [OfflineTags count]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.window) {
                LSRefreshPendingView(self);
            }
        });
    }
}
- (void)setStatusFor:(unsigned int)count {
    %orig(LSRecognitionEnabled() ? (unsigned int)[OfflineTags count] : count);
}
- (void)setHidden:(BOOL)hidden {
    %orig(LSShouldHidePendingView(self) || hidden || (LSRecognitionEnabled() && ![OfflineTags count]));
}
- (BOOL)shouldAppear {
    return LSRecognitionEnabled() ? ![OfflineTags isPaused] && [OfflineTags count] != 0 : %orig;
}
%end
%end

%group OfflinePending720
%hook SHUnsubmittedTagRingView
- (void)didMoveToSuperview {
    %orig;
    if (LSShazam720Pad) return;
    LSAttachPendingView(self);
    if (self.superview && [OfflineTags count]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.window) {
                LSRefreshPendingView(self);
            }
        });
    }
}
- (void)didMoveToWindow {
    %orig;
    if (!LSShazam720Pad) return;
    if (self.window) {
        if (LSTabletPendingView != self) {
            [LSTabletPendingView autorelease];
            LSTabletPendingView = [self retain];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (LSTabletPendingView == self && self.window) LSRefreshPendingView(self);
        });
    } else if (LSTabletPendingView == self) {
        LSTabletPendingView = nil;
        [self autorelease];
    }
}
- (void)setStatusFor:(unsigned int)count {
    %orig(LSRecognitionEnabled() ? count + (unsigned int)[OfflineTags count] : count);
}
- (void)setHidden:(BOOL)hidden {
    %orig(LSShouldHidePendingView(self) || hidden);
}
%end
%end

@interface SHBeaconManager : NSObject
+ (SHBeaconManager *)sharedBeaconManager;
- (NSMutableArray *)reliableBeacons;
- (BOOL)persistReliableBeacons:(NSArray *)beacons;
- (void)updateReliableBeaconsCopy;
- (BOOL)isBeaconing;
@end

@interface ShazamAppDelegate : NSObject
- (SHTaggingDataManager *)taggingDataManager;
- (SHBeaconManager *)sharedBeaconManager;
@end

@interface SHSettingsViewController : UITableViewController
@end

@interface LSPendingTagCleaner : NSObject <UIAlertViewDelegate>
- (void)confirmClear;
@end

// The dial counts SHUnsubmittedTagBeacon entries independently of the tag store.
static NSString *LSClearPendingQueue(SHBeaconManager *manager, NSUInteger *removed) {
    Class pendingClass = %c(SHUnsubmittedTagBeacon);
    if (!pendingClass || ![manager respondsToSelector:@selector(reliableBeacons)] ||
        ![manager respondsToSelector:@selector(persistReliableBeacons:)] ||
        ![manager respondsToSelector:@selector(updateReliableBeaconsCopy)] ||
        ![manager respondsToSelector:@selector(isBeaconing)]) {
        return @"Could not verify Shazam's pending queue.";
    }
    NSMutableArray *queue = [manager reliableBeacons];
    if (![queue isKindOfClass:[NSMutableArray class]]) {
        return @"Could not read Shazam's pending queue.";
    }
    NSMutableArray *remaining = [NSMutableArray arrayWithCapacity:queue.count];
    for (id item in queue) {
        if (![item isKindOfClass:pendingClass]) {
            [remaining addObject:item];
        }
    }
    NSUInteger count = queue.count - remaining.count;
    if (!count) {
        return nil;
    }
    if ([manager isBeaconing]) {
        return @"Shazam is processing its queue. Turn off Wi-Fi and cellular data, then try again.";
    }
    if (![manager persistReliableBeacons:remaining]) {
        return @"Could not save the cleared pending queue.";
    }
    [queue setArray:remaining];
    [manager updateReliableBeaconsCopy];
    *removed = count;
    return nil;
}

@implementation LSPendingTagCleaner
- (void)confirmClear {
    NSString *title = [NSString stringWithFormat:@"Clear %@?", LSQueuedTagTitle()];
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:title
        message:@"This removes old unmatched tags. Saved matches will be kept."
        delegate:self cancelButtonTitle:@"Cancel" otherButtonTitles:@"Clear", nil] autorelease];
    [alert show];
}

- (void)alertView:(UIAlertView *)alert clickedButtonAtIndex:(NSInteger)index {
    if (index == alert.cancelButtonIndex) {
        return;
    }
    BOOL clearedRecordings = [OfflineTags count] && [OfflineTags clear];
    NSString *message = @"Could not verify the pending-tag queue.";
    @try {
        id delegate = [UIApplication sharedApplication].delegate;
        SHTaggingDataManager *manager = [delegate respondsToSelector:@selector(taggingDataManager)]
            ? [delegate taggingDataManager] : nil;
        if (LSShazam720) {
            Class beaconClass = %c(SHBeaconManager);
            SHBeaconManager *beaconManager = [delegate respondsToSelector:@selector(sharedBeaconManager)]
                ? [delegate sharedBeaconManager] : nil;
            if (!beaconManager && [beaconClass respondsToSelector:@selector(sharedBeaconManager)]) {
                beaconManager = [beaconClass sharedBeaconManager];
            }
            NSUInteger queued = 0;
            NSString *queueError = LSClearPendingQueue(beaconManager, &queued);
            message = queueError ?: (queued ? @"Pending tags cleared. Reopen Shazam if the dial still shows the old count."
                                           : @"There are no pending tags to clear.");
        } else if ([manager respondsToSelector:@selector(unsubmittedTags)] &&
            [manager respondsToSelector:@selector(deleteTag:)]) {
            NSArray *tags = [[[manager unsubmittedTags] copy] autorelease];
            Class audioTagClass = %c(SHAudioTagMO);
            BOOL valid = audioTagClass && [tags isKindOfClass:[NSArray class]];
            for (id tag in tags) {
                if (![tag isKindOfClass:audioTagClass] ||
                    ![tag isKindOfClass:[NSManagedObject class]] ||
                    ![[[tag entity] relationshipsByName] objectForKey:@"tagResult"] ||
                    [tag valueForKey:@"tagResult"] != nil) {
                    valid = NO;
                    break;
                }
            }
            if (valid) {
                SHBeaconManager *beaconManager = [delegate respondsToSelector:@selector(sharedBeaconManager)]
                    ? [delegate sharedBeaconManager] : nil;
                NSUInteger queued = 0;
                NSString *queueError = LSClearPendingQueue(beaconManager, &queued);
                if (queueError) {
                    [NSException raise:NSInternalInconsistencyException format:@"%@", queueError];
                }
                for (NSManagedObject *tag in tags) {
                    if (tag.managedObjectContext && ![tag isDeleted] && ![tag valueForKey:@"tagResult"]) {
                        [manager deleteTag:tag];
                    }
                }
                if ([manager respondsToSelector:@selector(cacheTagCountData)]) {
                    [manager cacheTagCountData];
                }
                NSArray *remaining = [manager unsubmittedTags];
                if ([remaining isKindOfClass:[NSArray class]] && remaining.count == 0) {
                    message = (queued || tags.count) ? @"Pending tags cleared." : @"There are no pending tags to clear.";
                } else {
                    message = @"Some pending tags may remain.";
                }
            }
        }
    } @catch (NSException *exception) {
        NSLog(@"[ShazamX] Pending tag cleanup: %@", exception.reason);
        message = exception.reason ?: message;
    }
    if ([OfflineTags count]) {
        message = @"Some pending recordings could not be cleared.";
    } else if (clearedRecordings && [message isEqualToString:@"There are no pending tags to clear."]) {
        message = @"Pending tags cleared.";
    }
    UIAlertView *result = [[[UIAlertView alloc] initWithTitle:@"ShazamX" message:message
        delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
    [result show];
}
@end

%group PendingSettings
%hook SHSettingsViewController
- (void)viewDidLoad {
    %orig;
    static LSPendingTagCleaner *cleaner;
    if (!cleaner) {
        cleaner = [[LSPendingTagCleaner alloc] init];
    }
    if (![self respondsToSelector:@selector(tableView)]) {
        return;
    }
    UITableView *table = self.tableView;
    UIView *previous = table.tableFooterView;
    CGFloat previousHeight = previous.frame.size.height;
    UIView *footer = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, table.bounds.size.width, previousHeight + 64)] autorelease];
    if (previous) {
        [footer addSubview:previous];
    }
    UIButton *button = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    CGFloat available = MAX(0.0, footer.bounds.size.width - 40.0);
    CGFloat width = LSShazam720Pad ? MIN(240.0, available) : available;
    button.frame = CGRectMake((footer.bounds.size.width - width) * 0.5, previousHeight + 10, width, 44);
    button.autoresizingMask = LSShazam720Pad
        ? UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin
        : UIViewAutoresizingFlexibleWidth;
    [button setTitle:[NSString stringWithFormat:@"Clear %@", LSQueuedTagTitle()] forState:UIControlStateNormal];
    [button addTarget:cleaner action:@selector(confirmClear) forControlEvents:UIControlEventTouchUpInside];
    [footer addSubview:button];
    table.tableFooterView = footer;
}
%end
%end

@interface LSClassicTagCoverLookup : NSObject {
    UIImage *_cover;
}
- (id)initWithCover:(UIImage *)cover;
- (id)objectForKey:(id)key;
@end

@implementation LSClassicTagCoverLookup
- (id)initWithCover:(UIImage *)cover {
    self = [super init];
    if (self) {
        _cover = [cover retain];
    }
    return self;
}

- (id)objectForKey:(id)key {
    return _cover;
}

- (void)dealloc {
    [_cover release];
    [super dealloc];
}
@end

@interface SHTagListTableViewCell : UITableViewCell
- (UILabel *)dateLabel;
@end

static char LSClassicTagCoverLookupKey;
static char LSClassicThumbnailModeKey;
static const CGFloat LSClassicThumbnailSide = 64.0;

static UIImage *LSClassicThumbnail(NSData *data) {
    if (!data.length) {
        return nil;
    }

    static NSCache *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 16;
        cache.totalCostLimit = 1024 * 1024;
    });
    UIImage *thumbnail = [cache objectForKey:data];
    if (thumbnail) {
        return thumbnail;
    }

    CGFloat scale = [UIScreen mainScreen].scale;
    NSDictionary *sourceOptions = @{(NSString *)kCGImageSourceShouldCache: @NO};
    CGImageSourceRef source = CGImageSourceCreateWithData((CFDataRef)data, (CFDictionaryRef)sourceOptions);
    if (source) {
        NSDictionary *options = @{
            (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(LSClassicThumbnailSide * scale)
        };
        CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (CFDictionaryRef)options);
        if (image) {
            thumbnail = [UIImage imageWithCGImage:image scale:scale orientation:UIImageOrientationUp];
            NSUInteger cost = data.length + CGImageGetBytesPerRow(image) * CGImageGetHeight(image);
            if (cost <= cache.totalCostLimit) {
                [cache setObject:thumbnail forKey:data cost:cost];
            }
            CGImageRelease(image);
        }
        CFRelease(source);
    }
    return thumbnail ?: [UIImage imageWithData:data];
}

static void LSClassicSetThumbnailLayout(UITableViewCell *cell, BOOL enabled) {
    NSNumber *originalMode = objc_getAssociatedObject(cell, &LSClassicThumbnailModeKey);
    if (enabled && !originalMode) {
        objc_setAssociatedObject(cell, &LSClassicThumbnailModeKey, @(cell.imageView.contentMode),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
        [cell setNeedsLayout];
    } else if (!enabled && originalMode) {
        cell.imageView.contentMode = (UIViewContentMode)originalMode.integerValue;
        objc_setAssociatedObject(cell, &LSClassicThumbnailModeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [cell setNeedsLayout];
    }
}

%group ClassicHistory
%hook SHTagListTableViewCell
- (void)layoutSubviews {
    %orig;
    if (!objc_getAssociatedObject(self, &LSClassicThumbnailModeKey)) {
        return;
    }
    UIImageView *image = self.imageView;
    UIView *container = image.superview;
    if (!container) {
        return;
    }
    CGFloat height = CGRectGetHeight(self.contentView.bounds);
    CGFloat side = MAX(0, MIN(LSClassicThumbnailSide, height - 4.0));
    CGRect slot = CGRectMake(0, floor((height - side) / 2.0), side, side);
    image.frame = [container convertRect:slot fromView:self.contentView];
    UILabel *labels[] = {self.textLabel, self.detailTextLabel, [self dateLabel]};
    for (NSUInteger index = 0; index < sizeof(labels) / sizeof(labels[0]); index++) {
        UILabel *label = labels[index];
        if (!label.superview) {
            continue;
        }
        CGRect frame = label.frame;
        CGFloat left = [label.superview convertPoint:CGPointMake(side + 8.0, 0) fromView:self.contentView].x;
        frame.size.width = MAX(0, CGRectGetMaxX(frame) - left);
        frame.origin.x = left;
        label.frame = frame;
    }
}
%end

%hook SHTagListViewController
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    NSManagedObject *result = [[self fetchedResultsControllerForTableView:table] objectAtIndexPath:path];
    BOOL localTag = ![[result valueForKey:@"trackId"] longLongValue] &&
        ![[result valueForKey:@"albumArtURLString"] length] &&
        [[result valueForKey:@"completeResult"] boolValue] &&
        [[[result valueForKey:@"audioTag"] valueForKey:@"submitted"] boolValue];
    if (!localTag) {
        UITableViewCell *cell = %orig;
        LSClassicSetThumbnailLayout(cell, NO);
        return cell;
    }

    UIImage *cover = LSClassicThumbnail([result valueForKey:@"albumArtThumbnailData"]);
    if (!cover) {
        cover = LSClassicThumbnail([result valueForKey:@"albumArtData"]);
    }
    cover = cover ?: [UIImage imageNamed:@"cover_noproduct"];
    if (!cover) {
        UITableViewCell *cell = %orig;
        LSClassicSetThumbnailLayout(cell, NO);
        return cell;
    }

    // The stock row would look up all local tags under the same missing track ID.
    // Give it this row's image synchronously so it also skips the async thumbnail load.
    id previousLookup = [objc_getAssociatedObject(self, &LSClassicTagCoverLookupKey) retain];
    LSClassicTagCoverLookup *lookup = [[[LSClassicTagCoverLookup alloc] initWithCover:cover] autorelease];
    objc_setAssociatedObject(self, &LSClassicTagCoverLookupKey, lookup, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @try {
        UITableViewCell *cell = %orig;
        LSClassicSetThumbnailLayout(cell, YES);
        return cell;
    } @finally {
        objc_setAssociatedObject(self, &LSClassicTagCoverLookupKey, previousLookup, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [previousLookup release];
    }
}

- (id)imageCache {
    return objc_getAssociatedObject(self, &LSClassicTagCoverLookupKey) ?: %orig;
}
%end
@interface LSManageTagsController : UITableViewController <UIAlertViewDelegate> {
    NSArray *_tags;
}
@end

@implementation LSManageTagsController
- (void)dealloc {
    [_tags release];
    [super dealloc];
}

- (void)showMessage:(NSString *)message {
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:@"My Tags" message:message
        delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
    [alert show];
}

- (void)loadTags {
    NSManagedObjectContext *context = LSHistoryContext();
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"SHTagResultMO"];
    request.predicate = [NSPredicate predicateWithFormat:@"isInUserTagList == YES"];
    request.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"date" ascending:NO]];
    NSArray *tags = [context executeFetchRequest:request error:NULL];
    [_tags release];
    _tags = [tags copy];
    [self.tableView reloadData];
    self.navigationItem.rightBarButtonItem.enabled = _tags.count > 0;
    if (!tags) {
        [self showMessage:@"Could not load saved tags."];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Manage Tags";
    self.navigationItem.leftBarButtonItem = [[[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)] autorelease];
    self.navigationItem.rightBarButtonItem = [[[UIBarButtonItem alloc]
        initWithTitle:@"Delete All" style:UIBarButtonItemStylePlain target:self action:@selector(confirmDeleteAll)] autorelease];
    [self loadTags];
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)confirmDeleteAll {
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:@"Delete All Saved Tags?"
        message:@"This permanently removes the saved songs in My Tags."
        delegate:self cancelButtonTitle:@"Cancel" otherButtonTitles:@"Delete All", nil] autorelease];
    [alert show];
}

- (void)alertView:(UIAlertView *)alert clickedButtonAtIndex:(NSInteger)index {
    if (index != alert.cancelButtonIndex) {
        [self deleteTags:_tags];
    }
}

- (void)deleteTags:(NSArray *)tags {
    NSManagedObjectContext *source = LSHistoryContext();
    NSPersistentStoreCoordinator *store = source.persistentStoreCoordinator;
    if (!store) {
        [self showMessage:@"Could not open saved tags."];
        return;
    }
    // Isolate deletion so an unsuccessful save cannot leave the app's live context modified.
    NSManagedObjectContext *transaction = [[[NSManagedObjectContext alloc] init] autorelease];
    transaction.persistentStoreCoordinator = store;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    id observer = [center addObserverForName:NSManagedObjectContextDidSaveNotification
        object:transaction queue:nil usingBlock:^(NSNotification *note) {
        [source mergeChangesFromContextDidSaveNotification:note];
    }];
    for (NSManagedObject *tag in tags) {
        NSManagedObject *result = [transaction existingObjectWithID:tag.objectID error:NULL];
        if (![[result valueForKey:@"isInUserTagList"] boolValue]) {
            continue;
        }
        NSManagedObject *audio = [result valueForKey:@"audioTag"];
        if (audio && [audio valueForKey:@"tagResult"] == result) {
            [transaction deleteObject:audio];
        }
        if (![result isDeleted]) {
            [transaction deleteObject:result];
        }
    }
    BOOL saved = [transaction save:NULL];
    [center removeObserver:observer];
    if (!saved) {
        [self showMessage:@"Could not delete the selected saved tags."];
    } else {
        LSRefreshTagCount();
    }
    [self loadTags];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return _tags.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"SavedTag"];
    if (!cell) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"SavedTag"] autorelease];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    NSManagedObject *tag = [_tags objectAtIndex:path.row];
    cell.textLabel.text = [tag valueForKey:@"name"];
    NSString *artist = tag.entity.attributesByName[@"cachedArtistString"] ? [tag valueForKey:@"cachedArtistString"] : nil;
    cell.detailTextLabel.text = artist ?: [tag valueForKey:@"subtitle"];
    return cell;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style
forRowAtIndexPath:(NSIndexPath *)path {
    if (style == UITableViewCellEditingStyleDelete) {
        [self deleteTags:@[[_tags objectAtIndex:path.row]]];
    }
}
@end

@interface SHTagListViewController_iPhone : UIViewController
@end

%hook SHTagListViewController_iPhone
- (void)viewDidLoad {
    %orig;
    UIBarButtonItem *manage = [[[UIBarButtonItem alloc] initWithTitle:@"Manage"
        style:UIBarButtonItemStylePlain target:self action:@selector(lsManageTags)] autorelease];
    NSArray *buttons = self.navigationItem.rightBarButtonItems ?: @[];
    self.navigationItem.rightBarButtonItems = [buttons arrayByAddingObject:manage];
}

%new
- (void)lsManageTags {
    LSManageTagsController *controller = [[[LSManageTagsController alloc] initWithStyle:UITableViewStylePlain] autorelease];
    UINavigationController *navigation = [[[UINavigationController alloc] initWithRootViewController:controller] autorelease];
    [self presentViewController:navigation animated:YES completion:nil];
}
%end

%end

%group NativeSpectrum720
%hook SHTaggingAnimationRingLayer_PNG
- (id)audioMetering {
    return objc_getAssociatedObject(self, &LSNativeMeterKey) ?: %orig;
}
%end
%end

%group TabTagInput
%hook SHTagViewController_iPhone
- (void)viewDidAppear:(BOOL)animated {
    BOOL start = LSRecognitionEnabled() &&
        [self respondsToSelector:@selector(startTaggingOnAppear)] &&
        [self respondsToSelector:@selector(setStartTaggingOnAppear:)] &&
        [self startTaggingOnAppear];
    if (start) {
        [self setStartTaggingOnAppear:NO];
    }
    %orig;
    LSRegisterPendingView(self);
    LSRefreshPendingViews();
    if (start) {
        [self taggingButtonPressed:nil];
    }
}
%end
%end

%group TabTagAction
%hook SHTagViewController_iPhone
- (void)tagNowAction:(id)sender {
    if (LSRecognitionEnabled()) {
        [self taggingButtonPressed:sender];
    } else {
        %orig;
    }
}
%end
%end

%group ClassicStartTagging
%hook SHTagViewController_iPhone
- (void)startTagging {
    if (LSRecognitionEnabled()) {
        [self taggingButtonPressed:nil];
    } else {
        %orig;
    }
}
%end
%end

%group TagInput
%hook SHTagViewController_iPhone
- (void)cancelTagging:(id)sender {
    if (![Recognition cancelListening]) {
        %orig;
    }
}

- (void)taggingButtonPressed:(id)sender {
    if (!LSRecognitionEnabled()) {
        %orig;
        return;
    }
    LSRegisterPendingView(self);
    SHTagButtonView_iPhone *dial = [self taggingView];
    if (LSShazam720 && (![dial respondsToSelector:@selector(startTaggingAnimation)] ||
        ![dial respondsToSelector:@selector(stopTaggingAnimation)] ||
        ![dial respondsToSelector:@selector(audioReactiveView)])) {
        dial = nil;
    }
    UIButton *settingsButton = LSShazam720 && [self respondsToSelector:@selector(settingsButton)]
        ? [self settingsButton] : nil;
    UILabel *statusLabel = [self respondsToSelector:@selector(taggingStatusLabel)]
        ? [self taggingStatusLabel] : nil;
    [Recognition startWithDial:dial cancelButton:[self cancelTaggingButton]
        statusLabel:statusLabel settingsButton:settingsButton hostView:[self view]];
}
%end

%end

@interface SHTaggingView : UIView
@end

@interface SHTagButtonView_iPad : UIView
@end

%group LegacyDial
%hook SHTaggingView
%new
- (UIView *)audioReactiveView { return nil; }
%end
%end

@interface SHTagListCollectionViewCell_iPad : UICollectionViewCell
- (UILabel *)titleLabel;
- (UILabel *)artistLabel;
- (UIImageView *)albumArtImageView;
@end

@interface SHTagListDataManager_iPad : NSObject
- (NSManagedObject *)tagResultAtIndexPath:(NSIndexPath *)indexPath;
@end

@interface SHTagListViewControllerDataSource_iPad : NSObject
- (SHTagListDataManager_iPad *)tagListDataManager;
- (BOOL)isSelectionModeActive;
- (BOOL)isDeletionModeActive;
@end

@interface SHContinuousListeningViewController_iPad : UIViewController
- (UISwitch *)onOffSwitch;
@end

@interface SHTagViewController_iPad : UIViewController
- (SHTagButtonView_iPhone *)taggingView;
- (UIButton *)cancelTaggingButton;
@end

@interface SHTagResultTrackViewController_iPad : UIViewController
- (id)tagResult;
- (UIImageView *)resultMediaAlbumArtImageView;
@end

@interface SHLidingCloseButton : UIView
@end

@interface SHContinuousTaggingCarouselViewController : UIViewController
- (UIView *)clearCarouselButton;
@end

static char LSPadFavoriteCoverKey;

static NSManagedObject *LSPadFavoriteRecord(id item) {
    if (![item isKindOfClass:[NSManagedObject class]] && [item respondsToSelector:@selector(tagResult)]) {
        item = [item tagResult];
    }
    return [item isKindOfClass:NSClassFromString(@"SHTagResultMO")] ? item : nil;
}

%group PadInput
%hook SHLidingCloseButton
- (void)didMoveToSuperview {
    %orig;
    if (LSRecognitionEnabled()) self.hidden = YES;
}

- (void)setHidden:(BOOL)hidden {
    %orig(hidden || LSRecognitionEnabled());
}
%end

%hook SHContinuousTaggingCarouselViewController
- (void)viewDidLoad {
    %orig;
    if (LSRecognitionEnabled()) [self clearCarouselButton].hidden = YES;
}

- (void)updateTagCountButton {
    %orig;
    if (LSRecognitionEnabled()) [self clearCarouselButton].hidden = YES;
}
%end

%hook SHTagResultViewController_iPad
%new
- (void)shazamXCloseTabletResult {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}
%end

%hook SHContinuousListeningViewController_iPad
- (void)continuousTaggingSwitchValueChanged:(UISwitch *)sender {
    if (!LSRecognitionEnabled() || !sender.on) {
        %orig;
        return;
    }
    [sender setOn:NO animated:YES];
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:@"Auto Tagging Unavailable"
        message:@"Tap the Shazam button to identify a song." delegate:nil
        cancelButtonTitle:@"OK" otherButtonTitles:nil] autorelease];
    [alert show];
}
%end

%hook SHTagListViewControllerDataSource_iPad
- (void)collectionView:(UICollectionView *)collection didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (!LSRecognitionEnabled() || [self isSelectionModeActive] || [self isDeletionModeActive]) {
        %orig;
        return;
    }
    NSManagedObject *record = LSPadFavoriteRecord([[self tagListDataManager] tagResultAtIndexPath:indexPath]);
    if (!record) {
        %orig;
        return;
    }

    NSString *trackID = [[record valueForKey:@"trackId"] description];
    NSString *eventID = [[record valueForKey:@"eventId"] description];
    NSString *title = [record valueForKey:@"name"];
    if ((trackID.length && ![trackID isEqualToString:@"0"]) ||
        (eventID.length && ![eventID isEqualToString:@"0"]) ||
        ![title isKindOfClass:[NSString class]] || !title.length) {
        %orig;
        return;
    }

    [collection deselectItemAtIndexPath:indexPath animated:NO];
    UIViewController *host = collection.window.rootViewController;
    while (host.presentedViewController) host = host.presentedViewController;
    if (!host.view.window) return;

    @try {
        // Use the same detached result as a fresh relay match. The native
        // Favorites route tries to refresh saved records using server IDs.
        NSManagedObject *display = [[[[record class] alloc] initWithEntity:record.entity
            insertIntoManagedObjectContext:nil] autorelease];
        LSCopyMatchFields(record, display);
        [display setValue:@YES forKey:@"completeResult"];
        [display setValue:@YES forKey:@"wasAddedToMyTags"];
        [display setValue:[record valueForKey:@"isFavourite"] forKey:@"isFavourite"];
        Class resultClass = NSClassFromString(@"SHTagResultViewController_iPad");
        UIViewController *screen = [[[resultClass alloc] initWithTagResult:display modal:YES] autorelease];
        if (screen) {
            LSPresentPadResult(host, screen);
            return;
        }
    } @catch (NSException *exception) {
        NSLog(@"[ShazamX] Could not open local favorite: %@", exception.reason);
    }
    UIAlertView *alert = [[[UIAlertView alloc] initWithTitle:@"Could Not Open Saved Tag"
        message:@"The song is still in Favorites." delegate:nil cancelButtonTitle:@"OK"
        otherButtonTitles:nil] autorelease];
    [alert show];
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collection cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = %orig;
    if ([cell isKindOfClass:NSClassFromString(@"SHTagListCollectionViewCell_iPad")]) {
        SHTagListCollectionViewCell_iPad *tagCell = (SHTagListCollectionViewCell_iPad *)cell;
        NSManagedObject *record = LSPadFavoriteRecord([[self tagListDataManager] tagResultAtIndexPath:indexPath]);
        UILabel *titleLabel = [tagCell titleLabel];
        NSString *title = [record valueForKey:@"name"];
        if ([title isKindOfClass:[NSString class]] && title.length) {
            titleLabel.text = title;
            titleLabel.accessibilityLabel = title;
        }
        titleLabel.numberOfLines = 1;
        titleLabel.adjustsFontSizeToFitWidth = YES;
        titleLabel.minimumScaleFactor = 0.65;
        titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        NSString *artist = nil;
        UIImage *cover = LS720CachedCover(record, nil, &artist);
        if (!cover) {
            NSDictionary *attributes = record.entity.attributesByName;
            NSData *data = attributes[@"albumArtThumbnailData"] ? [record valueForKey:@"albumArtThumbnailData"] : nil;
            if (!data.length && attributes[@"albumArtData"]) data = [record valueForKey:@"albumArtData"];
            if (data.length) cover = [UIImage imageWithData:data];
        }
        objc_setAssociatedObject(tagCell, &LSPadFavoriteCoverKey, cover, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (cover) [tagCell albumArtImageView].image = cover;
    }
    return cell;
}

- (void)showAlbumArtImage:(UIImage *)image forCell:(SHTagListCollectionViewCell_iPad *)cell {
    UIImage *cachedCover = objc_getAssociatedObject(cell, &LSPadFavoriteCoverKey);
    %orig(cachedCover ?: image, cell);
}
%end

%hook SHTagListCollectionViewCell_iPad
- (void)prepareForReuse {
    objc_setAssociatedObject(self, &LSPadFavoriteCoverKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self titleLabel].accessibilityLabel = nil;
    %orig;
}
%end

%hook SHTagResultTrackViewController_iPad
- (void)viewDidLayoutSubviews {
    %orig;
    NSString *artist = nil;
    id result = [self tagResult];
    UIImage *cover = LS720CachedCover(result, nil, &artist);
    UIImageView *image = [self resultMediaAlbumArtImageView];
    if (!cover || !image || image.image == cover) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self tagResult] == result && [self resultMediaAlbumArtImageView] == image && image.image != cover) {
            image.image = cover;
        }
    });
}
%end


%hook SHTagViewController_iPad
- (void)cancelTagging:(id)sender {
    if (![Recognition cancelListening]) %orig;
}

- (void)taggingButtonPressed:(id)sender {
    if (!LSRecognitionEnabled() || ![[self view] window]) {
        %orig;
        return;
    }
    if ([Recognition cancelListening]) return;
    if ([self respondsToSelector:@selector(cancelTaggingButton)]) [self cancelTaggingButton].hidden = YES;
    SHTagButtonView_iPhone *dial = [self taggingView];
    [Recognition startWithDial:dial cancelButton:nil statusLabel:nil settingsButton:nil hostView:[[self view] window].rootViewController.view ?: self.view];
    [Recognition layoutTabletStatusForDial:dial];
}
%end
%end

%ctor {
    LSShazam511 = LSMatchesShazam(@"5.1.1", @"557");
    BOOL classic = LSShazam511 || LSMatchesShazam(@"5.5.1", @"572");
    LSShazam720 = LSMatchesShazam(@"7.2.0", @"741");
    if (!classic && !LSShazam720) return;
    LSInstallFoundationCompatibility();
    LSShazam720Pad = LSShazam720 && UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad;
    NSLog(@"[ShazamX] compatibility %@ / %@", [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
        LSShazam720Pad ? @"native iPad" : @"phone interface");
    if (LSShazam511) %init(LegacyDial);

    %init(PendingSettings);
    if (LSShazam720) {
        %init(NativeSpectrum720);
        %init(OfflinePending720);
    }
    if (LSShazam720Pad) {
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:nil usingBlock:^(NSNotification *notification) {
                static BOOL installed;
                if (installed) return;
                installed = YES;
                LSPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
                NSSetUncaughtExceptionHandler(LSWriteTabletException);
                %init(PadInput);
                Recognition = [[LSRecognition alloc] init];
                [[NSNotificationCenter defaultCenter] addObserver:Recognition
                    selector:@selector(applicationWillResignActive:)
                    name:UIApplicationWillResignActiveNotification object:nil];
                OfflineTags = [[LSOfflineTags alloc] init];
                LSRefreshPendingViews();
                [OfflineTags retry];
                NSLog(@"[ShazamX] 7.2.0 tablet hooks installed after activation");
            }];
        return;
    }
    OfflineTags = [[LSOfflineTags alloc] init];
    Recognition = [[LSRecognition alloc] init];
    [[NSNotificationCenter defaultCenter] addObserver:Recognition
        selector:@selector(applicationWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
    if (classic) {
        %init(ClassicResult);
        %init(ClassicUI);
        if (LSShazam511) %init(OfflinePending511);
        else %init(OfflinePendingClassic);
        if (!LSShazam511) %init(ClassicHistory);
    }
    Class controller = objc_getClass(LSShazam511 ? "SHTagViewController" : "SHTagViewController_iPhone");
    if (controller) {
        %init(TagInput, SHTagViewController_iPhone = controller);
        %init(TabTagInput, SHTagViewController_iPhone = controller);
    }
    if (class_getInstanceMethod(controller, @selector(tagNowAction:))) {
        %init(TabTagAction, SHTagViewController_iPhone = controller);
    }
    if (classic && class_getInstanceMethod(controller, @selector(startTagging))) {
        %init(ClassicStartTagging, SHTagViewController_iPhone = controller);
    }
    if (LSShazam720) {
        if (!LSShazam720Pad) %init(TagArtwork720);
        %init(RelayAddToTags720);
    }
}
