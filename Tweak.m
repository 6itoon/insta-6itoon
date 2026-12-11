// insta 6itoon — Instagram tweak for sideload (no jailbreak, no Substrate)
// Features: hide Seen (Direct + Stories), confirm before Like / Follow,
//           two-finger long-press to download photo / video.
// Settings: three-finger double-tap anywhere in Instagram.
//
// Hook targets were taken from selector names found in Beegram.dylib.
// Every hook is installed by scanning Instagram's own classes at launch, so a
// selector that no longer exists in a new Instagram version is simply skipped
// (no crash). The settings menu shows which hooks actually attached.

#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <string.h>

#pragma mark - Prefs

static NSString *const kSeenDM    = @"i6_hide_seen_dm";
static NSString *const kSeenStory = @"i6_hide_seen_story";
static NSString *const kConfLike  = @"i6_confirm_like";
static NSString *const kConfFollow= @"i6_confirm_follow";
static NSString *const kDownload  = @"i6_download";
static NSString *const kHideTyping= @"i6_hide_typing";

static BOOL gBypassConfirm = NO; // set while the tweak itself presses a button

static BOOL Pref(NSString *key) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([d objectForKey:key] == nil) return YES; // everything on by default
    return [d boolForKey:key];
}
static void SetPref(NSString *key, BOOL v) { [NSUserDefaults.standardUserDefaults setBool:v forKey:key]; }

static NSMutableArray<NSString *> *gHookLog;

#pragma mark - UI helpers

static UIViewController *TopVC(void) {
    UIWindow *win = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) { win = w; break; }
        if (win) break;
    }
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static void Toast(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = TopVC();
        if (!vc) return;
        UIAlertController *a = [UIAlertController alertControllerWithTitle:nil message:text preferredStyle:UIAlertControllerStyleAlert];
        [vc presentViewController:a animated:YES completion:^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [a dismissViewControllerAnimated:YES completion:nil];
            });
        }];
    });
}

#pragma mark - Generic method hooks (arm64)
// On arm64 every integer/pointer argument travels in x2..x7, so a block that
// takes six uintptr_t values can forward any method whose arguments are only
// objects / integers / BOOL / pointers. Methods with float or struct
// arguments are skipped.

typedef uintptr_t (*Fn6)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t);
typedef NS_ENUM(int, HookKind) { HookNoop, HookReturnNo, HookConfirm };

typedef struct { const char *sel; HookKind kind; __unsafe_unretained NSString *pref; const char *title; } HookSpec;

static char SkipQualifiers(const char *t) {
    while (*t && strchr("rnNoORVA", *t)) t++;
    return *t;
}

static BOOL ArgsSupported(Method m) {
    unsigned n = method_getNumberOfArguments(m);
    if (n > 8) return NO;
    for (unsigned i = 2; i < n; i++) {
        char t[128]; method_getArgumentType(m, i, t, sizeof t);
        if (!strchr("@#:*^cCsSiIlLqQB", SkipQualifiers(t))) return NO;
    }
    return YES;
}

static void RetainArgs(unsigned mask, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uintptr_t e, uintptr_t f) {
    uintptr_t v[6] = {a, b, c, d, e, f};
    for (int i = 0; i < 6; i++) if ((mask >> i & 1) && v[i]) CFRetain((CFTypeRef)v[i]);
}
static void ReleaseArgs(unsigned mask, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uintptr_t e, uintptr_t f) {
    uintptr_t v[6] = {a, b, c, d, e, f};
    for (int i = 0; i < 6; i++) if ((mask >> i & 1) && v[i]) CFRelease((CFTypeRef)v[i]);
}

