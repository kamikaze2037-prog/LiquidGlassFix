#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

@interface LGScrollEdgeEffectView : UIView
- (void)setShown:(BOOL)shown animated:(BOOL)animated;
- (void)updateVeil;
@end

@interface LGChromeState : NSObject
@property (nonatomic, strong) UIView *bar;
@property (nonatomic, strong) UIView *canvas;
@property (nonatomic, strong) LGScrollEdgeEffectView *edge;
@property (nonatomic, strong) LGScrollEdgeEffectView *hung;
@property (nonatomic, assign) BOOL darkGlass;
- (void)updateEdgeShown:(id)scrollView;
@end

static BOOL gIsFacebook = NO;
static BOOL gIsAppStore = NO;
static BOOL gEdgeHooksInstalled = NO;
static BOOL gChromeHooksInstalled = NO;
static const void *kLGFixStatusBarPendingKey = &kLGFixStatusBarPendingKey;
static __thread BOOL gInStatusBarCheck = NO;
static __thread BOOL gInDarkCheck = NO;

#pragma mark - Color & Luminance Helpers

static BOOL LGFixColorMetrics(UIColor *color, UITraitCollection *traits, CGFloat *outLum, CGFloat *outSat, CGFloat *outAlpha) {
    if (!color || ![color isKindOfClass:[UIColor class]]) return NO;

    UIColor *resolved = color;
    if (traits && [color respondsToSelector:@selector(resolvedColorWithTraitCollection:)]) {
        resolved = [color resolvedColorWithTraitCollection:traits];
    }

    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![resolved getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat w = 0;
        if (![resolved getWhite:&w alpha:&a]) {
            return NO;
        }
        r = g = b = w;
    }

    CGFloat maxC = MAX(r, MAX(g, b));
    CGFloat minC = MIN(r, MIN(g, b));

    if (outLum) *outLum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    if (outSat) *outSat = (maxC - minC);
    if (outAlpha) *outAlpha = a;
    return YES;
}

static BOOL LGFixIsDarkCGColor(CGColorRef cgColor, UITraitCollection *traits) {
    if (!cgColor) return NO;
    CGFloat lum = 1.0, alpha = 0.0;
    if (LGFixColorMetrics([UIColor colorWithCGColor:cgColor], traits, &lum, NULL, &alpha)) {
        return (alpha >= 0.45 && lum < 0.28);
    }
    return NO;
}

static BOOL LGFixIsDarkUIColor(UIColor *color, UITraitCollection *traits) {
    CGFloat lum = 1.0, alpha = 0.0;
    if (LGFixColorMetrics(color, traits, &lum, NULL, &alpha)) {
        return (alpha >= 0.45 && lum < 0.28);
    }
    return NO;
}

static BOOL LGFixIsBrightUIColor(UIColor *color, UITraitCollection *traits) {
    CGFloat lum = 0.0, alpha = 0.0;
    if (LGFixColorMetrics(color, traits, &lum, NULL, &alpha)) {
        return (alpha >= 0.55 && lum > 0.62);
    }
    return NO;
}

static BOOL LGFixIsDarkAchromaticColor(UIColor *color, UITraitCollection *traits) {
    CGFloat lum = 1.0, sat = 0.0, alpha = 0.0;
    if (LGFixColorMetrics(color, traits, &lum, &sat, &alpha)) {
        // Only treat neutral dark grays/black as broken text/icon colors.
        // Saturated accent colors like Facebook's blue "Xong" button are preserved.
        return (alpha >= 0.15 && sat < 0.20 && lum < 0.42);
    }
    return NO;
}

// Always resolve bar backdrop colors against a Light trait when checking whether
// a view is genuinely dark-backed (e.g. solid black header in Facebook).
// This prevents a feedback loop where setting UIUserInterfaceStyleDark turns a
// dynamic systemBackgroundColor dark and locks the bar dark forever.
static UITraitCollection *LGFixBackdropTraits(UIView *view) {
    UIView *probe = view.superview;
    while (probe) {
        if (![probe isKindOfClass:[UINavigationBar class]] &&
            ![probe isKindOfClass:objc_getClass("LGScrollEdgeEffectView")]) {
            UITraitCollection *tc = probe.traitCollection;
            if (tc && tc.userInterfaceStyle != UIUserInterfaceStyleUnspecified) {
                return tc;
            }
        }
        probe = probe.superview;
    }
    return [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleLight];
}

