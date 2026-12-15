#import <UIKit/UIKit.h>

@interface TVTestController : UIViewController <UITextFieldDelegate>
@property(nonatomic) UILabel *status, *typed;
@end

@implementation TVTestController
- (UILabel *)label:(CGRect)f text:(NSString *)t font:(UIFont *)font color:(UIColor *)c id:(NSString *)aid {
    UILabel *l = [[UILabel alloc] initWithFrame:f];
    l.text = t; l.font = font; l.textColor = c; l.accessibilityIdentifier = aid;
    [self.view addSubview:l]; return l;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    [self label:CGRectMake(120, 100, 1600, 120) text:@"icli tvOS TestHost" font:[UIFont boldSystemFontOfSize:80] color:UIColor.whiteColor id:@"screen.title"];
    self.status = [self label:CGRectMake(120, 240, 1600, 90) text:@"Ready" font:[UIFont systemFontOfSize:56] color:UIColor.greenColor id:@"status"];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = CGRectMake(120, 380, 600, 110); [button setTitle:@"Press Me" forState:UIControlStateNormal];
    button.accessibilityIdentifier = @"button.press";
    [button addTarget:self action:@selector(pressed:) forControlEvents:UIControlEventPrimaryActionTriggered];
    UITextField *field = [[UITextField alloc] initWithFrame:CGRectMake(120, 540, 900, 90)];
    field.placeholder = @"Type here"; field.delegate = self; field.accessibilityIdentifier = @"input.text";
    field.autocorrectionType = UITextAutocorrectionTypeNo; field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    [field addTarget:self action:@selector(edited:) forControlEvents:UIControlEventEditingChanged];
    [self.view addSubview:button]; [self.view addSubview:field];
    self.typed = [self label:CGRectMake(120, 660, 1600, 80) text:@"Typed: " font:[UIFont systemFontOfSize:48] color:UIColor.whiteColor id:@"input.echo"];
}
- (void)pressed:(id)s { (void)s; self.status.text = @"Pressed"; }
- (void)edited:(UITextField *)f { self.typed.text = [@"Typed: " stringByAppendingString:f.text ?: @""]; }
- (void)textFieldDidEndEditing:(UITextField *)f { [self edited:f]; }
- (void)openedURL:(NSURL *)url { self.status.text = [@"Opened " stringByAppendingString:url.absoluteString]; }
@end

@interface TVTestDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic) UIWindow *window;
@end
@implementation TVTestDelegate
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o {
    (void)a; self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [TVTestController new]; [self.window makeKeyAndVisible];
    if (o[UIApplicationLaunchOptionsURLKey]) [(TVTestController *)self.window.rootViewController openedURL:o[UIApplicationLaunchOptionsURLKey]];
    return YES;
}
- (BOOL)application:(UIApplication *)a openURL:(NSURL *)url options:(NSDictionary *)o {
    (void)a; (void)o; [(TVTestController *)self.window.rootViewController openedURL:url]; return YES;
}
@end
int main(int argc, char *argv[]) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(TVTestDelegate.class)); } }
