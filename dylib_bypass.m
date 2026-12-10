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
        UIWindow *win = [UIApplication sharedApplication].keyWindow;
        if (!win) { return; }
        UIViewController *vc = win.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"bypass"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:a animated:YES completion:nil];
    });
}
static id my_expirationTime(id self, SEL _cmd) { return futureDate(); }
static void my_setExpirationTime(id self, SEL _cmd, id v) { }
static BOOL my_needInput(id self, SEL _cmd) { return NO; }
static void doAllow(id self) {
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
static void my_onConfirmTap(id self, SEL _cmd) { showTopAlert(@"HIT onConfirmTap"); doAllow(self); }
static void my_onExitTap(id self, SEL _cmd) { showTopAlert(@"HIT onExitTap"); doAllow(self); }
static BOOL my_textFieldShouldReturn(id self, SEL _cmd, id tf) {
    showTopAlert(@"HIT textFieldShouldReturn");
    doAllow(self);
    return NO;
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
        }
        return;
    }
    Method mc = class_getInstanceMethod(ok, sel_registerName("onConfirmTap"));
    Method me = class_getInstanceMethod(ok, sel_registerName("onExitTap"));
    Method mh = class_getInstanceMethod(ok, sel_registerName("handler"));
    showTopAlert([NSString stringWithFormat:@"SETUP DONE confirm=%p exit=%p handler=%p", mc, me, mh]);
    hookMethod(gs, "expirationTime", (IMP)my_expirationTime);
    hookMethod(gs, "setExpirationTime:", (IMP)my_setExpirationTime);
    hookMethod(ok, "needInput", (IMP)my_needInput);
    hookMethod(ok, "onConfirmTap", (IMP)my_onConfirmTap);
    hookMethod(ok, "onExitTap", (IMP)my_onExitTap);
    hookMethod(ok, "textFieldShouldReturn:", (IMP)my_textFieldShouldReturn);
    Class bbk = objc_getClass("bbkInstance");
    if (bbk) {
        hookMethod(bbk, "gzb", (IMP)my_gzb);
        hookMethod(bbk, "setGzb:", (IMP)my_setGzb);
        hookMethod(bbk, "guan", (IMP)my_guan);
        hookMethod(bbk, "setGuan:", (IMP)my_setGuan);
    }
}
@interface BypassLoader : NSObject @end
@implementation BypassLoader
+ (void)load {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ showTopAlert(@"DYlib LOADED"); });
    setup();
}
@end
