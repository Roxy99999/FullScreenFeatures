// FullScreenFeatures — 控制中心快捷开关扩展 (CCExpand.x)
// iOS 15.4.1 / 非全面屏机型 (如 iPhone SE2)
//
// 需求：非全面屏控制中心底部矩形快捷开关默认只显示 2 行 × 4 个，太少。
//       扩展到可完整显示 3 行（行数可配 2/3/4），保持开关原有尺寸不压缩，
//       需要时把内容整体向上移动一个可调距离，给新增的行腾出垂直空间。
//
// 机制（来自 Oh My Insets / CCAster 等已验证实现）：
//   iOS 15 控制中心开关由 CCUIControlCenterPositionProvider 的布局引擎排布，
//   sizeLimit / maximumSize 的 height 决定网格能排几行。把 height 提到目标
//   行数即可多排一行；不动 itemEdgeSize，所以开关尺寸保持原样。
//   整体上移：对页面内容 view 施加 translation transform。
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

#pragma mark - 布局结构体

typedef struct {
    unsigned long long width;
    unsigned long long height;
} CCExpandLayoutSize;

typedef struct {
    unsigned long long width;
    unsigned long long height;
} CCExpandLayoutPoint;

#pragma mark - 行数扩展

%group CCERows

// 布局规则的网格上限：把 height 提到目标行数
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

// 生成每个 module 的 rect：把 maximumSize.height 提到目标行数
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

%group CCEShift

// 页面内容控制器承载开关网格；布局完成后施加向上的平移。
// transform 不影响 autolayout 的布局计算（只是在渲染层平移），不会造成循环。
%hook CCUIControlCenterPageContentViewController
- (void)viewDidLayoutSubviews {
    %orig;
    if (!cceEnabled || cceShift <= 0) return;
    @try {
        UIView *v = ((UIViewController *)self).view;
        CGAffineTransform want = CGAffineTransformMakeTranslation(0.0, -cceShift);
        if (!CGAffineTransformEqualToTransform(v.transform, want)) {
            v.transform = want;
        }
    } @catch (NSException *e) {}
}
%end

%end // CCEShift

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

        // 上移 hook：总是安装，是否平移由 cceShift 内部判断，
        // 这样运行时把上移距离从 0 调大也能立即生效
        if (objc_getClass("CCUIControlCenterPageContentViewController")) {
            %init(CCEShift);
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