static void InstallHook(Class cls, Method m, HookSpec spec) {
    char rt[128]; method_getReturnType(m, rt, sizeof rt);
    char r = SkipQualifiers(rt);
    if (spec.kind != HookReturnNo && r != 'v') return;         // no-op / confirm only on void methods
    if (spec.kind == HookReturnNo && !strchr("BcC", r)) return; // return NO only on BOOL methods
    if (!ArgsSupported(m)) return;

    SEL sel = method_getName(m);
    Fn6 orig = (Fn6)method_getImplementation(m);
    NSString *pref = spec.pref;
    NSString *title = spec.title ? @(spec.title) : nil;
    HookKind kind = spec.kind;

    unsigned n = method_getNumberOfArguments(m);
    unsigned objMask = 0; // bit i set = argument i is an object
    for (unsigned i = 2; i < n; i++) {
        char t[128]; method_getArgumentType(m, i, t, sizeof t);
        if (SkipQualifiers(t) == '@') objMask |= 1u << (i - 2);
    }

    id block = ^uintptr_t(id self, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uintptr_t e, uintptr_t f) {
        if (!Pref(pref)) return orig(self, sel, a, b, c, d, e, f);
        if (kind == HookNoop || kind == HookReturnNo) return 0;
        if (gBypassConfirm) return orig(self, sel, a, b, c, d, e, f);

        // HookConfirm: keep objects alive until the user answers
        RetainArgs(objMask, a, b, c, d, e, f);
        CFTypeRef keepSelf = CFBridgingRetain(self);
        void (^cleanup)(void) = ^{ ReleaseArgs(objMask, a, b, c, d, e, f); CFRelease(keepSelf); };
        UIViewController *vc = TopVC();
        if (!vc) { orig(self, sel, a, b, c, d, e, f); cleanup(); return 0; }
        UIAlertController *al = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleAlert];
        [al addAction:[UIAlertAction actionWithTitle:@"بله" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            orig(self, sel, a, b, c, d, e, f);
            cleanup();
        }]];
        [al addAction:[UIAlertAction actionWithTitle:@"لغو" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { cleanup(); }]];
        [vc presentViewController:al animated:YES completion:nil];
        return 0;
    };
    method_setImplementation(m, imp_implementationWithBlock(block));
    [gHookLog addObject:[NSString stringWithFormat:@"%s  -[%s %s]", pref.UTF8String, class_getName(cls), sel_getName(sel)]];
}

static BOOL HasAny(const char *s, const char *const *words) {
    for (; *words; words++) if (strstr(s, *words)) return YES;
    return NO;
}

static NSString *GhostPrefForSelector(const char *sel, const char *cls) {
    static const char *const seenVerbs[] = {"markSeen", "MarkSeen", "markAsSeen", "MarkAsSeen", "markItemSeen",
        "sendSeen", "SendSeen", "reportSeen", "ReportSeen", "uploadSeen", "UploadSeen", "flushSeen", "FlushSeen",
        "sendReadReceipt", "SendReadReceipt", NULL};
    static const char *const typingVerbs[] = {"sendTypingStatus", "SendTypingStatus", "sendTypingIndicator",
        "SendTypingIndicator", "sendIsTyping", "SendIsTyping", NULL};
    static const char *const skip[] = {"Local", "local", "Cache", "cache", "should", "Should", "did", "Did", NULL};
    if (HasAny(sel, skip)) return nil;
    if (HasAny(sel, typingVerbs)) return kHideTyping;
    if (HasAny(sel, seenVerbs)) {
        if (strstr(cls, "Story") || strstr(cls, "Reel")) return kSeenStory;
        return kSeenDM;
    }
    return nil;
}

