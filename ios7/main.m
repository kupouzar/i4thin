// "iOS 7" and "Video": apps for the virtual iPhone whose icons act on i4thin: one leaves it, the other
// opens its video settings (built with -DVIDEO). Opening it tells SpringBoard
// (layout/sensors.m), which tells the bridge, which tells i4thin on the iPhone 4 to close.
// It then steps back to the virtual home screen itself.
#import <UIKit/UIKit.h>
#include <notify.h>
#include <stdlib.h>
@interface Leave : UIResponder <UIApplicationDelegate> { UIWindow *window; } @end
@implementation Leave
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o {
    window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    window.rootViewController = [[UIViewController alloc] init];
    window.rootViewController.view.backgroundColor = [UIColor blackColor];
    [window makeKeyAndVisible];
    return YES;
}
- (void)applicationDidBecomeActive:(UIApplication *)a {
    static int done;
    if (done++) return;
#ifdef VIDEO
    notify_post("local.i4.video");
#else
    notify_post("local.i4.leave");
#endif
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{
        [a performSelector:NSSelectorFromString(@"suspend")];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ exit(0); });
    });
}
@end
int main(int argc, char **argv) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, @"Leave"); } }
