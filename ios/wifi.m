// A Wi-Fi list inside the app, so that a network can be changed without leaving Guided Access.
// MobileWiFi is private: everything is looked up at run time, and what is missing is said on screen.
// The app needs com.apple.wifi.manager-access (entitlements.plist).
#import <UIKit/UIKit.h>
#include <dlfcn.h>

typedef void *Manager, *Device, *Network;
static Manager (*managerCreate)(CFAllocatorRef, int);
static CFArrayRef (*copyDevices)(Manager), (*copyNetworks)(Manager);
static void (*schedule)(Manager, CFRunLoopRef, CFStringRef);
static void (*addNetwork)(Manager, Network);
static void (*scanAsync)(Device, CFDictionaryRef, void (*)(Device, CFArrayRef, CFErrorRef, void *), void *);
static void (*associate)(Device, Network, void (*)(Device, Network, CFDictionaryRef, CFErrorRef, void *), void *);
static Network (*copyCurrent)(Device);
static CFStringRef (*ssidOf)(Network);
static CFTypeRef (*property)(Network, CFStringRef);
static void (*setPassword)(Network, CFStringRef);
static Boolean (*isWEP)(Network), (*isWPA)(Network), (*isEAP)(Network), (*needsPassword)(Network);
static Manager manager;
static Device device;

