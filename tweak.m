#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static NSString *const kServerKey = @"XLServerURL";
static NSString *const kAPIKeyKey = @"XLAPIKey";
static NSString *const kHeaderKey = @"XLAPIKeyHeader";
static NSString *const kOldHost = @"leapmotor.dreamforge.top";

static NSString *const kLegalKey = @"legal.disclaimer.accepted.v1";

static void XLForceAcceptDisclaimer(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:YES forKey:kLegalKey];
    [d synchronize];
    NSUserDefaults *g = [[NSUserDefaults alloc] initWithSuiteName:@"group.top.dreamforge.leapmotor.link"];
    if (g) {
        [g setBool:YES forKey:kLegalKey];
        [g synchronize];
    }
}

static NSString *XLTrim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSURL *XLConfiguredServer(void) {
    NSString *s = XLTrim([[NSUserDefaults standardUserDefaults] stringForKey:kServerKey] ?: @"");
    if (!s.length) return nil;
    NSURL *u = [NSURL URLWithString:s];
    if (!u.scheme.length || !u.host.length) return nil;
    return u;
}

static NSURLRequest *XLRewriteRequest(NSURLRequest *request) {
    if (!request) return request;
    NSURL *url = request.URL;
    if (![url.host.lowercaseString isEqualToString:kOldHost]) return request;
    NSURL *server = XLConfiguredServer();
    if (!server) return request;

    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if (!c) return request;
    c.scheme = server.scheme;
    c.host = server.host;
    c.port = server.port;

    NSString *prefix = server.path ?: @"";
    while (prefix.length > 1 && [prefix hasSuffix:@"/"]) {
        prefix = [prefix substringToIndex:prefix.length - 1];
    }
    if (prefix.length && ![prefix isEqualToString:@"/"]) {
        c.path = [prefix stringByAppendingString:(c.path ?: @"")];
    }
    NSURL *newURL = c.URL;
    if (!newURL) return request;

    NSMutableURLRequest *m = [request mutableCopy];
    m.URL = newURL;

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *key = XLTrim([d stringForKey:kAPIKeyKey] ?: @"");
    if (key.length) {
        NSString *hname = XLTrim([d stringForKey:kHeaderKey] ?: @"");
        if (!hname.length) hname = @"X-API-Key";
        [m setValue:key forHTTPHeaderField:hname];
    }
    return m;
}

#pragma mark - NSURLSession swizzling

@interface NSURLSession (XLSelfHost)
- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request
                              completionHandler:(void (^)(NSData *data, NSURLResponse *response, NSError *error))completionHandler;
- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request;
- (NSURLSessionDataTask *)xl_dataTaskWithURL:(NSURL *)url
                           completionHandler:(void (^)(NSData *data, NSURLResponse *response, NSError *error))completionHandler;
- (NSURLSessionDataTask *)xl_dataTaskWithURL:(NSURL *)url;
- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request
                                        delegate:(id)delegate;
- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request
                                            fromData:(NSData *)bodyData
                                   completionHandler:(void (^)(NSData *data, NSURLResponse *response, NSError *error))completionHandler;
- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request
                                            fromData:(NSData *)bodyData;
- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request
                                            fromFile:(NSURL *)fileURL
                                   completionHandler:(void (^)(NSData *data, NSURLResponse *response, NSError *error))completionHandler;
- (NSURLSessionDownloadTask *)xl_downloadTaskWithRequest:(NSURLRequest *)request
                                      completionHandler:(void (^)(NSURL *location, NSURLResponse *response, NSError *error))completionHandler;
- (NSURLSessionDownloadTask *)xl_downloadTaskWithRequest:(NSURLRequest *)request;
@end

@implementation NSURLSession (XLSelfHost)

- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request
                              completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    return [self xl_dataTaskWithRequest:XLRewriteRequest(request) completionHandler:completionHandler];
}

- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request {
    return [self xl_dataTaskWithRequest:XLRewriteRequest(request)];
}

- (NSURLSessionDataTask *)xl_dataTaskWithURL:(NSURL *)url
                           completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    NSURLRequest *r = XLRewriteRequest([NSURLRequest requestWithURL:url]);
    if (![r.URL isEqual:url]) {
        return [self dataTaskWithRequest:r completionHandler:completionHandler];
    }
    return [self xl_dataTaskWithURL:url completionHandler:completionHandler];
}

- (NSURLSessionDataTask *)xl_dataTaskWithURL:(NSURL *)url {
    NSURLRequest *r = XLRewriteRequest([NSURLRequest requestWithURL:url]);
    if (![r.URL isEqual:url]) {
        return [self dataTaskWithRequest:r];
    }
    return [self xl_dataTaskWithURL:url];
}

- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request
                                        delegate:(id)delegate {
    return [self xl_dataTaskWithRequest:XLRewriteRequest(request) delegate:delegate];
}

- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request
                                            fromData:(NSData *)bodyData
                                   completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    return [self xl_uploadTaskWithRequest:XLRewriteRequest(request) fromData:bodyData completionHandler:completionHandler];
}

- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request
                                            fromData:(NSData *)bodyData {
    return [self xl_uploadTaskWithRequest:XLRewriteRequest(request) fromData:bodyData];
}

- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request
                                            fromFile:(NSURL *)fileURL
                                   completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    return [self xl_uploadTaskWithRequest:XLRewriteRequest(request) fromFile:fileURL completionHandler:completionHandler];
}

- (NSURLSessionDownloadTask *)xl_downloadTaskWithRequest:(NSURLRequest *)request
                                      completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))completionHandler {
    return [self xl_downloadTaskWithRequest:XLRewriteRequest(request) completionHandler:completionHandler];
}

- (NSURLSessionDownloadTask *)xl_downloadTaskWithRequest:(NSURLRequest *)request {
    return [self xl_downloadTaskWithRequest:XLRewriteRequest(request)];
}

@end

static void XLSwizzle(Class cls, SEL origSel, SEL altSel) {
    Method orig = class_getInstanceMethod(cls, origSel);
    Method alt = class_getInstanceMethod(cls, altSel);
    if (!orig || !alt) return;
    method_exchangeImplementations(orig, alt);
}

#pragma mark - UI

@interface XLPassView : UIView
@end

@implementation XLPassView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *r = [super hitTest:point withEvent:event];
    return (r == self) ? nil : r;
}
@end

// 关键修复：
// 只让根视图 hitTest 返回 nil 是不够的 —— UIView.hitTest 在子视图全部落空后会返回窗口自身，
// 于是 UIWindow 成为命中的视图并把所有触摸吞掉，下面 App 自己的界面（SwiftUI 按钮、系统弹窗）全部点不动。
// 因此必须在 UIWindow 层面把“落回窗口自身/根视图”的结果转成 nil，让事件穿透到下层窗口。
@interface XLOverlayWindow : UIWindow
@end

@implementation XLOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    if (!v || v == self) return nil;
    if (self.rootViewController && v == self.rootViewController.view) return nil;
    if ([v isKindOfClass:[XLPassView class]]) return nil;
    return v;
}
@end

static UIWindow *gOverlayWindow = nil;
static UIViewController *gOverlayRoot = nil;
static BOOL gAutoPromptDone = NO;

static UIWindowScene *XLActiveWindowScene(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]] && s.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)s;
        }
    }
    return nil;
}

static UIViewController *XLPresenter(void) {
    if (gOverlayRoot && gOverlayRoot.view.window) return gOverlayRoot;
    UIWindow *kw = nil;
    for (UIWindowScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in s.windows) {
            if (w.isKeyWindow) { kw = w; break; }
        }
        if (kw) break;
    }
    UIViewController *vc = kw.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static BOOL XLShowConfig(BOOL firstRun);

static void XLShowError(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *p = XLPresenter();
        if (!p) return;
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"小零助手 · 自建服务端" message:msg preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [p presentViewController:a animated:YES completion:nil];
    });
}

static BOOL XLShowConfig(BOOL firstRun) {
    UIViewController *p = XLPresenter();
    if (!p || p.presentedViewController) return NO;

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"小零助手 · 自建服务端"
                                                                 message:(firstRun ? @"首次启动：请填写你自建轨迹服务端的地址与密钥。地址只填协议+域名[:端口]，例如 https://track.example.com；密钥可留空。" : @"修改自建服务端地址与密钥，保存后立即对新请求生效。")
                                                          preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"服务地址，如 https://track.example.com";
        tf.text = [d stringForKey:kServerKey] ?: @"";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"密钥（可留空）";
        tf.text = [d stringForKey:kAPIKeyKey] ?: @"";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        NSString *h = [d stringForKey:kHeaderKey];
        tf.placeholder = @"密钥请求头，默认 X-API-Key";
        tf.text = h.length ? h : @"X-API-Key";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *srv = XLTrim(ac.textFields[0].text ?: @"");
        NSString *key = XLTrim(ac.textFields[1].text ?: @"");
        NSString *hdr = XLTrim(ac.textFields[2].text ?: @"");
        if (!hdr.length) hdr = @"X-API-Key";
        NSURL *u = [NSURL URLWithString:srv];
        if (!srv.length || !u.scheme.length || !u.host.length) {
            XLShowError(@"服务地址格式不对，需要包含 http:// 或 https:// 和域名。请点右上角齿轮重新填写。");
            return;
        }
        [d setObject:srv forKey:kServerKey];
        [d setObject:key forKey:kAPIKeyKey];
        [d setObject:hdr forKey:kHeaderKey];
        [d setBool:YES forKey:kLegalKey];
        [d synchronize];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:(firstRun ? @"稍后设置" : @"取消") style:UIAlertActionStyleCancel handler:nil]];

    [p presentViewController:ac animated:YES completion:nil];
    return YES;
}

