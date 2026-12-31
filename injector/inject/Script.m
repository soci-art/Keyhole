//  Script.m - see Script.h.
//
//  What a script sees (prelude below):
//    cls("SBFooView")                      a class of SpringBoard (null if it does not exist)
//    obj.setAlpha_(0.5)   obj.call("setAlpha:", 0.5)      a message; "_" stands for ":" (as many as there are arguments)
//    hook("SBFooView", "layoutSubviews", (self, orig, ...args) => { orig(); ... })     "+" before the class name: class method
//    views("SBFooView")                    the views of that class in SpringBoard's windows
//    after(seconds, fn)   every(seconds, fn)              timers (every returns a function that stops it)
//    pref("key")   onPrefs(fn)             the tweak's settings (package.json "prefs")
//    onSwitch(on => ...)                   the tweak's switch in the Tweaks tab went on or off
//    whenGone(obj, "setHidden:", 0)        a message SpringBoard sends itself when this app is gone
//    log(...)                              the app's log
//    device                                { model, system, width, height, scale, duo }
//  Values: objects of SpringBoard are wrapped; strings, numbers, arrays and dictionaries are copied; a struct is a flat
//  array of its numbers (a CGRect is [x, y, width, height]).
#import "Script.h"
#import "Bridge.h"
#import "Inject.h"
#import "Prefs.h"
#import "Sources.h"
#import <UIKit/UIKit.h>
#import <JavaScriptCore/JavaScriptCore.h>
extern id rl_object_for_pointer(const void *remote);       // TweakRT.m
#include <objc/runtime.h>
#include <sys/utsname.h>

Class rl_object_getClass(id obj);                       // TweakRT.m
Method rl_class_getInstanceMethod(Class cls, SEL sel);
void rl_when_app_gone(id target, SEL selector, NSUInteger argument);

// An object handed to JavaScript. JavaScriptCore asks an object what it is (isKindOfClass: ...) before it wraps it;
// for a proxy every such question would be a call into SpringBoard. The box is an ordinary local object.
@interface JSBox : NSObject
@property (nonatomic, strong) id obj;
@end
@implementation JSBox
@end

@interface ScriptTweak : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, strong) JSContext *context;
@property (nonatomic) BOOL active;
@property (nonatomic, strong) NSMutableArray *fixed;     // methods answered by a constant (always())
@property (nonatomic, strong) NSMutableArray *keep;      // hook records
@property (nonatomic, strong) NSMutableArray<JSValue *> *switches;      // onSwitch handlers
@end
@implementation ScriptTweak
@end

