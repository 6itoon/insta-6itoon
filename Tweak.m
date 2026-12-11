// 6itoonGram — Instagram tweak for sideload (no jailbreak, no Substrate)
//
// Features (each one can be switched on/off in the settings screen):
//   • Ghost mode: hide Seen in Direct and Stories, hide "typing…"
//   • Confirm before Like / Follow
//   • Download photo / video / reel / story: two-finger long-press on the media
//   • Like every story of the person you are watching (manual, stops at the next person)
//   • Open a profile by username
// Settings screen: three-finger double-tap anywhere in Instagram.
//
// Hooks are installed by scanning only Instagram's own images at launch, so a
// selector that does not exist in an Instagram version is skipped (no crash).
// "About" in settings shows which hooks attached.

#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <string.h>

#define I6_NAME    @"6itoonGram"
#define I6_VERSION @"1.2.1"

#pragma mark - Prefs

static NSString *const kSeenDM     = @"i6_hide_seen_dm";
static NSString *const kSeenStory  = @"i6_hide_seen_story";
static NSString *const kHideTyping = @"i6_hide_typing";
static NSString *const kConfLike   = @"i6_confirm_like";
static NSString *const kConfFollow = @"i6_confirm_follow";
static NSString *const kDownload   = @"i6_download";
static NSString *const kDLButton   = @"i6_download_button";

static BOOL Pref(NSString *key) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([d objectForKey:key] == nil) return YES; // everything on by default
    return [d boolForKey:key];
}
static void SetPref(NSString *key, BOOL v) { [NSUserDefaults.standardUserDefaults setBool:v forKey:key]; }

static NSMutableArray<NSString *> *gHookLog;
static BOOL gBypassConfirm = NO; // set while an already-confirmed action (or the tweak itself) runs

#pragma mark - UI helpers

static UIWindow *KeyWindow(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) return w;
    }
    return nil;
}

static UIViewController *TopVC(void) {
    UIViewController *vc = KeyWindow().rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) vc = vc.presentedViewController;
    return vc;
}

// Small HUD label instead of an alert, so it never collides with another presented screen.
static void Toast(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = KeyWindow();
        if (!w) return;
        static NSInteger tag = 0x6170;
        [[w viewWithTag:tag] removeFromSuperview];
        UILabel *l = [UILabel new];
        l.tag = tag;
        l.text = text;
        l.numberOfLines = 0;
        l.textAlignment = NSTextAlignmentCenter;
        l.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        l.textColor = UIColor.whiteColor;
        l.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.92];
        l.layer.cornerRadius = 14;
        l.clipsToBounds = YES;
        CGFloat maxW = w.bounds.size.width - 60;
        CGSize sz = [l sizeThatFits:CGSizeMake(maxW - 32, CGFLOAT_MAX)];
        l.frame = CGRectMake(0, 0, MIN(maxW, sz.width + 32), sz.height + 22);
        l.center = CGPointMake(CGRectGetMidX(w.bounds), w.bounds.size.height - w.safeAreaInsets.bottom - 110);
        l.alpha = 0;
        l.userInteractionEnabled = NO;
        [w addSubview:l];
        [UIView animateWithDuration:0.2 animations:^{ l.alpha = 1; } completion:^(BOOL f) {
            [UIView animateWithDuration:0.3 delay:1.6 options:0 animations:^{ l.alpha = 0; } completion:^(BOOL f2) { [l removeFromSuperview]; }];
        }];
    });
}

static NSArray<UIView *> *AllSubviews(UIView *v, int depth) {
    NSMutableArray *out = [NSMutableArray arrayWithObject:v];
    if (depth <= 0) return out;
    for (UIView *s in v.subviews) [out addObjectsFromArray:AllSubviews(s, depth - 1)];
    return out;
}

#pragma mark - Generic method hooks (arm64)
// On arm64 integer/pointer arguments travel in x2..x7, so a block taking six
// uintptr_t values can forward any method whose arguments are only objects /
// integers / BOOL / pointers. Methods with float or struct arguments are skipped.

typedef uintptr_t (*Fn6)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t);
typedef NS_ENUM(int, HookKind) { HookNoop, HookReturnNo, HookConfirm };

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

static void InstallHook(Class cls, Method m, HookKind kind, NSString *pref, NSString *title) {
    char rt[128]; method_getReturnType(m, rt, sizeof rt);
    char r = SkipQualifiers(rt);
    if (kind != HookReturnNo && r != 'v') return;          // no-op / confirm only on void methods
    if (kind == HookReturnNo && !strchr("BcC", r)) return; // return NO only on BOOL methods
    if (!ArgsSupported(m)) return;
    if (kind != HookConfirm) {
        unsigned na = method_getNumberOfArguments(m);
        for (unsigned i = 2; i < na; i++) {
            char t[128]; method_getArgumentType(m, i, t, sizeof t);
            const char *q = t; while (*q && strchr("rnNoORVA", *q)) q++;
            if (q[0] == '@' && q[1] == '?') return; // has a block argument
        }
    }

    SEL sel = method_getName(m);
    Fn6 orig = (Fn6)method_getImplementation(m);

    unsigned n = method_getNumberOfArguments(m);
    unsigned objMask = 0;
    for (unsigned i = 2; i < n; i++) {
        char t[128]; method_getArgumentType(m, i, t, sizeof t);
        if (SkipQualifiers(t) == '@') objMask |= 1u << (i - 2);
    }

    id block = ^uintptr_t(id self, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uintptr_t e, uintptr_t f) {
        if (!Pref(pref)) return orig(self, sel, a, b, c, d, e, f);
        if (kind == HookNoop || kind == HookReturnNo) return 0;

        // HookConfirm. Nested hooked calls (subclass → super, view → handler) pass straight through.
        if (gBypassConfirm || !NSThread.isMainThread) return orig(self, sel, a, b, c, d, e, f);
        UIViewController *vc = TopVC();
        if (!vc || [vc isKindOfClass:UIAlertController.class] || vc.isBeingPresented || vc.isBeingDismissed || !vc.view.window)
            return orig(self, sel, a, b, c, d, e, f);

        RetainArgs(objMask, a, b, c, d, e, f);
        CFTypeRef keepSelf = CFBridgingRetain(self);
        void (^cleanup)(void) = ^{ ReleaseArgs(objMask, a, b, c, d, e, f); CFRelease(keepSelf); };
        UIAlertController *al = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleAlert];
        [al addAction:[UIAlertAction actionWithTitle:@"لغو" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { cleanup(); }]];
        [al addAction:[UIAlertAction actionWithTitle:@"بله" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            gBypassConfirm = YES;
            orig((__bridge id)keepSelf, sel, a, b, c, d, e, f);
            gBypassConfirm = NO;
            cleanup();
        }]];
        [vc presentViewController:al animated:YES completion:nil];
        return 0;
    };
    method_setImplementation(m, imp_implementationWithBlock(block));
    [gHookLog addObject:[NSString stringWithFormat:@"%@  -[%s %s]", pref, class_getName(cls), sel_getName(sel)]];
}

