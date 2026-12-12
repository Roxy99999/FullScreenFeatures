// FullScreenFeatures — 全面屏功能 v2.2（iOS 15.4.1 / 非全面屏机型，如 iPhone SE2）
//
// 目标：把「进入后台（App Switcher）时那层把桌面+背景一同模糊」的效果，
//       复用/联动到「桌面打开 App、关闭 App 回桌面」的转场上。
//
// v2.2 相比 v2.1 的关键改动：
//   1) 删除 recipe boost hook —— v2.1  hook 了 MTRecipeMaterialSettings 去改
//      folderExpandedBackgroundHome / homeScreenBackdrop 的 blurRadius，结果
//      误伤了「文件夹展开」的模糊（用户实测：文件夹模糊多了一层），而 App
//      转场模糊仍没出现。v2.2 完全不碰 recipe / 系统材质参数。
//   2) 改为「定位系统已有的后台模糊层并复用其原生驱动」：
//      在桌面视图树里找 SBHomeScreenBackdropView → MTMaterialView（这就是
//      进入后台时负责模糊的那层），转场时优先调用它自己的原生方法
//      (setBlurProgress / setWeighting 等)，没有则退回 KVC weighting + alpha。
//      不新建窗口、不改 recipe、不摘系统视图、只在转场期间改强度并复位。
//   3) 兜底手段单独做成开关（fallback，默认关）：系统层找不到时，才自建一个
//      系统原生 MTMaterialView 放到桌面视图树最底层。用户实测主方案成功后
//      即可关掉/移除。
//   4) 挖入 hbyonly1/HalFiPad 的两处修复（受主开关控制）：
//      - SBDockView layoutSubviews：给 _backgroundView 设 continuousCornerRadius
//        + clipsToBounds，修复打开动画时 dock 栏看到边界。
//      - UITraitCollection displayCornerRadius：转场期间返回 0，修复尾帧圆角
//        没过渡到直角的问题；转场结束恢复原值，不影响全局圆角。
//   5) 详尽日志：记录定位到的视图类名 / weighting / alpha / 可用模糊方法，
//      以及进入后台时系统对 backdrop 的改动，便于下一次精确对齐。
//
// 作者：Roxy99999

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <string.h>

#pragma mark - 日志（隐根兼容：多候选路径，谁可写用谁）

static const char *kLogCandidates[] = {
    "/var/mobile/Documents/FFS_v22.log",
    "/var/mobile/FFS_v22.log",
    "/var/jb/var/mobile/Documents/FFS_v22.log",
    "/tmp/FFS_v22.log",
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

static BOOL FFSIsDisabled(void) {
    const char *paths[] = { "/var/mobile/.ffs_disabled", "/var/jb/var/mobile/.ffs_disabled" };
    for (unsigned i = 0; i < sizeof(paths)/sizeof(paths[0]); i++) {
        FILE *f = fopen(paths[i], "r");
        if (f) { fclose(f); return YES; }
    }
    return NO;
}

#pragma mark - 偏好

static BOOL gEnabled = YES;
static BOOL gFallback = NO;

static BOOL FFSReadBool(CFStringRef key, BOOL def) {
    BOOL out = def;
    CFTypeRef v = CFPreferencesCopyAppValue(key, CFSTR("com.roxy.fullscreenfeatures"));
    if (v) {
        if (CFGetTypeID(v) == CFBooleanGetTypeID()) out = CFBooleanGetValue((CFBooleanRef)v);
        CFRelease(v);
    }
    return out;
}

static void FFSLoadPrefs(void) {
    CFPreferencesAppSynchronize(CFSTR("com.roxy.fullscreenfeatures"));
    gEnabled  = FFSReadBool(CFSTR("enabled"), YES) && !FFSIsDisabled();
    gFallback = FFSReadBool(CFSTR("fallback"), NO);
}

#pragma mark - 运行时工具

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

// 是否是我们关心的「模糊/材质」类
static BOOL FFSIsBlurClass(const char *cn) {
    if (!cn) return NO;
    return strstr(cn, "MTMaterial") != NULL ||
           strstr(cn, "WallpaperEffect") != NULL ||
           strstr(cn, "BackdropView") != NULL ||
           strstr(cn, "UIBackdrop") != NULL;
}

// 在 root 子树里收集模糊视图。deep=NO 只到前几层（避免钻进文件夹/图标）
static void FFSCollectBlurViews(UIView *root, NSMutableArray *out, int depth, int maxDepth) {
    if (!root || depth > maxDepth) return;
    const char *cn = object_getClassName(root);
    if (FFSIsBlurClass(cn)) {
        [out addObject:root];
        return;  // 不再往material内部钻
    }
    @try {
        for (UIView *sub in [root subviews]) {
            FFSCollectBlurViews(sub, out, depth + 1, maxDepth);
        }
    } @catch (NSException *e) {}
}

static UIView *FFSFindHomeContainer(void) {
    NSArray *wins = [[UIApplication sharedApplication] windows];
    Class homeCls = objc_getClass("SBHomeScreenView");
    Class iconCls = objc_getClass("SBIconContentView");
    for (UIWindow *w in wins) {
        if (!homeCls) break;
        NSMutableArray *stack = [NSMutableArray arrayWithArray:[w subviews]];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:homeCls]) return v;
            [stack addObjectsFromArray:[v subviews]];
        }
    }
    for (UIWindow *w in wins) {
        if (!iconCls) break;
        NSMutableArray *stack = [NSMutableArray arrayWithArray:[w subviews]];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:iconCls]) return v;
            [stack addObjectsFromArray:[v subviews]];
        }
    }
    return nil;
}

