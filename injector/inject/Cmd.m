// Cmd.m - development aid (launch argument "cmd"): commands from the Mac, executed against SpringBoard through the
// bridge. One command per line in Documents/rl_cmd.txt (copied in with devicectl); results go to the log between
// "[CMD] > ..." and "[CMD] done".
//   shot <name>                  SpringBoard writes Documents/<name>.png (main screen)
//   shots <index> <name>         the same for [UIScreen screens][index]
//   shotd <display> <w> <h> <name>   a display by its CADisplay name, rendered by the render server (size in pixels)
//   views <Class>                every view of that class: frame in its window, text, the chain of superviews
//   scenes                       SpringBoard's scenes and their windows
//   methods <Class> [a|b]        its methods (names containing a or b); ivars <Class> [a|b]; classes <a|b>; tree $n [depth]
//   pref <tweak> <key> <value>   a tweak's setting (YES / NO / number / "text" / default)
//   x <receiver> <sel> [args]..  messages, left to right: receiver = a class name or $n (an earlier result);
//                                arguments: 12  1.5  "text"  nil  $n  @sel:name:  {x,y,w,h}   Result -> $n
#import "AppInject.h"
#import "Sources.h"
#import <UIKit/UIKit.h>
#import "Bridge.h"
#include <objc/runtime.h>
extern void app_log(const char *line);
// A finger drawn over the glass, for tests: the events are made here and sent by SpringBoard. Points are 0...1 of the display.
#include <dlfcn.h>
#include <mach/mach_time.h>
static uint64_t g_panel = 0x8000000817319372ull;        // which touch panel the events claim to come from ("panel <registry number>")
static void finger(double x, double y, int phase) {        // 0 down, 1 move, 2 up
    static CFTypeRef (*mk)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, double, double, double, double, double, Boolean, Boolean, uint32_t);
    static CFTypeRef (*mf)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, double, double, double, double, double, Boolean, Boolean, uint32_t);
    static void (*setI)(CFTypeRef, uint32_t, int); static void (*setF)(CFTypeRef, uint32_t, double); static void (*add)(CFTypeRef, CFTypeRef, uint32_t); static CFDataRef (*data)(CFAllocatorRef, CFTypeRef);
    if (!mk) { void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW); mk = dlsym(h, "IOHIDEventCreateDigitizerEvent"); mf = dlsym(h, "IOHIDEventCreateDigitizerFingerEvent"); setI = dlsym(h, "IOHIDEventSetIntegerValue");
        setF = dlsym(h, "IOHIDEventSetFloatValue"); add = dlsym(h, "IOHIDEventAppendEvent"); data = dlsym(h, "IOHIDEventCreateData"); }
    if (!mk || !mf || !setI || !setF || !add || !data) { rl_log(@"[CMD]   no HID functions"); return; }
    uint64_t t = mach_absolute_time(); BOOL on = phase != 2; uint32_t mask = phase == 1 ? 4 : 3;
    CFTypeRef hand = mk(NULL, t, 3, 0, 1, phase == 1 ? 4 : 2, 0, x, y, 0, 0, 0, false, on, 0), f = mf(NULL, t, 1, 3, mask, x, y, 0, 0, 0, on, on, 0);
    setI(hand, 0xB0019, 1); setI(hand, 4, 1); setI(f, 0xB0019, 1); setI(f, 4, 1); setF(f, 0xB0014, 0.04); setF(f, 0xB0015, 0.04); add(hand, f, 0);
    CFDataRef d = data(NULL, hand); static uint64_t client; if (!client) client = rl_c("IOHIDEventSystemClientCreate", 1, 0ull);
    uint64_t at; void *m = rl_scratch(CFDataGetLength(d), &at); memcpy(m, CFDataGetBytePtr(d), CFDataGetLength(d)); uint64_t e = rl_c("IOHIDEventCreateWithBytes", 3, 0ull, at, (uint64_t)CFDataGetLength(d));
    if (!e) rl_log(@"[CMD]   no event in SpringBoard"); else { rl_c("IOHIDEventSetSenderID", 2, e, g_panel); rl_c("IOHIDEventSystemClientDispatchEvent", 2, client, e); rl_c("CFRelease", 1, e); }
    CFRelease(d); CFRelease(hand); CFRelease(f);
}
static NSMutableArray *g_vals;
static NSString *Docs(void) { return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject; }
static NSString *short_desc(id o) { NSString *d = o ? [o description] : @"nil"; d = [d stringByReplacingOccurrencesOfString:@"\n" withString:@" "]; return d.length > 300 ? [[d substringToIndex:300] stringByAppendingString:@"..."] : d; }
static id keep(id o) { if (!o) return nil; [g_vals addObject:o]; return o; }
static id arg_obj(NSString *t) {
    if ([t isEqualToString:@"nil"]) return nil;
    if ([t hasPrefix:@"$"]) { NSInteger i = [[t substringFromIndex:1] integerValue]; return i < (NSInteger)g_vals.count ? g_vals[i] : nil; }
    if ([t hasPrefix:@"\""]) return [t substringWithRange:NSMakeRange(1, t.length - 2)];
    if ([t rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789.-"] invertedSet]].location != NSNotFound && !rl_getClass(t.UTF8String)) return t;       // a word without quotes that is no class: a string, not a number (that ended SpringBoard on 31 Dec 2026)
    if ([t rangeOfString:@"."].location != NSNotFound) return @(t.doubleValue);
    if (t.length && (isdigit([t characterAtIndex:0]) || [t characterAtIndex:0] == '-')) return @(t.longLongValue);
    return (id)rl_getClass(t.UTF8String);
}
// one message: target, selector, argument tokens -> result object (numbers and structs boxed)
static id send(id target, NSString *selName, NSArray<NSString *> *args) {
    SEL sel = NSSelectorFromString(selName); NSMethodSignature *sig = [target methodSignatureForSelector:sel];
    if (!sig) { rl_log(@"[CMD]   %@ does not respond to %@", short_desc(target), selName); return nil; }
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig]; inv.target = target; inv.selector = sel; NSMutableArray *hold = [NSMutableArray array];
    if (args.count + 2 != sig.numberOfArguments) { rl_log(@"[CMD]   refused: %@ takes %lu argument(s), %lu given", selName, (unsigned long)sig.numberOfArguments - 2, (unsigned long)args.count); return nil; }
    for (NSUInteger i = 0; i < args.count && i + 2 < sig.numberOfArguments; i++) { const char *ty = [sig getArgumentTypeAtIndex:i + 2]; NSString *t = args[i]; while (*ty && strchr("rnNoORV", *ty)) ty++;
        if (*ty == '@' && ty[1] == '?' && ![t isEqualToString:@"nil"]) { rl_log(@"[CMD]   refused: argument %lu of %@ is a block", (unsigned long)i + 1, selName); return nil; }      // (a mistyped multi-part selector once sent an object here: SpringBoard crashed)
        if (*ty == '@' || *ty == '#') { id o = arg_obj(t); if (o) [hold addObject:o]; [inv setArgument:&o atIndex:i + 2]; }
        else if (*ty == ':') { SEL s = NSSelectorFromString([t hasPrefix:@"@"] ? [t substringFromIndex:1] : t); [inv setArgument:&s atIndex:i + 2]; }
        else if (*ty == 'd') { double d = t.doubleValue; [inv setArgument:&d atIndex:i + 2]; }
        else if (*ty == 'f') { float f = t.floatValue; [inv setArgument:&f atIndex:i + 2]; }
        else if (*ty == '{') { double v[8] = {0}; int n = 0; for (NSString *p in [[t stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"{}"]] componentsSeparatedByString:@","]) if (n < 8) v[n++] = p.doubleValue; [inv setArgument:v atIndex:i + 2]; }
        else { long long v = [t hasPrefix:@"$"] ? (long long)(__bridge void *)arg_obj(t) : t.longLongValue; [inv setArgument:&v atIndex:i + 2]; } }
    @try { [inv invoke]; } @catch (id e) { rl_log(@"[CMD]   exception: %@", e); return nil; }
    const char *rt = sig.methodReturnType; while (*rt && strchr("rnNoORV", *rt)) rt++;
    if (*rt == 'v') return nil;
    if (*rt == '@' || *rt == '#') { __unsafe_unretained id o = nil; [inv getReturnValue:&o]; return o; }
    if (*rt == 'd') { double d; [inv getReturnValue:&d]; return @(d); } if (*rt == 'f') { float f; [inv getReturnValue:&f]; return @(f); }
    if (*rt == 'B' || *rt == 'c') { char c; [inv getReturnValue:&c]; return @((int)c); }
    if (*rt == '{') { double v[8] = {0}; if (sig.methodReturnLength <= sizeof v) [inv getReturnValue:v]; int n = (int)(sig.methodReturnLength / 8); NSMutableArray *a = [NSMutableArray array]; for (int i = 0; i < n && i < 8; i++) [a addObject:@(v[i])]; return [NSString stringWithFormat:@"{%@}", [a componentsJoinedByString:@", "]]; }
    if (*rt == ':') { SEL s = NULL; [inv getReturnValue:&s]; return NSStringFromSelector(s); }
    long long v = 0; if (sig.methodReturnLength <= 8) [inv getReturnValue:&v]; if (sig.methodReturnLength == 4) v = (int)v; return @(v);
}
static void cmd_x(NSArray<NSString *> *tok) {
    if (tok.count < 2) return; id cur = arg_obj(tok[1]); NSUInteger i = 2;
    while (i < tok.count) { NSString *sel = tok[i++]; NSUInteger colons = [sel componentsSeparatedByString:@":"].count - 1; NSMutableArray *args = [NSMutableArray array];
        for (NSUInteger k = 0; k < colons && i < tok.count; k++) [args addObject:tok[i++]];
        cur = send(cur, sel, args); if (!cur && i < tok.count) { rl_log(@"[CMD]   nil after %@", sel); return; } }
    if (cur) { keep(cur); rl_log(@"[CMD]   $%lu = %@", (unsigned long)g_vals.count - 1, short_desc(cur)); if ([cur isKindOfClass:NSArray.class] || [cur isKindOfClass:NSSet.class]) { int n = 0; for (id o in cur) { if (n++ >= 40) break; keep(o); rl_log(@"[CMD]     $%lu %@", (unsigned long)g_vals.count - 1, short_desc(o)); } } }
    else rl_log(@"[CMD]   (no result)");
}
extern NSString *rl_NSStringFromClass(Class cls);
static NSString *cls_name(id o) { return o ? rl_NSStringFromClass([o class]) : @"nil"; }       // (the class of a proxy is a class proxy)
static void cmd_views(NSString *cn) {
    for (UIView *v in rl_find_views(cn.UTF8String)) { keep(v); CGRect fr = [v convertRect:v.bounds toView:nil]; NSMutableString *chain = [NSMutableString string]; int depth = 0;
        for (UIView *s = v.superview; s && depth < 14; s = s.superview, depth++) [chain appendFormat:@" < %@", cls_name(s)];
        NSString *text = [v respondsToSelector:@selector(text)] ? [[(UILabel *)v text] stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"] : nil; UIWindow *w = v.window;
        rl_log(@"[CMD]   $%lu %@ in-window {%.0f,%.0f,%.0f,%.0f} hidden %d alpha %.2f%@%@ | window %@ level %.0f hidden %d |%@", (unsigned long)g_vals.count - 1, cls_name(v), fr.origin.x, fr.origin.y, fr.size.width, fr.size.height, (int)v.hidden, v.alpha,
               text ? [NSString stringWithFormat:@" text \"%@\"", text] : @"", [v respondsToSelector:@selector(numberOfLines)] ? [NSString stringWithFormat:@" lines %ld", (long)[(UILabel *)v numberOfLines]] : @"", cls_name(w), w.windowLevel, (int)w.hidden, chain); }
}
static void cmd_scenes(void) {
    id app = [(id)rl_getClass("UIApplication") sharedApplication];
    for (UIScene *sc in [app connectedScenes]) { keep(sc); BOOL ws = [sc isKindOfClass:(Class)rl_getClass("UIWindowScene")]; CGRect b = ws ? [[(UIWindowScene *)sc screen] bounds] : CGRectZero;
        rl_log(@"[CMD]   $%lu scene %@ state %ld screen %.0fx%.0f role %@ : %@", (unsigned long)g_vals.count - 1, cls_name(sc), (long)sc.activationState, b.size.width, b.size.height, sc.session.role, short_desc(sc));
        if (ws) for (UIWindow *w in [(UIWindowScene *)sc windows]) { keep(w); CGRect f = w.frame; rl_log(@"[CMD]       $%lu window %@ level %.0f hidden %d key %d frame {%.0f,%.0f,%.0f,%.0f}", (unsigned long)g_vals.count - 1, cls_name(w), w.windowLevel, (int)w.hidden, (int)w.isKeyWindow, f.origin.x, f.origin.y, f.size.width, f.size.height); } }
}
// ---- runtime of the target: classes, methods, ivars (all through plain C calls) ----
static uint64_t rd64(uint64_t remote) { uint64_t t; uint64_t *l = rl_scratch(8, &t); *l = 0; rl_c("memcpy", 3, t, remote, 8); return *l; }
static BOOL hit(NSString *name, NSString *filter) { if (!filter.length) return YES; for (NSString *f in [filter componentsSeparatedByString:@"|"]) if ([name rangeOfString:f options:NSCaseInsensitiveSearch].location != NSNotFound) return YES; return NO; }
static void cmd_methods(NSString *cn, NSString *filter) {
    uint64_t cls = rl_class(cn.UTF8String); if (!cls) { rl_log(@"[CMD]   no class %@", cn); return; }
    NSMutableString *chain = [NSMutableString string]; for (uint64_t c = cls; c; c = rl_c("class_getSuperclass", 1, c)) [chain appendFormat:@"%@ : ", rl_string(rl_c("class_getName", 1, c))]; rl_log(@"[CMD]   %@", chain);
    for (int meta = 0; meta < 2; meta++) { uint64_t c = meta ? rl_c("object_getClass", 1, cls) : cls, t; uint32_t *cnt = rl_scratch(8, &t); *cnt = 0;
        uint64_t list = rl_c("class_copyMethodList", 2, c, t); uint32_t n = *cnt; int shown = 0;
        for (uint32_t i = 0; list && i < n; i++) { uint64_t m = rd64(list + 8 * i); NSString *name = rl_string(rl_c("sel_getName", 1, rl_c("method_getName", 1, m)));
            if (!hit(name, filter)) continue; if (shown++ > 150) break;
            rl_log(@"[CMD]   %c%@  %@", meta ? '+' : '-', name, rl_string(rl_c("method_getTypeEncoding", 1, m))); }
        if (list) rl_c("free", 1, list); }
}
static void cmd_ivars(NSString *cn, NSString *filter) {
    uint64_t cls = rl_class(cn.UTF8String), t; if (!cls) { rl_log(@"[CMD]   no class %@", cn); return; } uint32_t *cnt = rl_scratch(8, &t); *cnt = 0;
    uint64_t list = rl_c("class_copyIvarList", 2, cls, t); uint32_t n = *cnt;
    for (uint32_t i = 0; list && i < n; i++) { uint64_t v = rd64(list + 8 * i); NSString *name = rl_string(rl_c("ivar_getName", 1, v)); if (!hit(name, filter)) continue;
        rl_log(@"[CMD]   %@  %@  +%lld", name, rl_string(rl_c("ivar_getTypeEncoding", 1, v)), (long long)rl_c("ivar_getOffset", 1, v)); }
    if (list) rl_c("free", 1, list);
}
static void cmd_classes(NSString *filter) {
    uint64_t t; uint32_t *cnt = rl_scratch(8, &t); *cnt = 0; uint64_t list = rl_c("objc_copyClassList", 1, t); uint32_t n = *cnt; int shown = 0;
    for (uint32_t i = 0; list && i < n; i++) { NSString *name = rl_string(rl_c("class_getName", 1, rd64(list + 8 * i))); if (!name || !hit(name, filter)) continue; if (shown++ > 200) break; rl_log(@"[CMD]   %@", name); }
    if (list) rl_c("free", 1, list); rl_log(@"[CMD]   (%u classes looked at)", n);
}
// the subviews of a kept value ($n), to a depth
static void cmd_tree(UIView *v, int depth, int max) {
    CGRect fr = v.frame; NSMutableString *pad = [NSMutableString string]; for (int i = 0; i < depth; i++) [pad appendString:@"  "]; keep(v);
    rl_log(@"[CMD]   %@$%lu %@ {%.0f,%.0f,%.0f,%.0f} hidden %d alpha %.2f", pad, (unsigned long)g_vals.count - 1, cls_name(v), fr.origin.x, fr.origin.y, fr.size.width, fr.size.height, (int)v.hidden, v.alpha);
    if (depth < max) for (UIView *s in v.subviews) cmd_tree(s, depth + 1, max);
}
static NSArray<NSString *> *tokens(NSString *line) {       // split at spaces, keeping "quoted text" and {braces} together
    NSMutableArray *out = [NSMutableArray array]; NSMutableString *cur = [NSMutableString string]; BOOL q = NO; int br = 0;
    for (NSUInteger i = 0; i < line.length; i++) { unichar c = [line characterAtIndex:i];
        if (c == '"') q = !q; if (c == '{') br++; if (c == '}') br--;
        if (c == ' ' && !q && br <= 0) { if (cur.length) { [out addObject:[cur copy]]; [cur setString:@""]; } } else [cur appendFormat:@"%C", c]; }
    if (cur.length) [out addObject:[cur copy]]; return out;
}
void rl_cmd_loop(void) {
    g_vals = [NSMutableArray array]; NSString *path = [Docs() stringByAppendingPathComponent:@"rl_cmd.txt"]; [NSFileManager.defaultManager removeItemAtPath:path error:nil]; rl_log(@"[CMD] ready");
    for (;;) { usleep(300000); NSString *all = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]; if (!all.length) continue; [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        for (NSString *raw in [all componentsSeparatedByString:@"\n"]) { NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]; if (!line.length) continue;
            @autoreleasepool { rl_log(@"[CMD] > %@", line); NSArray<NSString *> *t = tokens(line);
                @try {
                    if ([t[0] isEqualToString:@"shot"] && t.count > 1) rl_screenshot([Docs() stringByAppendingPathComponent:[t[1] stringByAppendingString:@".png"]]);
                    else if ([t[0] isEqualToString:@"shots"] && t.count > 2) rl_screenshot_screen(t[1].intValue, [Docs() stringByAppendingPathComponent:[t[2] stringByAppendingString:@".png"]]);
                    else if ([t[0] isEqualToString:@"shotd"] && t.count > 4) rl_screenshot_display(t[1], t[2].intValue, t[3].intValue, [Docs() stringByAppendingPathComponent:[t[4] stringByAppendingString:@".png"]]);
                    else if ([t[0] isEqualToString:@"views"] && t.count > 1) cmd_views(t[1]);
                    else if ([t[0] isEqualToString:@"scenes"]) cmd_scenes();
                    else if ([t[0] isEqualToString:@"clean"]) { extern NSString *clean_old_models(void); rl_log(@"[CMD]   %@", clean_old_models() ?: @"started"); }
                    else if ([t[0] isEqualToString:@"swipe"] && t.count > 4) {
                        double x = t[1].doubleValue, y = t[2].doubleValue, u = t[3].doubleValue, v = t[4].doubleValue; int n = t.count > 5 ? t[5].intValue : 14; finger(x, y, 0);
                        for (int i = 1; i <= n; i++) { usleep(16000); finger(x + (u - x) * i / n, y + (v - y) * i / n, 1); } finger(u, v, 2); }
                    else if ([t[0] isEqualToString:@"tap"] && t.count > 2) { finger(t[1].doubleValue, t[2].doubleValue, 0); usleep(70000); finger(t[1].doubleValue, t[2].doubleValue, 2); }
                    else if ([t[0] isEqualToString:@"panel"] && t.count > 1) g_panel = strtoull(t[1].UTF8String, NULL, 0);
                    else if ([t[0] isEqualToString:@"promise"] && t.count > 1) {       // copies an image that is only handed over after so many seconds
                        double sec = t[1].doubleValue; dispatch_async(dispatch_get_main_queue(), ^{
                            NSItemProvider *p = [NSItemProvider new]; [p registerDataRepresentationForTypeIdentifier:@"public.png" visibility:NSItemProviderRepresentationVisibilityAll loadHandler:^NSProgress *(void (^done)(NSData *, NSError *)) {
                                rl_log(@"[CMD]   the image is asked for"); dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)), dispatch_get_global_queue(0, 0), ^{ rl_log(@"[CMD]   the image is handed over"); done([[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(200, 200)] PNGDataWithActions:^(UIGraphicsImageRendererContext *c) { [UIColor.systemPinkColor setFill]; [c fillRect:CGRectMake(0, 0, 200, 200)]; }], nil); }); return nil; }];
                            UIPasteboard.generalPasteboard.itemProviders = @[p]; }); }
                    else if ([t[0] isEqualToString:@"wait"] && t.count > 1) usleep((useconds_t)(t[1].doubleValue * 1e6));
                    else if ([t[0] isEqualToString:@"home"]) dispatch_async(dispatch_get_main_queue(), ^{ [UIApplication.sharedApplication performSelector:NSSelectorFromString(@"suspend")]; });       // this app to the background
                    else if ([t[0] isEqualToString:@"hooks"]) rl_log(@"[CMD]   %@", rl_hook_stats());       // calls and time per hook
                    else if ([t[0] isEqualToString:@"x"]) cmd_x(t);
                    else if ([t[0] isEqualToString:@"pref"] && t.count > 3) { extern void prefs_set(NSString *, NSString *, id); extern id prefs_get(NSString *, NSString *);       // a tweak's setting, as the "Tweaks" tab would set it
                        NSString *v = [t[3] hasPrefix:@"\""] ? [t[3] substringWithRange:NSMakeRange(1, t[3].length - 2)] : t[3]; id value = [v isEqualToString:@"default"] ? nil : [v isEqualToString:@"YES"] ? (id)@YES : [v isEqualToString:@"NO"] ? (id)@NO : ((isdigit([v characterAtIndex:0]) || [v characterAtIndex:0] == '-') ? (id)@(v.doubleValue) : (id)v);
                        prefs_set(t[1], t[2], value); rl_log(@"[CMD]   %@.%@ = %@", t[1], t[2], prefs_get(t[1], t[2])); }
                    else if ([t[0] isEqualToString:@"js"] && line.length > 3) { extern NSString *script_eval(NSString *); rl_log(@"[CMD]   %@", script_eval([line substringFromIndex:3])); }      // a line of JavaScript, as a script tweak would run it
                    else if ([t[0] isEqualToString:@"enter"] && t.count > 1) app_inject(t[1], nil);       // tweaks into an app, as the "Apps" tab does it
                    else if ([t[0] isEqualToString:@"apps"]) for (TargetApp *a in app_list()) rl_log(@"[CMD]   %@ %@ (%@)", a.bundle, a.name, a.executable);
                    else if ([t[0] isEqualToString:@"app"] && line.length > 4) rl_log(@"[CMD]   %@", app_eval([line substringFromIndex:4]));       // a line of JavaScript in the app entered last
                    else if ([t[0] isEqualToString:@"apphooks"]) rl_log(@"[CMD]   %@", app_hook_stats());
                    else if ([t[0] isEqualToString:@"tweak"] && t.count > 2) { BOOL on = [t[2] isEqualToString:@"on"];      // a source tweak's switch
                        rl_tweak_set(t[1], on); tweak_script_set_active(t[1], on); }
                    else if ([t[0] isEqualToString:@"uninstall"] && t.count > 1) { extern void sources_uninstall(NSString *); sources_uninstall(t[1]); }
                    else if ([t[0] isEqualToString:@"install"] && t.count > 1) { NSDictionary *p = sources_available_package(t[1]); if (!p) rl_log(@"[CMD]   no source has %@", t[1]);
                        else sources_install(p, ^(NSString *error) { rl_log(@"[CMD]   install: %@", error ?: @"ok"); }); }
                    else if ([t[0] isEqualToString:@"methods"] && t.count > 1) cmd_methods(t[1], t.count > 2 ? t[2] : nil);
                    else if ([t[0] isEqualToString:@"ivars"] && t.count > 1) cmd_ivars(t[1], t.count > 2 ? t[2] : nil);
                    else if ([t[0] isEqualToString:@"classes"] && t.count > 1) cmd_classes(t[1]);
                    else if ([t[0] isEqualToString:@"tree"] && t.count > 1) { id v = arg_obj(t[1]); if (v) cmd_tree(v, 0, t.count > 2 ? t[2].intValue : 3); }
                    else rl_log(@"[CMD]   unknown command");
                } @catch (id e) { rl_log(@"[CMD]   exception: %@", e); } } }
        rl_log(@"[CMD] done"); }
}