typedef struct { const char *sel; HookKind kind; int group; const char *title; } HookSpec;
enum { G_DM, G_STORY, G_LIKE, G_FOLLOW };

static NSString *PrefForGroup(int g) {
    switch (g) { case G_DM: return kSeenDM; case G_STORY: return kSeenStory; case G_LIKE: return kConfLike; default: return kConfFollow; }
}

static BOOL HasAny(const char *s, const char *const *words) {
    for (; *words; words++) if (strstr(s, *words)) return YES;
    return NO;
}

// Stronger ghost mode: any void "send/mark/report seen" or "send typing" method, found by name.
static NSString *GhostPrefForSelector(const char *sel, const char *cls) {
    static const char *const seenVerbs[] = {"markSeen", "MarkSeen", "markAsSeen", "MarkAsSeen", "markItemSeen",
        "sendSeen", "SendSeen", "reportSeen", "ReportSeen", "uploadSeen", "UploadSeen", "flushSeen", "FlushSeen",
        "sendReadReceipt", "SendReadReceipt", NULL};
    static const char *const typingVerbs[] = {"sendTypingStatus", "SendTypingStatus", "sendTypingIndicator",
        "SendTypingIndicator", "sendIsTyping", "SendIsTyping", NULL};
    static const char *const skip[] = {"Local", "local", "Cache", "cache", "should", "Should", "did", "Did",
        "will", "Will", "Count", "count", NULL};
    if (HasAny(sel, skip)) return nil;
    if (HasAny(sel, typingVerbs)) return kHideTyping;
    if (HasAny(sel, seenVerbs)) return (strstr(cls, "Story") || strstr(cls, "Reel")) ? kSeenStory : kSeenDM;
    return nil;
}

static void HookClass(Class cls, const HookSpec *specs, int nSpecs, const SEL *sels) {
    unsigned mc = 0;
    Method *methods = class_copyMethodList(cls, &mc);
    for (unsigned k = 0; k < mc; k++) {
        SEL s = method_getName(methods[k]);
        BOOL matched = NO;
        for (int i = 0; i < nSpecs; i++) {
            if (s != sels[i]) continue;
            InstallHook(cls, methods[k], specs[i].kind, PrefForGroup(specs[i].group),
                        specs[i].title ? @(specs[i].title) : nil);
            matched = YES;
            break;
        }
        if (matched) continue;
        NSString *pref = GhostPrefForSelector(sel_getName(s), class_getName(cls));
        if (pref) InstallHook(cls, methods[k], HookNoop, pref, nil);
    }
    free(methods);
}

static void MaybeHookLayout(Class cls, const char *name);

static void InstallAllHooks(void) {
    static const HookSpec specs[] = {
        // Direct: hide seen
        {"markLastMessageAsSeen", HookNoop, G_DM, NULL},
        {"updateLastSeenMessage", HookNoop, G_DM, NULL},
        {"markNewestMessageSeenAfterUpdateAwayFromBottomWithIsEnabled:isActiveAndNearBottom:", HookNoop, G_DM, NULL},
        {"shouldUpdateLastSeenMessage", HookReturnNo, G_DM, NULL},
        {"sendDisappearingMessagesAfterViewSeenState", HookNoop, G_DM, NULL},
        // Stories: hide seen
        {"reportSeenItem:sectionController:", HookNoop, G_STORY, NULL},
        {"fullscreenSectionController:didMarkItemAsSeen:", HookNoop, G_STORY, NULL},
        // Confirm like
        {"_onLikeButtonPressed:", HookConfirm, G_LIKE, "لایک بشه؟"},
        {"_onLikeButtonPressed", HookConfirm, G_LIKE, "لایک بشه؟"},
        {"didTapLikeButton", HookConfirm, G_LIKE, "لایک بشه؟"},
        {"handleStoryLikeTapWith:", HookConfirm, G_LIKE, "استوری لایک بشه؟"},
        // Confirm follow
        {"_onFollowButtonTapped:", HookConfirm, G_FOLLOW, "فالو / آنفالو بشه؟"},
        {"didPressFollowButtonWith:", HookConfirm, G_FOLLOW, "فالو / آنفالو بشه؟"},
        {"didPressFollowButtonFromControlEvent", HookConfirm, G_FOLLOW, "فالو / آنفالو بشه؟"},
        {"profileActionBarView:didTapFollowWithUserAction:", HookConfirm, G_FOLLOW, "فالو / آنفالو بشه؟"},
        {"navigationItemsControllerDidTapHeaderFollowButton:", HookConfirm, G_FOLLOW, "فالو بشه؟"},
    };
    const int nSpecs = (int)(sizeof specs / sizeof specs[0]);
    SEL sels[sizeof specs / sizeof specs[0]];
    for (int i = 0; i < nSpecs; i++) sels[i] = sel_registerName(specs[i].sel);

    // Only Instagram's own binaries (main executable + its Frameworks). Faster than objc_copyClassList
    // and never touches system classes.
    uint32_t imgCount = _dyld_image_count();
    for (uint32_t im = 0; im < imgCount; im++) {
        const char *path = _dyld_get_image_name(im);
        if (!path || !strstr(path, "/Instagram.app/") || strstr(path, "6itoonGram")) continue;
        unsigned cc = 0;
        const char **names = objc_copyClassNamesForImage(path, &cc);
        for (unsigned c = 0; c < cc; c++) {
            Class cls = objc_getClass(names[c]);
            if (!cls) continue;
            HookClass(cls, specs, nSpecs, sels);
            MaybeHookLayout(cls, names[c]);
        }
        free(names);
    }
}