#pragma mark - 定位后台模糊层

static __weak UIView *gBlurView = nil;       // 当前驱动的模糊视图
static UIView *gOwnBlurView = nil;           // 兜底自建视图（强引用）
static BOOL gUsingOwn = NO;
static unsigned long gPlayToken = 0;
static BOOL gPlaying = NO;                // 是否处于转场模糊播放期（供圆角修复判断）
static CGFloat gOrigAlpha = 0.0;
static double gOrigWeighting = -1.0;
static BOOL gHasOriginal = NO;

static double FFSReadWeighting(id v) {
    @try {
        id w = [v valueForKey:@"weighting"];
        if ([w isKindOfClass:[NSNumber class]]) return [(NSNumber *)w doubleValue];
    } @catch (NSException *e) {}
    return -1.0;
}

static void FFSWriteWeighting(id v, double w) {
    @try { [v setValue:@(w) forKey:@"weighting"]; } @catch (NSException *e) {}
}

// 打印对象上存在的原生模糊方法名（探测用，只在首次定位时打）
static void FFSLogBlurMethods(id v) {
    if (!v) return;
    @try {
        unsigned int n = 0;
        Method *list = class_copyMethodList(object_getClass(v), &n);
        for (unsigned i = 0; i < n; i++) {
            SEL s = method_getName(list[i]);
            const char *name = sel_getName(s);
            if (strstr(name, "Blur") || strstr(name, "blur") ||
                strstr(name, "Weighting") || strstr(name, "weighting") ||
                strstr(name, "Progress") || strstr(name, "Fraction") ||
                strstr(name, "Recipe") || strstr(name, "recipe")) {
                FFSLog("  METHOD %s", name);
            }
        }
        if (list) free(list);
    } @catch (NSException *e) {}
    FFSLog("  weighting=%.3f alpha=%.3f", FFSReadWeighting(v), [(UIView *)v alpha]);
}

// 调系统原生方法设置模糊进度（优先），返回是否成功调用
static BOOL FFSNativeSet(id v, double p) {
    // 常见的系统原生签名，逐个尝试；存在即调用，用系统自己的实现驱动
    const char *sels[] = {
        "setBlurProgress:", "_setBlurProgress:", "setWeighting:", "_setWeighting:",
        "_setBlurFraction:", "setBlurFraction:"
    };
    for (unsigned i = 0; i < sizeof(sels)/sizeof(sels[0]); i++) {
        SEL sel = sel_registerName(sels[i]);
        if ([v respondsToSelector:sel]) {
            @try {
                ((void (*)(id, SEL, double))objc_msgSend)(v, sel, p);
                return YES;
            } @catch (NSException *e) {}
        }
    }
    return NO;
}

