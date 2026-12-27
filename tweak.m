#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static NSString *const kServerKey = @"XLServerURL";
static NSString *const kAPIKeyKey = @"XLAPIKey";
static NSString *const kHeaderKey = @"XLAPIKeyHeader";
static NSString *const kBypassKey = @"XLBypassRewrite";
static NSString *const kOldHost = @"leapmotor.dreamforge.top";
static NSString *const kLegalKey = @"legal.disclaimer.accepted.v1";
static NSString *const kPromoKey = @"promotion.free50kWhChargeCard.handled";
static NSString *const kGroupID = @"group.top.dreamforge.leapmotor.link";

// 默认指向自建历史数据网关（地址与密钥仍可在 App 内右上角齿轮里修改）
static NSString *const kDefaultServer = @"http://43.226.44.69:7862";
static NSString *const kDefaultKey = @"OwHJ3IXjQlFrq74h8TPo";

#pragma mark - Log

static NSMutableArray<NSString *> *gLogLines = nil;
static NSDateFormatter *gLogFmt = nil;
static NSObject *gLogLock = nil;

static NSObject *XLLogLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gLogLock = [NSObject new]; });
    return gLogLock;
}

static void XLLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    @synchronized (XLLogLock()) {
        if (!gLogFmt) {
            gLogFmt = [[NSDateFormatter alloc] init];
            gLogFmt.dateFormat = @"HH:mm:ss";
        }
        if (!gLogLines) gLogLines = [NSMutableArray array];
        NSString *line = [NSString stringWithFormat:@"%@ %@", [gLogFmt stringFromDate:[NSDate date]], body];
        [gLogLines addObject:line];
        while (gLogLines.count > 400) [gLogLines removeObjectAtIndex:0];
    }
}

static NSString *XLLogSnapshot(void) {
    @synchronized (XLLogLock()) {
        return [gLogLines componentsJoinedByString:@"\n"] ?: @"";
    }
}

static void XLLogRequest(NSString *tag, NSURLRequest *orig, NSURLRequest *now) {
    NSURL *u = now.URL ?: orig.URL;
    NSString *q = u.query.length > 100 ? [[u.query substringToIndex:100] stringByAppendingString:@"..."] : (u.query ?: @"");
    XLLog(@"%@ %@ %@://%@%@%@", tag, orig.HTTPMethod ?: @"GET", u.scheme, u.host, u.path ?: @"", q.length ? [@"?" stringByAppendingString:q] : @"");
}

static void XLLogResponse(NSURLRequest *req, NSData *data, NSURLResponse *resp, NSError *err) {
    NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : -1;
    NSString *snip = @"";
    if (data.length) {
        NSUInteger n = MIN(data.length, (NSUInteger)90);
        NSString *t = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, n)] encoding:NSUTF8StringEncoding];
        if (t) {
            snip = [[t stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
            snip = [[snip stringByReplacingOccurrencesOfString:@"\t" withString:@" "] stringByReplacingOccurrencesOfString:@"  " withString:@" "];
        } else {
            snip = @"<binary>";
        }
    }
    XLLog(@"  <- %ld %@ len=%lu %@ %@", (long)code, req.URL.path ?: @"", (unsigned long)data.length, err ? err.localizedDescription : @"", snip);
}

#pragma mark - Defaults

static void XLForceAcceptDisclaimer(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:YES forKey:kLegalKey];
    [d synchronize];
    NSUserDefaults *g = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
    if (g) {
        [g setBool:YES forKey:kLegalKey];
        [g synchronize];
    }
}