#pragma mark - Download

static AVPlayerLayer *FindPlayerLayer(CALayer *l, CGPoint pWin, UIWindow *w) {
    if (l.hidden) return nil;
    if ([l isKindOfClass:AVPlayerLayer.class] && ((AVPlayerLayer *)l).player.currentItem) {
        CGRect r = [l convertRect:l.bounds toLayer:w.layer];
        if (CGRectContainsPoint(r, pWin)) return (AVPlayerLayer *)l;
    }
    for (CALayer *s in l.sublayers) { AVPlayerLayer *f = FindPlayerLayer(s, pWin, w); if (f) return f; }
    return nil;
}

static NSURL *TempFile(NSString *ext) {
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"6itoonGram-%@.%@", NSUUID.UUID.UUIDString, ext]]];
}

typedef NS_ENUM(int, I6Deliver) { I6DeliverPhotos, I6DeliverShare, I6DeliverAudio };

static void SaveFileToPhotos(NSURL *file, BOOL video) {
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus st) {
        if (st != PHAuthorizationStatusAuthorized && st != PHAuthorizationStatusLimited) {
            Toast(@"دسترسی Photos داده نشده (Settings ← Instagram ← Photos)");
            [NSFileManager.defaultManager removeItemAtURL:file error:nil];
            return;
        }
        [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
            PHAssetCreationRequest *r = [PHAssetCreationRequest creationRequestForAsset];
            PHAssetResourceCreationOptions *o = [PHAssetResourceCreationOptions new];
            o.shouldMoveFile = YES;
            [r addResourceWithType:(video ? PHAssetResourceTypeVideo : PHAssetResourceTypePhoto) fileURL:file options:o];
        } completionHandler:^(BOOL ok, NSError *err) {
            Toast(ok ? @"ذخیره شد ✓" : [NSString stringWithFormat:@"خطا: %@", err.localizedDescription]);
            if (!ok) [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        }];
    }];
}

static void ShareFile(NSURL *file) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = TopVC();
        if (!vc) return;
        UIActivityViewController *a = [[UIActivityViewController alloc] initWithActivityItems:@[file] applicationActivities:nil];
        a.completionWithItemsHandler = ^(UIActivityType t, BOOL done, NSArray *items, NSError *e) {
            [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        };
        a.popoverPresentationController.sourceView = vc.view;
        a.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(vc.view.bounds), CGRectGetMidY(vc.view.bounds), 1, 1);
        [vc presentViewController:a animated:YES completion:nil];
    });
}

// Gets the playing video as a local .mp4 (direct download when possible, otherwise exports what the player loaded)
static void ObtainVideoFile(AVPlayerItem *item, void (^done)(NSURL *file)) {
    AVAsset *asset = item.asset;
    NSURL *tmp = TempFile(@"mp4");
    void (^export)(void) = ^{
        AVAssetExportSession *ex = [AVAssetExportSession exportSessionWithAsset:asset presetName:AVAssetExportPresetHighestQuality];
        if (!ex) { Toast(@"این ویدیو قابل ذخیره نیست"); return; }
        ex.outputURL = tmp;
        ex.outputFileType = AVFileTypeMPEG4;
        [ex exportAsynchronouslyWithCompletionHandler:^{
            if (ex.status == AVAssetExportSessionStatusCompleted) done(tmp);
            else Toast([NSString stringWithFormat:@"خطا: %@", ex.error.localizedDescription ?: @"export"]);
        }];
    };
    Toast(@"در حال دانلود…");
    if ([asset isKindOfClass:AVURLAsset.class]) {
        NSURL *u = ((AVURLAsset *)asset).URL;
        if ([u.scheme.lowercaseString hasPrefix:@"http"]) {
            [[NSURLSession.sharedSession downloadTaskWithURL:u completionHandler:^(NSURL *loc, NSURLResponse *resp, NSError *err) {
                NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 200;
                if (!loc || code >= 400 || ![NSFileManager.defaultManager moveItemAtURL:loc toURL:tmp error:nil]) { export(); return; }
                done(tmp);
            }] resume];
            return;
        }
        if (u.isFileURL && [NSFileManager.defaultManager copyItemAtURL:u toURL:tmp error:nil]) { done(tmp); return; }
    }
    export();
}

static void ExtractAudio(NSURL *video, void (^done)(NSURL *file)) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:video options:nil];
    AVAssetExportSession *ex = [AVAssetExportSession exportSessionWithAsset:asset presetName:AVAssetExportPresetAppleM4A];
    if (!ex) { Toast(@"این ویدیو صدا ندارد"); [NSFileManager.defaultManager removeItemAtURL:video error:nil]; return; }
    NSURL *out = TempFile(@"m4a");
    ex.outputURL = out;
    ex.outputFileType = AVFileTypeAppleM4A;
    [ex exportAsynchronouslyWithCompletionHandler:^{
        [NSFileManager.defaultManager removeItemAtURL:video error:nil];
        if (ex.status == AVAssetExportSessionStatusCompleted) done(out);
        else Toast([NSString stringWithFormat:@"خطا: %@", ex.error.localizedDescription ?: @"audio"]);
    }];
}

static void DeliverVideo(AVPlayerItem *item, I6Deliver how) {
    ObtainVideoFile(item, ^(NSURL *file) {
        if (how == I6DeliverPhotos) SaveFileToPhotos(file, YES);
        else if (how == I6DeliverShare) ShareFile(file);
        else ExtractAudio(file, ^(NSURL *a) { ShareFile(a); });
    });
}

static void DeliverImage(UIImage *img, I6Deliver how) {
    if (how == I6DeliverAudio) { Toast(@"این پست ویدیو نیست"); return; }
    NSData *d = UIImageJPEGRepresentation(img, 1.0);
    if (!d) { Toast(@"این عکس قابل ذخیره نیست"); return; }
    NSURL *tmp = TempFile(@"jpg");
    [d writeToURL:tmp atomically:YES];
    if (how == I6DeliverShare) ShareFile(tmp); else SaveFileToPhotos(tmp, NO);
}