static JSVirtualMachine *gVM; static NSMutableDictionary<NSString *, ScriptTweak *> *gTweaks;
static void once(void) { static dispatch_once_t t; dispatch_once(&t, ^{ gVM = [JSVirtualMachine new]; gTweaks = [NSMutableDictionary dictionary]; }); }
static void fail(JSContext *c, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
static void fail(JSContext *c, NSString *format, ...) {
    va_list ap; va_start(ap, format); NSString *m = [[NSString alloc] initWithFormat:format arguments:ap]; va_end(ap);
    c.exception = [JSValue valueWithNewErrorFromMessage:m inContext:c];
}

// ---------------- values ----------------
static const char *skip_qualifiers(const char *t) { while (*t && strchr("rnNoORV", *t)) t++; return t; }
// The numbers of a struct encoding, in order: type character and offset of each.
typedef struct { char type; size_t offset; } field_t;
static const char *flatten(const char *t, size_t base, field_t *out, int *n, int max, size_t *size, size_t *align) {
    t = skip_qualifiers(t);
    if (*t == '{') {
        const char *p = t + 1; while (*p && *p != '=' && *p != '}') p++;
        if (*p != '=') return NULL; p++;
        size_t off = 0, al = 1;
        while (*p && *p != '}') {
            if (*p == '"') { p++; while (*p && *p != '"') p++; if (*p) p++; continue; }       // a field name of an extended encoding
            size_t fs = 0, fa = 1; NSUInteger s2 = 0, a2 = 0; @try { NSGetSizeAndAlignment(p, &s2, &a2); } @catch (id e) { return NULL; }
            fa = a2 ?: 1; off = (off + fa - 1) / fa * fa;
            const char *next = flatten(p, base + off, out, n, max, &fs, &fa); if (!next) return NULL;
            off += s2; if (a2 > al) al = a2; p = next;
        }
        if (*p != '}') return NULL;
        if (size) *size = (off + al - 1) / al * al; if (align) *align = al; return p + 1;
    }
    if (!strchr("cislqCISLQBfd", *t) || *n >= max) return NULL;
    NSUInteger s = 0, a = 0; NSGetSizeAndAlignment(t, &s, &a);
    out[(*n)++] = (field_t){ *t, base }; if (size) *size = s; if (align) *align = a; return t + 1;
}
static double num_get(char type, const void *p) {
    switch (type) {
        case 'c': return *(const int8_t *)p; case 'i': return *(const int32_t *)p; case 's': return *(const int16_t *)p; case 'l': return *(const int32_t *)p;
        case 'q': return (double)*(const int64_t *)p; case 'C': return *(const uint8_t *)p; case 'I': return *(const uint32_t *)p; case 'S': return *(const uint16_t *)p;
        case 'L': return *(const uint32_t *)p; case 'Q': return (double)*(const uint64_t *)p; case 'B': return *(const uint8_t *)p != 0; case 'f': return *(const float *)p; case 'd': return *(const double *)p;
    }
    return 0;
}
static void num_set(char type, void *p, double v) {
    switch (type) {
        case 'c': *(int8_t *)p = (int8_t)v; break; case 'i': case 'l': *(int32_t *)p = (int32_t)v; break; case 's': *(int16_t *)p = (int16_t)v; break;
        case 'q': *(int64_t *)p = (int64_t)v; break; case 'C': *(uint8_t *)p = (uint8_t)v; break; case 'I': case 'L': *(uint32_t *)p = (uint32_t)v; break;
        case 'S': *(uint16_t *)p = (uint16_t)v; break; case 'Q': *(uint64_t *)p = (uint64_t)v; break; case 'B': *(uint8_t *)p = v != 0; break;
        case 'f': *(float *)p = (float)v; break; case 'd': *(double *)p = v; break;
    }
}

// A pointer that is no object (CGColor, CGPath, ...). As a JavaScript number it would be rounded: iPhones with memory
// tagging have a tag in the top bits, which is more than the 53 bits a double keeps, and SpringBoard then crashed on a
// slightly wrong address. So such a value goes through the script as an opaque object.
@interface JSPtr : NSObject
@property (nonatomic) uintptr_t p;
@end
@implementation JSPtr
- (NSString *)description { return [NSString stringWithFormat:@"0x%lx", (unsigned long)_p]; }
@end
static JSValue *ptr_to_js(uintptr_t p, JSContext *c) {
    if (p < (1ull << 53)) return [JSValue valueWithDouble:(double)p inContext:c];
    JSPtr *o = [JSPtr new]; o.p = p; return [JSValue valueWithObject:o inContext:c];
}
static JSPtr *js_to_ptr(JSValue *v) { if (!v || !v.isObject || v.isNull || v.isArray) return nil; id o = v.toObject; return [o isKindOfClass:JSPtr.class] ? o : nil; }

static JSValue *obj_to_js(id o, JSContext *c) {
    if (!o || o == NSNull.null) return [JSValue valueWithNullInContext:c];
    if (!rl_as_proxy(o) && !object_isClass(o)) {
        if ([o isKindOfClass:NSString.class]) return [JSValue valueWithObject:[o copy] inContext:c];
        if ([o isKindOfClass:NSNumber.class]) return CFGetTypeID((__bridge CFTypeRef)o) == CFBooleanGetTypeID() ? [JSValue valueWithBool:[o boolValue] inContext:c] : [JSValue valueWithDouble:[o doubleValue] inContext:c];
        if ([o isKindOfClass:NSArray.class]) { JSValue *a = [JSValue valueWithNewArrayInContext:c]; NSUInteger i = 0; for (id e in (NSArray *)o) a[i++] = obj_to_js(e, c); return a; }
        if ([o isKindOfClass:NSDictionary.class]) { JSValue *d = [JSValue valueWithNewObjectInContext:c]; for (id k in (NSDictionary *)o) d[[k description]] = obj_to_js(((NSDictionary *)o)[k], c); return d; }
    }
    JSBox *box = [JSBox new]; box.obj = o;
    return [c[@"__wrap"] callWithArguments:@[[JSValue valueWithObject:box inContext:c]]];
}
static id js_to_obj(JSValue *v) {
    if (!v || v.isNull || v.isUndefined) return nil;
    if (v.isString) return v.toString;
    if (v.isBoolean) return @(v.toBool);
    if (v.isNumber) return v.toNumber;
    if (v.isArray) { NSMutableArray *a = [NSMutableArray array]; NSUInteger n = [v[@"length"] toUInt32]; for (NSUInteger i = 0; i < n; i++) [a addObject:js_to_obj(v[i]) ?: NSNull.null]; return a; }
    if (v.isObject) {
        JSPtr *ptr = js_to_ptr(v); if (ptr) return rl_object_for_pointer((const void *)ptr.p);
        JSValue *h = v[@"__h"];
        if (h && !h.isUndefined) { id box = h.toObject; return [box isKindOfClass:JSBox.class] ? ((JSBox *)box).obj : nil; }
        id box = v.toObject; if ([box isKindOfClass:JSBox.class]) return ((JSBox *)box).obj;
        if ([box isKindOfClass:NSDictionary.class]) { NSMutableDictionary *d = [NSMutableDictionary dictionary]; for (NSString *k in [v.context[@"Object"] invokeMethod:@"keys" withArguments:@[v]].toArray) d[k] = js_to_obj(v[k]) ?: NSNull.null; return d; }
    }
    return nil;
}

// One value of Objective-C type `type` at `buf` -> JavaScript.
static JSValue *to_js(const char *type, const void *buf, JSContext *c, int family) {
    type = skip_qualifiers(type);
    switch (*type) {
        case 'v': return [JSValue valueWithUndefinedInContext:c];
        case '@': case '#': { void *raw = *(void *const *)buf; id o = family ? (__bridge_transfer id)raw : (__bridge id)raw; return obj_to_js(o, c); }
        case ':': { SEL s = *(SEL const *)buf; return s ? [JSValue valueWithObject:@(sel_getName(s)) inContext:c] : [JSValue valueWithNullInContext:c]; }
        case '*': { const char *s = *(const char *const *)buf; return s ? [JSValue valueWithObject:@(s) inContext:c] : [JSValue valueWithNullInContext:c]; }
        case '^': case '?': return ptr_to_js(*(const uintptr_t *)buf, c);
        case 'B': return [JSValue valueWithBool:*(const uint8_t *)buf != 0 inContext:c];
        case '{': { field_t f[32]; int n = 0; if (!flatten(type, 0, f, &n, 32, NULL, NULL)) return [JSValue valueWithNullInContext:c];
            JSValue *a = [JSValue valueWithNewArrayInContext:c]; for (int i = 0; i < n; i++) a[i] = @(num_get(f[i].type, (const uint8_t *)buf + f[i].offset)); return a; }
        default: return strchr("cislqCISLQfd", *type) ? [JSValue valueWithDouble:num_get(*type, buf) inContext:c] : [JSValue valueWithNullInContext:c];
    }
}
// JavaScript -> one value of type `type` at `buf` (zeroed by the caller). Objects made on the way go to `keep`.
static BOOL from_js(JSValue *v, const char *type, void *buf, NSMutableArray *keep) {
    type = skip_qualifiers(type);
    switch (*type) {
        case 'v': return YES;
        case '@': { if (type[1] == '?' && v.isObject && !v.isNull) return NO;        // a block
            id o = js_to_obj(v); if (o) [keep addObject:o]; *(void **)buf = (__bridge void *)o; return YES; }
        case '#': { id o = v.isString ? (id)rl_getClass(v.toString.UTF8String) : js_to_obj(v); *(void **)buf = (__bridge void *)o; return YES; }
        case ':': { *(SEL *)buf = v.isString ? sel_registerName(v.toString.UTF8String) : NULL; return YES; }
        case '*': { NSString *s = v.isNull || v.isUndefined ? nil : v.toString; if (s) [keep addObject:s]; *(const char **)buf = s.UTF8String; return YES; }
        case '^': case '?': { JSPtr *ptr = js_to_ptr(v); *(uintptr_t *)buf = ptr ? ptr.p : v.isNumber ? (uintptr_t)v.toDouble : 0; return YES; }
        case '{': { field_t f[32]; int n = 0; if (!flatten(type, 0, f, &n, 32, NULL, NULL) || !v.isArray) return NO;
            for (int i = 0; i < n; i++) num_set(f[i].type, (uint8_t *)buf + f[i].offset, [v[i] toDouble]); return YES; }
        default: if (!strchr("cislqCISLQBfd", *type)) return NO;
            num_set(*type, buf, v.isBoolean ? v.toBool : v.toDouble); return YES;
    }
}

// ---------------- messages ----------------
// The selector a script means by `name` with `n` arguments. A name with ":" is taken as it is. Else "_" stands for
// ":" - but names have underscores of their own (sbh_removeGlass, _setFoo:), so exactly n of them become colons: the
// last one, and n - 1 of the others (not the leading ones), in the first combination the object has a method for.
static BOOL has_method(id obj, NSString *name) { return [obj respondsToSelector:sel_registerName(name.UTF8String)]; }
static NSString *pick(id obj, NSMutableString *work, NSArray<NSNumber *> *inner, NSUInteger from, NSUInteger left) {
    if (!left) return has_method(obj, work) ? [work copy] : nil;
    for (NSUInteger i = from; i + left <= inner.count; i++) {
        NSRange r = NSMakeRange(inner[i].unsignedIntegerValue, 1); [work replaceCharactersInRange:r withString:@":"];
        NSString *hit = pick(obj, work, inner, i + 1, left - 1); if (hit) return hit;
        [work replaceCharactersInRange:r withString:@"_"];
    }
    return nil;
}
static NSString *selector_for(id obj, NSString *name, NSUInteger n) {
    if ([name containsString:@":"] || ![name containsString:@"_"]) return name;
    if (!n) return name;
    if (![name hasSuffix:@"_"]) return name;
    NSMutableString *work = [name mutableCopy]; [work replaceCharactersInRange:NSMakeRange(work.length - 1, 1) withString:@":"];
    NSMutableArray *inner = [NSMutableArray array]; NSUInteger lead = 0; while (lead < name.length && [name characterAtIndex:lead] == '_') lead++;
    for (NSUInteger i = lead; i + 1 < name.length; i++) if ([name characterAtIndex:i] == '_') [inner addObject:@(i)];
    if (inner.count < n - 1) return work;
    return pick(obj, work, inner, 0, n - 1) ?: work;
}
static JSValue *send(JSContext *c, JSValue *target, NSString *name, JSValue *args) {
    id obj = js_to_obj(target); if (!obj) return [JSValue valueWithNullInContext:c];
    NSUInteger given = args.isArray ? [args[@"length"] toUInt32] : 0; name = selector_for(obj, name, given);
    SEL sel = sel_registerName(name.UTF8String); NSMethodSignature *sig = nil;
    @try { sig = [obj methodSignatureForSelector:sel]; } @catch (id e) {}
    if (!sig) { fail(c, @"no method %@", name); return nil; }
    NSUInteger n = sig.numberOfArguments - 2;
    if (given != n) { fail(c, @"%@ takes %lu argument(s), %lu given", name, (unsigned long)n, (unsigned long)given); return nil; }
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig]; inv.selector = sel; NSMutableArray *keep = [NSMutableArray array];
    for (NSUInteger i = 0; i < n; i++) {
        const char *t = [sig getArgumentTypeAtIndex:i + 2]; NSUInteger size = 0; NSGetSizeAndAlignment(t, &size, NULL);
        NSMutableData *b = [NSMutableData dataWithLength:MAX(size, 16)];
        if (!from_js(args[i], t, b.mutableBytes, keep)) { fail(c, @"%@: argument %lu (type %s) cannot be given from a script", name, (unsigned long)i + 1, t); return nil; }
        [inv setArgument:b.mutableBytes atIndex:i + 2];
    }
    int family = rl_sel_family(name.UTF8String);
    if (family == 2) CFRetain((__bridge CFTypeRef)obj);                 // init consumes its receiver
    @try { [inv invokeWithTarget:obj]; } @catch (id e) { fail(c, @"%@: %@", name, e); return nil; }
    const char *rt = skip_qualifiers(sig.methodReturnType); if (*rt == 'v') return [JSValue valueWithUndefinedInContext:c];
    NSMutableData *r = [NSMutableData dataWithLength:MAX(sig.methodReturnLength, 16)]; [inv getReturnValue:r.mutableBytes];
    return to_js(rt, r.bytes, c, *rt == '@' ? family : 0);
}

