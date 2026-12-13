#import "FFSRootListController.h"
#import <UIKit/UIKit.h>
#import <spawn.h>
#import <unistd.h>

extern char **environ;

@implementation FFSRootListController

- (NSBundle *)bundle {
    return [NSBundle bundleForClass:[self class]];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)respring {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"注销 SpringBoard"
                                                                 message:@"将重启用户空间使设置立即生效，确定继续？"
                                                          preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *cancel = [UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil];
    __weak typeof(self) weakSelf = self;
    UIAlertAction *confirm = [UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf doRespring];
    }];
    [alert addAction:cancel];
    [alert addAction:confirm];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)doRespring {
    char * const argv[] = { "killall", "-9", "SpringBoard", NULL };
    const char *paths[] = { "/var/jb/usr/bin/killall", "/usr/bin/killall", NULL };
    for (int i = 0; paths[i] != NULL; i++) {
        if (access(paths[i], X_OK) != 0) continue;
        pid_t pid = -1;
        posix_spawn(&pid, paths[i], NULL, NULL, argv, environ);
        break;
    }
}

- (void)resetPrefs {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"重置插件参数"
                                                                 message:@"将本插件所有设置恢复默认（模糊开启、垫底关闭、控制中心扩展开启且为 3 行），确定继续？"
                                                          preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *cancel = [UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil];
    __weak typeof(self) weakSelf = self;
    UIAlertAction *confirm = [UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        CFStringRef domain = CFSTR("com.roxy.fullscreenfeatures");
        // 清掉所有已知键，恢复默认值
        const CFStringRef keys[] = {
            CFSTR("enabled"), CFSTR("fallback"), CFSTR("intensity"), CFSTR("duration"),
            CFSTR("ccEnabled"), CFSTR("ccRows"), CFSTR("ccShift")
        };
        for (int i = 0; i < 7; i++) CFPreferencesSetAppValue(keys[i], NULL, domain);
        CFPreferencesAppSynchronize(domain);

        // 同时删除 plist 文件本体（兼容 rootless / 隐根两种位置）
        NSArray *paths = @[
            @"/var/mobile/Library/Preferences/com.roxy.fullscreenfeatures.plist",
            @"/var/jb/var/mobile/Library/Preferences/com.roxy.fullscreenfeatures.plist"
        ];
        for (NSString *p in paths) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
                [[NSFileManager defaultManager] removeItemAtPath:p error:nil];
            }
        }

        // 通知 SpringBoard 重载偏好并刷新本页 UI
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            CFSTR("com.roxy.fullscreenfeatures/prefschanged"), NULL, NULL, YES);
        [weakSelf reloadSpecifiers];
    }];
    [alert addAction:cancel];
    [alert addAction:confirm];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)followAuthor {
    NSURL *appURL = [NSURL URLWithString:@"coolmarket://u/3537755"];
    NSURL *webURL = [NSURL URLWithString:@"http://www.coolapk.com/u/3537755"];
    UIApplication *app = [UIApplication sharedApplication];
    [app openURL:appURL options:@{} completionHandler:^(BOOL success) {
        if (!success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [app openURL:webURL options:@{} completionHandler:nil];
            });
        }
    }];
}

@end