static void SaveVideo(AVPlayerItem *item) { DeliverVideo(item, I6DeliverPhotos); }
static void SaveImage(UIImage *img) { DeliverImage(img, I6DeliverPhotos); }

#pragma mark - Story helpers (found by class-name fragments, so they survive renames like Legacy/V2)

static BOOL OnScreen(UIView *v) {
    if (!v.window || v.hidden || v.alpha < 0.05) return NO;
    CGRect r = [v convertRect:v.bounds toView:nil];
    CGFloat mid = CGRectGetMidX(v.window.bounds); // only the story page centered on screen
    return r.origin.x < mid && CGRectGetMaxX(r) > mid && CGRectIntersectsRect(r, v.window.bounds);
}

static UIView *FindView(UIView *root, NSString *classFragment) {
    if (!root || root.hidden) return nil;
    if ([NSStringFromClass(root.class) containsString:classFragment] && OnScreen(root)) return root;
    for (UIView *s in root.subviews) { UIView *f = FindView(s, classFragment); if (f) return f; }
    return nil;
}

static NSArray<UILabel *> *Labels(UIView *root) {
    NSMutableArray *out = [NSMutableArray array];
    for (UIView *v in AllSubviews(root, 12))
        if ([v isKindOfClass:UILabel.class] && !v.hidden && ((UILabel *)v).text.length) [out addObject:v];
    BOOL rtl = root.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    [out sortUsingComparator:^NSComparisonResult(UILabel *x, UILabel *y) {
        CGFloat ax = [x convertPoint:CGPointZero toView:nil].x, bx = [y convertPoint:CGPointZero toView:nil].x;
        if (rtl) { CGFloat t = ax; ax = -bx; bx = -t; }
        return ax < bx ? NSOrderedAscending : ax > bx ? NSOrderedDescending : NSOrderedSame;
    }];
    return out;
}

static UIView *StoryHeader(void) {
    UIWindow *w = KeyWindow();
    return w ? FindView(w, @"StoryFullscreenHeader") : nil;
}

// Username in the story header = the first label in reading order
static NSString *CurrentStoryUser(void) {
    UIView *h = StoryHeader();
    return h ? Labels(h).firstObject.text : nil;
}

// Identifies the story item on screen: all header labels (username, time, music…)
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

#pragma mark - Download button (reels / posts / stories)

typedef NS_ENUM(int, I6BtnKind) { I6BtnReel, I6BtnFeed, I6BtnStory };

static BOOL CenterOnScreen(UIView *v) {
    if (!v.window || v.hidden || v.alpha < 0.05) return NO;
    CGRect r = [v convertRect:v.bounds toView:nil];
    CGRect w = v.window.bounds;
    return CGRectContainsPoint(w, CGPointMake(CGRectGetMidX(r), MIN(MAX(CGRectGetMidY(r), 1), w.size.height - 1)))
        && CGRectIntersectsRect(r, w);
}

static void CollectPlayers(CALayer *l, NSMutableArray *out) {
    if (l.hidden) return;
    if ([l isKindOfClass:AVPlayerLayer.class] && ((AVPlayerLayer *)l).player.currentItem) [out addObject:l];
    for (CALayer *s in l.sublayers) CollectPlayers(s, out);
}

static CGFloat AreaOnWindow(CGRect r, UIWindow *w) {
    CGRect i = CGRectIntersection(r, w.bounds);
    return CGRectIsNull(i) ? 0 : i.size.width * i.size.height;
}

// The views that belong to the same reel / post / story as the button
static NSArray<UIView *> *MediaRoots(UIView *btn, I6BtnKind kind) {
    UIWindow *w = btn.window;
    if (!w) return @[];
    if (kind == I6BtnFeed) {
        // IGListKit: one post = one section split into cells (header, media, buttons, caption…)
        UICollectionViewCell *cell = nil; UICollectionView *cv = nil;
        for (UIView *v = btn; v; v = v.superview) {
            if (!cell && [v isKindOfClass:UICollectionViewCell.class]) cell = (UICollectionViewCell *)v;
            else if (cell && [v isKindOfClass:UICollectionView.class]) { cv = (UICollectionView *)v; break; }
        }
        NSIndexPath *ip = cell && cv ? [cv indexPathForCell:cell] : nil;
        if (ip) {
            NSMutableArray *out = [NSMutableArray array];
            for (UICollectionViewCell *c in cv.visibleCells) {
                NSIndexPath *cip = [cv indexPathForCell:c];
                if (cip && cip.section == ip.section) [out addObject:c];
            }
            if (out.count) return out;
        }
    }
    // Reels / stories: climb until the view covers (almost) the whole screen
    UIView *v = btn.superview;
    while (v.superview && v.bounds.size.height < w.bounds.size.height * 0.85) v = v.superview;
    if (kind == I6BtnReel) {
        for (UIView *a = btn.superview; a; a = a.superview)
            if ([a isKindOfClass:UICollectionViewCell.class]) return @[a];
    }
    return v ? @[v] : @[];
}

static AVPlayerItem *BestVideo(NSArray<UIView *> *roots) {
    UIWindow *w = roots.firstObject.window;
    NSMutableArray *players = [NSMutableArray array];
    for (UIView *r in roots) CollectPlayers(r.layer, players);
    AVPlayerLayer *best = nil; CGFloat bestA = 0;
    for (AVPlayerLayer *l in players) {
        CGFloat a = AreaOnWindow([l convertRect:l.bounds toLayer:w.layer], w);
        if (a > bestA) { bestA = a; best = l; }
    }
    return bestA > 0 ? best.player.currentItem : nil;
}

static UIImage *BestImage(NSArray<UIView *> *roots) {
    UIWindow *w = roots.firstObject.window;
    UIImageView *best = nil; CGFloat bestA = 0;
    for (UIView *r in roots) for (UIView *v in AllSubviews(r, 14)) {
        if (![v isKindOfClass:UIImageView.class] || !CenterOnScreen(v)) continue;
        UIImage *img = ((UIImageView *)v).image;
        if (!img || MIN(v.bounds.size.width, v.bounds.size.height) < 120) continue; // skip avatars and icons
        CGFloat a = AreaOnWindow([v convertRect:v.bounds toView:nil], w);
        if (a > bestA) { bestA = a; best = (UIImageView *)v; }
    }
    return best.image;
}

