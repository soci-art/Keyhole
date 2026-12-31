//  SceneDelegate.m

#import "SceneDelegate.h"
#import "ViewController.h"
#import "AppInject.h"
#import "Prefs.h"

@interface SceneDelegate ()

@end

// Supported systems: iOS 27.0 - 27.2.1 only.
static BOOL os_supported(void) {
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    if (v.majorVersion != 27) return NO;
    if (v.minorVersion < 2) return YES;
    if (v.minorVersion == 2) return v.patchVersion <= 1;
    return NO;
}

// Shown instead of the tabs when the system is outside 27.0 - 27.2.1.
@interface UnsupportedViewController : UIViewController
@end
@implementation UnsupportedViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel *label = [UILabel new];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    label.textColor = UIColor.labelColor;
    label.text = [NSString stringWithFormat:T(@"This iOS version is not supported\n\nOnly iOS 27.0 – 27.2.1 is supported\nCurrent system: %@"),
                  NSProcessInfo.processInfo.operatingSystemVersionString];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [label.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [label.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:24],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-24],
    ]];
}
@end

@implementation SceneDelegate


- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    static dispatch_once_t once; dispatch_once(&once, ^{ prefs_keep_copy(); });
    if (!os_supported()) {
        self.window.rootViewController = [UnsupportedViewController new];
        return;
    }
    // two tabs: the log with the actions, and the apps (choose an app, pick dylibs, inject)
    UINavigationController *log = [[UINavigationController alloc] initWithRootViewController:[MainViewController new]];
    log.tabBarItem = [[UITabBarItem alloc] initWithTitle:T(@"Log") image:[UIImage systemImageNamed:@"text.alignleft"] tag:0];
    UINavigationController *apps = [[UINavigationController alloc] initWithRootViewController:[AppsViewController new]];
    apps.tabBarItem = [[UITabBarItem alloc] initWithTitle:T(@"Apps") image:[UIImage systemImageNamed:@"app.badge.checkmark"] tag:1];
    UITabBarController *tabs = [UITabBarController new]; tabs.viewControllers = @[log, apps];
    if ([NSProcessInfo.processInfo.arguments containsObject:@"tab=apps"]) tabs.selectedIndex = 1;
    self.window.rootViewController = tabs;
    [log.viewControllers.firstObject loadViewIfNeeded];      // the log's controller reads the launch arguments, whichever tab is in front
}


- (void)sceneDidDisconnect:(UIScene *)scene {
}


- (void)sceneDidBecomeActive:(UIScene *)scene {
}


- (void)sceneWillResignActive:(UIScene *)scene {
}


- (void)sceneWillEnterForeground:(UIScene *)scene {
}


- (void)sceneDidEnterBackground:(UIScene *)scene {
}


@end