static BOOL LGFixIsGlassOrEdgeClass(UIView *view) {
    if (!view) return NO;
    NSString *cls = NSStringFromClass([view class]);
    return [cls hasPrefix:@"LGGlass"] ||
           [cls isEqualToString:@"LGScrollEdgeEffectView"] ||
           [cls isEqualToString:@"LGLumaView"];
}

#pragma mark - Fix 1: Sheet Detection & Scroll Edge Effect Suppression

static UIViewController *LGFixOwningViewController(UIView *view) {
    UIResponder *r = view;
    NSInteger depth = 0;
    while (r && depth < 32) {
        if ([r isKindOfClass:[UIViewController class]]) {
            return (UIViewController *)r;
        }
        r = [r nextResponder];
        depth++;
    }
    return nil;
}

static BOOL LGFixIsPresentationStyleSheet(UIViewController *vc) {
    if (!vc || !vc.presentingViewController) return NO;

    UIPresentationController *pc = vc.presentationController;
    if (pc) {
        Class sheetPCClass = NSClassFromString(@"UISheetPresentationController");
        if (sheetPCClass && [pc isKindOfClass:sheetPCClass]) {
            return YES;
        }
        NSString *pcName = NSStringFromClass([pc class]);
        if ([pcName containsString:@"SheetPresentation"]) {
            return YES;
        }
    }

    UIModalPresentationStyle style = vc.modalPresentationStyle;
    if (style == UIModalPresentationPageSheet ||
        style == UIModalPresentationFormSheet) {
        return YES;
    }

    if (style == UIModalPresentationAutomatic) {
        if (!pc) return YES;
        NSString *pcName = NSStringFromClass([pc class]);
        if (![pcName containsString:@"Fullscreen"] && ![pcName containsString:@"FullScreen"]) {
            return YES;
        }
    }
    return NO;
}

static BOOL LGFixIsInsideSheet(UIView *view) {
    if (!view) return NO;

    // 1. Check superview chain for UIKit's sheet container view.
    UIView *cur = view.superview;
    NSInteger depth = 0;
    Class dropShadowCls = NSClassFromString(@"UIDropShadowView");
    while (cur && depth < 24) {
        if (dropShadowCls && [cur isKindOfClass:dropShadowCls]) {
            return YES;
        }
        NSString *name = NSStringFromClass([cur class]);
        if ([name isEqualToString:@"UIDropShadowView"] ||
            [name containsString:@"SheetPresentation"]) {
            return YES;
        }
        if ([cur isKindOfClass:[UIWindow class]]) {
            break;
        }
        cur = cur.superview;
        depth++;
    }

    // 2. Check owning UIViewController chain for sheet presentation.
    UIViewController *vc = LGFixOwningViewController(view);
    NSInteger vcDepth = 0;
    while (vc && vcDepth < 12) {
        if (LGFixIsPresentationStyleSheet(vc)) {
            return YES;
        }
        vc = vc.parentViewController;
        vcDepth++;
    }

    return NO;
}

static BOOL LGFixWindowHasSheetOverlay(UIWindow *window) {
    if (!window) return NO;
    UIViewController *root = window.rootViewController;
    UIViewController *presented = root.presentedViewController;
    while (presented) {
        if (LGFixIsPresentationStyleSheet(presented)) {
            return YES;
        }
        presented = presented.presentedViewController;
    }
    Class dropShadowCls = NSClassFromString(@"UIDropShadowView");
    for (UIView *sub in window.subviews) {
        if (dropShadowCls && [sub isKindOfClass:dropShadowCls]) {
            return YES;
        }
        for (UIView *inner in sub.subviews) {
            if (dropShadowCls && [inner isKindOfClass:dropShadowCls]) {
                return YES;
            }
        }
    }
    return NO;
}

static void LGFixApplySheetEdgeRule(UIView *edgeView) {
    if (!edgeView) return;

    if (LGFixIsInsideSheet(edgeView)) {
        // Never show LiquidGlass's misplaced white scroll-edge blur inside a modal sheet.
        edgeView.hidden = YES;
        edgeView.alpha = 0.0;
        edgeView.layer.opacity = 0.0f;
        return;
    }

    // Keep edge fades on the main App Store / app window behind any presented sheet
    // so the white blur stays cleanly at the status bar behind the sheet card.
    if ([edgeView.superview isKindOfClass:[UIWindow class]] &&
        LGFixWindowHasSheetOverlay((UIWindow *)edgeView.superview)) {
        [edgeView.superview sendSubviewToBack:edgeView];
    }
}