static NSString *BestCaption(NSArray<UIView *> *roots) {
    NSString *best = nil;
    for (UIView *r in roots) for (UIView *v in AllSubviews(r, 16)) {
        NSString *t = nil;
        if ([v isKindOfClass:UILabel.class]) t = ((UILabel *)v).text;
        else if ([v isKindOfClass:UITextView.class]) t = ((UITextView *)v).text;
        if (!t.length) t = v.accessibilityLabel;
        if (t.length > best.length) best = t;
    }
    return best;
}

static void RunDownload(UIView *btn, I6BtnKind kind, I6Deliver how) {
    NSArray *roots = MediaRoots(btn, kind);
    AVPlayerItem *video = BestVideo(roots);
    if (video) { DeliverVideo(video, how); return; }
    UIImage *img = BestImage(roots);
    if (img) { DeliverImage(img, how); return; }
    Toast(@"عکس یا ویدیویی پیدا نشد");
}

static UIButton *MakeDownloadButton(I6BtnKind kind) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:(kind == I6BtnFeed ? 22 : 25) weight:UIImageSymbolWeightRegular];
    [b setImage:[UIImage systemImageNamed:@"arrow.down.circle" withConfiguration:cfg] forState:UIControlStateNormal];
    b.tintColor = kind == I6BtnFeed ? UIColor.labelColor : UIColor.whiteColor;
    if (kind != I6BtnFeed) {
        b.layer.shadowColor = UIColor.blackColor.CGColor;
        b.layer.shadowOpacity = 0.45;
        b.layer.shadowRadius = 3;
        b.layer.shadowOffset = CGSizeZero;
    }
    b.accessibilityLabel = @"6itoonGram download";
    __weak UIButton *wb = b;
    void (^go)(I6Deliver) = ^(I6Deliver how) { UIButton *s = wb; if (s) RunDownload(s, kind, how); };
    NSMutableArray *items = [NSMutableArray arrayWithArray:@[
        [UIAction actionWithTitle:@"دانلود کنید" image:[UIImage systemImageNamed:@"arrow.down.to.line"] identifier:nil handler:^(UIAction *a) { go(I6DeliverPhotos); }],
        [UIAction actionWithTitle:@"دانلود و اشتراک‌گذاری" image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil handler:^(UIAction *a) { go(I6DeliverShare); }],
        [UIAction actionWithTitle:@"دانلود فایل صوتی" image:[UIImage systemImageNamed:@"music.note"] identifier:nil handler:^(UIAction *a) { go(I6DeliverAudio); }],
    ]];
    if (kind != I6BtnStory) {
        [items addObject:[UIAction actionWithTitle:@"کپی کپشن" image:[UIImage systemImageNamed:@"text.quote"] identifier:nil handler:^(UIAction *a) {
            UIButton *s = wb; if (!s) return;
            NSString *t = BestCaption(MediaRoots(s, kind));
            if (t.length) { UIPasteboard.generalPasteboard.string = t; Toast(@"کپشن کپی شد"); }
            else Toast(@"کپشنی پیدا نشد");
        }]];
    }
    b.menu = [UIMenu menuWithTitle:@"6itoonGram" children:items];
    b.showsMenuAsPrimaryAction = YES;
    return b;
}

static char kI6BtnKey;