static void InstallAllHooks(void) {
    static const HookSpec specs[] = {
        // ---- Direct: hide seen
        {"markLastMessageAsSeen",            HookNoop,     nil, NULL},
        {"updateLastSeenMessage",            HookNoop,     nil, NULL},
        {"markNewestMessageSeenAfterUpdateAwayFromBottomWithIsEnabled:isActiveAndNearBottom:", HookNoop, nil, NULL},
        {"shouldUpdateLastSeenMessage",      HookReturnNo, nil, NULL},
        {"sendDisappearingMessagesAfterViewSeenState", HookNoop, nil, NULL},
        // ---- Stories: hide seen
        {"reportSeenItem:sectionController:",               HookNoop, nil, NULL},
        {"fullscreenSectionController:didMarkItemAsSeen:",  HookNoop, nil, NULL},
        // ---- Confirm like
        {"_onLikeButtonPressed:",            HookConfirm, nil, "لایک بشه؟"},
        {"_onLikeButtonPressed",             HookConfirm, nil, "لایک بشه؟"},
        {"didTapLikeButton",                 HookConfirm, nil, "لایک بشه؟"},
        {"handleStoryLikeTapWith:",          HookConfirm, nil, "استوری لایک بشه؟"},
        // ---- Confirm follow
        {"_onFollowButtonTapped:",           HookConfirm, nil, "فالو / آنفالو بشه؟"},
        {"didPressFollowButtonWith:",        HookConfirm, nil, "فالو / آنفالو بشه؟"},
        {"didPressFollowButtonFromControlEvent", HookConfirm, nil, "فالو / آنفالو بشه؟"},
        {"profileActionBarView:didTapFollowWithUserAction:", HookConfirm, nil, "فالو / آنفالو بشه؟"},
        {"navigationItemsControllerDidTapHeaderFollowButton:", HookConfirm, nil, "فالو بشه؟"},
    };
    #define N_SPECS ((int)(sizeof specs / sizeof specs[0]))
    // spec order above: 0-4 Direct seen, 5-6 Story seen, 7-10 like, rest follow
    #define PREF_FOR(i) ((i) < 5 ? kSeenDM : (i) < 7 ? kSeenStory : (i) < 11 ? kConfLike : kConfFollow)
    SEL sels[N_SPECS];
    for (int i = 0; i < N_SPECS; i++) sels[i] = sel_registerName(specs[i].sel);

    unsigned count = 0;
    Class *classes = objc_copyClassList(&count);
    for (unsigned c = 0; c < count; c++) {
        Class cls = classes[c];
        const char *img = class_getImageName(cls);
        if (!img || !strstr(img, "/Instagram.app/")) continue; // only Instagram's own code
        unsigned mc = 0;
        Method *methods = class_copyMethodList(cls, &mc);
        for (unsigned k = 0; k < mc; k++) {
            SEL s = method_getName(methods[k]);
            BOOL matched = NO;
            for (int i = 0; i < N_SPECS; i++) {
                if (s != sels[i]) continue;
                HookSpec sp = specs[i]; sp.pref = PREF_FOR(i);
                InstallHook(cls, methods[k], sp);
                matched = YES;
            }
            if (matched) continue;
            // Stronger ghost mode: catch any void "send/mark/report seen" or "send typing" method by name
            NSString *pref = GhostPrefForSelector(sel_getName(s), class_getName(cls));
            if (pref) {
                HookSpec sp = {sel_getName(s), HookNoop, pref, NULL};
                InstallHook(cls, methods[k], sp);
            }
        }
        free(methods);
    }
    free(classes);
}

#pragma mark - Download

static NSArray<UIView *> *AllSubviews(UIView *v, int depth) {
    NSMutableArray *out = [NSMutableArray arrayWithObject:v];
    if (depth <= 0) return out;
    for (UIView *s in v.subviews) [out addObjectsFromArray:AllSubviews(s, depth - 1)];
    return out;
}

static AVPlayerLayer *FindPlayerLayer(CALayer *l, CGPoint pWin, UIWindow *w) {
    if ([l isKindOfClass:AVPlayerLayer.class] && ((AVPlayerLayer *)l).player.currentItem) {
        CGRect r = [l convertRect:l.bounds toLayer:w.layer];
        if (CGRectContainsPoint(r, pWin)) return (AVPlayerLayer *)l;
    }
    for (CALayer *s in l.sublayers) { AVPlayerLayer *f = FindPlayerLayer(s, pWin, w); if (f) return f; }
    return nil;
}

static void SaveFileToPhotos(NSURL *file, BOOL video) {
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus st) {
        [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
            PHAssetCreationRequest *r = [PHAssetCreationRequest creationRequestForAsset];
            PHAssetResourceCreationOptions *o = [PHAssetResourceCreationOptions new];
            o.shouldMoveFile = YES;
            [r addResourceWithType:(video ? PHAssetResourceTypeVideo : PHAssetResourceTypePhoto) fileURL:file options:o];
        } completionHandler:^(BOOL ok, NSError *err) {
            Toast(ok ? @"ذخیره شد ✓" : [NSString stringWithFormat:@"خطا: %@", err.localizedDescription]);
        }];
    }];
}