// 找桌面里的系统后台模糊层（SBHomeScreenBackdropView 内的 material 优先）
static UIView *FFSLocateSystemBlur(void) {
    Class bdCls = objc_getClass("SBHomeScreenBackdropView");
    if (!bdCls) bdCls = objc_getClass("_SBHomeScreenBackdropView");

    UIView *host = nil;
    NSArray *wins = [[UIApplication sharedApplication] windows];
    if (bdCls) {
        for (UIWindow *w in wins) {
            NSMutableArray *stack = [NSMutableArray arrayWithArray:[w subviews]];
            while (stack.count && !host) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                if ([v isKindOfClass:bdCls]) { host = v; break; }
                [stack addObjectsFromArray:[v subviews]];
            }
            if (host) break;
        }
    }
    FFSLog("LOCATE backdropHost=%s", host ? object_getClassName(host) : "(nil)");

    if (host) {
        NSMutableArray *mats = [NSMutableArray array];
        FFSCollectBlurViews(host, mats, 0, 6);
        if (mats.count) {
            UIView *m = mats[0];
            FFSLog("LOCATE system material cls=%s", object_getClassName(m));
            FFSLogBlurMethods(m);
            return m;
        }
    }

    // 退回：桌面容器浅层里的第一个模糊视图（限制深度，避免钻进文件夹）
    UIView *container = FFSFindHomeContainer();
    if (container) {
        NSMutableArray *mats = [NSMutableArray array];
        FFSCollectBlurViews(container, mats, 0, 3);
        for (UIView *m in mats) {
            FFSLog("LOCATE container material cls=%s", object_getClassName(m));
            FFSLogBlurMethods(m);
            return m;
        }
    }
    return nil;
}

// 兜底：自建系统原生 MTMaterialView 挂到桌面视图树最底层
static UIView *FFSEnsureOwnBlur(void) {
    if (gOwnBlurView && gOwnBlurView.superview) return gOwnBlurView;
    Class mtCls = objc_getClass("MTMaterialView");
    if (!mtCls) { FFSLog("OWN skip: no MTMaterialView"); return nil; }
    UIView *container = FFSFindHomeContainer();
    if (!container) { FFSLog("OWN skip: no container"); return nil; }

    UIView *mv = nil;
    @try {
        SEL sel = sel_registerName("materialViewWithRecipe:configuration:");
        if ([mtCls respondsToSelector:sel]) {
            mv = ((id (*)(Class, SEL, NSInteger, NSInteger))objc_msgSend)(mtCls, sel, 1, 1);
        }
        if (!mv) mv = [[mtCls alloc] init];
    } @catch (NSException *e) {
        FFSLog("OWN create exception %s", [[e reason] UTF8String] ?: "?");
    }
    if (![mv isKindOfClass:[UIView class]]) { FFSLog("OWN skip: create nil"); return nil; }

    [mv setFrame:[container bounds]];
    [mv setAlpha:0.0];
    [mv setUserInteractionEnabled:NO];
    [mv setAutoresizingMask:UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight];
    [container insertSubview:mv atIndex:0];
    gOwnBlurView = mv;
    FFSLog("OWN created cls=%s", object_getClassName(mv));
    return mv;
}

static void FFSLocateBlur(void) {
    gBlurView = nil;
    gUsingOwn = NO;
    UIView *sys = FFSLocateSystemBlur();
    if (sys) { gBlurView = sys; return; }
    if (gFallback) {
        UIView *own = FFSEnsureOwnBlur();
        if (own) { gBlurView = own; gUsingOwn = YES; return; }
    }
    FFSLog("LOCATE none");
}

#pragma mark - 播放 / 复位

static void FFSReset(unsigned long tok) {
    if (tok != gPlayToken) return;
    gPlaying = NO;
    UIView *v = gBlurView;
    if (v) {
        if (gUsingOwn) {
            @try { [v setAlpha:0.0]; } @catch (NSException *e) {}
        } else {
            FFSNativeSet(v, gOrigWeighting >= 0 ? gOrigWeighting : 0.0);
            FFSWriteWeighting(v, gOrigWeighting >= 0 ? gOrigWeighting : 0.0);
            @try { [v setAlpha:gOrigAlpha]; } @catch (NSException *e) {}
        }
    }
    FFSLog("RESET tok=%lu", tok);
}

static void FFSStopBlur(void) {
    gPlayToken++;
    gPlaying = NO;
    UIView *v = gBlurView;
    if (v) {
        if (gUsingOwn) @try { [v setAlpha:0.0]; } @catch (NSException *e) {}
        else {
            FFSNativeSet(v, gOrigWeighting >= 0 ? gOrigWeighting : 0.0);
            FFSWriteWeighting(v, gOrigWeighting >= 0 ? gOrigWeighting : 0.0);
            @try { [v setAlpha:gOrigAlpha]; } @catch (NSException *e) {}
        }
    }
    FFSLog("STOP tok=%lu", gPlayToken);
}