static void LGFixHideEdgeSubviewsInTree(UIView *root, NSInteger depth) {
    if (!root || depth > 5) return;
    Class edgeCls = objc_getClass("LGScrollEdgeEffectView");
    if (!edgeCls) return;
    for (UIView *sub in root.subviews) {
        if ([sub isKindOfClass:edgeCls]) {
            LGFixApplySheetEdgeRule(sub);
        } else {
            LGFixHideEdgeSubviewsInTree(sub, depth + 1);
        }
    }
}

#pragma mark - Fix 2: Facebook Dark Header Bar Contrast

static BOOL LGFixCheckBackgroundDarkOrBright(UIView *view, UITraitCollection *traits, BOOL *outIsBright) {
    if (!view || view.hidden || view.alpha < 0.45) return NO;
    if (LGFixIsGlassOrEdgeClass(view)) return NO;

    if (view.backgroundColor) {
        if (LGFixIsDarkUIColor(view.backgroundColor, traits)) return YES;
        if (LGFixIsBrightUIColor(view.backgroundColor, traits)) {
            if (outIsBright) *outIsBright = YES;
            return NO;
        }
    }
    if (view.layer.backgroundColor) {
        UIColor *lc = [UIColor colorWithCGColor:view.layer.backgroundColor];
        if (LGFixIsDarkUIColor(lc, traits)) return YES;
        if (LGFixIsBrightUIColor(lc, traits)) {
            if (outIsBright) *outIsBright = YES;
            return NO;
        }
    }
    return NO;
}

static BOOL LGFixIsViewDarkBackedInternal(UIView *view) {
    if (!view) return NO;
    UIWindow *window = view.window;
    if (!window) return NO;

    UITraitCollection *traits = LGFixBackdropTraits(view);

    // 1. If UINavigationBar, check its own style, barTint, appearances & _UIBarBackground.
    if ([view isKindOfClass:[UINavigationBar class]]) {
        UINavigationBar *bar = (UINavigationBar *)view;
        BOOL isBright = NO;

        if (LGFixCheckBackgroundDarkOrBright(bar, traits, &isBright)) return YES;
        if (isBright) return NO;

        if (bar.barTintColor) {
            if (LGFixIsDarkUIColor(bar.barTintColor, traits)) return YES;
            if (LGFixIsBrightUIColor(bar.barTintColor, traits)) return NO;
        }

        if (bar.standardAppearance && bar.standardAppearance.backgroundColor) {
            UIColor *bg = bar.standardAppearance.backgroundColor;
            if (LGFixIsDarkUIColor(bg, traits)) return YES;
            if (LGFixIsBrightUIColor(bg, traits)) return NO;
        }
        if (bar.scrollEdgeAppearance && bar.scrollEdgeAppearance.backgroundColor) {
            UIColor *bg = bar.scrollEdgeAppearance.backgroundColor;
            if (LGFixIsDarkUIColor(bg, traits)) return YES;
            if (LGFixIsBrightUIColor(bg, traits)) return NO;
        }

        if (bar.barStyle == UIBarStyleBlack) {
            return YES;
        }

        for (UIView *sub in bar.subviews) {
            NSString *subName = NSStringFromClass([sub class]);
            if ([subName isEqualToString:@"_UIBarBackground"]) {
                if (LGFixCheckBackgroundDarkOrBright(sub, traits, &isBright)) return YES;
                for (UIView *bgChild in sub.subviews) {
                    if (bgChild.bounds.size.width >= bar.bounds.size.width * 0.5 &&
                        bgChild.bounds.size.height >= bar.bounds.size.height * 0.5) {
                        if (LGFixCheckBackgroundDarkOrBright(bgChild, traits, &isBright)) return YES;
                    }
                }
            }
        }
    } else {
        BOOL isBright = NO;
        if (LGFixCheckBackgroundDarkOrBright(view, traits, &isBright)) return YES;
        if (isBright) return NO;
    }

    // 2. Check sibling views sitting behind the bar in the same superview (common in Facebook),
    // and walk up to 4 ancestors (stopping at UIWindow).
    CGRect targetInWin = [view convertRect:view.bounds toView:window];
    if (targetInWin.size.width < 10 || targetInWin.size.height < 10) return NO;

    UIView *cur = view;
    UIView *sup = view.superview;
    NSInteger depth = 0;
    while (sup && depth < 5) {
        NSUInteger curIdx = [sup.subviews indexOfObjectIdenticalTo:cur];
        if (curIdx != NSNotFound) {
            for (NSInteger i = (NSInteger)curIdx - 1; i >= 0; i--) {
                UIView *sib = sup.subviews[i];
                if (sib.hidden || sib.alpha < 0.45 || LGFixIsGlassOrEdgeClass(sib)) continue;

                CGRect sibInWin = [sib convertRect:sib.bounds toView:window];
                CGRect inter = CGRectIntersection(targetInWin, sibInWin);
                if (!CGRectIsNull(inter) &&
                    inter.size.width >= targetInWin.size.width * 0.55 &&
                    inter.size.height >= targetInWin.size.height * 0.45) {
                    BOOL sibBright = NO;
                    if (LGFixCheckBackgroundDarkOrBright(sib, traits, &sibBright)) return YES;
                    if (sibBright) return NO;
                }
            }
        }

        BOOL supBright = NO;
        if ([sup isKindOfClass:[UIWindow class]]) {
            if (LGFixIsDarkUIColor(sup.backgroundColor, traits) ||
                LGFixIsDarkCGColor(sup.layer.backgroundColor, traits)) {
                return YES;
            }
            break;
        }
        if (LGFixCheckBackgroundDarkOrBright(sup, traits, &supBright)) return YES;
        if (supBright) return NO;

        cur = sup;
        sup = sup.superview;
        depth++;
    }

    return NO;
}