// ---------------- hooks ----------------
@interface ScriptHook : NSObject
@property (nonatomic, weak) ScriptTweak *tweak;
@property (nonatomic, strong) JSValue *fn;
@property (nonatomic, copy) NSString *name;
@end
@implementation ScriptHook
@end

// One argument between the registers of a call (Bridge.h, rl_layout) and a value of its type. An NSInvocation
// cannot carry the registers: its frame is signed, and bytes copied into it make it "corrupt".
static void arg_get(const rl_slot *s, const uint8_t *frame, uint8_t *value) {
    if (s->kind == RL_INT) memcpy(value, &RL_X(frame, s->reg), 8 * (size_t)MAX(1, s->n));
    else if (s->kind == RL_FP) for (int k = 0; k < s->n; k++) memcpy(value + k * s->elem, RL_Q(frame, s->reg + k), s->elem);
    else if (s->kind == RL_INDIRECT && RL_X(frame, s->reg)) memcpy(value, (const void *)RL_X(frame, s->reg), s->size);
}
static void arg_set(const rl_slot *s, uint8_t *frame, const uint8_t *value, NSMutableArray *keep) {
    if (s->kind == RL_INT) memcpy(&RL_X(frame, s->reg), value, 8 * (size_t)MAX(1, s->n));
    else if (s->kind == RL_FP) for (int k = 0; k < s->n; k++) { memset(RL_Q(frame, s->reg + k), 0, 16); memcpy(RL_Q(frame, s->reg + k), value + k * s->elem, s->elem); }
    else if (s->kind == RL_INDIRECT) { NSData *copy = [NSData dataWithBytes:value length:s->size]; [keep addObject:copy]; RL_X(frame, s->reg) = (uint64_t)copy.bytes; }
}
// the result registers of a call, as one value of the return type
static void ret_value(const rl_layout *L, const uint8_t *ret, const void *stret, uint8_t *out) {
    if (L->ret.kind == RL_INT) memcpy(out, ret, 16);
    else if (L->ret.kind == RL_FP) for (int k = 0; k < L->ret.n; k++) memcpy(out + k * L->ret.elem, RL_Q(ret, k), L->ret.elem);
    else if (L->ret.kind == RL_INDIRECT && stret) memcpy(out, stret, L->ret.size);
}
static void js_hook(void *vctx, const char *types, int token, uint8_t *frame, uint8_t *ret) {
    ScriptHook *hk = (__bridge ScriptHook *)vctx; ScriptTweak *tw = hk.tweak; const rl_layout *L = rl_layout_for(types);
    NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:types];
    if (!tw.active || !L || !L->ok || (int)sig.numberOfArguments != L->nargs) { rl_hook_orig(token, frame, ret); return; }
    JSContext *c = tw.context; int family = rl_sel_family(hk.name.UTF8String);
    NSMutableArray *args = [NSMutableArray array]; NSMutableArray *keep = [NSMutableArray array];
    [args addObject:obj_to_js((__bridge id)(void *)RL_X(frame, 0), c)];
    __block BOOL called = NO; NSMutableData *lastData = [NSMutableData dataWithLength:RL_FRAME]; uint8_t *last = lastData.mutableBytes; NSMutableData *lastStret = L->ret.kind == RL_INDIRECT ? [NSMutableData dataWithLength:L->ret.size] : nil;
    const char *rt = skip_qualifiers(sig.methodReturnType);
    JSValue *orig = [JSValue valueWithObject:^JSValue *(void) {
        NSArray<JSValue *> *given = [JSContext currentArguments]; JSContext *cc = [JSContext currentContext];
        uint8_t f2[RL_FRAME]; memcpy(f2, frame, RL_FRAME);
        for (NSUInteger i = 0; i < given.count && i + 2 < sig.numberOfArguments; i++) {
            const char *t = [sig getArgumentTypeAtIndex:i + 2]; uint8_t value[256] = {0};
            if (L->arg[i + 2].size > sizeof value || !from_js(given[i], t, value, keep)) { fail(cc, @"orig: argument %lu (type %s) cannot be given from a script", (unsigned long)i + 1, t); return nil; }
            arg_set(&L->arg[i + 2], f2, value, keep);
        }
        if (lastStret) RL_X(f2, 8) = (uint64_t)lastStret.mutableBytes;
        [lastData self];                    // (the block keeps the buffer `last` points into)
        rl_hook_orig(token, f2, last); called = YES;
        uint8_t value[256] = {0}; ret_value(L, last, lastStret.bytes, value);
        return *rt == 'v' ? [JSValue valueWithUndefinedInContext:cc] : to_js(rt, value, cc, 0);
    } inContext:c];
    [args addObject:orig];
    for (NSUInteger i = 2; i < sig.numberOfArguments; i++) {
        const char *t = [sig getArgumentTypeAtIndex:i]; uint8_t value[256] = {0};
        if (L->arg[i].size <= sizeof value) arg_get(&L->arg[i], frame, value);
        [args addObject:to_js(t, value, c, 0)];
    }
    JSValue *result = [hk.fn callWithArguments:args];
    if (c.exception) { rl_log(@"[JS %@] %@: %@", tw.identifier, hk.name, c.exception); c.exception = nil; result = nil; }
    // No value from the script (it failed, or it forgot `return orig()`): what the original gave, calling it if needed.
    if (*rt != 'v' && (!result || result.isUndefined)) {
        if (!called) rl_hook_orig(token, frame, last), called = YES;
        memcpy(ret, last, RL_FRAME); if (lastStret && RL_X(frame, 8)) memcpy((void *)RL_X(frame, 8), lastStret.bytes, L->ret.size);
        return;
    }
    if (*rt == 'v') { if (!result && !called) rl_hook_orig(token, frame, ret); return; }
    uint8_t value[256] = {0};
    if (!from_js(result, rt, value, keep)) { rl_log(@"[JS %@] %@: the returned value does not fit the type %s", tw.identifier, hk.name, rt); if (!called) rl_hook_orig(token, frame, last); memcpy(ret, last, RL_FRAME); return; }
    if (L->ret.kind == RL_INT) { memcpy(ret, value, 16);
        if (*rt == '@') { id o = (__bridge id)*(void **)value; if (o) { CFAutorelease(CFBridgingRetain(o)); if (family) CFRetain((__bridge CFTypeRef)o); } } }
    else if (L->ret.kind == RL_FP) for (int k = 0; k < L->ret.n; k++) memcpy(RL_Q(ret, k), value + k * L->ret.elem, L->ret.elem);
    else if (L->ret.kind == RL_INDIRECT && RL_X(frame, 8)) memcpy((void *)RL_X(frame, 8), value, L->ret.size);
}