static void FFSPlayBlur(void) {
    if (!gEnabled) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            FFSLocateBlur();
            UIView *v = gBlurView;
            if (!v) { FFSLog("PLAY skip: no blur view"); return; }

            gPlayToken++;
            gPlaying = YES;
            unsigned long tok = gPlayToken;

            if (!gHasOriginal || v != gBlurView) {
                gOrigAlpha = [v alpha];
                gOrigWeighting = FFSReadWeighting(v);
                gHasOriginal = YES;
            }

            FFSLog("PLAY tok=%lu cls=%s own=%d origW=%.3f origA=%.3f",
                   tok, object_getClassName(v), gUsingOwn, gOrigWeighting, gOrigAlpha);

            if (gUsingOwn) {
                // 兜底视图：没有原生驱动，靠 alpha 淡入淡出 + weighting 拉满
                FFSWriteWeighting(v, 1.0);
                [UIView animateWithDuration:0.10 animations:^{ [v setAlpha:0.75]; }];
            } else {
                // 系统层：优先用原生方法驱动到满，再补 KVC/alpha 保底
                BOOL native = FFSNativeSet(v, 1.0);
                FFSWriteWeighting(v, 1.0);
                [v setAlpha:1.0];
                FFSLog("PLAY native=%d", native);
            }

            // 转场约 0.5s；结束后复位并加看门狗
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.62 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ FFSReset(tok); });
        } @catch (NSException *e) {
            FFSLog("PLAY exception %s", [[e reason] UTF8String] ?: "?");
        }
    });
}

#pragma mark - 探测：进入后台时系统怎么驱动 backdrop（只在值变化时打点）

static CGFloat gLastObservedW = -999;
static CGFloat gLastObservedA = -999;

static void FFSObserveBackdrop(id v) {
    if (!gEnabled) return;
    @try {
        CGFloat w = (CGFloat)FFSReadWeighting(v);
        CGFloat a = [(UIView *)v alpha];
        if (w != gLastObservedW || a != gLastObservedA) {
            FFSLog("OBSERVE backdrop cls=%s w=%.3f a=%.3f",
                   object_getClassName(v), w, a);
            gLastObservedW = w; gLastObservedA = a;
        }
    } @catch (NSException *e) {}
}

// hook SBHomeScreenBackdropView 的 layoutSubviews：进后台/回桌面时系统改模糊，
// 我们在 %orig 之后采点，拿到系统原生驱动的真实 weighting/alpha。
static IMP gOrigBackdropLayout = NULL;
static void ffs_backdropLayout(id self, SEL _cmd) {
    if (gOrigBackdropLayout) ((void (*)(id, SEL))gOrigBackdropLayout)(self, _cmd);
    FFSObserveBackdrop(self);
}

#pragma mark - 转场信号 hook（运行时查找，不硬链私有类）