static const char *load(void) {
    if (device) return NULL;
    void *h = dlopen("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi", RTLD_NOW);
    if (!h) return "This iOS has no Wi-Fi library the app can use.";
#define SYM(p, n) *(void **)&p = dlsym(h, n)
    SYM(managerCreate, "WiFiManagerClientCreate"); SYM(copyDevices, "WiFiManagerClientCopyDevices");
    SYM(copyNetworks, "WiFiManagerClientCopyNetworks"); SYM(schedule, "WiFiManagerClientScheduleWithRunLoop");
    SYM(addNetwork, "WiFiManagerClientAddNetwork"); SYM(scanAsync, "WiFiDeviceClientScanAsync");
    SYM(associate, "WiFiDeviceClientAssociateAsync"); SYM(copyCurrent, "WiFiDeviceClientCopyCurrentNetwork");
    SYM(ssidOf, "WiFiNetworkGetSSID"); SYM(property, "WiFiNetworkGetProperty"); SYM(setPassword, "WiFiNetworkSetPassword");
    SYM(isWEP, "WiFiNetworkIsWEP"); SYM(isWPA, "WiFiNetworkIsWPA"); SYM(isEAP, "WiFiNetworkIsEAP"); SYM(needsPassword, "WiFiNetworkRequiresPassword");
    if (!managerCreate || !copyDevices || !schedule || !scanAsync || !associate || !copyCurrent || !ssidOf) return "A Wi-Fi function is missing on this iOS.";
    if (!manager) manager = managerCreate(kCFAllocatorDefault, 0);
    if (!manager) return "iOS did not let the app talk to Wi-Fi.";
    schedule(manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    CFArrayRef devices = copyDevices(manager);
    if (devices && CFArrayGetCount(devices)) device = (Device)CFRetain(CFArrayGetValueAtIndex(devices, 0));
    if (devices) CFRelease(devices);
    return device ? NULL : "iOS did not let the app talk to Wi-Fi (no device).";
}
static NSString *name(Network n) { return n ? (NSString *)ssidOf(n) : nil; }
static NSString *currentName(void) {
    Network n = copyCurrent(device);
    NSString *s = [[name(n) copy] autorelease];
    if (n) CFRelease(n);
    return s;
}
static int locked(Network n) {
    return (needsPassword && needsPassword(n)) || (isWEP && isWEP(n)) || (isWPA && isWPA(n)) || (isEAP && isEAP(n));
}
static int strength(Network n) {
    CFTypeRef r = property ? property(n, CFSTR("RSSI")) : NULL;
    int v = -100;
    if (r && CFGetTypeID(r) == CFNumberGetTypeID()) CFNumberGetValue(r, kCFNumberIntType, &v);
    return v;
}
static Network savedNamed(NSString *s) {            // retained, with its stored password
    if (!copyNetworks) return NULL;
    CFArrayRef all = copyNetworks(manager);
    Network found = NULL;
    for (CFIndex i = 0; all && i < CFArrayGetCount(all) && !found; i++) {
        Network n = (Network)CFArrayGetValueAtIndex(all, i);
        if ([name(n) isEqualToString:s]) found = (Network)CFRetain(n);
    }
    if (all) CFRelease(all);
    return found;
}

@interface Wifi : UITableViewController <UIAlertViewDelegate> {
    NSArray *found;                                 // networks (CF objects), strongest first
    NSString *status, *wanted;
    id chosen;
    int scan, join;                                 // which scan and join are the latest
}
- (void)results:(CFArrayRef)results error:(CFErrorRef)error;
@end
static Wifi *scanning;
static void scanned(Device d, CFArrayRef results, CFErrorRef error, void *context) {
    Wifi *w = scanning; scanning = nil;
    [w results:results error:error];
    [w release];
}
static void joined(Device d, Network n, CFDictionaryRef info, CFErrorRef error, void *context) { }   // the outcome is read from the current network

@implementation Wifi
- (void)say:(NSString *)s { [status release]; status = [s copy]; [self.tableView reloadData]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Wi-Fi";
    self.navigationItem.leftBarButtonItem = [[[UIBarButtonItem alloc] initWithTitle:@"Back" style:UIBarButtonItemStylePlain target:self action:@selector(back)] autorelease];
    self.navigationItem.rightBarButtonItem = [[[UIBarButtonItem alloc] initWithTitle:@"Scan" style:UIBarButtonItemStylePlain target:self action:@selector(rescan)] autorelease];
    [self rescan];
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (void)back { join++; [self.navigationController dismissViewControllerAnimated:YES completion:nil]; }
- (void)rescan {
    const char *problem = load();
    if (problem) { [self say:@(problem)]; return; }
    if (scanning) return;
    scanning = [self retain];
    [self say:@"Looking for networks…"];
    scanAsync(device, (CFDictionaryRef)[NSDictionary dictionary], scanned, NULL);
    [self performSelector:@selector(scanLate:) withObject:@(++scan) afterDelay:20];
}
- (void)scanLate:(NSNumber *)which { if (which.intValue == scan && scanning == self) { scanning = nil; [self say:@"The scan did not answer."]; [self release]; } }
- (void)results:(CFArrayRef)results error:(CFErrorRef)error {
    scan++;
    NSMutableDictionary *best = [NSMutableDictionary dictionary];
    for (id n in (NSArray *)results) {
        NSString *s = name((Network)n);
        if (s.length && (!best[s] || strength((Network)n) > strength((Network)best[s]))) best[s] = n;
    }
    [found release];
    found = [[[best allValues] sortedArrayUsingComparator:^(id a, id b) {
        int x = strength((Network)a), y = strength((Network)b);
        return x > y ? NSOrderedAscending : x < y ? NSOrderedDescending : NSOrderedSame; }] retain];
    NSString *now = currentName();
    [self say:error ? [NSString stringWithFormat:@"The scan failed (error %ld).", (long)CFErrorGetCode(error)]
            : !found.count ? @"No networks. Is Wi-Fi switched on?"
            : now ? [@"Connected to " stringByAppendingString:now] : @"Not connected."];
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return found.count; }
- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s { return status; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)at {
    UITableViewCell *c = [t dequeueReusableCellWithIdentifier:@"n"] ?: [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"n"] autorelease];
    Network n = (Network)found[at.row];
    int r = strength(n);
    c.textLabel.text = name(n);
    c.detailTextLabel.text = [NSString stringWithFormat:@"%@%@", locked(n) ? @"🔒 " : @"", r > -60 ? @"strong" : r > -72 ? @"fair" : @"weak"];
    c.accessoryType = [name(n) isEqualToString:currentName()] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return c;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)at {
    [t deselectRowAtIndexPath:at animated:YES];
    [chosen release]; chosen = [found[at.row] retain];
    Network n = (Network)chosen, saved = savedNamed(name(n));
    if (saved) { [self joinNetwork:saved password:nil]; CFRelease(saved); }
    else if (isEAP && isEAP(n)) [self say:@"Company networks with a user name are not supported here."];
    else if (!locked(n)) [self joinNetwork:n password:nil];
    else [self ask];
}
- (void)tableView:(UITableView *)t commitEditingStyle:(UITableViewCellEditingStyle)e forRowAtIndexPath:(NSIndexPath *)at { }
- (void)ask {
    UIAlertView *a = [[[UIAlertView alloc] initWithTitle:name((Network)chosen) message:@"Password" delegate:self cancelButtonTitle:@"Cancel" otherButtonTitles:@"Join", nil] autorelease];
    a.alertViewStyle = UIAlertViewStyleSecureTextInput;
    [a show];
}
- (void)alertView:(UIAlertView *)a clickedButtonAtIndex:(NSInteger)i {
    if (i != a.cancelButtonIndex) [self joinNetwork:(Network)chosen password:[a textFieldAtIndex:0].text];
}
- (void)joinNetwork:(Network)n password:(NSString *)password {
    if (password && setPassword) setPassword(n, (CFStringRef)password);
    [wanted release]; wanted = [name(n) copy];
    [self say:[NSString stringWithFormat:@"Joining %@…", wanted]];
    associate(device, n, joined, NULL);
    // Remembered only once it worked, so that a mistyped password is not kept.
    [self performSelector:@selector(check:) withObject:@[ @(++join), @0, (id)n, @(password != nil) ] afterDelay:2];
}
- (void)check:(NSArray *)what {
    int which = [what[0] intValue], tries = [what[1] intValue];
    if (which != join) return;
    if ([currentName() isEqualToString:wanted]) {
        if (addNetwork) addNetwork(manager, (Network)what[2]);
        [self say:[@"Connected to " stringByAppendingString:wanted]];
    } else if (tries < 10) {
        [self performSelector:@selector(check:) withObject:@[ what[0], @(tries + 1), what[2], what[3] ] afterDelay:2];
    } else {
        [self say:[NSString stringWithFormat:@"Could not join %@.", wanted]];
        if (![what[3] boolValue] && locked((Network)chosen)) [self ask];       // the stored password no longer fits
    }
}
- (void)dealloc { [found release]; [status release]; [wanted release]; [chosen release]; [super dealloc]; }
@end

UIViewController *wifiScreen(void) {
    UINavigationController *n = [[[UINavigationController alloc] initWithRootViewController:[[[Wifi alloc] initWithStyle:UITableViewStylePlain] autorelease]] autorelease];
    return n;
}

// The crossed-out Wi-Fi sign on the screen with no picture: shown while the phone is on no
// network at all (this phone has no other way out than Wi-Fi).
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>

static int onWifi(void) {
    struct ifaddrs *all = NULL, *a;
    if (getifaddrs(&all)) return 1;                      // unknown: claim nothing
    int yes = 0;
    for (a = all; a; a = a->ifa_next)
        if (a->ifa_addr && a->ifa_addr->sa_family == AF_INET && !strcmp(a->ifa_name, "en0") && (a->ifa_flags & IFF_RUNNING)
            && ntohl(((struct sockaddr_in *)a->ifa_addr)->sin_addr.s_addr) >> 16 != 0xA9FE) yes = 1;      // 169.254: no router answered
    freeifaddrs(all);
    return yes;
}

@interface NoWifi : UIView { UIView *screen; } @end
@implementation NoWifi
- (id)initBeside:(UIView *)status {
    if ((self = [super initWithFrame:CGRectMake(110, 56, 100, 96)])) {
        screen = status;                                  // shown while there is a status text
        self.opaque = NO; self.backgroundColor = [UIColor clearColor]; self.hidden = YES; self.userInteractionEnabled = NO;
        [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(look) userInfo:nil repeats:YES];
    }
    return self;
}
- (void)look { self.hidden = screen.hidden || onWifi(); }
- (void)drawRect:(CGRect)r {
    CGContextRef c = UIGraphicsGetCurrentContext();
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetStrokeColorWithColor(c, [UIColor lightGrayColor].CGColor);
    CGContextSetFillColorWithColor(c, [UIColor lightGrayColor].CGColor);
    CGContextSetLineWidth(c, 6);
    for (int i = 1; i <= 3; i++) {                        // arcs around the dot, opening upwards
        CGContextAddArc(c, 50, 62, 16 * i, -M_PI * 3 / 4, -M_PI / 4, 0);
        CGContextStrokePath(c);
    }
    CGContextFillEllipseInRect(c, CGRectMake(44, 56, 12, 12));
    CGContextSetStrokeColorWithColor(c, [UIColor redColor].CGColor);
    CGContextMoveToPoint(c, 20, 10); CGContextAddLineToPoint(c, 80, 70);
    CGContextStrokePath(c);
    [@"No Wi-Fi" drawInRect:CGRectMake(0, 76, 100, 20) withAttributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:15],
        NSForegroundColorAttributeName: [UIColor lightGrayColor], NSParagraphStyleAttributeName: ({
            NSMutableParagraphStyle *p = [[[NSMutableParagraphStyle alloc] init] autorelease]; p.alignment = NSTextAlignmentCenter; p; }) }];
}
@end

UIView *noWifiMark(UIView *status) { return [[[NoWifi alloc] initBeside:status] autorelease]; }
