// FullScreenFeatures — 全面屏功能（iOS 15.4.1 / 非全面屏机型，如 iPhone SE2）
//
// 目标：把全面屏机型在「桌面启动 / 关闭 App」转场时那层背景模糊，移植到非全面屏机型。
//
// 关键认知（来自 ParallelLaunchAnimation 探测日志 + 深度调研）：
//   系统里本来就有这层模糊，就是桌面窗口里的：
//     SBHomeScreenWindow(level=-2) → SBHomeScreenView → SBHomeScreenBackdropView
//       → MTMaterialView   ← 桌面静止时 alpha=0.00，App 转场时 alpha=1.00
//   非全面屏机型上这层没被激活。全面屏机型激活它，配合 SBIconContentView 缩到 0.75。
//   所以正确做法不是自己建窗口（会盖在动画之上导致整个界面模糊），而是
//   【直接把这层已有的 MTMaterialView 作为模糊载体，转场时强制激活它】。
//
// 为什么改系统树是安全的（对照历史崩溃教训）：
//   - 只改一个已经存在的 view 的 alpha / hidden，不摘走、不移动、不重挂任何系统视图
//     （v3.0 崩溃的根因就是摘走了系统可复用视图 SBReusableSnapshotItemContainer）
//   - 找到的 MTMaterialView 本来就属于桌面 backdrop，模糊它正是系统原生行为
//   - 找不到就什么都不做；每个 hook 都 try/catch；token + 看门狗保证 alpha 一定复位
//
// 模糊层定位（多重兜底，运行时查找，不硬链私有类）：
//   1) SBHomeScreenBackdropView 内的 MTMaterialView（首选，最贴近系统原生）
//   2) 找不到时退回到 SBHomeScreenBackdropView 自身
//   3) 再找不到时退回 SBIconContentView 里那张全屏 MTMaterialView
//
// 触发点（来自 v4.1 实测日志，iOS 15.4.1 稳定命中）：
//   SBWorkspaceTransaction _willInterruptForTransitionRequest:
//     label=SBUIApplicationIconLaunchEventLabel → 点图标启动 App
//   SBUIAnimationController / SBWorkspaceTransaction _didInterruptWithReason:
//     reason 含 transition request → 上滑回桌面（关闭 App）
//   另外 hook SBHomeScreenIconTransitionAnimator 的 start/cancel 作为启动/关闭兜底，
//   解决「首次启动没模糊、反复开关才有」的问题（首次时 backdrop 视图可能还没被缓存）。
//
// 偏好：com.roxy.fullscreenfeatures（enabled / intensity / duration），开关实时生效。
// 日志 /var/jb/var/mobile/FFS_v20.log（关键字 HIT / FIND / PLAY / RESET / prefs）

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <string.h>

#pragma mark - 日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/FFS_v20.log",
    "/var/jb/var/mobile/Documents/FFS_v20.log",
    "/var/jb/tmp/FFS_v20.log",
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
static int   gIntensity = 35;      // 目标 alpha 百分比 0~100（映射到 MTMaterialView.alpha）
static double gDuration = 0.45;    // 模糊保持时长（秒）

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

#pragma mark - 系统树里的模糊载体（缓存引用，只改 alpha）

// 弱引用：绝不 retain 系统视图，避免影响其生命周期/复用
static __weak UIView *gBackdropHost = nil;      // SBHomeScreenBackdropView
static __weak UIView *gBlurView = nil;          // 里面的 MTMaterialView（真正的模糊层）
static unsigned long gPlayToken = 0;
static CGFloat gBlurOriginalAlpha = 0.0;        // 记住系统原值，复位时还回去
static BOOL gHasOriginal = NO;                  // 原值只记一次，避免连续触发把中间值当原值

static id FFSIvar(id obj, const char *name) {
    if (!obj) return nil;
    Class cls = object_getClass(obj);
    while (cls) {
        Ivar iv = class_getInstanceVariable(cls, name);
        if (iv) return object_getIvar(obj, iv);
        cls = class_getSuperclass(cls);
    }
    return nil;
}