static void LayoutDownloadButton(UIView *host, I6BtnKind kind) {
    UIButton *b = objc_getAssociatedObject(host, &kI6BtnKey);
    if (!Pref(kDLButton)) { b.hidden = YES; return; }
    UIView *parent = kind == I6BtnFeed ? host : host.superview;
    if (!parent || !host.window || host.bounds.size.width < 1) { b.hidden = YES; return; }
    if (!b) { b = MakeDownloadButton(kind); objc_setAssociatedObject(host, &kI6BtnKey, b, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    if (b.superview != parent) [parent addSubview:b];
    b.hidden = host.hidden || host.alpha < 0.01;
    BOOL rtl = host.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGRect f = host.frame;
    switch (kind) {
        case I6BtnReel:   // above the like / comment / share column
            b.frame = CGRectMake(CGRectGetMidX(f) - 22, CGRectGetMinY(f) - 50, 44, 44); break;
        case I6BtnStory:  // above the reply bar, on the side of the like button
            b.frame = CGRectMake(rtl ? CGRectGetMinX(f) + 8 : CGRectGetMaxX(f) - 52, CGRectGetMinY(f) - 50, 44, 44); break;
        case I6BtnFeed: { // inside the like / comment / share bar, next to the save button
            CGFloat h = host.bounds.size.height, wdt = host.bounds.size.width;
            b.frame = CGRectMake(rtl ? 50 : wdt - 94, (h - 44) / 2, 44, 44); break;
        }
    }
    [parent bringSubviewToFront:b];
}

static BOOL NameIs(const char *name, const char *want) {
    if (!strcmp(name, want)) return YES;
    size_t n = strlen(name), k = strlen(want);  // Swift-mangled: _TtC<module><len><name>
    return !strncmp(name, "_TtC", 4) && n > k && !strcmp(name + n - k, want);
}

static void MaybeHookLayout(Class cls, const char *name) {
    int kind;
    if (NameIs(name, "IGSundialViewerVerticalUFI")) kind = I6BtnReel;
    else if (NameIs(name, "IGUFIButtonBarView")) kind = I6BtnFeed;
    else if (NameIs(name, "IGStoryFullscreenDefaultFooterView")) kind = I6BtnStory;
    else return;

    SEL sel = @selector(layoutSubviews);
    Method own = NULL;
    unsigned mc = 0;
    Method *ms = class_copyMethodList(cls, &mc);
    for (unsigned i = 0; i < mc; i++) if (method_getName(ms[i]) == sel) own = ms[i];
    free(ms);
    IMP orig = own ? method_getImplementation(own) : NULL;
    Class sup = class_getSuperclass(cls);
    id block = ^(UIView *self) {
        IMP o = orig ?: class_getMethodImplementation(sup, sel);
        ((void (*)(id, SEL))o)(self, sel);
        LayoutDownloadButton(self, (I6BtnKind)kind);
    };
    IMP imp = imp_implementationWithBlock(block);
    if (own) method_setImplementation(own, imp);
    else class_addMethod(cls, sel, imp, "v@:");
    [gHookLog addObject:[NSString stringWithFormat:@"%@  -[%s layoutSubviews]", kDLButton, name]];
}

#pragma mark - Settings screen

@class I6Handler;
static void I6OpenProfile(NSString *username);

typedef NS_ENUM(int, I6RowType) { I6RowToggle, I6RowMenu, I6RowAction, I6RowInfo };

@interface I6Row : NSObject
@property (nonatomic) I6RowType type;
@property (nonatomic, copy) NSString *title, *subtitle, *icon, *key, *badge;
@property (nonatomic, copy) NSArray *(^menu)(void);       // sections for a sub-screen
@property (nonatomic, copy) void (^action)(UIViewController *from);
@property (nonatomic) BOOL destructive;
@end
@implementation I6Row
+ (instancetype)type:(I6RowType)t title:(NSString *)title sub:(NSString *)sub icon:(NSString *)icon {
    I6Row *r = [I6Row new]; r.type = t; r.title = title; r.subtitle = sub; r.icon = icon; return r;
}
@end

// Section = @[header, @[rows], footer?]
@interface I6SettingsVC : UITableViewController
@property (nonatomic, copy) NSArray *(^builder)(void);
@property (nonatomic, strong) NSArray *sections;
@end

@implementation I6SettingsVC
- (instancetype)initWithTitle:(NSString *)title builder:(NSArray *(^)(void))builder {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) { self.title = title; self.builder = builder; }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    self.tableView.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    if (self.navigationController.viewControllers.firstObject == self)
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self reload]; }
- (void)reload { self.sections = self.builder(); [self.tableView reloadData]; }
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return self.sections.count; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return [self.sections[s][1] count]; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s { NSString *h = self.sections[s][0]; return h.length ? h : nil; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s { NSArray *x = self.sections[s]; return x.count > 2 ? x[2] : nil; }
- (void)tableView:(UITableView *)tv willDisplayHeaderView:(UIView *)v forSection:(NSInteger)s {
    if ([v isKindOfClass:UITableViewHeaderFooterView.class]) ((UITableViewHeaderFooterView *)v).textLabel.textAlignment = NSTextAlignmentRight;
}
- (void)tableView:(UITableView *)tv willDisplayFooterView:(UIView *)v forSection:(NSInteger)s {
    if ([v isKindOfClass:UITableViewHeaderFooterView.class]) ((UITableViewHeaderFooterView *)v).textLabel.textAlignment = NSTextAlignmentRight;
}

- (I6Row *)rowAt:(NSIndexPath *)ip { return self.sections[ip.section][1][ip.row]; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    I6Row *r = [self rowAt:ip];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    c.text = r.title;
    c.secondaryText = r.subtitle;
    c.textProperties.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    c.secondaryTextProperties.numberOfLines = 2;
    c.textProperties.alignment = UIListContentTextAlignmentNatural;
    if (r.icon) {
        c.image = [UIImage systemImageNamed:r.icon];
        c.imageProperties.tintColor = r.destructive ? UIColor.systemRedColor : UIColor.labelColor;
        c.imageProperties.reservedLayoutSize = CGSizeMake(30, 30);
    }
    if (r.destructive) c.textProperties.color = UIColor.systemRedColor;
    if (r.type == I6RowInfo) c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    cell.contentConfiguration = c;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (r.type == I6RowToggle) {
        UISwitch *sw = [UISwitch new];
        sw.on = Pref(r.key);
        sw.accessibilityIdentifier = r.key;
        [sw addTarget:self action:@selector(toggled:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (r.type == I6RowMenu || r.badge) {
        UIStackView *st = [UIStackView new];
        st.spacing = 8;
        st.alignment = UIStackViewAlignmentCenter;
        if (r.badge) {
            UILabel *b = [UILabel new];
            b.text = [NSString stringWithFormat:@"  %@  ", r.badge];
            b.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
            b.textColor = UIColor.whiteColor;
            b.backgroundColor = UIColor.systemBlueColor;
            b.layer.cornerRadius = 11;
            b.clipsToBounds = YES;
            [b.heightAnchor constraintEqualToConstant:22].active = YES;
            [st addArrangedSubview:b];
        }
        if (r.type == I6RowMenu) {
            UIImageView *chev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.left"]];
            chev.tintColor = UIColor.tertiaryLabelColor;
            [st addArrangedSubview:chev];
        }
        [st sizeToFit];
        st.frame = CGRectMake(0, 0, [st systemLayoutSizeFittingSize:UILayoutFittingCompressedSize].width, 30);
        cell.accessoryView = st;
    } else if (r.type == I6RowInfo) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)toggled:(UISwitch *)sw { SetPref(sw.accessibilityIdentifier, sw.on); }

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    I6Row *r = [self rowAt:ip];
    if (r.type == I6RowMenu && r.menu) {
        I6SettingsVC *sub = [[I6SettingsVC alloc] initWithTitle:r.title builder:r.menu];
        [self.navigationController pushViewController:sub animated:YES];
    } else if (r.type == I6RowAction && r.action) {
        r.action(self);
    } else if (r.type == I6RowToggle) {
        SetPref(r.key, !Pref(r.key));
        [self reload];
    }
}
@end

#pragma mark - Handler (gestures, story like, settings)

@interface I6Handler : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, copy) NSString *likeTarget;
@property (nonatomic, strong) NSTimer *likeTimer;
@property (nonatomic, strong) NSMutableSet<NSString *> *likedKeys;
@property (nonatomic) int likeMisses, likeCount;
@property (nonatomic, weak) UIViewController *settingsNav;
+ (instancetype)shared;
@end

static I6Row *Toggle(NSString *title, NSString *sub, NSString *icon, NSString *key) {
    I6Row *r = [I6Row type:I6RowToggle title:title sub:sub icon:icon]; r.key = key; return r;
}
static I6Row *Menu(NSString *title, NSString *sub, NSString *icon, NSArray *(^menu)(void)) {
    I6Row *r = [I6Row type:I6RowMenu title:title sub:sub icon:icon]; r.menu = menu; return r;
}
static I6Row *Action(NSString *title, NSString *sub, NSString *icon, void (^action)(UIViewController *)) {
    I6Row *r = [I6Row type:I6RowAction title:title sub:sub icon:icon]; r.action = action; return r;
}

static NSUInteger HookCount(NSString *key) {
    NSUInteger n = 0;
    for (NSString *l in gHookLog) if ([l hasPrefix:key]) n++;
    return n;
}

@implementation I6Handler
+ (instancetype)shared { static I6Handler *h; static dispatch_once_t t; dispatch_once(&t, ^{ h = [I6Handler new]; }); return h; }

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o { return YES; }

#pragma mark Download gesture

- (void)onDownload:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan || !Pref(kDownload) || self.settingsNav) return;
    UIWindow *w = (UIWindow *)g.view;
    CGPoint p = [g locationInView:w];
    UIView *hit = [w hitTest:p withEvent:nil];
    for (UIView *anc = hit; anc && anc != w; anc = anc.superview) {
        AVPlayerLayer *pl = FindPlayerLayer(anc.layer, p, w);
        if (pl) {
            AVPlayerItem *item = pl.player.currentItem;
            [self ask:@"ذخیره ویدیو" run:^{ SaveVideo(item); }];
            return;
        }
        UIImageView *best = nil;
        for (UIView *v in AllSubviews(anc, 6)) {
            if (![v isKindOfClass:UIImageView.class] || v.hidden || v.alpha < 0.05) continue;
            UIImage *img = ((UIImageView *)v).image;
            if (!img || img.size.width * img.scale < 150) continue;
            if (!CGRectContainsPoint([v convertRect:v.bounds toView:w], p)) continue;
            if (!best || v.bounds.size.width * v.bounds.size.height > best.bounds.size.width * best.bounds.size.height) best = (UIImageView *)v;
        }
        if (best) {
            UIImage *img = best.image;
            [self ask:@"ذخیره عکس" run:^{ SaveImage(img); }];
            return;
        }
    }
    Toast(@"عکس یا ویدیویی اینجا پیدا نشد");
}

