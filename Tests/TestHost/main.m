#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <os/log.h>
#import <Vision/Vision.h>
#import <Security/Security.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <unistd.h>
#include <signal.h>

#define R CGRectMake
#define B(x) (__bridge id)(x)
static NSString *const StatePath = @"/var/mobile/Library/Caches/icli-testhost/state.json";

@interface TestController : UIViewController <UITextViewDelegate, UIScrollViewDelegate>
@property(nonatomic) NSMutableDictionary *state;
@property(nonatomic) UITextView *input;
@property(nonatomic) UIScrollView *scroll;
@property(nonatomic) UILabel *status, *delayed;
@property(nonatomic) UIView *dragTarget;
@property(nonatomic) CGPoint dragStart;
@property(nonatomic) UIImage *ocrImage;
@property(nonatomic) AVAudioPlayer *player;
- (void)handleURL:(NSURL *)url;
@end

@implementation TestController
- (UILabel *)label:(CGRect)f text:(NSString *)t font:(UIFont *)font id:(NSString *)aid {
    UILabel *l = [[UILabel alloc] initWithFrame:f];
    l.text = t; if (font) l.font = font; l.accessibilityIdentifier = aid;
    [self.view addSubview:l]; return l;
}
- (void)button:(CGRect)f title:(NSString *)t id:(NSString *)aid action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = f; [b setTitle:t forState:UIControlStateNormal]; b.accessibilityIdentifier = aid;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside]; [self.view addSubview:b];
}
- (UIView *)box:(CGRect)f color:(UIColor *)c label:(NSString *)lbl id:(NSString *)aid {
    UIView *v = [[UIView alloc] initWithFrame:f];
    v.backgroundColor = c; v.isAccessibilityElement = YES; v.accessibilityLabel = lbl; v.accessibilityIdentifier = aid;
    [self.view addSubview:v]; return v;
}
- (void)bump:(NSString *)k { self.state[k] = @([self.state[k] intValue] + 1); }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.state = [NSMutableDictionary dictionary];
    [self label:R(24, 65, 370, 40) text:@"icli TestHost" font:[UIFont boldSystemFontOfSize:28] id:@"screen.title"];
    UITextView *input = [[UITextView alloc] initWithFrame:R(24, 120, 360, 90)];
    input.backgroundColor = UIColor.secondarySystemBackgroundColor; input.font = [UIFont systemFontOfSize:20];
    input.autocorrectionType = UITextAutocorrectionTypeNo; input.autocapitalizationType = UITextAutocapitalizationTypeNone;
    input.smartQuotesType = UITextSmartQuotesTypeNo; input.smartDashesType = UITextSmartDashesTypeNo;
    input.delegate = self; input.accessibilityLabel = @"Test input"; input.accessibilityIdentifier = @"input.text";
    [self.view addSubview:input]; self.input = input;
    [self button:R(24, 225, 170, 44) title:@"Increment" id:@"counter.increment" action:@selector(increment:)];
    [self button:R(210, 225, 174, 44) title:@"Delayed element" id:@"element.toggle" action:@selector(toggleDelayed:)];
    self.status = [self label:R(24, 275, 360, 28) text:nil font:nil id:@"counter.status"];
    self.delayed = [self label:R(24, 307, 360, 30) text:@"Ready element" font:nil id:@"element.ready"];
    UIView *gestures = [self box:R(24, 350, 360, 100) color:UIColor.systemTealColor label:@"Gesture area" id:@"gesture.area"];
    UITapGestureRecognizer *dt = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(doubleTapped:)];
    dt.numberOfTapsRequired = 2; [gestures addGestureRecognizer:dt];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressed:)];
    lp.minimumPressDuration = 0.4; [gestures addGestureRecognizer:lp];
    [gestures addGestureRecognizer:[[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinched:)]];
    self.dragTarget = [self box:R(24, 470, 60, 60) color:UIColor.systemOrangeColor label:@"Drag target" id:@"drag.target"];
    [self.dragTarget addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragged:)]];
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:R(24, 550, 360, 100)];
    scroll.contentSize = CGSizeMake(360, 900); scroll.backgroundColor = UIColor.secondarySystemBackgroundColor;
    scroll.accessibilityIdentifier = @"scroll.list"; scroll.delegate = self;
    for (int i = 0; i < 20; i++) {
        UILabel *row = [[UILabel alloc] initWithFrame:R(10, i * 44, 330, 40)];
        row.text = [NSString stringWithFormat:@"Row %d", i]; [scroll addSubview:row];
    }
    [self.view addSubview:scroll]; self.scroll = scroll;
    self.ocrImage = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(360, 80)] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [UIColor.whiteColor setFill]; [ctx fillRect:R(0, 0, 360, 80)];
        [@"HELLO 123" drawAtPoint:CGPointMake(8, 4) withAttributes:@{NSFontAttributeName: [UIFont boldSystemFontOfSize:28], NSForegroundColorAttributeName: UIColor.blackColor}];
        [@"中文测试" drawAtPoint:CGPointMake(8, 40) withAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:26], NSForegroundColorAttributeName: UIColor.blackColor}];
    }];
    UIImageView *ocr = [[UIImageView alloc] initWithImage:self.ocrImage];
    ocr.frame = R(24, 670, 360, 80); ocr.isAccessibilityElement = NO; [self.view addSubview:ocr];
    [self reset];
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { (void)t; os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_ERROR, "icli-testhost-heartbeat"); }];
}
- (void)save {
    NSNumber *counter = self.state[@"counter"] ?: @0;
    [self.state addEntriesFromDictionary:@{@"text": self.input.text ?: @"", @"delayed_visible": @(!self.delayed.hidden),
        @"drag_x": @(self.dragTarget.center.x), @"drag_y": @(self.dragTarget.center.y), @"counter": counter}];
    self.status.text = [NSString stringWithFormat:@"Count: %@", counter];
    [NSFileManager.defaultManager createDirectoryAtPath:StatePath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSJSONSerialization dataWithJSONObject:self.state options:NSJSONWritingSortedKeys error:nil] writeToFile:StatePath atomically:YES];
}
- (void)reset {
    [self.input resignFirstResponder]; [self.state removeAllObjects];
    self.input.text = @""; self.delayed.hidden = YES; self.dragTarget.center = CGPointMake(54, 500);
    [self.scroll setContentOffset:CGPointZero animated:NO]; [self save];
}
- (void)increment:(id)s { (void)s; [self bump:@"counter"]; [self.input resignFirstResponder]; [self save]; }
- (void)doubleTapped:(id)s { (void)s; [self bump:@"double_taps"]; [self save]; }
- (void)longPressed:(UILongPressGestureRecognizer *)r { if (r.state == UIGestureRecognizerStateBegan) { [self bump:@"long_presses"]; [self save]; } }
- (void)pinched:(UIPinchGestureRecognizer *)r {
    if (r.state == UIGestureRecognizerStateBegan) [self bump:@"pinches"];
    if (isfinite(r.scale)) self.state[@"pinch_scale"] = @(r.scale);
    [self save];
}
- (void)toggleDelayed:(id)s { (void)s; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ self.delayed.hidden = !self.delayed.hidden; [self save]; }); }
- (void)dragged:(UIPanGestureRecognizer *)r {
    if (r.state == UIGestureRecognizerStateBegan) self.dragStart = self.dragTarget.center;
    CGPoint d = [r translationInView:self.view];
    self.dragTarget.center = CGPointMake(self.dragStart.x + d.x, self.dragStart.y + d.y);
    [self bump:@"drag_events"]; [self save];
}
- (void)scrollViewDidScroll:(UIScrollView *)sv { if (sv != self.input) { self.state[@"scroll_y"] = @(sv.contentOffset.y); [self save]; } }
- (void)textViewDidChange:(UITextView *)tv { (void)tv; [self save]; }