// ---------------- a tweak's context ----------------
static NSString *const kPrelude = @""
"function __wrap(h) {"
"  return new Proxy({ __h: h }, { get(t, k) {"
"    if (k === '__h') return h;"
"    if (k === 'call') return (s, ...a) => __send(h, s, a);"
"    if (k === 'toString' || k === Symbol.toPrimitive) return () => String(__send(h, 'description', []));"
"    if (typeof k !== 'string' || k === 'then' || k === 'toJSON') return undefined;"
"    return (...a) => __send(h, k, a);"
"  } });"
"}"
"function cls(name) { return __cls(name); }"
"function hook(c, sel, fn) { return __hook(String(c), String(sel), fn); }"
"function always(c, sel, v) { return __always(String(c), String(sel), v ? 1 : 0); }"
"function filter(c, sel, n, format) { return __filter(String(c), String(sel), Number(n), String(format)); }"
"function views(name) { return __views(String(name)); }"
"function after(seconds, fn) { __after(seconds, fn, false); }"
"function every(seconds, fn) { return __after(seconds, fn, true); }"
"function pref(key) { return __pref(String(key)); }"
"function onPrefs(fn) { __onPrefs(fn); }"
"function onSwitch(fn) { __onSwitch(fn); }"
"function whenGone(obj, sel, arg) { __gone(obj, String(sel), arg || 0); }"
"function log(...a) { __log(a.map(x => typeof x === 'string' ? x : (x && x.__h ? String(x) : JSON.stringify(x))).join(' ')); }";

