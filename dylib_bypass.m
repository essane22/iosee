// bypass_dylib.m —— gh 卡密运行时绕过
// 在 macOS(macOS runner) 上用 xcrun clang 编译成 iOS arm64 dylib
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static id g_future = nil;
static id futureDate(void) {
    if (!g_future) g_future = [NSDate dateWithTimeIntervalSince1970:4102444800.0]; // 2100-01-01
    return g_future;
}

static void swizzle(Class cls, const char *orig, const char *repl) {
    Method m1 = class_getInstanceMethod(cls, sel_registerName(orig));
    Method m2 = class_getInstanceMethod(cls, sel_registerName(repl));
    if (m1 && m2) method_exchangeImplementations(m1, m2);
}

@implementation NSObject (BypassHooks)

// ---- GlobalState: 到期时间 -> 2100 ----
- (id)_by_expirationTime { return futureDate(); }
- (void)_by_setExpirationTime:(id)v { (void)v; }

// ---- ok: 不需要输入，确认即放行 ----
- (BOOL)_by_needInput { return NO; }

- (void)_by_onConfirmTap {
    // 设置全局到期时间为远未来
    Class gsCls = objc_getClass("GlobalState");
    if (gsCls) {
        id gs = ((id(*)(id,SEL))objc_msgSend)(gsCls, sel_registerName("sharedInstance"));
        if (gs) ((void(*)(id,SEL,id))objc_msgSend)(gs, sel_registerName("setExpirationTime:"), futureDate());
    }
    // 关闭卡密对话框：移除 overlay / 自身 / 父视图
    id ov = nil;
    if ([self respondsToSelector:sel_registerName("overlay")]) {
        ov = ((id(*)(id,SEL))objc_msgSend)(self, sel_registerName("overlay"));
    }
    if (ov) ((void(*)(id,SEL))objc_msgSend)(ov, sel_registerName("removeFromSuperview"));
    if ([self respondsToSelector:sel_registerName("superview")]) {
        id sv = ((id(*)(id,SEL))objc_msgSend)(self, sel_registerName("superview"));
        if (sv) ((void(*)(id,SEL))objc_msgSend)(sv, sel_registerName("removeFromSuperview"));
    }
}

// ---- bbkInstance: 状态位强制真 ----
- (BOOL)_by_gzb { return YES; }
- (void)_by_setGzb:(BOOL)b { (void)b; }
- (BOOL)_by_guan { return YES; }
- (void)_by_setGuan:(BOOL)b { (void)b; }

@end

static void setup(void) {
    Class gs = objc_getClass("GlobalState");
    if (gs) {
        swizzle(gs, "expirationTime", "_by_expirationTime");
        swizzle(gs, "setExpirationTime:", "_by_setExpirationTime:");
    }
    Class ok = objc_getClass("ok");
    if (ok) {
        swizzle(ok, "needInput", "_by_needInput");
        swizzle(ok, "onConfirmTap", "_by_onConfirmTap");
    }
    Class bbk = objc_getClass("bbkInstance");
    if (bbk) {
        swizzle(bbk, "gzb", "_by_gzb");
        swizzle(bbk, "setGzb:", "_by_setGzb:");
        swizzle(bbk, "guan", "_by_guan");
        swizzle(bbk, "setGuan:", "_by_setGuan:");
    }
}

__attribute__((constructor))
static void bypass_init(void) {
    if (objc_getClass("GlobalState")) {
        setup();
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ setup(); });
    }
}
