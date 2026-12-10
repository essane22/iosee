// dylib_bypass.m (v2 诊断版)
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static id g_future = nil;
static id futureDate(void) {
    if (!g_future) g_future = [NSDate dateWithTimeIntervalSince1970:4102444800.0];
    return g_future;
}
static void showAlert(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = nil;
        if (@available(iOS 13.0, *)) {
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    for (UIWindow *w in ((UIWindowScene*)s).windows) { win = w; break; }
                }
            }
        }
        UIViewController *vc = win.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"bypass" message:msg preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:a animated:YES completion:nil];
    });
}
static void swizzle(Class cls, const char *orig, const char *repl) {
    Method m1 = class_getInstanceMethod(cls, sel_registerName(orig));
    Method m2 = class_getInstanceMethod(cls, sel_registerName(repl));
    if (m1 && m2) method_exchangeImplementations(m1, m2);
}
@implementation NSObject (BypassHooks)
- (id)_by_expirationTime { return futureDate(); }
- (void)_by_setExpirationTime:(id)v { (void)v; }
- (BOOL)_by_needInput { return NO; }
- (id)_by_handler { return nil; }
- (void)_by_onConfirmTap {
    showAlert(@"HOOK HIT onConfirmTap");
    Class gsCls = objc_getClass("GlobalState");
    if (gsCls) {
        id gs = ((id(*)(id,SEL))objc_msgSend)(gsCls, sel_registerName("sharedInstance"));
        if (gs) ((void(*)(id,SEL,id))objc_msgSend)(gs, sel_registerName("setExpirationTime:"), futureDate());
    }
    id ov = nil;
    if ([self respondsToSelector:sel_registerName("overlay")])
        ov = ((id(*)(id,SEL))objc_msgSend)(self, sel_registerName("overlay"));
    if (ov) ((void(*)(id,SEL))objc_msgSend)(ov, sel_registerName("removeFromSuperview"));
    if ([self respondsToSelector:sel_registerName("superview")]) {
        id sv = ((id(*)(id,SEL))objc_msgSend)(self, sel_registerName("superview"));
        if (sv) ((void(*)(id,SEL))objc_msgSend)(sv, sel_registerName("removeFromSuperview"));
    }
}
- (BOOL)_by_textFieldShouldReturn:(id)tf {
    ((void(*)(id,SEL))objc_msgSend)(tf, sel_registerName("resignFirstResponder"));
    return NO;
}
- (BOOL)_by_gzb { return YES; }
- (void)_by_setGzb:(BOOL)b { (void)b; }
- (BOOL)_by_guan { return YES; }
- (void)_by_setGuan:(BOOL)b { (void)b; }
@end
static void setup(void) {
    Class gs = objc_getClass("GlobalState");
    Class ok = objc_getClass("ok");
    if (!gs || !ok) {
        static int retries = 0;
        if (retries < 25) { retries++;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ setup(); });
        } else {
            showAlert([NSString stringWithFormat:@"CLASS NOT FOUND gs=%p ok=%p", gs, ok]);
        }
        return;
    }
    swizzle(gs, "expirationTime", "_by_expirationTime");
    swizzle(gs, "setExpirationTime:", "_by_setExpirationTime:");
    swizzle(ok, "needInput", "_by_needInput");
    swizzle(ok, "handler", "_by_handler");
    swizzle(ok, "onConfirmTap", "_by_onConfirmTap");
    swizzle(ok, "textFieldShouldReturn:", "_by_textFieldShouldReturn:");
    Class bbk = objc_getClass("bbkInstance");
    if (bbk) {
        swizzle(bbk, "gzb", "_by_gzb");
        swizzle(bbk, "setGzb:", "_by_setGzb:");
        swizzle(bbk, "guan", "_by_guan");
        swizzle(bbk, "setGuan:", "_by_setGuan:");
    }
    showAlert([NSString stringWithFormat:@"SETUP DONE gs=%p ok=%p", gs, ok]);
}
__attribute__((constructor))
static void bypass_init(void) { setup(); }