static void SaveVideo(AVPlayerItem *item) {
    AVAsset *asset = item.asset;
    NSURL *tmp = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".mp4"]]];
    if ([asset isKindOfClass:AVURLAsset.class]) {
        NSURL *u = ((AVURLAsset *)asset).URL;
        if ([u.scheme hasPrefix:@"http"]) {
            Toast(@"در حال دانلود…");
            [[NSURLSession.sharedSession downloadTaskWithURL:u completionHandler:^(NSURL *loc, NSURLResponse *resp, NSError *err) {
                if (!loc) { Toast(@"دانلود ناموفق بود"); return; }
                [NSFileManager.defaultManager moveItemAtURL:loc toURL:tmp error:nil];
                SaveFileToPhotos(tmp, YES);
            }] resume];
            return;
        }
        if (u.isFileURL) {
            [NSFileManager.defaultManager copyItemAtURL:u toURL:tmp error:nil];
            SaveFileToPhotos(tmp, YES);
            return;
        }
    }
    // Fallback: export whatever the player has loaded
    AVAssetExportSession *ex = [AVAssetExportSession exportSessionWithAsset:asset presetName:AVAssetExportPresetHighestQuality];
    if (!ex) { Toast(@"این ویدیو قابل ذخیره نیست"); return; }
    ex.outputURL = tmp; ex.outputFileType = AVFileTypeMPEG4;
    Toast(@"در حال ذخیره ویدیو…");
    [ex exportAsynchronouslyWithCompletionHandler:^{
        if (ex.status == AVAssetExportSessionStatusCompleted) SaveFileToPhotos(tmp, YES);
        else Toast([NSString stringWithFormat:@"خطا: %@", ex.error.localizedDescription ?: @"export"]);
    }];
}

static void SaveImage(UIImage *img) {
    NSData *d = UIImageJPEGRepresentation(img, 1.0);
    NSURL *tmp = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".jpg"]]];
    [d writeToURL:tmp atomically:YES];
    SaveFileToPhotos(tmp, NO);
}

#pragma mark - Story helpers (found by class-name fragments, so they survive renames like Legacy/V2)

static UIWindow *KeyWindow(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) return w;
    }
    return nil;
}

static BOOL OnScreen(UIView *v) {
    if (!v.window || v.hidden || v.alpha < 0.05) return NO;
    CGRect r = [v convertRect:v.bounds toView:nil];
    CGFloat mid = CGRectGetMidX(v.window.bounds); // only the story page that is centered on screen
    return r.origin.x < mid && CGRectGetMaxX(r) > mid && CGRectIntersectsRect(r, v.window.bounds);
}

static UIView *FindView(UIView *root, NSString *classFragment) {
    if ([NSStringFromClass(root.class) containsString:classFragment] && OnScreen(root)) return root;
    for (UIView *s in root.subviews) { UIView *f = FindView(s, classFragment); if (f) return f; }
    return nil;
}

static NSArray<UILabel *> *Labels(UIView *root) {
    NSMutableArray *out = [NSMutableArray array];
    for (UIView *v in AllSubviews(root, 12))
        if ([v isKindOfClass:UILabel.class] && !v.hidden && ((UILabel *)v).text.length) [out addObject:v];
    [out sortUsingComparator:^NSComparisonResult(UILabel *x, UILabel *y) {
        CGFloat ax = [x convertPoint:CGPointZero toView:nil].x, bx = [y convertPoint:CGPointZero toView:nil].x;
        return ax < bx ? NSOrderedAscending : ax > bx ? NSOrderedDescending : NSOrderedSame;
    }];
    return out;
}

static UIView *StoryHeader(void) {
    UIWindow *w = KeyWindow();
    return w ? FindView(w, @"StoryFullscreenHeader") : nil;
}

// Username shown in the story header (left-most label)
static NSString *CurrentStoryUser(void) {
    UIView *h = StoryHeader();
    return h ? Labels(h).firstObject.text : nil;
}

// Identifies the story item currently shown: username + every header label (time, music, etc.)
static NSString *CurrentStoryKey(void) {
    UIView *h = StoryHeader();
    if (!h) return nil;
    return [[Labels(h) valueForKey:@"text"] componentsJoinedByString:@"|"];
}

