#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static inline BOOL LSMatchesShazam(NSString *version, NSString *build) {
    NSBundle *bundle = [NSBundle mainBundle];
    return [bundle.bundleIdentifier isEqualToString:@"com.shazam.Shazam"] &&
        [[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:version] &&
        [[[bundle objectForInfoDictionaryKey:@"CFBundleVersion"] description] isEqualToString:build];
}

static inline NSString *LSCreateTagIdentifier(void) {
    CFUUIDRef uuid = CFUUIDCreate(kCFAllocatorDefault);
    if (!uuid) return nil;
    NSString *identifier = (NSString *)CFUUIDCreateString(kCFAllocatorDefault, uuid);
    CFRelease(uuid);
    return [identifier autorelease];
}

static id LSObjectForKey(id collection, SEL command, id key) {
    return [collection objectForKey:key];
}

static id LSObjectAtIndex(id collection, SEL command, NSUInteger index) {
    return [collection objectAtIndex:index];
}

static void LSSetObjectForKey(id collection, SEL command, id object, id key) {
    if (object) [collection setObject:object forKey:key];
    else [collection removeObjectForKey:key];
}

static void LSSetObjectAtIndex(id collection, SEL command, id object, NSUInteger index) {
    if (index == [collection count]) [collection addObject:object];
    else [collection replaceObjectAtIndex:index withObject:object];
}

static inline void LSInstallFoundationCompatibility(void) {
    // iOS 5 Foundation collections lack the Objective-C subscript entry points.
    Class dictionary = [NSDictionary class];
    Class array = [NSArray class];
    if (!class_getInstanceMethod(dictionary, @selector(objectForKeyedSubscript:))) {
        class_addMethod(dictionary, @selector(objectForKeyedSubscript:), (IMP)LSObjectForKey, "@@:@");
        class_addMethod([NSMutableDictionary class], @selector(setObject:forKeyedSubscript:),
            (IMP)LSSetObjectForKey, "v@:@@");
    }
    if (!class_getInstanceMethod(array, @selector(objectAtIndexedSubscript:))) {
        class_addMethod(array, @selector(objectAtIndexedSubscript:), (IMP)LSObjectAtIndex, "@@:I");
        class_addMethod([NSMutableArray class], @selector(setObject:atIndexedSubscript:),
            (IMP)LSSetObjectAtIndex, "v@:@I");
    }
}