// 从 backdrop 视图里找 MTMaterialView（模糊层）；找不到返回 nil
static UIView *FFSFindMaterialIn(id backdrop) {
    if (!backdrop || ![backdrop isKindOfClass:[UIView class]]) return nil;
    UIView *host = (UIView *)backdrop;

    // 先试常见 ivar
    const char *names[] = { "_materialView", "_backdropView", "_material", "_blurView" };
    for (int i = 0; i < 4; i++) {
        id v = FFSIvar(host, names[i]);
        if ([v isKindOfClass:[UIView class]]) {
            FFSLog("FIND via ivar %s cls=%s alpha=%.2f", names[i],
                   object_getClassName(v) ?: "?", [(UIView *)v alpha]);
            return (UIView *)v;
        }
    }

    // 再递归遍历【子视图】（不含 host 自己，否则 host 类名含 Backdrop 会误命中）
    // 第一优先：类名含 Material 的（真正的模糊层）
    NSMutableArray *stack = [NSMutableArray arrayWithArray:[host subviews]];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        const char *cn = object_getClassName(v) ?: "?";
        if (strstr(cn, "Material")) {
            FFSLog("FIND via tree cls=%s alpha=%.2f", cn, [v alpha]);
            return v;
        }
        [stack addObjectsFromArray:[v subviews]];
    }
    return nil;
}

// 在桌面窗口里定位 backdrop 宿主 + 模糊层。每次触发都重新找一遍（视图可能被复用）。
static void FFSLocateBlur(void) {
    gBackdropHost = nil;
    gBlurView = nil;

    // 候选 1：SBHomeScreenBackdropView（系统原生那层，首选）
    Class bdCls = objc_getClass("SBHomeScreenBackdropView");
    if (!bdCls) bdCls = objc_getClass("_SBHomeScreenBackdropView");

    UIView *host = nil;
    if (bdCls) {
        // 从所有 window 里找这个类的实例
        for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
            for (UIView *v in [w subviews]) {
                if ([v isKindOfClass:bdCls]) { host = v; break; }
            }
            if (host) break;
            // 递归找
            NSMutableArray *stack = [NSMutableArray arrayWithArray:[w subviews]];
            while (stack.count && !host) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                if ([v isKindOfClass:bdCls]) { host = v; break; }
                [stack addObjectsFromArray:[v subviews]];
            }
            if (host) break;
        }
    }

    if (host) {
        FFSLog("FIND host=%s alpha=%.2f", object_getClassName(host) ?: "?", [host alpha]);
        gBackdropHost = host;
        UIView *mat = FFSFindMaterialIn(host);
        if (mat) { gBlurView = mat; return; }
        // 找不到内部 material 就直接用 host 本身当载体
        gBlurView = host;
        FFSLog("FIND fallback host as blur view");
        return;
    }

    // 候选 2：SBIconContentView 里那张全屏 MTMaterialView（转场时出现）
    Class mtCls = objc_getClass("MTMaterialView");
    Class icCls = objc_getClass("SBIconContentView");
    if (mtCls && icCls) {
        for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
            NSMutableArray *stack = [NSMutableArray arrayWithArray:[w subviews]];
            while (stack.count) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                if ([v isKindOfClass:icCls]) {
                    for (UIView *sv in [v subviews]) {
                        if ([sv isKindOfClass:mtCls]) {
                            FFSLog("FIND iconContent material alpha=%.2f", [sv alpha]);
                            gBlurView = sv;
                            return;
                        }
                    }
                }
                [stack addObjectsFromArray:[v subviews]];
            }
        }
    }
    FFSLog("FIND none (no host/material yet)");
}

#pragma mark - 模糊播放：只调 alpha，token + 看门狗

static void FFSResetBlur(unsigned long tok) {
    if (tok != gPlayToken) return;
    UIView *v = gBlurView;
    if (v) {
        @try { [v setAlpha:gBlurOriginalAlpha]; } @catch (NSException *e) {}
    }
    FFSLog("RESET tok=%lu alpha=%.2f", tok, gBlurOriginalAlpha);
}

static void FFSPlayBlur(void) {
    if (!gEnabled) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            FFSLocateBlur();
            UIView *v = gBlurView;
            if (!v) { FFSLog("PLAY skip: no blur view"); return; }

            gPlayToken++;
            unsigned long tok = gPlayToken;
            double target = (double)gIntensity / 100.0;
            if (target < 0.0) target = 0.0;
            if (target > 1.0) target = 1.0;
            double hold = gDuration;

            if (!gHasOriginal) {
                gBlurOriginalAlpha = [v alpha];
                gHasOriginal = YES;
            }
            FFSLog("PLAY tok=%lu cls=%s orig=%.2f cur=%.2f target=%.2f hold=%.2f",
                   tok, object_getClassName(v) ?: "?", gBlurOriginalAlpha, [v alpha], target, hold);

            [v layer]; // 确保 layer 存在
            [UIView animateWithDuration:0.08 animations:^{
                if (tok != gPlayToken) return;
                [v setAlpha:target];
            } completion:^(BOOL finished) {
                if (tok != gPlayToken) return;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (tok != gPlayToken) return;
                    [UIView animateWithDuration:0.22 animations:^{
                        [v setAlpha:gBlurOriginalAlpha];
                    } completion:^(BOOL f) {
                        FFSResetBlur(tok);
                    }];
                });
            }];

            // 看门狗：hold + 1s 后无论如何复位，绝不残留
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((hold + 1.0) * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                FFSResetBlur(tok);
            });
        } @catch (NSException *e) {
            FFSLog("PLAY exception: %s", [[e reason] UTF8String] ?: "?");
        }
    });
}