static void run_guarded(ScriptTweak *tw, NSString *what, void (^block)(void)) {
    @autoreleasepool { @try { block(); } @catch (id e) { rl_log(@"[JS %@] %@: %@", tw.identifier, what, e); }
        if (tw.context.exception) { rl_log(@"[JS %@] %@: %@", tw.identifier, what, tw.context.exception); tw.context.exception = nil; } }
}

// ---------------- always(): a method replaced by a constant ----------------
// The method's implementation becomes a function the target already has that returns 0 or 1. No code of this app takes
// part in the call: it works on every thread, costs nothing, and stays when this app goes away.
@interface ScriptFixed : NSObject { @public uint64_t cls, sel, types, orig, imp; BOOL wanted, on, filter; int token; }
@end
@implementation ScriptFixed
@end
static uint64_t constant_function(int one) {
    Class c = one ? object_getClass(NSData.class) : NSObject.class; SEL s = one ? @selector(supportsSecureCoding) : @selector(isProxy);
    const uint32_t *f = (const uint32_t *)((uint64_t)class_getMethodImplementation(c, s) & 0x7fffffffffull);
    if (*f == 0xd503245f) f++;                                   // bti c
    return f[0] == (one ? 0x52800020u : 0x52800000u) && f[1] == 0xd65f03c0u ? g_pump_sign(inj_there((uint64_t)f)) : 0;       // mov w0, #n ; ret
}
static void fixed_apply(ScriptTweak *tw, ScriptFixed *f) {
    BOOL on = tw.active && f->wanted; if (on == f->on || !g_rl_ready) return; if (f->filter) { rl_filter_set(f->token, on); f->on = on; return; }
    rl_c("class_replaceMethod", 4, f->cls, f->sel, on ? f->imp : f->orig, f->types); f->on = on;
}
static ScriptFixed *fixed_make(ScriptTweak *tw, NSString *cname, NSString *sname, int one) {
    BOOL meta = [cname hasPrefix:@"+"]; if (meta || [cname hasPrefix:@"-"]) cname = [cname substringFromIndex:1];
    uint64_t c = rl_class(cname.UTF8String), s = rl_sel(sname.UTF8String); if (c && meta) c = rl_c("object_getClass", 1, c);
    uint64_t m = c ? rl_c("class_getInstanceMethod", 2, c, s) : 0; if (!m) { rl_log(@"[JS %@] always: %c[%@ %@] does not exist", tw.identifier, meta ? '+' : '-', cname, sname); return nil; }
    ScriptFixed *f = [ScriptFixed new]; f->cls = c; f->sel = s; f->types = rl_c("method_getTypeEncoding", 1, m); f->orig = rl_c("method_getImplementation", 1, m); f->imp = constant_function(one); f->wanted = YES;
    NSString *t = rl_string(f->types); unichar r = t.length ? [t characterAtIndex:0] : 0;
    if (!f->orig || !f->imp || !r || !strchr(one ? "Bc" : "vBcCsSiIlLqQ@#*^", r)) { rl_log(@"[JS %@] always: %@ returns \"%@\", which %d does not fit", tw.identifier, sname, t, one); return nil; }
    [tw.fixed addObject:f]; fixed_apply(tw, f); return f;
}

