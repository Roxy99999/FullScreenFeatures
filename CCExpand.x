// FullScreenFeatures — 控制中心快捷开关扩展 (CCExpand.x)
// iOS 15.4.1 / 非全面屏机型 (如 iPhone SE2)
//
// 需求：非全面屏控制中心底部矩形快捷开关默认只显示 2 行 × 4 个，太少。
//       扩展到可完整显示 3 行（行数可配 2/3/4），保持开关原有尺寸不压缩，
//       需要时把内容整体向上移动一个可调距离，给新增的行腾出垂直空间。
//
// 机制（依据 iOS 15.5 ControlCenterUI 私有头文件及已验证 tweak 实现）：
//   iOS 15 控制中心开关由 CCUIControlCenterPositionProvider 的布局引擎排布，
//   CCUILayoutSize.height 就是网格行数（width 是列数）。把 sizeLimit /
//   maximumSize 的 height 提到目标行数即可多排一行；不动每个 module 的
//   sizeValue，所以开关尺寸保持原样，不会压缩。
//   整体上移：iOS 15 上没有 CCUIControlCenterPageContentViewController，
//   实际承载开关网格的是 CCUIModuleCollectionView；在
//   CCUIModuleCollectionViewController 布局完成后对它施加向上平移。
//
// 所有 hook 都是运行时动态安装 / %hook 私有类，类不存在时自动跳过，不会崩溃。
// 偏好域与主 tweak 共用 com.roxy.fullscreenfeatures：
//   ccEnabled (BOOL, 默认 YES)   控制中心扩展总开关
//   ccRows    (整数, 默认 3)     显示的快捷开关行数 (2/3/4)
//   ccShift   (浮点, 默认 44)    内容整体向上移动距离(pt)，0=不移动
//
// 作者：Roxy99999

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - 偏好

static BOOL cceEnabled = YES;
static NSInteger cceRows = 3;
static CGFloat cceShift = 44.0;

static BOOL CCEReadBool(CFStringRef key, BOOL def) {
    BOOL out = def;
    CFTypeRef v = CFPreferencesCopyAppValue(key, CFSTR("com.roxy.fullscreenfeatures"));
    if (v) {
        if (CFGetTypeID(v) == CFBooleanGetTypeID()) out = CFBooleanGetValue((CFBooleanRef)v);
        CFRelease(v);
    }
    return out;
}

static NSInteger CCEReadInt(CFStringRef key, NSInteger def) {
    NSInteger out = def;
    CFTypeRef v = CFPreferencesCopyAppValue(key, CFSTR("com.roxy.fullscreenfeatures"));
    if (v) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberNSIntegerType, &out);
        CFRelease(v);
    }
    return out;
}

static CGFloat CCEReadDouble(CFStringRef key, CGFloat def) {
    double out = (double)def;
    CFTypeRef v = CFPreferencesCopyAppValue(key, CFSTR("com.roxy.fullscreenfeatures"));
    if (v) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &out);
        CFRelease(v);
    }
    return (CGFloat)out;
}

static void CCEReloadPrefs(void) {
    CFPreferencesAppSynchronize(CFSTR("com.roxy.fullscreenfeatures"));
    cceEnabled = CCEReadBool(CFSTR("ccEnabled"), YES);
    cceRows = CCEReadInt(CFSTR("ccRows"), 3);
    if (cceRows < 2) cceRows = 2;
    if (cceRows > 4) cceRows = 4;
    cceShift = CCEReadDouble(CFSTR("ccShift"), 44.0);
    if (cceShift < 0) cceShift = 0;
    if (cceShift > 120) cceShift = 120;
}

#pragma mark - 布局结构体（与 CCUILayoutSize / CCUILayoutPoint 一致，均为两个 NSUInteger）

typedef struct {
    unsigned long long width;
    unsigned long long height;
} CCExpandLayoutSize;

typedef struct {
    unsigned long long x;
    unsigned long long y;
} CCExpandLayoutPoint;