- (void)handleURL:(NSURL *)url {
    NSString *h = url.host;
    if ([h isEqual:@"reset"]) [self reset];
    else if ([h isEqual:@"focus"]) [self.input becomeFirstResponder];
    else if ([h isEqual:@"blur"]) [self.input resignFirstResponder];
    else if ([h isEqual:@"toggle"]) [self toggleDelayed:nil];
    else if ([h isEqual:@"clipboard-set"]) UIPasteboard.generalPasteboard.string = @"TestHost clipboard 中文 🌱";
    else if ([h isEqual:@"clipboard-read"]) self.state[@"clipboard"] = UIPasteboard.generalPasteboard.string ?: @"";
    else if ([h isEqual:@"brightness-set"]) UIScreen.mainScreen.brightness = 0.25;
    else if ([h isEqual:@"brightness-reset"]) UIScreen.mainScreen.brightness = 0.5;
    else if ([h isEqual:@"audio-start"]) {
        AVAudioSession *as = AVAudioSession.sharedInstance;
        [as setCategory:AVAudioSessionCategoryPlayback error:nil]; [as setActive:YES error:nil];
        unsigned char hdr[44] = {'R','I','F','F',0x24,0x7d,0,0,'W','A','V','E','f','m','t',' ',16,0,0,0,1,0,1,0,0x40,0x1f,0,0,0x80,0x3e,0,0,2,0,16,0,'d','a','t','a',0,0x7d,0,0};
        NSMutableData *wave = [NSMutableData dataWithBytes:hdr length:44]; [wave increaseLengthBy:32000];
        self.player = [[AVAudioPlayer alloc] initWithData:wave error:nil]; self.player.numberOfLoops = -1;
        self.state[@"audio_playing"] = @([self.player play]);
    } else if ([h isEqual:@"audio-stop"]) { [self.player stop]; [AVAudioSession.sharedInstance setActive:NO error:nil]; }
    else if ([h isEqual:@"ocr"]) {
        VNRecognizeTextRequest *req = [VNRecognizeTextRequest new];
        req.recognitionLevel = VNRequestTextRecognitionLevelAccurate; req.recognitionLanguages = @[@"en-US", @"zh-Hans"];
        NSError *err = nil;
        BOOL ok = [[[VNImageRequestHandler alloc] initWithCGImage:self.ocrImage.CGImage options:@{}] performRequests:@[req] error:&err];
        NSMutableArray *texts = [NSMutableArray array];
        for (VNRecognizedTextObservation *r in req.results) [texts addObject:[r topCandidates:1].firstObject.string ?: @""];
        self.state[@"ocr"] = @{@"ok": @(ok), @"error": err.description ?: @"", @"texts": texts};
    } else if ([h isEqual:@"network-probe"]) {
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        struct sockaddr_in a = {.sin_len = sizeof(a), .sin_family = AF_INET, .sin_port = htons(54321), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        const char payload[] = "icli acceptance packet";
        self.state[@"network_bytes"] = @(sendto(fd, payload, sizeof(payload), 0, (struct sockaddr *)&a, sizeof(a)));
        if (fd >= 0) close(fd);
    } else if ([h isEqual:@"keychain-probe"]) {
        NSData *val = [@"testhost-fixture" dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *q = @{B(kSecClass): B(kSecClassGenericPassword), B(kSecAttrService): [@"icli.testhost." stringByAppendingString:NSUUID.UUID.UUIDString], B(kSecAttrAccount): @"acceptance"};
        NSMutableDictionary *item = q.mutableCopy, *lookup = q.mutableCopy;
        item[B(kSecValueData)] = val; lookup[B(kSecReturnData)] = @YES;
        OSStatus added = SecItemAdd((__bridge CFDictionaryRef)item, NULL); CFTypeRef found = NULL;
        OSStatus read = SecItemCopyMatching((__bridge CFDictionaryRef)lookup, &found);
        BOOL matches = found && [(__bridge id)found isEqual:val]; if (found) CFRelease(found);
        self.state[@"keychain"] = @{@"add_status": @(added), @"read_status": @(read), @"matches": @(matches), @"delete_status": @(SecItemDelete((__bridge CFDictionaryRef)q))};
    } else if ([h isEqual:@"crash"]) abort();
    else if ([h isEqual:@"ignore-sigterm"]) signal(SIGTERM, SIG_IGN);
    self.state[@"last_url"] = url.absoluteString; [self save];
}
@end

// iOS 27 SDK requires the scene life cycle at launch (UIKit/assert_for_no_scene_lifecycle).
@interface TestDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic) TestController *controller;
@end
@implementation TestDelegate
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o { (void)a; (void)o; self.controller = [TestController new]; return YES; }
@end

static TestController *ctrl(void) { return ((TestDelegate *)UIApplication.sharedApplication.delegate).controller; }
static void openURLs(NSSet<UIOpenURLContext *> *ctxs) { for (UIOpenURLContext *x in ctxs) [ctrl() handleURL:x.URL]; }

@interface TestSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic) UIWindow *window;
@end
@implementation TestSceneDelegate
- (void)scene:(UIScene *)s willConnectToSession:(UISceneSession *)sess options:(UISceneConnectionOptions *)o {
    (void)sess; self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)s];
    self.window.rootViewController = ctrl(); [self.window makeKeyAndVisible]; openURLs(o.URLContexts);
}
- (void)scene:(UIScene *)s openURLContexts:(NSSet<UIOpenURLContext *> *)c { (void)s; openURLs(c); }
@end

int main(int argc, char **argv) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(TestDelegate.class)); } }