static ScriptTweak *make_tweak(NSString *identifier) {
    once(); ScriptTweak *tw = [ScriptTweak new]; tw.identifier = identifier; tw.active = YES; tw.keep = [NSMutableArray array]; tw.switches = [NSMutableArray array]; tw.fixed = [NSMutableArray array];
    JSContext *c = [[JSContext alloc] initWithVirtualMachine:gVM]; tw.context = c; c.name = identifier; __weak ScriptTweak *weak = tw;
    c.exceptionHandler = ^(JSContext *cc, JSValue *e) { cc.exception = e; };
    c[@"__log"] = ^(NSString *line) { rl_log(@"[JS %@] %@", identifier, line); };
    c[@"__send"] = ^JSValue *(JSValue *target, NSString *name, JSValue *args) { return send([JSContext currentContext], target, name, args); };
    c[@"__cls"] = ^JSValue *(NSString *name) { JSContext *cc = [JSContext currentContext]; Class k = rl_getClass(name.UTF8String);
        if (!k) return [JSValue valueWithNullInContext:cc];
        RLProxy *p = rl_as_proxy((id)k); if (p && !p.remote) return [JSValue valueWithNullInContext:cc];
        return obj_to_js((id)k, cc); };
    c[@"__hook"] = ^BOOL(NSString *cname, NSString *sname, JSValue *fn) {
        JSContext *cc = [JSContext currentContext]; ScriptTweak *t = weak; if (!t || !fn.isObject) return NO;
        BOOL meta = [cname hasPrefix:@"+"]; if (meta || [cname hasPrefix:@"-"]) cname = [cname substringFromIndex:1];
        Class k = rl_getClass(cname.UTF8String); RLProxy *p = rl_as_proxy((id)k);
        if (!k || !p || !p.remote) { rl_log(@"[JS %@] hook: SpringBoard has no class %@", identifier, cname); return NO; }
        Class target = meta ? rl_object_getClass((id)k) : k; SEL sel = sel_registerName(sname.UTF8String);
        if (!target || !rl_class_getInstanceMethod(target, sel)) { rl_log(@"[JS %@] hook: %c[%@ %@] does not exist", identifier, meta ? '+' : '-', cname, sname); return NO; }
        ScriptHook *hk = [ScriptHook new]; hk.tweak = t; hk.fn = fn; hk.name = sname; [t.keep addObject:hk];
        int token = rl_hook_generic(target, sel, js_hook, (__bridge void *)hk);
        if (token < 0) { rl_log(@"[JS %@] hook: %c[%@ %@] could not be hooked", identifier, meta ? '+' : '-', cname, sname); return NO; }
        (void)cc; return YES; };
    // filter(): an array argument goes through an NSPredicate in the target itself, on whatever thread the method is called
    c[@"__filter"] = ^JSValue *(NSString *cname, NSString *sname, int n, NSString *format) {
        JSContext *cc = [JSContext currentContext]; ScriptTweak *t = weak; ScriptFixed *f = nil; BOOL meta = [cname hasPrefix:@"+"]; NSString *plain = meta || [cname hasPrefix:@"-"] ? [cname substringFromIndex:1] : cname;
        @try { [NSPredicate predicateWithFormat:format]; } @catch (id e) { rl_log(@"[JS %@] filter: %@", t.identifier, e); format = nil; }
        Class k = format ? rl_getClass(plain.UTF8String) : Nil; if (k && meta) k = object_getClass(k); if (format && !k) rl_log(@"[JS %@] filter: class %@ does not exist", t.identifier, plain);
        int token = k && t ? rl_hook_filter(k, sel_registerName(sname.UTF8String), n, format.UTF8String) : -1;
        if (token >= 0) { f = [ScriptFixed new]; f->filter = YES; f->token = token; f->wanted = f->on = YES; [t.fixed addObject:f]; fixed_apply(t, f); }
        return [JSValue valueWithObject:^(BOOL on) { ScriptTweak *t2 = weak; if (!f || !t2) return; f->wanted = on; fixed_apply(t2, f); } inContext:cc]; };
    c[@"__always"] = ^JSValue *(NSString *cname, NSString *sname, int one) {
        JSContext *cc = [JSContext currentContext]; ScriptTweak *t = weak; ScriptFixed *f = t ? fixed_make(t, cname, sname, one) : nil;
        return [JSValue valueWithObject:^(BOOL on) { ScriptTweak *t2 = weak; if (!f || !t2) return; f->wanted = on; fixed_apply(t2, f); } inContext:cc]; };
    c[@"__views"] = ^JSValue *(NSString *name) { JSContext *cc = [JSContext currentContext]; JSValue *a = [JSValue valueWithNewArrayInContext:cc]; NSUInteger i = 0;
        for (id v in rl_find_views(name.UTF8String)) a[i++] = obj_to_js(v, cc); return a; };
    c[@"__pref"] = ^JSValue *(NSString *key) { return obj_to_js(prefs_get(identifier, key), [JSContext currentContext]); };
    c[@"__onPrefs"] = ^(JSValue *fn) { ScriptTweak *t = weak; if (!t || !fn.isObject) return; [t.keep addObject:fn];
        rl_pref_changed(identifier.UTF8String, ^{ dispatch_async(rl_tweak_queue(), ^{ ScriptTweak *t2 = weak; if (t2.active && g_rl_ready) run_guarded(t2, @"onPrefs", ^{ [fn callWithArguments:@[]]; }); }); }); };
    c[@"__onSwitch"] = ^(JSValue *fn) { ScriptTweak *t = weak; if (t && fn.isObject) [t.switches addObject:fn]; };
    c[@"__gone"] = ^(JSValue *target, NSString *sel, double arg) { id o = js_to_obj(target); if (o) rl_when_app_gone(o, sel_registerName(sel.UTF8String), (NSUInteger)arg); };
    c[@"__after"] = ^JSValue *(double seconds, JSValue *fn, BOOL repeat) {
        JSContext *cc = [JSContext currentContext]; ScriptTweak *t = weak; if (!t || !fn.isObject) return [JSValue valueWithUndefinedInContext:cc];
        if (seconds < 0.02) seconds = 0.02;
        if (!repeat) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), rl_tweak_queue(), ^{ ScriptTweak *t2 = weak; if (t2.active && g_rl_ready) run_guarded(t2, @"after", ^{ [fn callWithArguments:@[]]; }); }); return [JSValue valueWithUndefinedInContext:cc]; }
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, rl_tweak_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), (uint64_t)(seconds * NSEC_PER_SEC), (uint64_t)(seconds * NSEC_PER_SEC / 10));
        dispatch_block_t turn = ^{ ScriptTweak *t2 = weak; if (t2.active && g_rl_ready) run_guarded(t2, @"every", ^{ [fn callWithArguments:@[]]; }); };