#pragma mark - 行数扩展

%group CCERows

// 布局规则的网格上限：把 height（行数）提到目标行数。
// 只改 height，width 保持系统原值，因此每行仍是原来的列数、图标不会被压缩。
%hook CCUIControlCenterPositionProviderPackingRule
- (id)initWithPackFrom:(unsigned long long)from
           packingOrder:(unsigned long long)order
              sizeLimit:(CCExpandLayoutSize)limit
{
    if (cceEnabled && limit.height < (unsigned long long)cceRows) {
        limit.height = (unsigned long long)cceRows;
    }
    return %orig;
}
%end

// 生成每个 module 的 rect：同样抬高 maximumSize.height。
%hook CCUIControlCenterPositionProvider
- (id)_generateRectByIdentifierWithOrderedIdentifiers:(NSArray *)identifiers
                                         orderedSizes:(NSArray *)sizes
                                         packingOrder:(unsigned long long)order
                                         startPosition:(CCExpandLayoutPoint)start
                                          maximumSize:(CCExpandLayoutSize)max
                                     outputLayoutSize:(CCExpandLayoutSize *)out
{
    if (cceEnabled && max.height < (unsigned long long)cceRows) {
        max.height = (unsigned long long)cceRows;
    }
    return %orig;
}
%end

%end // CCERows

#pragma mark - 整体上移

static void CCEApplyShift(UIView *view) {
    if (!cceEnabled || cceShift <= 0 || !view) return;
    @try {
        CGAffineTransform want = CGAffineTransformMakeTranslation(0.0, -cceShift);
        if (!CGAffineTransformEqualToTransform(view.transform, want)) {
            view.transform = want;
        }
    } @catch (NSException *e) {}
}

// iOS 15：moduleCollectionView 是真正承载开关网格的 view。
%group CCEShiftIOS15

%hook CCUIModuleCollectionViewController
- (void)viewDidLayoutSubviews {
    %orig;
    @try {
        UIView *grid = (UIView *)[(id)self performSelector:@selector(moduleCollectionView)];
        CCEApplyShift(grid);
    } @catch (NSException *e) {}
}
%end

%end // CCEShiftIOS15

// 兼容老系统（iOS 14 及以前）的页面内容控制器。
%group CCEShiftLegacy

%hook CCUIControlCenterPageContentViewController
- (void)viewDidLayoutSubviews {
    %orig;
    CCEApplyShift(((UIViewController *)self).view);
}
%end

%end // CCEShiftLegacy

#pragma mark - 偏好变更回调

static void CCPrefsChanged(CFNotificationCenterRef center, void *observer,
                           CFStringRef name, const void *object,
                           CFDictionaryRef userInfo) {
    CCEReloadPrefs();
}

#pragma mark - init

__attribute__((constructor)) static void CCEInit(void) {
    @autoreleasepool {
        CCEReloadPrefs();

        // 行数 hook：类存在才初始化，缺失时 Logos 会自动跳过，不崩
        Class ruleCls = objc_getClass("CCUIControlCenterPositionProviderPackingRule");
        Class providerCls = objc_getClass("CCUIControlCenterPositionProvider");
        if (ruleCls || providerCls) {
            %init(CCERows);
        }

        // 上移 hook：iOS 15 用 CCUIModuleCollectionViewController；
        // 老系统退回 CCUIControlCenterPageContentViewController。
        // 只安装其中一个 group，避免父/子 view 同时平移导致位移翻倍。
        if (objc_getClass("CCUIModuleCollectionViewController")) {
            %init(CCEShiftIOS15);
        } else if (objc_getClass("CCUIControlCenterPageContentViewController")) {
            %init(CCEShiftLegacy);
        }

        // 偏好实时刷新（与主 tweak 同一通知）
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            CCPrefsChanged,
            CFSTR("com.roxy.fullscreenfeatures/prefschanged"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}
