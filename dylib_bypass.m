// dylib_bypass.m (v3)
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static id futureDate(void) {
    static id f = nil;
    if (!f) f = [NSDate dateWithTimeIntervalSince1970:4102444800.0];
    return f;
}
static void showTopAlert(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        static UIWindow *g_win = nil;
        if (!g_win) {
            g_win = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
            g_win.windowLevel = UIWindowLevelAlert + 100;
            g_win.rootViewController = [[UIViewController alloc] init];
            [g_win makeKeyAndVisible];
        }
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"bypass"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [g_win.rootViewController presentViewController:a animated:YES completion:nil];
    });
}
static id my_expirationTime(id self, SEL _cmd) { return futureDate(); }
static void my_setExpirationTime(id self, SEL _cmd, id v) { }
static BOOL my_needInput(id self, SEL _cmd) { return NO; }
static void my_onConfirmTap(id self, SEL _cmd) {
    showTopAlert(@"HOOK HIT onConfirmTap");
    Class gsCls = objc_getClass("GlobalState");
    if (gsCls) {
        id gs = ((id(*)(id,SEL))objc_msgSend)(gsCls, sel_registerName("sharedInstance"));
        if (gs) ((void(*)(id,SEL,id))objc_msgSend)(gs, sel_registerName("setExpirationTime:"), futureDate());
    }
    id ov = ((id(*)(id,SEL))objc_msgSend)(self, sel_registerName("overlay"));
    if (ov) ((void(*)(id,SEL))objc_msgSend)(ov, sel_registerName("removeFromSuperview"));
    id sv = ((id(*)(id,SEL))objc_msgSend)(self, sel_registerName("superview"));
    if (sv) ((void(*)(id,SEL))objc_msgSend)(sv, sel_registerName("removeFromSuperview"));
}
static BOOL my_gzb(id self, SEL _cmd) { return YES; }
static void my_setGzb(id self, SEL _cmd, BOOL b) { }
static BOOL my_guan(id self, SEL _cmd) { return YES; }
static void my_setGuan(id self, SEL _cmd, BOOL b) { }
static void hookMethod(Class cls, const char *name, IMP imp) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel_registerName(name));
    if (m) method_setImplementation(m, imp);
}
static void setup(void) {
    Class gs = objc_getClass("GlobalState");
    Class ok = objc_getClass("ok");
    if (!gs || !ok) {
        static int retries = 0;
        if (retries < 30) { retries++;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ setup(); });
        } else {
            showTopAlert([NSString stringWithFormat:@"CLASS NOT FOUND gs=%p ok=%p", gs, ok]);
        }
        return;
    }
    hookMethod(gs, "expirationTime", (IMP)my_expirationTime);
    hookMethod(gs, "setExpirationTime:", (IMP)my_setExpirationTime);
    hookMethod(ok, "needInput", (IMP)my_needInput);
    hookMethod(ok, "onConfirmTap", (IMP)my_onConfirmTap);
    Class bbk = objc_getClass("bbkInstance");
    if (bbk) {
        hookMethod(bbk, "gzb", (IMP)my_gzb);
        hookMethod(bbk, "setGzb:", (IMP)my_setGzb);
        hookMethod(bbk, "guan", (IMP)my_guan);
        hookMethod(bbk, "setGuan:", (IMP)my_setGuan);
    }
    showTopAlert([NSString stringWithFormat:@"SETUP DONE gs=%p ok=%p", gs, ok]);
}
__attribute__((constructor))
static void bypass_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ showTopAlert(@"DYlib LOADED"); });
    setup();
}
