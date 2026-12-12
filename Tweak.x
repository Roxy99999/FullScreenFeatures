// FullScreenFeatures — 全面屏功能 v2.1（iOS 15.4.1 / 非全面屏机型，如 iPhone SE2）
//
// 目标：把全面屏机型在「桌面启动 / 关闭 App」转场时那层背景模糊，移植到非全面屏机型。
//
// v2.1 相比 v2.0 的三处关键修复：
//   1) 隐根（RootHide）兼容：日志与停用开关路径不再硬编码 /var/jb。
//      RootHide 的越狱根是随机化的伪路径，写死 /var/jb 会导致日志永远写不进、
//      停用开关永远读不到。改为优先用真实用户目录 /var/mobile（rootless 与
//      RootHide 下都稳定存在），再逐个兜底到 /var/jb、/tmp。
//   2) 模糊载体改为「系统原生 MTMaterialView」多层兜底，并同时驱动 alpha + weighting：
//      v2.0 只改 alpha，若该 material 的 weighting=0 / recipe 无 blurRadius，
//      改 alpha 也不会出现任何模糊。v2.1 会确保视图有有效模糊配置。
//   3) recipe 层增强（对应用户需求「复制文件夹打开时那层模糊的参数」）：
//      系统里 folderExpandedBackgroundHome / homeScreenBackdrop 这类 recipe 自带
//      blurRadius。v2.1 在 recipe 初始化时，把目标 recipe 的 blurRadius 提升到
//      一个可见值（只增不减），让「文件夹展开那层模糊」的同一套渲染参数
//      也能用在 App 转场的 backdrop 上。
//
// 层级安全（对照 ParallelLaunchAnimation v3.0 崩溃教训）：
//   - 自建模糊 view 只 addSubview 到桌面视图树最底层，不摘走、不移动任何系统视图
//   - 系统已有的 backdrop material 只改 alpha / weighting，不动层级
//   - 看不到就什么都不做；每个 hook 都在 @try/@catch 内；token + 看门狗保证复位
//
// 作者：Roxy99999

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <string.h>

#pragma mark - 日志（隐根兼容：多候选路径，谁可写用谁）

static const char *kLogCandidates[] = {
    "/var/mobile/Documents/FFS_v21.log",   // 真实用户目录：rootless / RootHide 都稳定
    "/var/mobile/FFS_v21.log",
    "/var/jb/var/mobile/Documents/FFS_v21.log",
    "/var/jb/tmp/FFS_v21.log",
    "/tmp/FFS_v21.log",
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

// 停用开关同样兼容隐根
static BOOL FFSIsDisabled(void) {
    const char *paths[] = {
        "/var/mobile/.ffs_disabled",
        "/var/jb/var/mobile/.ffs_disabled",
    };
    for (unsigned i = 0; i < sizeof(paths)/sizeof(paths[0]); i++) {
        FILE *f = fopen(paths[i], "r");
        if (f) { fclose(f); return YES; }
    }
    return NO;
}

#pragma mark - 偏好

static BOOL gEnabled = YES;
static int   gIntensity = 35;      // 模糊强度百分比 0~100 → alpha / weighting
static double gDuration = 0.45;    // 模糊保持时长（秒）

static BOOL FFSReadEnabled(void) {
    BOOL on = YES;
    CFTypeRef v = CFPreferencesCopyAppValue(CFSTR("enabled"), CFSTR("com.roxy.fullscreenfeatures"));
    if (v) {
        if (CFGetTypeID(v) == CFBooleanGetTypeID()) on = CFBooleanGetValue((CFBooleanRef)v);
        CFRelease(v);
    }
    return on;
}

static double FFSReadNumber(CFStringRef key, double def, double min, double max) {
    double out = def;
    CFTypeRef v = CFPreferencesCopyAppValue(key, CFSTR("com.roxy.fullscreenfeatures"));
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
    CFPreferencesAppSynchronize(CFSTR("com.roxy.fullscreenfeatures"));
    gEnabled = FFSReadEnabled() && !FFSIsDisabled();
    gIntensity = (int)FFSReadNumber(CFSTR("intensity"), 35, 0, 100);
    gDuration  = FFSReadNumber(CFSTR("duration"), 0.45, 0.1, 1.2);
}

#pragma mark - 系统树里定位模糊载体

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

static BOOL FFSIsMaterialClass(const char *cn) {
    if (!cn) return NO;
    return strstr(cn, "Material") != NULL || strstr(cn, "WallpaperEffect") != NULL;
}

// 在给定视图子树里找 MTMaterialView / WallpaperEffectView
static UIView *FFSFindMaterialIn(UIView *host) {
    if (!host || ![host isKindOfClass:[UIView class]]) return nil;
    const char *names[] = { "_materialView", "_backdropView", "_material", "_blurView", "_wallpaperEffectView" };
    for (int i = 0; i < 5; i++) {
        id v = FFSIvar(host, names[i]);
        if ([v isKindOfClass:[UIView class]] && FFSIsMaterialClass(object_getClassName(v))) {
            FFSLog("FIND ivar %s cls=%s", names[i], object_getClassName(v) ?: "?");
            return (UIView *)v;
        }
    }
    NSMutableArray *stack = [NSMutableArray arrayWithArray:[host subviews]];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if (FFSIsMaterialClass(object_getClassName(v))) {
            FFSLog("FIND tree cls=%s", object_getClassName(v) ?: "?");
            return v;
        }
        [stack addObjectsFromArray:[v subviews]];
    }
    return nil;
}