#ifndef RL_APP_ENGINE
        extern dispatch_block_t inject_resting(dispatch_source_t source, dispatch_block_t block); turn = inject_resting(timer, turn);        // (rests while the display is off)
#endif
        dispatch_source_set_event_handler(timer, turn);
        dispatch_resume(timer); [t.keep addObject:timer];
        return [JSValue valueWithObject:^{ dispatch_source_cancel(timer); } inContext:cc]; };
    struct utsname u; uname(&u); CGRect b = UIScreen.mainScreen.bounds;
    c[@"device"] = @{ @"model": @(u.machine), @"system": UIDevice.currentDevice.systemVersion ?: @"", @"width": @(b.size.width), @"height": @(b.size.height), @"scale": @(UIScreen.mainScreen.scale), @"duo": rl_device_is_duo() ? @YES : @NO };
    [c evaluateScript:kPrelude];
    return tw;
}

static BOOL start(NSString *identifier, NSString *script) {
    once(); if (!g_rl_ready || !script.length) return NO;
    @synchronized (gTweaks) { if (gTweaks[identifier]) { gTweaks[identifier].active = YES; return YES; } }
    ScriptTweak *tw = make_tweak(identifier); @synchronized (gTweaks) { gTweaks[identifier] = tw; }
    void (^run)(void) = ^{ run_guarded(tw, @"start", ^{ [tw.context evaluateScript:script withSourceURL:[NSURL URLWithString:[NSString stringWithFormat:@"inject://%@/tweak.js", identifier]]]; }); };
    if (rl_on_tweak_thread()) run(); else dispatch_sync(rl_tweak_queue(), run);
    rl_log(@"[JS %@] started", identifier);
    return YES;
}