static BOOL LGFixIsDarkBackedHeader(UIView *view) {
    if (!gIsFacebook || !view || gInDarkCheck) return NO;
    gInDarkCheck = YES;
    BOOL result = LGFixIsViewDarkBackedInternal(view);
    gInDarkCheck = NO;
    return result;
}

static BOOL LGFixHasTopDarkStripInView(UIView *rootView) {
    if (!gIsFacebook || !rootView || !rootView.window || rootView.hidden || rootView.alpha < 0.45) return NO;
    UITraitCollection *traits = LGFixBackdropTraits(rootView);
    CGFloat minWidth = rootView.bounds.size.width * 0.65;
    if (minWidth <= 0) return NO;

    BOOL rootBright = NO;
    if (LGFixCheckBackgroundDarkOrBright(rootView, traits, &rootBright)) {
        return YES;
    }

    for (UIView *sub in rootView.subviews) {
        if (sub.hidden || sub.alpha < 0.45 || LGFixIsGlassOrEdgeClass(sub)) continue;
        CGRect f = sub.frame;
        if (f.origin.y <= 12.0 && f.size.width >= minWidth && f.size.height >= 28.0 && f.size.height <= 140.0) {
            if (LGFixIsDarkUIColor(sub.backgroundColor, traits) ||
                LGFixIsDarkCGColor(sub.layer.backgroundColor, traits)) {
                return YES;
            }
        }
    }
    return NO;
}

