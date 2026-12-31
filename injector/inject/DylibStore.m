//  DylibStore.m - see DylibStore.h.
#import "DylibStore.h"
#include <mach-o/loader.h>
#include <stdint.h>

NSString *dylib_dir(void) {
    NSString *d = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                   stringByAppendingPathComponent:@"Dylibs"];
    [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}

NSArray<NSString *> *dylib_list(void) {
    NSArray<NSString *> *all = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dylib_dir() error:nil] ?: @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *n in all) if ([n.pathExtension.lowercaseString isEqualToString:@"dylib"] && ![n hasPrefix:@"."]) [out addObject:n];
    return [out sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

int dylib_arch(NSString *name) {
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:[dylib_dir() stringByAppendingPathComponent:name]];
    NSData *d = [h readDataUpToLength:sizeof(struct mach_header_64) error:nil];
    if (d.length < sizeof(struct mach_header)) return -1;
    const struct mach_header_64 *m = d.bytes;
    if (m->magic != MH_MAGIC_64) return -1;
    if (m->cputype != CPU_TYPE_ARM64) return -1;
    return (m->cpusubtype & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E ? 1 : 0;
}

BOOL dylib_import(NSURL *url, NSError **error) {
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:error];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data) return NO;
    if (data.length < sizeof(struct mach_header)) {
        if (error) *error = [NSError errorWithDomain:@"DylibInjector" code:1 userInfo:@{ NSLocalizedDescriptionKey: NSLocalizedString(@"Not a Mach-O file", nil) }];
        return NO;
    }
    NSString *name = url.lastPathComponent;
    if (![name.pathExtension.lowercaseString isEqualToString:@"dylib"]) name = [name stringByAppendingString:@".dylib"];
    NSString *dst = [dylib_dir() stringByAppendingPathComponent:name];
    if (![data writeToFile:dst options:NSDataWritingAtomic error:error]) return NO;
    return YES;
}

void dylib_delete(NSString *name) {
    [[NSFileManager defaultManager] removeItemAtPath:[dylib_dir() stringByAppendingPathComponent:name] error:nil];
}

static NSString *sel_key(NSString *bundle) { return [@"dylibsel." stringByAppendingString:bundle]; }

NSArray<NSString *> *dylib_selected(NSString *bundle) {
    NSArray *a = [NSUserDefaults.standardUserDefaults arrayForKey:sel_key(bundle)];
    NSMutableArray *out = [NSMutableArray array];
    for (id n in a) if ([n isKindOfClass:NSString.class]) [out addObject:n];
    return out;
}

void dylib_set_selected(NSString *bundle, NSArray<NSString *> *names) {
    [NSUserDefaults.standardUserDefaults setObject:names forKey:sel_key(bundle)];
}