// "app" in package.json: the bundle identifier of the app the script is for; without it the script is SpringBoard's.
static BOOL for_this_target(NSDictionary *p) {
    NSString *app = [p[@"app"] isKindOfClass:NSString.class] && [p[@"app"] length] ? p[@"app"] : nil;
#ifdef RL_APP_ENGINE
    return [app isEqualToString:inj_target_bundle()];
#else
    return app == nil;
#endif
}
BOOL script_start(NSString *identifier) { NSDictionary *p = sources_installed_package(identifier); return p && for_this_target(p) && rl_device_fits(p[@"only"]) ? start(identifier, p[@"script"]) : NO; }
void script_start_all(void) {
    for (NSDictionary *p in sources_installed()) {
        if (!for_this_target(p)) continue;
        if (!rl_device_fits(p[@"only"])) rl_log(@"[JS %@] is not for this device", p[@"id"]);
        else if (rl_tweak_on(p[@"id"])) start(p[@"id"], p[@"script"]);
    }
}
void script_set_active(NSString *identifier, BOOL active) {
    once(); ScriptTweak *tw; @synchronized (gTweaks) { tw = gTweaks[identifier]; }
    if (tw) {
        if (tw.active == active) return;
        tw.active = active; rl_log(@"[JS %@] %@", identifier, active ? @"on" : @"off (its hooks pass the calls on)");
        // the script puts back what it changed (off) or applies it again (on)
        void (^tell)(void) = ^{ for (ScriptFixed *f in tw.fixed) fixed_apply(tw, f); if (g_rl_ready) for (JSValue *fn in [tw.switches copy]) run_guarded(tw, @"onSwitch", ^{ [fn callWithArguments:@[@(active)]]; }); };
        if (rl_on_tweak_thread()) tell(); else dispatch_async(rl_tweak_queue(), tell);
    }
    else if (active) script_start(identifier);
}
BOOL script_is_running(NSString *identifier) { once(); @synchronized (gTweaks) { return gTweaks[identifier].active; } }

NSString *script_eval(NSString *code) {
    once(); if (!g_rl_ready) return @"the bridge is not ready (Inject first)";
    ScriptTweak *tw; @synchronized (gTweaks) { tw = gTweaks[@"console"]; if (!tw) gTweaks[@"console"] = tw = make_tweak(@"console"); }
    __block NSString *out = nil;
    void (^run)(void) = ^{ @autoreleasepool { JSValue *v = nil; @try { v = [tw.context evaluateScript:code]; } @catch (id e) { out = [NSString stringWithFormat:@"exception: %@", e]; return; }
        if (tw.context.exception) { out = [NSString stringWithFormat:@"error: %@", tw.context.exception]; tw.context.exception = nil; return; }
        if (v.isObject && !v.isArray && !v[@"__h"].isUndefined) out = [v invokeMethod:@"toString" withArguments:@[]].toString;
        else { JSValue *j = [tw.context[@"JSON"] invokeMethod:@"stringify" withArguments:@[v]]; out = j.isUndefined ? v.toString : j.toString; tw.context.exception = nil; } } };
    if (rl_on_tweak_thread()) run(); else dispatch_sync(rl_tweak_queue(), run);
    return out ?: @"undefined";
}