- (void)ask:(NSString *)title run:(void (^)(void))run {
    UIViewController *vc = TopVC();
    if (!vc || [vc isKindOfClass:UIAlertController.class]) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:I6_NAME message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { run(); }]];
    [a addAction:[UIAlertAction actionWithTitle:@"لغو" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = vc.view;
    a.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(vc.view.bounds), CGRectGetMidY(vc.view.bounds), 1, 1);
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
    if ([top isKindOfClass:UIAlertController.class] || self.settingsNav) return; // a sheet/alert is covering the story
    NSString *user = CurrentStoryUser();
    if (!user) { if (++self.likeMisses >= 4) [self stopStoryLike:@"از استوری خارج شدی"]; return; }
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

#pragma mark Settings

- (void)onSettings:(UITapGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateRecognized) [self showSettings];
}

- (NSArray *)rootSections:(NSString *)storyUser {
    __weak I6Handler *ws = self;
    I6Row *ghost = Menu(@"حالت روح", @"پیام‌ها و استوری‌ها را ناشناس ببین", @"eye.slash", ^NSArray *{
        return @[@[@"", @[
            Toggle(@"مخفی کردن Seen دایرکت", [NSString stringWithFormat:@"%lu هوک فعال", (unsigned long)HookCount(kSeenDM)], @"bubble.left.and.bubble.right", kSeenDM),
            Toggle(@"مخفی کردن Seen استوری", [NSString stringWithFormat:@"%lu هوک فعال", (unsigned long)HookCount(kSeenStory)], @"circle.dashed", kSeenStory),
            Toggle(@"مخفی کردن «در حال نوشتن…»", [NSString stringWithFormat:@"%lu هوک فعال", (unsigned long)HookCount(kHideTyping)], @"ellipsis.bubble", kHideTyping),
        ], @"اگر عدد هوک یک گزینه صفر باشد، آن قابلیت روی این نسخه اینستاگرام کار نمی‌کند."]];
    });

    I6Row *stories = Menu(@"استوری‌ها", @"لایک همه استوری‌های یک نفر", @"circle.dashed", ^NSArray *{
        NSMutableArray *rows = [NSMutableArray array];
        I6Handler *s = ws;
        if (s.likeTarget) {
            I6Row *stop = Action([NSString stringWithFormat:@"توقف لایک استوری‌های %@", s.likeTarget], nil, @"stop.circle", ^(UIViewController *from) {
                [ws stopStoryLike:@"متوقف شد"];
                [(I6SettingsVC *)from reload];
            });
            stop.destructive = YES;
            [rows addObject:stop];
        } else if (storyUser.length) {
            [rows addObject:Action([NSString stringWithFormat:@"لایک همه استوری‌های %@", storyUser],
                                   @"با جلو رفتن استوری‌ها، هرکدام یک بار لایک می‌شود", @"heart.circle", ^(UIViewController *from) {
                [from dismissViewControllerAnimated:YES completion:^{ [ws startStoryLike:storyUser]; }];
            })];
        } else {
            I6Row *info = [I6Row type:I6RowInfo title:@"لایک همه استوری‌های یک نفر" sub:@"اول استوری‌های آن نفر را باز کن، بعد همین صفحه را با سه انگشت دو بار تپ باز کن" icon:@"heart.circle"];
            [rows addObject:info];
        }
        return @[@[@"", rows, @"فقط برای کسی که خودت داری استوری‌هایش را می‌بینی؛ با رفتن به نفر بعد خودش متوقف می‌شود."]];
    });

    I6Row *media = Menu(@"قرقره‌ها و پست‌ها", @"دانلود عکس، ویدیو، ریلز و استوری", @"play.rectangle", ^NSArray *{
        return @[@[@"", @[
            Toggle(@"دکمه دانلود", [NSString stringWithFormat:@"دکمه ⬇︎ روی ریلز، پست و استوری · %lu هوک فعال", (unsigned long)HookCount(kDLButton)], @"arrow.down.circle", kDLButton),
            Toggle(@"دانلود با دو انگشت", @"دو انگشت را روی عکس یا ویدیو نگه دار", @"hand.tap", kDownload),
        ], @"ویدیوهایی که به‌صورت تکه‌تکه (DASH) پخش می‌شوند ممکن است ذخیره نشوند."]];
    });

    I6Row *confirm = Menu(@"تأیید اقدامات", @"جلوگیری از لایک و فالوی اشتباهی", @"checkmark.shield", ^NSArray *{
        return @[@[@"", @[
            Toggle(@"تأیید قبل از لایک", [NSString stringWithFormat:@"%lu هوک فعال · لایک با دابل‌تپ شامل نمی‌شود", (unsigned long)HookCount(kConfLike)], @"heart", kConfLike),
            Toggle(@"تأیید قبل از فالو / آنفالو", [NSString stringWithFormat:@"%lu هوک فعال", (unsigned long)HookCount(kConfFollow)], @"person.badge.plus", kConfFollow),
        ]]];
    });

    I6Row *search = Action(@"جستجوی کاربر", @"باز کردن پروفایل با یوزرنیم", @"magnifyingglass", ^(UIViewController *from) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"جستجوی کاربر" message:@"یوزرنیم را بنویس" preferredStyle:UIAlertControllerStyleAlert];
        [a addTextFieldWithConfigurationHandler:^(UITextField *t) {
            t.placeholder = @"username";
            t.autocapitalizationType = UITextAutocapitalizationTypeNone;
            t.autocorrectionType = UITextAutocorrectionTypeNo;
            t.textAlignment = NSTextAlignmentLeft;
        }];
        __weak UIAlertController *wa = a;
        [a addAction:[UIAlertAction actionWithTitle:@"لغو" style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:@"باز کردن" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            NSString *u = [wa.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" @\n"]];
            if (!u.length) return;
            [from dismissViewControllerAnimated:YES completion:^{ I6OpenProfile(u); }];
        }]];
        [from presentViewController:a animated:YES completion:nil];
    });

    I6Row *about = Menu(@"درباره", [NSString stringWithFormat:@"%@ نسخه %@", I6_NAME, I6_VERSION], @"info.circle", ^NSArray *{
        I6Row *v = [I6Row type:I6RowInfo title:I6_NAME sub:[NSString stringWithFormat:@"نسخه %@ · %lu هوک فعال", I6_VERSION, (unsigned long)gHookLog.count] icon:@"sparkles"];
        I6Row *copy = Action(@"کپی لیست هوک‌ها", @"برای عیب‌یابی", @"doc.on.doc", ^(UIViewController *from) {
            UIPasteboard.generalPasteboard.string = gHookLog.count ? [gHookLog componentsJoinedByString:@"\n"] : @"(no hooks attached)";
            Toast(@"کپی شد");
        });
        I6Row *reset = Action(@"بازگردانی تنظیمات پیش‌فرض", nil, @"arrow.counterclockwise", ^(UIViewController *from) {
            for (NSString *k in @[kSeenDM, kSeenStory, kHideTyping, kConfLike, kConfFollow, kDownload, kDLButton])
                [NSUserDefaults.standardUserDefaults removeObjectForKey:k];
            [(I6SettingsVC *)from reload];
            Toast(@"تنظیمات بازگردانی شد");
        });
        reset.destructive = YES;
        return @[@[@"", @[v, copy, reset], @"باز کردن این صفحه: سه انگشت، دو بار تپ"]];
    });

    return @[
        @[@"استوری‌ها و پیام‌ها", @[ghost, stories]],
        @[@"عمومی", @[media, confirm, search]],
        @[@"", @[about]],
    ];
}