// 找桌面容器（SBHomeScreenView 优先，退回 SBIconContentView）
static UIView *FFSFindHomeContainer(void) {
    NSArray *wins = [[UIApplication sharedApplication] windows];
    Class homeCls = objc_getClass("SBHomeScreenView");
    Class iconCls = objc_getClass("SBIconContentView");
    for (UIWindow *w in wins) {
        if (homeCls) {
            NSMutableArray *stack = [NSMutableArray arrayWithArray:[w subviews]];
            while (stack.count) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                if ([v isKindOfClass:homeCls]) { FFSLog("CONTAINER cls=%s", object_getClassName(v)); return v; }
                [stack addObjectsFromArray:[v subviews]];
            }
        }
    }
    for (UIWindow *w in wins) {
        if (iconCls) {
            NSMutableArray *stack = [NSMutableArray arrayWithArray:[w subviews]];
            while (stack.count) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                if ([v isKindOfClass:iconCls]) { FFSLog("CONTAINER fallback cls=%s", object_getClassName(v)); return v; }
                [stack addObjectsFromArray:[v subviews]];
            }
        }
    }
    return nil;
}

#pragma mark - 模糊视图（系统已有优先，否则自建系统原生 MTMaterialView）

static __weak UIView *gBlurView = nil;         // 当前正在驱动的模糊视图（系统或自建）
static UIView *gOwnBlurView = nil;             // 自建视图强引用，常驻桌面底层
static BOOL gUsingSystemView = NO;             // YES=系统视图(还原原值) NO=自建(淡出到0)
static unsigned long gPlayToken = 0;
static CGFloat gOrigAlpha = 0.0;
static double gOrigWeighting = -1.0;
static BOOL gHasOriginal = NO;

// 懒加载：创建一张系统原生 MTMaterialView，放到桌面视图树最底层
static UIView *FFSEnsureOwnBlur(UIView *container) {
    if (gOwnBlurView && gOwnBlurView.superview == container) return gOwnBlurView;

    Class mtCls = objc_getClass("MTMaterialView");
    if (!mtCls) { FFSLog("OWN skip: no MTMaterialView class"); return nil; }

    UIView *mv = nil;
    @try {
        SEL sel = sel_registerName("materialViewWithRecipe:configuration:");
        if ([mtCls respondsToSelector:sel]) {
            mv = ((id (*)(Class, SEL, NSInteger, NSInteger))objc_msgSend)(mtCls, sel, 1, 1);
        }
        if (!mv) mv = [[mtCls alloc] init];
    } @catch (NSException *e) {
        FFSLog("OWN create exception: %s", [[e reason] UTF8String] ?: "?");
    }
    if (![mv isKindOfClass:[UIView class]]) { FFSLog("OWN skip: create nil"); return nil; }

    [mv setAlpha:0.0];
    [mv setUserInteractionEnabled:NO];
    [mv setAutoresizingMask:UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight];
    [container insertSubview:mv atIndex:0];   // 最底层，不遮挡图标与转场动画
    gOwnBlurView = mv;
    FFSLog("OWN created cls=%s alpha=%.2f", object_getClassName(mv) ?: "?", [mv alpha]);
    return mv;
}