static void LGFixBrightenDarkBarSubviews(UIView *view, UITraitCollection *traits, NSInteger depth) {
    if (!view || depth > 8 || view.hidden) return;
    if (LGFixIsGlassOrEdgeClass(view)) return;

    UIColor *white = [UIColor whiteColor];

    if ([view isKindOfClass:[UILabel class]]) {
        UILabel *label = (UILabel *)view;
        if (label.textColor && LGFixIsDarkAchromaticColor(label.textColor, traits)) {
            label.textColor = white;
        }
        if (label.attributedText.length > 0) {
            NSRange full = NSMakeRange(0, label.attributedText.length);
            __block BOOL needsUpdate = NO;
            __block NSMutableAttributedString *mut = nil;
            [label.attributedText enumerateAttribute:NSForegroundColorAttributeName
                                             inRange:full
                                             options:0
                                          usingBlock:^(id value, NSRange range, BOOL *stop) {
                if ([value isKindOfClass:[UIColor class]] &&
                    LGFixIsDarkAchromaticColor((UIColor *)value, traits)) {
                    if (!mut) mut = [label.attributedText mutableCopy];
                    [mut addAttribute:NSForegroundColorAttributeName value:white range:range];
                    needsUpdate = YES;
                }
            }];
            if (needsUpdate && mut) {
                label.attributedText = mut;
            }
        }
    } else if ([view isKindOfClass:[UIButton class]]) {
        UIButton *btn = (UIButton *)view;
        UIColor *normalColor = [btn titleColorForState:UIControlStateNormal];
        if (normalColor && LGFixIsDarkAchromaticColor(normalColor, traits)) {
            [btn setTitleColor:white forState:UIControlStateNormal];
        }
        if (btn.tintColor && LGFixIsDarkAchromaticColor(btn.tintColor, traits)) {
            btn.tintColor = white;
        }
        if (@available(iOS 15.0, *)) {
            UIButtonConfiguration *cfg = btn.configuration;
            if (cfg && cfg.baseForegroundColor && LGFixIsDarkAchromaticColor(cfg.baseForegroundColor, traits)) {
                UIButtonConfiguration *newCfg = [cfg copy];
                newCfg.baseForegroundColor = white;
                btn.configuration = newCfg;
            }
        }
        NSAttributedString *attr = [btn attributedTitleForState:UIControlStateNormal];
        if (attr.length > 0) {
            NSRange full = NSMakeRange(0, attr.length);
            __block BOOL needsUpdate = NO;
            __block NSMutableAttributedString *mut = nil;
            [attr enumerateAttribute:NSForegroundColorAttributeName
                             inRange:full
                             options:0
                          usingBlock:^(id value, NSRange range, BOOL *stop) {
                if ([value isKindOfClass:[UIColor class]] &&
                    LGFixIsDarkAchromaticColor((UIColor *)value, traits)) {
                    if (!mut) mut = [attr mutableCopy];
                    [mut addAttribute:NSForegroundColorAttributeName value:white range:range];
                    needsUpdate = YES;
                }
            }];
            if (needsUpdate && mut) {
                [btn setAttributedTitle:mut forState:UIControlStateNormal];
            }
        }
    } else if ([view isKindOfClass:[UIImageView class]]) {
        UIImageView *iv = (UIImageView *)view;
        if (iv.image && iv.image.renderingMode == UIImageRenderingModeAlwaysTemplate) {
            if (iv.tintColor && LGFixIsDarkAchromaticColor(iv.tintColor, traits)) {
                iv.tintColor = white;
            }
        }
    } else {
        NSString *cls = NSStringFromClass([view class]);
        if ([cls containsString:@"BarButton"] || [cls containsString:@"TitleControl"]) {
            if (view.tintColor && LGFixIsDarkAchromaticColor(view.tintColor, traits)) {
                view.tintColor = white;
            }
        }
    }

    for (UIView *sub in view.subviews) {
        LGFixBrightenDarkBarSubviews(sub, traits, depth + 1);
    }
}

static NSDictionary *LGFixSanitizeTitleAttributes(NSDictionary *attrs, UITraitCollection *traits) {
    if (!attrs) return nil;
    id fg = attrs[NSForegroundColorAttributeName];
    if ([fg isKindOfClass:[UIColor class]] && LGFixIsDarkAchromaticColor((UIColor *)fg, traits)) {
        NSMutableDictionary *mut = [attrs mutableCopy];
        mut[NSForegroundColorAttributeName] = [UIColor whiteColor];
        return mut;
    }
    return attrs;
}

