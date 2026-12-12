// FullScreenFeatures — 全面屏功能（iOS 15.4.1 / 非全面屏机型，如 iPhone SE2）
//
// 目标：把全面屏机型在「桌面启动 / 关闭 App」转场时那层背景模糊，移植到非全面屏机型。
// 参考：BlurryLaunch (Billy-Ellis) —— 用独立 UIWindow + UIVisualEffectView 在系统动画期间
//       铺一层高斯模糊再淡出。这里适配 iOS 15，并补上「关闭 App」方向。
//
// 触发点（来自 ParallelLaunchAnimation v4.1 实测日志，iOS 15.4.1 稳定命中）：
//   SBWorkspaceTransaction _willInterruptForTransitionRequest:
//     label=SBUIApplicationIconLaunchEventLabel  → 点图标启动 App
//     label=SBFluidSwitcherGesture               → 上滑回桌面（关闭 App）
//
// 安全设计（吸取之前摘系统可复用视图导致崩溃的教训）：
//   - 只用自己创建的 UIWindow，绝不摘/改系统视图树
//   - userInteractionEnabled=NO，不挡任何触摸
//   - 看门狗定时器 + token 机制，保证模糊层一定被清理，不残留
// 偏好：com.roxy.fullscreenfeatures（enabled / intensity / duration），开关实时生效。
// 日志 /var/jb/var/mobile/FFS_v10.log（关键字 HIT / PLAY / CLEANUP / prefs）

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <string.h>

#pragma mark - 日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/FFS_v10.log",
    "/var/jb/var/mobile/Documents/FFS_v10.log",
    "/var/jb/tmp/FFS_v10.log",
};
static const char *gLogPath = NULL;

static void FFSLog(const char *fmt, ...) {
    const char *path = gLogPath ? gLogPath : kLogCandidates[0];
    FILE *f = fopen(path, "a");
    if (!f) return;
    va_list ap; va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

static void FFSInitLog(void) {
    for (unsigned i = 0; i < sizeof(kLogCandidates)/sizeof(kLogCandidates[0]); i++) {
        FILE *f = fopen(kLogCandidates[i], "a");
        if (f) { fclose(f); gLogPath = kLogCandidates[i]; return; }
    }
}

#pragma mark - 偏好

static BOOL gEnabled = YES;
static int   gIntensity = 35;      // 模糊层强度百分比 0~100
static double gDuration = 0.45;    // 保持时长（秒）

static BOOL FFSReadEnabled(void) {
    BOOL on = YES;
    CFStringRef dom = CFSTR("com.roxy.fullscreenfeatures");
    CFTypeRef v = CFPreferencesCopyAppValue(CFSTR("enabled"), dom);
    if (v) {
        if (CFGetTypeID(v) == CFBooleanGetTypeID()) on = CFBooleanGetValue((CFBooleanRef)v);
        CFRelease(v);
    }
    return on;
}

static double FFSReadNumber(CFStringRef key, double def, double min, double max) {
    double out = def;
    CFStringRef dom = CFSTR("com.roxy.fullscreenfeatures");
    CFTypeRef v = CFPreferencesCopyAppValue(key, dom);
    if (v) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) {
            double d = 0;
            if (CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &d)) out = d;
        } else if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
            out = CFBooleanGetValue((CFBooleanRef)v) ? 1.0 : 0.0;
        }
        CFRelease(v);
    }
    if (out < min) out = min;
    if (out > max) out = max;
    return out;
}

static void FFSLoadPrefs(void) {
    gEnabled = FFSReadEnabled() &&
        ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.ffs_disabled"];
    gIntensity = (int)FFSReadNumber(CFSTR("intensity"), 35, 0, 100);
    gDuration  = FFSReadNumber(CFSTR("duration"), 0.45, 0.1, 1.2);
}

#pragma mark - 模糊层（独立 UIWindow，public API，不碰系统视图树）

static UIWindow *gWindow = nil;
static UIVisualEffectView *gEffect = nil;
static unsigned long gPlayToken = 0;

static void FFSEnsureWindow(void) {
    if (gWindow) return;
    CGRect b = [[UIScreen mainScreen] bounds];
    gWindow = [[UIWindow alloc] initWithFrame:b];
    gWindow.windowLevel = UIWindowLevelStatusBar;   // 盖住桌面，状态栏在其之上
    gWindow.userInteractionEnabled = NO;            // 绝不挡触摸
    gWindow.backgroundColor = [UIColor clearColor];
    gWindow.hidden = YES;

    UIBlurEffect *be = [UIBlurEffect effectWithStyle:UIBlurEffectStyleLight];
    gEffect = [[UIVisualEffectView alloc] initWithEffect:be];
    gEffect.frame = gWindow.bounds;
    gEffect.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [gWindow addSubview:gEffect];
}