static void FFSLocateBlur(void) {
    gBlurView = nil;
    gUsingSystemView = NO;

    // 1) 系统已有 backdrop material（最接近全面屏原生）
    Class bdCls = objc_getClass("SBHomeScreenBackdropView");
    if (!bdCls) bdCls = objc_getClass("_SBHomeScreenBackdropView");
    UIView *host = nil;
    if (bdCls) {
        for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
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
        UIView *mat = FFSFindMaterialIn(host);
        if (mat) {
            gBlurView = mat;
            gUsingSystemView = YES;
            FFSLog("LOCATE system backdrop cls=%s alpha=%.2f", object_getClassName(mat) ?: "?", [mat alpha]);
            return;
        }
    }

    // 2) 自建系统原生 material，挂到桌面容器底层
    UIView *container = FFSFindHomeContainer();
    if (container) {
        UIView *own = FFSEnsureOwnBlur(container);
        if (own) {
            gBlurView = own;
            gUsingSystemView = NO;
            FFSLog("LOCATE own material cls=%s", object_getClassName(own) ?: "?");
            return;
        }
    }
    FFSLog("LOCATE none");
}

#pragma mark - 播放：alpha + weighting 一起驱动，token + 看门狗

static void FFSSetWeighting(UIView *v, double w) {
    @try { [v setValue:@(w) forKey:@"weighting"]; } @catch (NSException *e) {}
}

static void FFSResetBlur(unsigned long tok) {
    if (tok != gPlayToken) return;
    UIView *v = gBlurView;
    if (v) {
        @try { [v setAlpha:gUsingSystemView ? gOrigAlpha : 0.0]; } @catch (NSException *e) {}
        if (gUsingSystemView && gOrigWeighting >= 0) FFSSetWeighting(v, gOrigWeighting);
    }
    FFSLog("RESET tok=%lu to=%.2f", tok, gUsingSystemView ? gOrigAlpha : 0.0);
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
                gOrigAlpha = [v alpha];
                gHasOriginal = YES;
                @try {
                    id w = [v valueForKey:@"weighting"];
                    if ([w isKindOfClass:[NSNumber class]]) gOrigWeighting = [(NSNumber *)w doubleValue];
                } @catch (NSException *e) {}
            }
            FFSLog("PLAY tok=%lu cls=%s sys=%d orig=%.2f target=%.2f hold=%.2f",
                   tok, object_getClassName(v) ?: "?", gUsingSystemView, gOrigAlpha, target, hold);

            // weighting 拉满保证模糊一定渲染（v2.0 只改 alpha 没模糊，就是因为
            // 这层 material 的 weighting 可能是 0）；强度完全由 alpha 控制，语义清晰。
            FFSSetWeighting(v, 1.0);
            [UIView animateWithDuration:0.08 animations:^{
                if (tok != gPlayToken) return;
                [v setAlpha:target];
            } completion:^(BOOL finished) {
                if (tok != gPlayToken) return;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (tok != gPlayToken) return;
                    [UIView animateWithDuration:0.22 animations:^{
                        [v setAlpha:gUsingSystemView ? gOrigAlpha : 0.0];
                    } completion:^(BOOL f) {
                        FFSResetBlur(tok);
                    }];
                });
            }];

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
    if (v) @try { [v setAlpha:gUsingSystemView ? gOrigAlpha : 0.0]; } @catch (NSException *e) {}
    FFSLog("STOP tok=%lu", gPlayToken);
}

static void FFSPrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef ui) {
    FFSLoadPrefs();
    if (!gEnabled) FFSStopBlur();
    FFSLog("prefs changed enabled=%d intensity=%d duration=%.2f", gEnabled, gIntensity, gDuration);
}

#pragma mark - recipe 层：复制「文件夹展开模糊」的 blurRadius 参数到 App 转场 backdrop

@interface MTRecipeMaterialSettings : NSObject
- (id)initWithRecipeName:(id)arg1 andDescription:(id)arg2 descendantDescriptions:(id)arg3 bundle:(id)arg4;
- (id)initWithRecipeName:(id)arg1 andDescription:(id)arg2 descendantDescriptions:(id)arg3;
@end

static BOOL FFSIsBlurRecipe(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) return NO;
    // 应用后台 / 文件夹展开：这两类 recipe 的模糊参数我们要复用
    return [name containsString:@"homeScreenBackdrop"] ||
           [name containsString:@"folderExpandedBackgroundHome"];
}