static void LGFixScheduleStatusBarUpdate(UIView *view) {
    if (!gIsFacebook || !view) return;
    UIViewController *vc = LGFixOwningViewController(view);
    if (!vc) return;
    if ([objc_getAssociatedObject(vc, kLGFixStatusBarPendingKey) boolValue]) return;
    objc_setAssociatedObject(vc, kLGFixStatusBarPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async(dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(vc, kLGFixStatusBarPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [vc setNeedsStatusBarAppearanceUpdate];
    });
}

#pragma mark - LiquidGlass Hooks (installed safely once LiquidGlass is loaded)

%group EdgeHooks

%hook LGScrollEdgeEffectView

- (void)didMoveToWindow {
    %orig;
    LGFixApplySheetEdgeRule(self);
}

- (void)didMoveToSuperview {
    %orig;
    LGFixApplySheetEdgeRule(self);
}

- (void)layoutSubviews {
    %orig;
    LGFixApplySheetEdgeRule(self);
}

- (void)updateVeil {
    %orig;
    LGFixApplySheetEdgeRule(self);
}

- (void)setShown:(BOOL)shown animated:(BOOL)animated {
    if (LGFixIsInsideSheet(self)) {
        %orig(NO, NO);
        LGFixApplySheetEdgeRule(self);
        return;
    }
    %orig;
}

- (void)setAlpha:(CGFloat)alpha {
    if (LGFixIsInsideSheet(self)) {
        %orig(0.0);
        return;
    }
    %orig;
}

- (void)setHidden:(BOOL)hidden {
    if (LGFixIsInsideSheet(self)) {
        %orig(YES);
        return;
    }
    %orig;
}

- (void)setOverrideUserInterfaceStyle:(UIUserInterfaceStyle)style {
    if (gIsFacebook && style == UIUserInterfaceStyleLight && LGFixIsDarkBackedHeader(self.superview)) {
        %orig(UIUserInterfaceStyleDark);
        return;
    }
    %orig;
}

%end

%end

%group ChromeHooks

%hook LGChromeState

- (void)updateEdgeShown:(id)scrollView {
    %orig;
    if ([self respondsToSelector:@selector(edge)]) {
        LGFixApplySheetEdgeRule([self edge]);
    }
    if ([self respondsToSelector:@selector(hung)]) {
        LGFixApplySheetEdgeRule([self hung]);
    }
}

- (BOOL)darkGlass {
    BOOL orig = %orig;
    if (!orig && gIsFacebook) {
        UIView *bar = [self respondsToSelector:@selector(bar)] ? [self bar] : nil;
        UIView *canvas = [self respondsToSelector:@selector(canvas)] ? [self canvas] : nil;
        if (LGFixIsDarkBackedHeader(bar) || LGFixIsDarkBackedHeader(canvas)) {
            return YES;
        }
    }
    return orig;
}

- (void)setDarkGlass:(BOOL)darkGlass {
    if (!darkGlass && gIsFacebook) {
        UIView *bar = [self respondsToSelector:@selector(bar)] ? [self bar] : nil;
        UIView *canvas = [self respondsToSelector:@selector(canvas)] ? [self canvas] : nil;
        if (LGFixIsDarkBackedHeader(bar) || LGFixIsDarkBackedHeader(canvas)) {
            %orig(YES);
            if (canvas) {
                canvas.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
                LGFixBrightenDarkBarSubviews(canvas, [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleLight], 0);
            }
            return;
        }
    }
    %orig;
}

%end

%end

#pragma mark - UIKit Hooks

%group UIKitHooks

%hook UINavigationBar

- (void)setOverrideUserInterfaceStyle:(UIUserInterfaceStyle)style {
    if (gIsFacebook && style == UIUserInterfaceStyleLight && LGFixIsDarkBackedHeader(self)) {
        %orig(UIUserInterfaceStyleDark);
        return;
    }
    %orig;
}

- (void)setTintColor:(UIColor *)tintColor {
    if (gIsFacebook && tintColor && LGFixIsDarkBackedHeader(self)) {
        UITraitCollection *checkTrait = LGFixBackdropTraits(self);
        if (LGFixIsDarkAchromaticColor(tintColor, checkTrait)) {
            %orig([UIColor whiteColor]);
            return;
        }
    }
    %orig;
}

- (void)setTitleTextAttributes:(NSDictionary<NSAttributedStringKey, id> *)titleTextAttributes {
    if (gIsFacebook && titleTextAttributes && LGFixIsDarkBackedHeader(self)) {
        UITraitCollection *checkTrait = LGFixBackdropTraits(self);
        NSDictionary *fixed = LGFixSanitizeTitleAttributes(titleTextAttributes, checkTrait);
        %orig(fixed);
        return;
    }
    %orig;
}

- (void)setLargeTitleTextAttributes:(NSDictionary<NSAttributedStringKey, id> *)largeTitleTextAttributes {
    if (gIsFacebook && largeTitleTextAttributes && LGFixIsDarkBackedHeader(self)) {
        UITraitCollection *checkTrait = LGFixBackdropTraits(self);
        NSDictionary *fixed = LGFixSanitizeTitleAttributes(largeTitleTextAttributes, checkTrait);
        %orig(fixed);
        return;
    }
    %orig;
}

- (void)layoutSubviews {
    %orig;

    // Fix 1: Ensure no misplaced scroll-edge white blur lives inside a modal sheet.
    if (LGFixIsInsideSheet(self)) {
        LGFixHideEdgeSubviewsInTree(self, 0);
        if (self.superview && ![self.superview isKindOfClass:[UIWindow class]]) {
            Class edgeCls = objc_getClass("LGScrollEdgeEffectView");
            if (edgeCls) {
                for (UIView *sib in self.superview.subviews) {
                    if ([sib isKindOfClass:edgeCls]) {
                        LGFixApplySheetEdgeRule(sib);
                    }
                }
            }
        }
    }

    // Ensure any top-level window edge fade stays behind a presented sheet (at the status bar).
    if (gIsAppStore || LGFixIsInsideSheet(self)) {
        UIWindow *win = self.window;
        if (win && LGFixWindowHasSheetOverlay(win)) {
            Class edgeCls = objc_getClass("LGScrollEdgeEffectView");
            if (edgeCls) {
                for (UIView *sub in win.subviews) {
                    if ([sub isKindOfClass:edgeCls]) {
                        [win sendSubviewToBack:sub];
                    }
                }
            }
        }
    }

    // Fix 2: Dark-backed header contrast fix in Facebook (preserves all LiquidGlass effects).
    if (gIsFacebook && LGFixIsDarkBackedHeader(self)) {
        if (self.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) {
            self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        }
        UITraitCollection *checkTrait = [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleLight];
        if (self.tintColor && LGFixIsDarkAchromaticColor(self.tintColor, checkTrait)) {
            self.tintColor = [UIColor whiteColor];
        }
        if (self.titleTextAttributes) {
            NSDictionary *fixed = LGFixSanitizeTitleAttributes(self.titleTextAttributes, checkTrait);
            if (fixed != self.titleTextAttributes) {
                self.titleTextAttributes = fixed;
            }
        }
        LGFixBrightenDarkBarSubviews(self, checkTrait, 0);
        LGFixScheduleStatusBarUpdate(self);
    }
}

%end

%hook UIViewController

- (UIStatusBarStyle)preferredStatusBarStyle {
    UIStatusBarStyle orig = %orig;
    if (!gIsFacebook || gInStatusBarCheck || orig == UIStatusBarStyleLightContent) {
        return orig;
    }
    if (!self.isViewLoaded || !self.view.window) {
        return orig;
    }
    gInStatusBarCheck = YES;
    BOOL shouldBeLight = NO;
    UINavigationBar *navBar = self.navigationController ? self.navigationController.navigationBar : nil;
    if (navBar && !navBar.hidden && navBar.window == self.view.window) {
        if (LGFixIsDarkBackedHeader(navBar)) {
            shouldBeLight = YES;
        }
    }
    if (!shouldBeLight && LGFixHasTopDarkStripInView(self.view)) {
        shouldBeLight = YES;
    }
    gInStatusBarCheck = NO;
    return shouldBeLight ? UIStatusBarStyleLightContent : orig;
}

%end

%hook UINavigationController

- (UIStatusBarStyle)preferredStatusBarStyle {
    UIStatusBarStyle orig = %orig;
    if (!gIsFacebook || gInStatusBarCheck || orig == UIStatusBarStyleLightContent) {
        return orig;
    }
    if (!self.navigationBarHidden && self.navigationBar.window) {
        gInStatusBarCheck = YES;
        BOOL isDark = LGFixIsDarkBackedHeader(self.navigationBar) ||
                      (self.topViewController.isViewLoaded && LGFixHasTopDarkStripInView(self.topViewController.view));
        gInStatusBarCheck = NO;
        if (isDark) {
            return UIStatusBarStyleLightContent;
        }
    }
    return orig;
}

%end

%end

#pragma mark - Initialization

static void LGFixTryInitLiquidGlassHooks(void) {
    if (!gEdgeHooksInstalled && objc_getClass("LGScrollEdgeEffectView")) {
        gEdgeHooksInstalled = YES;
        %init(EdgeHooks);
    }
    if (!gChromeHooksInstalled && objc_getClass("LGChromeState")) {
        gChromeHooksInstalled = YES;
        %init(ChromeHooks);
    }
}

%ctor {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (!bundleID) return;

    gIsFacebook = [bundleID isEqualToString:@"com.facebook.Facebook"] ||
                  [bundleID isEqualToString:@"com.facebook.katana"];
    gIsAppStore = [bundleID isEqualToString:@"com.apple.AppStore"];

    %init(UIKitHooks);
    LGFixTryInitLiquidGlassHooks();

    if (!gEdgeHooksInstalled || !gChromeHooksInstalled) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LGFixTryInitLiquidGlassHooks();
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LGFixTryInitLiquidGlassHooks();
        });
    }
}