static NSString *XLTrim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *XLNormalizeServer(NSString *raw) {
    NSString *s = XLTrim(raw ?: @"");
    while (s.length > 1 && [s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    // 旧版本里保存过的轨迹服务端直连地址 -> 自动迁移到网关地址
    if ([s isEqualToString:@"http://43.226.44.69:7860"] || [s isEqualToString:@"43.226.44.69:7860"]) {
        return kDefaultServer;
    }
    if (!s.length) return kDefaultServer;
    return s;
}

static NSString *XLEffectiveServerString(void) {
    NSString *s = XLNormalizeServer([[NSUserDefaults standardUserDefaults] stringForKey:kServerKey]);
    return s;
}

static NSString *XLEffectiveKey(void) {
    NSString *k = XLTrim([[NSUserDefaults standardUserDefaults] stringForKey:kAPIKeyKey] ?: @"");
    if (!k.length) k = kDefaultKey;
    return k;
}

static NSURL *XLConfiguredServer(void) {
    NSString *s = XLEffectiveServerString();
    NSURL *u = [NSURL URLWithString:s];
    if (!u.scheme.length || !u.host.length) return nil;
    return u;
}

static NSURLRequest *XLRewriteRequest(NSURLRequest *request) {
    if (!request) return request;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud boolForKey:kBypassKey]) return request;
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

    NSString *key = XLEffectiveKey();
    if (key.length) {
        NSString *hname = XLTrim([ud stringForKey:kHeaderKey] ?: @"");
        if (!hname.length || [hname isEqualToString:@"X-API-Key"]) hname = @"X-Tracker-Secret";
        [m setValue:key forHTTPHeaderField:hname];
    }
    return m;
}

#pragma mark - NSURLSession swizzling

typedef void (^XLRespBlock)(NSData *data, NSURLResponse *response, NSError *error);

static XLRespBlock XLWrapCompletion(NSURLRequest *r, XLRespBlock cb) {
    if (!cb) return nil;
    return [^(NSData *d, NSURLResponse *resp, NSError *e) {
        XLLogResponse(r, d, resp, e);
        if (cb) cb(d, resp, e);
    } copy];
}

static NSURLRequest *XLPrepared(NSURLRequest *request) {
    NSURLRequest *r = XLRewriteRequest(request);
    XLLogRequest(r == request ? @"REQ " : @"REQ*", request, r);
    return r;
}

static NSURLRequest *XLPreparedURL(NSURL *url) {
    NSURLRequest *base = [NSURLRequest requestWithURL:url];
    return XLPrepared(base);
}

@interface NSURLSession (XLSelfHost)
- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request completionHandler:(XLRespBlock)completionHandler;
- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request;
- (NSURLSessionDataTask *)xl_dataTaskWithURL:(NSURL *)url completionHandler:(XLRespBlock)completionHandler;
- (NSURLSessionDataTask *)xl_dataTaskWithURL:(NSURL *)url;
- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request delegate:(id)delegate;
- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData completionHandler:(XLRespBlock)completionHandler;
- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData;
- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL completionHandler:(XLRespBlock)completionHandler;
- (NSURLSessionDownloadTask *)xl_downloadTaskWithRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURL *location, NSURLResponse *response, NSError *error))completionHandler;
- (NSURLSessionDownloadTask *)xl_downloadTaskWithRequest:(NSURLRequest *)request;
@end

@implementation NSURLSession (XLSelfHost)

- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request completionHandler:(XLRespBlock)completionHandler {
    NSURLRequest *r = XLPrepared(request);
    return [self xl_dataTaskWithRequest:r completionHandler:XLWrapCompletion(r, completionHandler)];
}

- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request {
    return [self xl_dataTaskWithRequest:XLPrepared(request)];
}

- (NSURLSessionDataTask *)xl_dataTaskWithURL:(NSURL *)url completionHandler:(XLRespBlock)completionHandler {
    NSURLRequest *r = XLPreparedURL(url);
    return [self xl_dataTaskWithRequest:r completionHandler:XLWrapCompletion(r, completionHandler)];
}

- (NSURLSessionDataTask *)xl_dataTaskWithURL:(NSURL *)url {
    return [self xl_dataTaskWithRequest:XLPreparedURL(url)];
}

- (NSURLSessionDataTask *)xl_dataTaskWithRequest:(NSURLRequest *)request delegate:(id)delegate {
    return [self xl_dataTaskWithRequest:XLPrepared(request) delegate:delegate];
}

- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData completionHandler:(XLRespBlock)completionHandler {
    NSURLRequest *r = XLPrepared(request);
    return [self xl_uploadTaskWithRequest:r fromData:bodyData completionHandler:XLWrapCompletion(r, completionHandler)];
}

- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData {
    return [self xl_uploadTaskWithRequest:XLPrepared(request) fromData:bodyData];
}

- (NSURLSessionUploadTask *)xl_uploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL completionHandler:(XLRespBlock)completionHandler {
    NSURLRequest *r = XLPrepared(request);
    return [self xl_uploadTaskWithRequest:r fromFile:fileURL completionHandler:XLWrapCompletion(r, completionHandler)];
}

- (NSURLSessionDownloadTask *)xl_downloadTaskWithRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))completionHandler {
    NSURLRequest *r = XLPrepared(request);
    if (!completionHandler) return [self xl_downloadTaskWithRequest:r completionHandler:nil];
    return [self xl_downloadTaskWithRequest:r completionHandler:^(NSURL *loc, NSURLResponse *resp, NSError *e) {
        XLLogResponse(r, nil, resp, e);
        completionHandler(loc, resp, e);
    }];
}

- (NSURLSessionDownloadTask *)xl_downloadTaskWithRequest:(NSURLRequest *)request {
    return [self xl_downloadTaskWithRequest:XLPrepared(request)];
}

@end

static void XLSwizzle(Class cls, SEL origSel, SEL altSel) {
    Method orig = class_getInstanceMethod(cls, origSel);
    Method alt = class_getInstanceMethod(cls, altSel);
    if (!orig || !alt) return;
    method_exchangeImplementations(orig, alt);
}

#pragma mark - 推广弹窗强制视为已处理

static BOOL XLIsPromoKey(id key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    NSString *s = (NSString *)key;
    return [s isEqualToString:kPromoKey]
        || [s isEqualToString:@"charge.promotion.banner"]
        || [s isEqualToString:@"charge.promotion.claim"];
}

// 充电页「免费领70度充电卡」属于原后端活动，自建服务端无法领取：三位一并强制为“已领取/已看过”。
@interface NSUserDefaults (XLPromo)
- (BOOL)xl_boolForKey:(NSString *)key;
- (id)xl_objectForKey:(NSString *)key;
- (NSString *)xl_stringForKey:(NSString *)key;
- (NSInteger)xl_integerForKey:(NSString *)key;
- (double)xl_doubleForKey:(NSString *)key;
@end

@implementation NSUserDefaults (XLPromo)
- (BOOL)xl_boolForKey:(NSString *)key {
    if (XLIsPromoKey(key)) return YES;
    return [self xl_boolForKey:key];
}
- (id)xl_objectForKey:(NSString *)key {
    if (XLIsPromoKey(key)) return @YES;
    return [self xl_objectForKey:key];
}
- (NSString *)xl_stringForKey:(NSString *)key {
    if (XLIsPromoKey(key)) return @"1";
    return [self xl_stringForKey:key];
}
- (NSInteger)xl_integerForKey:(NSString *)key {
    if (XLIsPromoKey(key)) return 1;
    return [self xl_integerForKey:key];
}
- (double)xl_doubleForKey:(NSString *)key {
    if (XLIsPromoKey(key)) return 1.0;
    return [self xl_doubleForKey:key];
}
@end

static void XLInstallPromoOverride(void) {
    Class c = [NSUserDefaults class];
    XLSwizzle(c, @selector(boolForKey:), @selector(xl_boolForKey:));
    XLSwizzle(c, @selector(objectForKey:), @selector(xl_objectForKey:));
    XLSwizzle(c, @selector(stringForKey:), @selector(xl_stringForKey:));
    XLSwizzle(c, @selector(integerForKey:), @selector(xl_integerForKey:));
    XLSwizzle(c, @selector(doubleForKey:), @selector(xl_doubleForKey:));
}