// 递归把 description 里所有 blurRadius 提升到至少 kMinBlur（只增不减，保留系统其它字段）
static double const kMinBlur = 18.0;
static id FFSBoostBlur(id obj, BOOL *changed) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSMutableDictionary *md = nil;
        for (NSString *key in dict) {
            id val = dict[key];
            if ([key isEqualToString:@"blurRadius"] && [val isKindOfClass:[NSNumber class]]) {
                double cur = [(NSNumber *)val doubleValue];
                if (cur < kMinBlur) {
                    if (!md) md = [dict mutableCopy];
                    md[key] = @(kMinBlur);
                    if (changed) *changed = YES;
                }
            } else {
                id rw = FFSBoostBlur(val, changed);
                if (rw != val) {
                    if (!md) md = [dict mutableCopy];
                    md[key] = rw;
                }
            }
        }
        return md ? md : obj;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        NSArray *arr = (NSArray *)obj;
        NSMutableArray *ma = nil;
        for (NSUInteger i = 0; i < arr.count; i++) {
            id rw = FFSBoostBlur(arr[i], changed);
            if (rw != arr[i]) {
                if (!ma) ma = [arr mutableCopy];
                ma[i] = rw;
            }
        }
        return ma ? ma : obj;
    }
    return obj;
}

static IMP gOrigRecipe4 = NULL;
static IMP gOrigRecipe3 = NULL;

static id ffs_recipe4(id self, SEL cmd, id name, id desc, id descs, id bundle) {
    if (gEnabled && FFSIsBlurRecipe(name)) {
        BOOL ch = NO;
        desc  = FFSBoostBlur(desc, &ch);
        descs = FFSBoostBlur(descs, &ch);
        if (ch) FFSLog("RECIPE boost name=%s", [name UTF8String] ?: "?");
    }
    if (gOrigRecipe4) return ((id (*)(id, SEL, id, id, id, id))gOrigRecipe4)(self, cmd, name, desc, descs, bundle);
    return nil;
}

static id ffs_recipe3(id self, SEL cmd, id name, id desc, id descs) {
    if (gEnabled && FFSIsBlurRecipe(name)) {
        BOOL ch = NO;
        desc  = FFSBoostBlur(desc, &ch);
        descs = FFSBoostBlur(descs, &ch);
        if (ch) FFSLog("RECIPE boost3 name=%s", [name UTF8String] ?: "?");
    }
    if (gOrigRecipe3) return ((id (*)(id, SEL, id, id, id))gOrigRecipe3)(self, cmd, name, desc, descs);
    return nil;
}

static IMP FFSInstallId(const char *clsName, const char *selName, int nargs, IMP repl) {
    Class cls = objc_getClass(clsName);
    if (!cls) { FFSLog("skip class %s", clsName); return NULL; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { FFSLog("skip method %s %s", clsName, selName); return NULL; }
    if (method_getNumberOfArguments(m) != nargs) { FFSLog("skip nargs %s %s", clsName, selName); return NULL; }
    char *ret = method_copyReturnType(m);
    BOOL isObj = ret && ret[0] == '@';
    if (ret) free(ret);
    if (!isObj) { FFSLog("skip return %s %s", clsName, selName); return NULL; }
    IMP orig = method_setImplementation(m, repl);
    FFSLog("hooked %s %s %s", clsName, selName, orig ? "OK" : "NIL");
    return orig;
}

#pragma mark - 转场信号 hook（运行时查找，不硬链私有类）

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
        FFSLog("=== FullScreenFeatures v2.1 loaded enabled=%d intensity=%d duration=%.2f ===",
               gEnabled, gIntensity, gDuration);
        FFSLog("LOGPATH %s", gLogPath ? gLogPath : "(none)");

        // recipe 层：复制文件夹/应用后台模糊的 blurRadius 参数（先装，转场前生效）
        gOrigRecipe4 = FFSInstallId("MTRecipeMaterialSettings",
                        "initWithRecipeName:andDescription:descendantDescriptions:bundle:", 6, (IMP)ffs_recipe4);
        gOrigRecipe3 = FFSInstallId("MTRecipeMaterialSettings",
                        "initWithRecipeName:andDescription:descendantDescriptions:", 5, (IMP)ffs_recipe3);

        // 即使当前关闭也装 hook，保证设置开关能实时开/关；关闭时 hook 内直接透传。
        gOrigWillInt = FFSInstallVoid("SBWorkspaceTransaction",
                                      "_willInterruptForTransitionRequest:", (IMP)ffs_willInterrupt);
        gOrigDidInt  = FFSInstallVoid("SBUIAnimationController",
                                      "_didInterruptWithReason:", (IMP)ffs_didInterrupt);
        gOrigAnimCancel = FFSInstallVoid("SBHomeScreenIconTransitionAnimator",
                                         "cancel", (IMP)ffs_animCancel);

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, FFSPrefsChanged, CFSTR("com.roxy.fullscreenfeatures/prefschanged"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        FFSLog("=== init done ===");
    }
}