static BOOL LabelMeansLike(NSString *l) {
    l = l.lowercaseString;
    if (!l.length) return NO;
    for (NSString *no in @[@"unlike", @"liked", @"لغو", @"برداشتن", @"پسندیده", @"لایک شده"]) if ([l containsString:no]) return NO;
    for (NSString *yes in @[@"like", @"لایک", @"پسند"]) if ([l containsString:yes]) return YES;
    return NO;
}

static UIControl *StoryLikeButton(void) {
    UIWindow *w = KeyWindow();
    UIView *footer = w ? (FindView(w, @"StoryFullscreenDefaultFooter") ?: FindView(w, @"StoryFullscreenFooter")) : nil;
    if (!footer) return nil;
    for (UIView *v in AllSubviews(footer, 12)) {
        if (![v isKindOfClass:UIControl.class] || v.hidden || !v.userInteractionEnabled) continue;
        UIControl *c = (UIControl *)v;
        if (c.isSelected) continue;
        if (LabelMeansLike(c.accessibilityLabel) || LabelMeansLike(c.accessibilityIdentifier)) return c;
    }
    return nil;
}

@interface I6Handler : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, copy) NSString *likeTarget;
@property (nonatomic, strong) NSTimer *likeTimer;
@property (nonatomic, strong) NSMutableSet<NSString *> *likedKeys;
@property (nonatomic) int likeMisses;
@property (nonatomic) int likeCount;
@end

@implementation I6Handler
+ (instancetype)shared { static I6Handler *h; static dispatch_once_t t; dispatch_once(&t, ^{ h = [I6Handler new]; }); return h; }

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o { return YES; }

- (void)onDownload:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan || !Pref(kDownload)) return;
    UIWindow *w = (UIWindow *)g.view;
    CGPoint p = [g locationInView:w];
    UIView *hit = [w hitTest:p withEvent:nil];
    // Walk up from the touched view; at each level look for a video layer, then an image, under the finger.
    for (UIView *anc = hit; anc && anc != w; anc = anc.superview) {
        AVPlayerLayer *pl = FindPlayerLayer(anc.layer, p, w);
        if (pl) { [self ask:@"ذخیره ویدیو" run:^{ SaveVideo(pl.player.currentItem); }]; return; }
        for (UIView *v in AllSubviews(anc, 6)) {
            if (![v isKindOfClass:UIImageView.class] || v.hidden || v.alpha < 0.05) continue;
            UIImage *img = ((UIImageView *)v).image;
            if (!img || img.size.width * img.scale < 150) continue;
            if (!CGRectContainsPoint([v convertRect:v.bounds toView:w], p)) continue;
            [self ask:@"ذخیره عکس" run:^{ SaveImage(img); }];
            return;
        }
    }
    Toast(@"عکس یا ویدیویی اینجا پیدا نشد");
}

- (void)ask:(NSString *)title run:(void (^)(void))run {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"insta 6itoon" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { run(); }]];
    [a addAction:[UIAlertAction actionWithTitle:@"لغو" style:UIAlertActionStyleCancel handler:nil]];
    UIViewController *vc = TopVC();
    a.popoverPresentationController.sourceView = vc.view;
    [vc presentViewController:a animated:YES completion:nil];
}

#pragma mark Story like (manual, only the person you are watching)

- (void)startStoryLike:(NSString *)user {
    self.likeTarget = user;
    self.likedKeys = [NSMutableSet set];
    self.likeMisses = 0;
    self.likeCount = 0;
    [self.likeTimer invalidate];
    self.likeTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(storyLikeTick) userInfo:nil repeats:YES];
    Toast([NSString stringWithFormat:@"لایک استوری‌های %@ شروع شد", user]);
}

- (void)stopStoryLike:(NSString *)why {
    [self.likeTimer invalidate];
    self.likeTimer = nil;
    if (self.likeTarget) Toast([NSString stringWithFormat:@"%@ — %d استوری لایک شد", why, self.likeCount]);
    self.likeTarget = nil;
}