static void FFSStopBlur(void) {
    gPlayToken++;
    UIView *v = gBlurView;
    if (v) @try { [v setAlpha:gBlurOriginalAlpha]; } @catch (NSException *e) {}
    FFSLog("STOP tok=%lu", gPlayToken);
}

static void FFSPrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef ui) {
    FFSLoadPrefs();
    if (!gEnabled) FFSStopBlur();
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
    FFSLog("hooked %s %s nargs=%d %s", clsName, selName,
           method_getNumberOfArguments(m), orig ? "OK" : "NIL");
    return orig;
}

static IMP gOrigWillInt = NULL;
static IMP gOrigDidInt = NULL;
static IMP gOrigAnimCancel = NULL;
static int gHitCount = 0;

static NSString *FFSLabelOf(id req) {
    if (!req) return nil;
    @try {
        id lbl = [req valueForKey:@"_eventLabel"];
        if ([lbl isKindOfClass:[NSString class]]) return (NSString *)lbl;
    } @catch (NSException *e) {}
    return nil;
}

// 启动：点图标（SBUIApplicationIconLaunchEventLabel）
static void ffs_willInterrupt(id self, SEL _cmd, id req) {
    if (gEnabled) {
        @try {
            NSString *label = FFSLabelOf(req);
            if ([label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"]) {
                gHitCount++;
                FFSLog("HIT #%d LAUNCH self=%s", gHitCount, object_getClassName(self) ?: "?");
                FFSPlayBlur();
            }
        } @catch (NSException *e) {}
    }
    if (gOrigWillInt) ((void (*)(id, SEL, id))gOrigWillInt)(self, _cmd, req);
}

// 关闭：上滑回桌面。reason 字符串里含 "transition request" 或 "gesture" 的算关闭
static void ffs_didInterrupt(id self, SEL _cmd, id reason) {
    if (gEnabled) {
        @try {
            NSString *rs = [reason isKindOfClass:[NSString class]] ? (NSString *)reason : [reason description];
            if ([rs containsString:@"transition request"] || [rs containsString:@"gesture"] ||
                [rs containsString:@"Home"]) {
                gHitCount++;
                FFSLog("HIT #%d CLOSE self=%s reason=%s", gHitCount,
                       object_getClassName(self) ?: "?", [rs UTF8String] ?: "?");
                FFSPlayBlur();
            }
        } @catch (NSException *e) {}
    }
    if (gOrigDidInt) ((void (*)(id, SEL, id))gOrigDidInt)(self, _cmd, reason);
}

// 兜底：SBHomeScreenIconTransitionAnimator cancel（v0.2 日志确认命中）
// 解决首次启动时 backdrop 视图尚未被缓存、_willInterrupt 漏掉的问题
static void ffs_animCancel(id self, SEL _cmd) {
    if (gEnabled) {
        gHitCount++;
        FFSLog("HIT #%d ANIM-CANCEL self=%s", gHitCount, object_getClassName(self) ?: "?");
        FFSPlayBlur();
    }
    if (gOrigAnimCancel) ((void (*)(id, SEL))gOrigAnimCancel)(self, _cmd);
}

#pragma mark - init

__attribute__((constructor)) static void FFSInit(void) {
    @autoreleasepool {
        FFSInitLog();
        FFSLoadPrefs();
        FFSLog("=== FullScreenFeatures v2.0 loaded enabled=%d intensity=%d duration=%.2f ===",
               gEnabled, gIntensity, gDuration);

        // 即使当前关闭也装 hook，保证设置开关能实时开/关；关闭时 hook 内直接透传。
        gOrigWillInt = FFSInstallVoid("SBWorkspaceTransaction",
                                      "_willInterruptForTransitionRequest:", (IMP)ffs_willInterrupt);
        gOrigDidInt  = FFSInstallVoid("SBUIAnimationController",
                                      "_didInterruptWithReason:", (IMP)ffs_didInterrupt);

        // 关闭兜底：该类在 v0.2 日志里确认存在（cancel 命中过）
        gOrigAnimCancel = FFSInstallVoid("SBHomeScreenIconTransitionAnimator",
                                         "cancel", (IMP)ffs_animCancel);

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, FFSPrefsChanged, CFSTR("com.roxy.fullscreenfeatures/prefschanged"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        FFSLog("=== init done ===");
    }
}