#pragma mark - UI

static UIWindow *gOverlayWindow = nil;
static UIViewController *gOverlayRoot = nil;
static BOOL gAutoPromptDone = NO;

// 让悬浮窗只在齿轮按钮上响应触摸，其余触摸交给下面 App 自己的窗口。
@interface XLPassView : UIView
@end

@implementation XLPassView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *r = [super hitTest:point withEvent:event];
    return (r == self) ? nil : r;
}
@end

// 关键：只让根视图 hitTest 返回 nil 不够，UIWindow 自身仍会接住触摸。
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

#pragma mark - Diagnostics UI

@interface XLDiagVC : UIViewController
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UIButton *toggleButton;
@end

@implementation XLDiagVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.font = [UIFont boldSystemFontOfSize:17];
    title.text = @"小零助手 · 网络诊断";
    [self.view addSubview:title];

    UIButton *copy = [UIButton buttonWithType:UIButtonTypeSystem];
    copy.translatesAutoresizingMaskIntoConstraints = NO;
    [copy setTitle:@"复制" forState:UIControlStateNormal];
    [copy addTarget:self action:@selector(onCopy) forControlEvents:UIControlEventTouchUpInside];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];

    UIButton *toggle = [UIButton buttonWithType:UIButtonTypeSystem];
    toggle.translatesAutoresizingMaskIntoConstraints = NO;
    toggle.titleLabel.font = [UIFont systemFontOfSize:13];
    toggle.titleLabel.numberOfLines = 2;
    toggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [toggle addTarget:self action:@selector(onToggle) forControlEvents:UIControlEventTouchUpInside];
    self.toggleButton = toggle;

    UITextView *tv = [[UITextView alloc] init];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    tv.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.textView = tv;

    [self.view addSubview:copy];
    [self.view addSubview:close];
    [self.view addSubview:toggle];
    [self.view addSubview:tv];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:g.topAnchor constant:12],
        [title.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],

        [close.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [close.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],

        [copy.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [copy.trailingAnchor constraintEqualToAnchor:close.leadingAnchor constant:-16],

        [toggle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:6],
        [toggle.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],
        [toggle.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],

        [tv.topAnchor constraintEqualToAnchor:toggle.bottomAnchor constant:6],
        [tv.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [tv.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],
        [tv.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12],
    ]];

    [self refreshContent];
}

- (void)refreshContent {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL bypass = [d boolForKey:kBypassKey];
    [self.toggleButton setTitle:(bypass ? @"当前：直连原服务器（暂停改写）— 点此恢复自建服务端" : @"当前：使用自建服务端 — 点此切换为直连原服务器") forState:UIControlStateNormal];

    NSString *srv = XLEffectiveServerString();
    NSString *key = XLEffectiveKey();
    NSString *hdr = [d stringForKey:kHeaderKey] ?: @"";
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"服务地址: %@\n", srv];
    [s appendFormat:@"请求头: %@  密钥: %@\n", hdr.length ? hdr : @"(默认 X-Tracker-Secret)", key.length ? [NSString stringWithFormat:@"已生效(%lu位)", (unsigned long)key.length] : @"未填写"];
    [s appendFormat:@"改写开关: %@\n", bypass ? @"直连原服务器(暂停改写)" : @"改写→自建服务端"];
    [s appendFormat:@"免责标记: %d  promo.handled: %d\n", [d boolForKey:kLegalKey], [d boolForKey:kPromoKey]];
    [s appendFormat:@"promo.banner: %@  promo.claim: %@\n", [d objectForKey:@"charge.promotion.banner"] ?: @"nil", [d objectForKey:@"charge.promotion.claim"] ?: @"nil"];
    [s appendString:@"---- 最近网络请求（请求/响应）----\n"];
    NSString *logs = XLLogSnapshot();
    NSArray<NSString *> *lines = logs.length ? [logs componentsSeparatedByString:@"\n"] : @[];
    if (lines.count > 180) lines = [lines subarrayWithRange:NSMakeRange(lines.count - 180, 180)];
    [s appendString:[lines componentsJoinedByString:@"\n"]];
    if (!lines.count) [s appendString:@"(暂无记录：还没有观察到任何网络请求)"];
    self.textView.text = s;
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onCopy {
    UIPasteboard.generalPasteboard.string = self.textView.text ?: @"";
}