static IMP InstallVoidHook(const char *clsName, const char *selName, IMP repl, const char *tag) {
    Class cls = objc_getClass(clsName);
    if (!cls) { FFSLog("skip %s: no class %s", tag, clsName); return NULL; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { FFSLog("skip %s: no method %s %s", tag, clsName, selName); return NULL; }
    char *ret = method_copyReturnType(m);
    BOOL isVoid = ret && ret[0] == 'v';
    if (ret) free(ret);
    if (!isVoid) { FFSLog("skip %s: return not void %s %s", tag, clsName, selName); return NULL; }
    IMP orig = method_setImplementation(m, repl);
    FFSLog("hooked %s %s nargs=%d %s", tag, selName, method_getNumberOfArguments(m), orig ? "OK" : "NIL");
    return orig;
}

static IMP gOrigWillInt = NULL;
static IMP gOrigDidInt = NULL;
static IMP gOrigAnimCancel = NULL;
static int gHit = 0;

static NSString *FFSEventLabel(id req) {
    if (!req) return nil;
    @try {
        id l = [req valueForKey:@"_eventLabel"];
        if ([l isKindOfClass:[NSString class]]) return (NSString *)l;
    } @catch (NSException *e) {}
    return nil;
}

static void ffs_willInterrupt(id self, SEL _cmd, id req) {
    if (gEnabled) {
        @try {
            NSString *label = FFSEventLabel(req);
            if ([label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"]) {
                gHit++; FFSLog("HIT#%d LAUNCH label=%s", gHit, [label UTF8String] ?: "?");
                FFSPlayBlur();
            }
        } @catch (NSException *e) {}
    }
    if (gOrigWillInt) ((void (*)(id, SEL, id))gOrigWillInt)(self, _cmd, req);
}

static void ffs_didInterrupt(id self, SEL _cmd, id reason) {
    if (gEnabled) {
        @try {
            NSString *rs = [reason isKindOfClass:[NSString class]] ? (NSString *)reason : [reason description];
            if ([rs containsString:@"transition request"] || [rs containsString:@"Home"] ||
                [rs containsString:@"gesture"] || [rs containsString:@"switcher"]) {
                gHit++; FFSLog("HIT#%d CLOSE reason=%s", gHit, [rs UTF8String] ?: "?");
                FFSPlayBlur();
            }
        } @catch (NSException *e) {}
    }
    if (gOrigDidInt) ((void (*)(id, SEL, id))gOrigDidInt)(self, _cmd, reason);
}

static void ffs_animCancel(id self, SEL _cmd) {
    if (gEnabled) {
        gHit++; FFSLog("HIT#%d ANIM-CANCEL", gHit);
        FFSPlayBlur();
    }
    if (gOrigAnimCancel) ((void (*)(id, SEL))gOrigAnimCancel)(self, _cmd);
}

#pragma mark - HalFiPad 两处修复（受主开关控制）

// 1) dock 边界：给 dock background 设连续圆角 + 裁剪，修复打开动画看到边界
static IMP gOrigDockLayout = NULL;
static void ffs_dockLayout(id self, SEL _cmd) {
    if (gOrigDockLayout) ((void (*)(id, SEL))gOrigDockLayout)(self, _cmd);
    if (!gEnabled) return;
    @try {
        UIView *bg = FFSIvar(self, "_backgroundView");
        if (bg && [bg respondsToSelector:sel_registerName("_setContinuousCornerRadius:")]) {
            ((void (*)(id, SEL, double))objc_msgSend)(bg, sel_registerName("_setContinuousCornerRadius:"), 0.0);
            [bg setClipsToBounds:YES];
        }
    } @catch (NSException *e) {}
}

// 2) 尾帧圆角：转场期间 displayCornerRadius 返回 0，结束恢复。
//    只在 gPlayToken 有效（正在播放）时返回 0，不影响全局圆角。
static IMP gOrigCorner = NULL;
static CGFloat ffs_displayCornerRadius(id self, SEL _cmd) {
    if (gEnabled && gPlaying) return 0.0;
    if (gOrigCorner) return ((CGFloat (*)(id, SEL))gOrigCorner)(self, _cmd);
    return 0.0;
}

#pragma mark - 偏好变更

static void FFSPrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef ui) {
    FFSLoadPrefs();
    if (!gEnabled) FFSStopBlur();
    FFSLog("prefs enabled=%d fallback=%d", gEnabled, gFallback);
}

#pragma mark - init

__attribute__((constructor)) static void FFSInit(void) {
    @autoreleasepool {
        FFSInitLog();
        FFSLoadPrefs();
        FFSLog("=== FullScreenFeatures v2.2 enabled=%d fallback=%d ===", gEnabled, gFallback);
        FFSLog("LOGPATH %s", gLogPath ? gLogPath : "(none)");

        // 转场信号（即使关闭也装，保证开关实时生效；hook 内 gEnabled 判断）
        gOrigWillInt = InstallVoidHook("SBWorkspaceTransaction", "_willInterruptForTransitionRequest:", (IMP)ffs_willInterrupt, "launch");
        gOrigDidInt = InstallVoidHook("SBUIAnimationController", "_didInterruptWithReason:", (IMP)ffs_didInterrupt, "close");
        gOrigAnimCancel = InstallVoidHook("SBHomeScreenIconTransitionAnimator", "cancel", (IMP)ffs_animCancel, "animCancel");

        // 后台模糊层探测：采系统进后台时原生驱动的 weighting/alpha
        gOrigBackdropLayout = InstallVoidHook("SBHomeScreenBackdropView", "layoutSubviews", (IMP)ffs_backdropLayout, "backdropProbe");

        // HalFiPad 两处修复
        gOrigDockLayout = InstallVoidHook("SBDockView", "layoutSubviews", (IMP)ffs_dockLayout, "dockFix");

        // displayCornerRadius 返回 CGFloat，单独装
        Class tc = objc_getClass("UITraitCollection");
        if (tc) {
            SEL sel = sel_registerName("displayCornerRadius");
            Method m = class_getInstanceMethod(tc, sel);
            if (m) {
                gOrigCorner = method_setImplementation(m, (IMP)ffs_displayCornerRadius);
                FFSLog("hooked displayCornerRadius %s", gOrigCorner ? "OK" : "NIL");
            } else FFSLog("skip displayCornerRadius: no method");
        } else FFSLog("skip displayCornerRadius: no class");

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, FFSPrefsChanged, CFSTR("com.roxy.fullscreenfeatures/prefschanged"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        FFSLog("=== init done ===");
    }
}