- (void)showSettings {
    if (self.settingsNav) return;
    UIViewController *top = TopVC();
    if (!top || [top isKindOfClass:UIAlertController.class]) return;
    NSString *storyUser = CurrentStoryUser(); // read before the sheet covers the story
    __weak I6Handler *ws = self;
    I6SettingsVC *root = [[I6SettingsVC alloc] initWithTitle:I6_NAME builder:^NSArray *{ return [ws rootSections:storyUser]; }];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.view.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    nav.navigationBar.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    nav.navigationBar.prefersLargeTitles = NO;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    self.settingsNav = nav;
    [top presentViewController:nav animated:YES completion:nil];
}

- (void)attachToWindow:(UIWindow *)w {
    static char kKey;
    if (!w || objc_getAssociatedObject(w, &kKey)) return;
    objc_setAssociatedObject(w, &kKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onDownload:)];
    lp.numberOfTouchesRequired = 2;
    lp.minimumPressDuration = 0.6;
    lp.allowableMovement = 12;  // a pinch-zoom moves more than this, so it will not trigger a download
    lp.cancelsTouchesInView = NO;
    lp.delaysTouchesBegan = NO;
    lp.delaysTouchesEnded = NO;
    lp.delegate = self;
    [w addGestureRecognizer:lp];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onSettings:)];
    tap.numberOfTouchesRequired = 3;
    tap.numberOfTapsRequired = 2;
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesEnded = NO;
    tap.delegate = self;
    [w addGestureRecognizer:tap];
}
@end

static void I6OpenProfile(NSString *username) {
    NSString *enc = [username stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
    NSURL *url = [NSURL URLWithString:[@"instagram://user?username=" stringByAppendingString:enc]];
    if (!url) { Toast(@"یوزرنیم نامعتبر است"); return; }
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL ok) {
        if (!ok) Toast(@"باز نشد");
    }];
}

#pragma mark - Entry

__attribute__((constructor)) static void I6Init(void) {
    gHookLog = [NSMutableArray new];
    @try { InstallAllHooks(); } @catch (__unused id e) {}

    void (^attach)(NSNotification *) = ^(NSNotification *n) {
        if (![n.object isKindOfClass:UIWindow.class]) return;
        NSString *cn = NSStringFromClass([n.object class]);
        if ([cn containsString:@"Keyboard"] || [cn containsString:@"TextEffects"] || [cn containsString:@"RemoteKeyboard"]) return;
        [I6Handler.shared attachToWindow:n.object];
    };
    [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:attach];
    [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:attach];
}