// 强制收尾：保证任何情况下窗口都会被隐藏，绝不残留挡住桌面
static void FFSForceCleanup(unsigned long tok) {
    if (tok != gPlayToken) return;
    gWindow.hidden = YES;
    gWindow.alpha = 0.0;
    FFSLog("CLEANUP tok=%lu", tok);
}

static void FFSPlayBlur(void) {
    if (!gEnabled) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            FFSEnsureWindow();
            gPlayToken++;
            unsigned long tok = gPlayToken;

            double intensity = (double)gIntensity / 100.0;
            if (intensity < 0.0) intensity = 0.0;
            if (intensity > 1.0) intensity = 1.0;
            double hold = gDuration;

            FFSLog("PLAY tok=%lu intensity=%.2f hold=%.2f", tok, intensity, hold);

            gWindow.alpha = 0.0;
            gWindow.hidden = NO;

            // 淡入 → 保持 → 淡出；每步都带 token 校验，避免连续触发串场
            [UIView animateWithDuration:0.06 animations:^{
                gWindow.alpha = intensity;
            } completion:^(BOOL finished) {
                if (tok != gPlayToken) return;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (tok != gPlayToken) return;
                    [UIView animateWithDuration:0.22 animations:^{
                        gWindow.alpha = 0.0;
                    } completion:^(BOOL f) {
                        FFSForceCleanup(tok);
                    }];
                });
            }];

            // 看门狗：hold + 0.8s 后无论如何强制清理
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((hold + 0.8) * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                FFSForceCleanup(tok);
            });
        } @catch (NSException *e) {
            FFSLog("PLAY exception: %s", [[e reason] UTF8String] ?: "?");
            gWindow.hidden = YES;
        }
    });
}

static void FFSPrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef ui) {
    FFSLoadPrefs();
    if (!gEnabled) {
        gPlayToken++;
        gWindow.hidden = YES;
        gWindow.alpha = 0.0;
    }
    FFSLog("prefs changed enabled=%d intensity=%d duration=%.2f", gEnabled, gIntensity, gDuration);
}

#pragma mark - hook 安装器（运行时查找，不硬链私有类）

static IMP FFSInstallVoid(const char *clsName, const char *selName, IMP repl) {
    Class cls = objc_getClass(clsName);
    if (!cls) { FFSLog("skip class %s", clsName); return NULL; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { FFSLog("skip method %s %s", clsName, selName); return NULL; }
    char *ret = method_copyReturnType(m);
    BOOL isVoid = ret && ret[0] == 'v';
    if (ret) free(ret);
    if (!isVoid) { FFSLog("skip return %s %s", clsName, selName); return NULL; }
    IMP orig = method_setImplementation(m, repl);
    FFSLog("hooked %s %s nargs=%d %s", clsName, selName, method_getNumberOfArguments(m), orig ? "OK" : "NIL");
    return orig;
}

static IMP gOrigWillInt = NULL;
static int gHitCount = 0;

// SBWorkspaceTransaction _willInterruptForTransitionRequest:
//   label=SBUIApplicationIconLaunchEventLabel → 点图标「启动」
//   label=SBFluidSwitcherGesture              → 上滑「关闭/回桌面」
static void ffs_willInterrupt(id self, SEL _cmd, id req) {
    if (gEnabled) {
        @try {
            id lbl = nil;
            @try { lbl = [req valueForKey:@"_eventLabel"]; } @catch (NSException *e) {}
            if ([lbl isKindOfClass:[NSString class]]) {
                NSString *label = (NSString *)lbl;
                BOOL launch = [label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"];
                BOOL close  = [label isEqualToString:@"SBFluidSwitcherGesture"];
                if (launch || close) {
                    gHitCount++;
                    FFSLog("HIT #%d %s self=%s", gHitCount,
                           launch ? "LAUNCH" : "CLOSE", object_getClassName(self) ?: "?");
                    FFSPlayBlur();
                }
            }
        } @catch (NSException *e) {
            FFSLog("willInterrupt exception: %s", [[e reason] UTF8String] ?: "?");
        }
    }
    if (gOrigWillInt) ((void (*)(id, SEL, id))gOrigWillInt)(self, _cmd, req);
}

#pragma mark - init

__attribute__((constructor)) static void FFSInit(void) {
    @autoreleasepool {
        FFSInitLog();
        FFSLoadPrefs();
        FFSLog("=== FullScreenFeatures v1.0 loaded enabled=%d intensity=%d duration=%.2f ===",
               gEnabled, gIntensity, gDuration);

        // 即使当前关闭也装 hook，保证设置开关能实时开/关；关闭时 hook 内直接透传。
        gOrigWillInt = FFSInstallVoid("SBWorkspaceTransaction",
                                      "_willInterruptForTransitionRequest:", (IMP)ffs_willInterrupt);

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, FFSPrefsChanged, CFSTR("com.roxy.fullscreenfeatures/prefschanged"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        FFSLog("=== init done ===");
    }
}