- (void)storyLikeTick {
    UIViewController *top = TopVC();
    if ([top isKindOfClass:UIAlertController.class]) return; // our own alert is open
    NSString *user = CurrentStoryUser();
    if (!user) { if (++self.likeMisses >= 3) [self stopStoryLike:@"از استوری خارج شدی"]; return; }
    self.likeMisses = 0;
    if (![user isEqualToString:self.likeTarget]) { [self stopStoryLike:@"استوری‌های این نفر تمام شد"]; return; }

    NSString *key = CurrentStoryKey();
    if (!key || [self.likedKeys containsObject:key]) return; // never press twice on the same item
    UIControl *btn = StoryLikeButton();
    if (!btn) return;
    [self.likedKeys addObject:key];
    gBypassConfirm = YES;
    [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
    gBypassConfirm = NO;
    self.likeCount++;
}

#pragma mark User search

- (void)showUserSearch {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"جستجوی کاربر" message:@"یوزرنیم را بنویس" preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *t) {
        t.placeholder = @"username";
        t.autocapitalizationType = UITextAutocapitalizationTypeNone;
        t.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"باز کردن" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        NSString *u = [a.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" @"]];
        if (!u.length) return;
        NSString *enc = [u stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
        NSURL *url = [NSURL URLWithString:[@"instagram://user?username=" stringByAppendingString:enc]];
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL ok) {
            if (!ok) Toast(@"باز نشد");
        }];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"لغو" style:UIAlertActionStyleCancel handler:nil]];
    [TopVC() presentViewController:a animated:YES completion:nil];
}

#pragma mark Settings

- (void)onSettings:(UITapGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateRecognized) return;
    [self showSettings];
}

- (void)showSettings {
    NSArray *items = @[@[kSeenDM, @"مخفی کردن Seen دایرکت"], @[kSeenStory, @"مخفی کردن Seen استوری"],
                       @[kConfLike, @"تأیید قبل از لایک"], @[kConfFollow, @"تأیید قبل از فالو"],
                       @[kHideTyping, @"مخفی کردن «در حال نوشتن…»"],
                       @[kDownload, @"دانلود با لمس طولانی دو انگشتی"]];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"insta 6itoon"
        message:[NSString stringWithFormat:@"%lu هوک فعال شد", (unsigned long)gHookLog.count]
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSArray *it in items) {
        NSString *key = it[0];
        NSString *t = [NSString stringWithFormat:@"%@  %@", Pref(key) ? @"✅" : @"⬜️", it[1]];
        [a addAction:[UIAlertAction actionWithTitle:t style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            SetPref(key, !Pref(key));
            [self showSettings];
        }]];
    }
    // Story tools
    if (self.likeTarget) {
        [a addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"⏹ توقف لایک استوری‌های %@", self.likeTarget] style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
            [self stopStoryLike:@"متوقف شد"];
        }]];
    } else {
        NSString *user = CurrentStoryUser();
        if (user.length) {
            [a addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"❤️ لایک همه استوری‌های %@", user] style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
                [self startStoryLike:user];
            }]];
        }
    }
    [a addAction:[UIAlertAction actionWithTitle:@"🔎 جستجو و باز کردن پروفایل" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        [self showUserSearch];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"کپی لیست هوک‌ها (برای عیب‌یابی)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        UIPasteboard.generalPasteboard.string = gHookLog.count ? [gHookLog componentsJoinedByString:@"\n"] : @"(no hooks attached)";
        Toast(@"کپی شد");
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"بستن" style:UIAlertActionStyleCancel handler:nil]];
    UIViewController *vc = TopVC();
    a.popoverPresentationController.sourceView = vc.view;
    [vc presentViewController:a animated:YES completion:nil];
}

- (void)attachToWindow:(UIWindow *)w {
    static char kKey;
    if (!w || objc_getAssociatedObject(w, &kKey)) return;
    objc_setAssociatedObject(w, &kKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onDownload:)];
    lp.numberOfTouchesRequired = 2;
    lp.minimumPressDuration = 0.5;
    lp.cancelsTouchesInView = NO;
    lp.delegate = self;
    [w addGestureRecognizer:lp];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onSettings:)];
    tap.numberOfTouchesRequired = 3;
    tap.numberOfTapsRequired = 2;
    tap.cancelsTouchesInView = NO;
    tap.delegate = self;
    [w addGestureRecognizer:tap];
}
@end

#pragma mark - Entry

__attribute__((constructor)) static void I6Init(void) {
    gHookLog = [NSMutableArray new];
    @try { InstallAllHooks(); } @catch (__unused id e) {}

    [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        [I6Handler.shared attachToWindow:n.object];
    }];
}