static void XLSetupOverlay(void) {
    if (gOverlayWindow) return;
    UIWindowScene *scene = XLActiveWindowScene();
    if (!scene) return;

    XLOverlayWindow *w = [[XLOverlayWindow alloc] initWithWindowScene:scene];
    w.windowLevel = UIWindowLevelAlert + 5;
    w.backgroundColor = [UIColor clearColor];
    w.userInteractionEnabled = YES;

    XLPassView *v = [[XLPassView alloc] initWithFrame:scene.coordinateSpace.bounds];
    v.backgroundColor = [UIColor clearColor];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view = v;
    w.rootViewController = vc;

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.55];
    btn.layer.cornerRadius = 18;
    btn.tintColor = [UIColor whiteColor];
    [btn setImage:[UIImage systemImageNamed:@"gearshape.fill"] forState:UIControlStateNormal];
    [btn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        XLShowConfig(NO);
    }] forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:btn];
    [NSLayoutConstraint activateConstraints:@[
        [btn.widthAnchor constraintEqualToConstant:36],
        [btn.heightAnchor constraintEqualToConstant:36],
        [btn.topAnchor constraintEqualToAnchor:v.safeAreaLayoutGuide.topAnchor constant:8],
        [btn.trailingAnchor constraintEqualToAnchor:v.safeAreaLayoutGuide.trailingAnchor constant:-8],
    ]];

    gOverlayRoot = vc;
    gOverlayWindow = w;
    w.hidden = NO;
}

static void XLInstallSwizzles(void) {
    Class c = [NSURLSession class];
    XLSwizzle(c, @selector(dataTaskWithRequest:completionHandler:), @selector(xl_dataTaskWithRequest:completionHandler:));
    XLSwizzle(c, @selector(dataTaskWithRequest:), @selector(xl_dataTaskWithRequest:));
    XLSwizzle(c, @selector(dataTaskWithURL:completionHandler:), @selector(xl_dataTaskWithURL:completionHandler:));
    XLSwizzle(c, @selector(dataTaskWithURL:), @selector(xl_dataTaskWithURL:));
    if (class_getInstanceMethod(c, @selector(dataTaskWithRequest:delegate:))) {
        XLSwizzle(c, @selector(dataTaskWithRequest:delegate:), @selector(xl_dataTaskWithRequest:delegate:));
    }
    XLSwizzle(c, @selector(uploadTaskWithRequest:fromData:completionHandler:), @selector(xl_uploadTaskWithRequest:fromData:completionHandler:));
    XLSwizzle(c, @selector(uploadTaskWithRequest:fromData:), @selector(xl_uploadTaskWithRequest:fromData:));
    XLSwizzle(c, @selector(uploadTaskWithRequest:fromFile:completionHandler:), @selector(xl_uploadTaskWithRequest:fromFile:completionHandler:));
    XLSwizzle(c, @selector(downloadTaskWithRequest:completionHandler:), @selector(xl_downloadTaskWithRequest:completionHandler:));
    XLSwizzle(c, @selector(downloadTaskWithRequest:), @selector(xl_downloadTaskWithRequest:));
}

__attribute__((constructor)) static void XLInit(void) {
    XLForceAcceptDisclaimer();
    XLInstallSwizzles();

    // 引导页「小零助手福利」弹窗属于原后端活动，自建服务端无法领取，直接标记为已处理，避免首次进入被它拦住。
    NSUserDefaults *sd = [NSUserDefaults standardUserDefaults];
    [sd setBool:YES forKey:@"promotion.free50kWhChargeCard.handled"];
    [sd synchronize];
    NSUserDefaults *gd = [[NSUserDefaults alloc] initWithSuiteName:@"group.top.dreamforge.leapmotor.link"];
    if (gd) {
        [gd setBool:YES forKey:@"promotion.free50kWhChargeCard.handled"];
        [gd synchronize];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            XLSetupOverlay();
            if (!gAutoPromptDone) {
                NSString *srv = [[NSUserDefaults standardUserDefaults] stringForKey:kServerKey];
                if (!srv.length) {
                    gAutoPromptDone = YES;
                    __block int tries = 0;
                    __block void (^retry)(void);
                    retry = ^{
                        tries++;
                        NSString *cur = [[NSUserDefaults standardUserDefaults] stringForKey:kServerKey];
                        if (cur.length) return;
                        if (!XLShowConfig(YES) && tries < 8) {
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), retry);
                        }
                    };
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), retry);
                }
            }
        }];

        if (UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) {
            XLSetupOverlay();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (!gAutoPromptDone) {
                    NSString *srv = [[NSUserDefaults standardUserDefaults] stringForKey:kServerKey];
                    if (!srv.length && XLShowConfig(YES)) {
                        gAutoPromptDone = YES;
                    }
                }
            });
        }
    });
}