- (void)onToggle {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL v = ![d boolForKey:kBypassKey];
    [d setBool:v forKey:kBypassKey];
    [d synchronize];
    [self refreshContent];
}

@end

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

static void XLShowDiag(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *p = XLPresenter();
        if (!p || p.presentedViewController) return;
        XLDiagVC *vc = [[XLDiagVC alloc] init];
        vc.modalPresentationStyle = UIModalPresentationFullScreen;
        [p presentViewController:vc animated:YES completion:nil];
    });
}

static BOOL XLShowConfig(BOOL firstRun) {
    UIViewController *p = XLPresenter();
    if (!p || p.presentedViewController) return NO;

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"小零助手 · 自建服务端"
                                                                 message:(firstRun ? @"首次启动：已预填默认的自建服务地址与密钥，直接点“保存”即可；也可改成你自己的地址。" : @"修改自建服务端地址与密钥，保存后立即对新请求生效。")
                                                          preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"服务地址，如 http://1.2.3.4:7862";
        tf.text = XLEffectiveServerString();
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"密钥（API_SECRET，可留空）";
        tf.text = XLEffectiveKey();
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        NSString *h = [d stringForKey:kHeaderKey];
        tf.placeholder = @"密钥请求头，默认 X-Tracker-Secret";
        tf.text = h.length ? h : @"X-Tracker-Secret";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *srv = XLTrim(ac.textFields[0].text ?: @"");
        NSString *key = XLTrim(ac.textFields[1].text ?: @"");
        NSString *hdr = XLTrim(ac.textFields[2].text ?: @"");
        if (!hdr.length) hdr = @"X-Tracker-Secret";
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
        XLLog(@"CONFIG saved server=%@ header=%@ keyLen=%lu", srv, hdr, (unsigned long)key.length);
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"诊断" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            XLShowDiag();
        });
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

static void XLSetBoolEverywhere(NSString *key) {
    NSUserDefaults *sd = [NSUserDefaults standardUserDefaults];
    [sd setBool:YES forKey:key];
    [sd synchronize];
    NSUserDefaults *gd = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
    if (gd) {
        [gd setBool:YES forKey:key];
        [gd synchronize];
    }
}

__attribute__((constructor)) static void XLInit(void) {
    XLForceAcceptDisclaimer();
    XLInstallSwizzles();

    // 迁移旧版本保存的 7860 直连地址到网关地址（7862）
    NSUserDefaults *ud0 = [NSUserDefaults standardUserDefaults];
    NSString *storedSrv = [ud0 stringForKey:kServerKey];
    if (storedSrv.length) {
        NSString *norm = XLNormalizeServer(storedSrv);
        if (![norm isEqualToString:storedSrv]) {
            [ud0 setObject:norm forKey:kServerKey];
            [ud0 synchronize];
            XLLog(@"migrated server %@ -> %@", storedSrv, norm);
        }
    }

    // 充电页「免费领70度充电卡」推广属于原后端活动，自建服务端无法领取：
    // 预置标记 + hook NSUserDefaults 让三个键恒为已处理，彻底不弹窗/不显示横幅。
    XLSetBoolEverywhere(kPromoKey);
    XLSetBoolEverywhere(@"charge.promotion.banner");
    XLSetBoolEverywhere(@"charge.promotion.claim");
    XLInstallPromoOverride();
    XLLog(@"XLInit done server=%@ bypass=%@", XLEffectiveServerString(), [[NSUserDefaults standardUserDefaults] boolForKey:kBypassKey] ? @"YES" : @"NO");

    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            XLSetupOverlay();
        }];

        if (UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) {
            XLSetupOverlay();
        }
    });
}
