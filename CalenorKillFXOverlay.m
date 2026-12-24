// CalenorKillFXOverlay.m — R165：击杀特效 UIKit 后备渲染（屏幕叠加窗）
#import "CalenorKillFXOverlay.h"
#import "CalenorGameCamera.h"
#import "CalenorWLGeometry.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>
#include <math.h>
#include <stdlib.h>

static CGFloat OLClamp(CGFloat v, CGFloat lo, CGFloat hi) { return v < lo ? lo : (v > hi ? hi : v); }

@interface CalenorKillFXOverlayView : UIView
@property (nonatomic, assign) int style;
@property (nonatomic, assign) float wx, wy, wz;
@property (nonatomic, assign) float duration;
@property (nonatomic, assign) double startedAt;
@property (nonatomic, assign) float r, g, b;
@property (nonatomic, strong) CADisplayLink *link;
@end

static UIWindow *gOLWindow = nil;
static CalenorKillFXOverlayView *gOLView = nil;

static BOOL OLProject(float x, float y, float z, CGPoint *out, CGSize size) {
    CalenorWLCamera cam; CalenorGameCameraFrame fr;
    memset(&cam, 0, sizeof(cam)); memset(&fr, 0, sizeof(fr));
    if (CalenorGameCameraCopyRawFrame(&cam, &fr) != CalenorGameCameraReady || fr.world == 0 || !CalenorWLIsValidCamera(cam)) return NO;
    // cameraToWorld 是相机→世界；这里直接对世界点求逆：view = inv(cameraToWorld) * p
    simd_float3 r = cam.cameraToWorld.columns[0].xyz, u = cam.cameraToWorld.columns[1].xyz, b = cam.cameraToWorld.columns[2].xyz, e = cam.cameraToWorld.columns[3].xyz;
    float cx = simd_dot(simd_make_float3(x - e.x, y - e.y, z - e.z), r);
    float cy = simd_dot(simd_make_float3(x - e.x, y - e.y, z - e.z), u);
    float cz = -simd_dot(simd_make_float3(x - e.x, y - e.y, z - e.z), b); // 相机看向 -Z
    simd_float4 p = simd_mul(cam.projection, simd_make_float4(cx, cy, -cz, 1.0f));
    if (p.w <= 0.02f) return NO;
    float nx = p.x / p.w, ny = p.y / p.w;
    out->x = (nx * 0.5f + 0.5f) * size.width;
    out->y = (1.0f - (ny * 0.5f + 0.5f)) * size.height;
    return YES;
}

@implementation CalenorKillFXOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.userInteractionEnabled = NO;
        self.opaque = NO;
        self.multipleTouchEnabled = NO;
    }
    return self;
}

- (void)startLink {
    if (self.link) return;
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    if (@available(iOS 15.0, *)) self.link.preferredFrameRateRange = CAFrameRateRangeMake(30.0, 60.0, 60.0);
    else self.link.preferredFramesPerSecond = 60;
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)stopLink { [self.link invalidate]; self.link = nil; }
- (void)tick:(CADisplayLink *)l { (void)l; [self setNeedsDisplay]; }

- (void)drawRect:(CGRect)rect {
    (void)rect;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    double t = CACurrentMediaTime() - self.startedAt;
    float dur = MAX(0.4f, self.duration);
    if (t > dur) { [self stopLink]; self.hidden = YES; return; }
    CGSize sz = self.bounds.size;
    CGPoint p;
    if (!OLProject(self.wx, self.wy, self.wz, &p, sz)) return;
    CGPoint top; OLProject(self.wx + 1.5f, self.wy + 26.0f, self.wz, &top, sz);
    float grow = (float)MIN(1.0, t / 0.16);
    if (self.style == 2) {
        // 纯白闪电：主雷 + 侧雷 + 分叉 + 地面电弧
        CGContextSetLineCap(ctx, kCGLineCapRound);
        int frames = (int)(t * 30.0) + 1;
        srand((unsigned)frames * 7919u + 17u);
        CGFloat strength = (float)MAX(0.0, 1.0 - t / (dur * 0.55f));
        for (int k = 0; k < 2; k++) {
            CGPoint a = k == 0 ? top : CGPointMake(top.x - 42.0, top.y + 8.0);
            CGPoint b = p;
            CGPoint pts[9]; pts[0] = a;
            for (int i = 1; i < 8; i++) {
                CGFloat f = i / 8.0;
                pts[i] = CGPointMake(a.x + (b.x - a.x) * f + ((rand() % 100) - 50) * 1.6,
                                     a.y + (b.y - a.y) * f + ((rand() % 100) - 50) * 0.5);
            }
            pts[8] = b;
            for (int pass = 0; pass < 2; pass++) {
                CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:(pass == 0 ? 0.35 : 1.0) * strength].CGColor);
                CGContextSetLineWidth(ctx, (pass == 0 ? 7.0 : 2.6) * MAX(1.0, sz.width / 390.0));
                CGContextMoveToPoint(ctx, pts[0].x, pts[0].y);
                for (int i = 1; i <= 8; i++) CGContextAddLineToPoint(ctx, pts[i].x, pts[i].y);
                CGContextStrokePath(ctx);
            }
            // 分叉
            for (int br = 0; br < 3; br++) {
                int idx = 2 + br * 2; if (idx > 7) idx = 7;
                CGPoint s = pts[idx];
                CGPoint e = CGPointMake(s.x + ((rand() % 2) ? 1 : -1) * (40 + rand() % 70), s.y + 30 + rand() % 60);
                CGContextSetLineWidth(ctx, 1.2); CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.7 * strength].CGColor);
                CGContextMoveToPoint(ctx, s.x, s.y); CGContextAddLineToPoint(ctx, e.x, e.y); CGContextStrokePath(ctx);
            }
        }
        // 地面电弧
        for (int k = 0; k < 8; k++) {
            CGFloat ang = k * 0.785 + 0.2;
            CGPoint e = CGPointMake(p.x + cos(ang) * (50 + 60 * grow), p.y + sin(ang) * (14 + 16 * grow));
            CGContextSetLineWidth(ctx, 1.2);
            CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.75 * strength].CGColor);
            CGContextMoveToPoint(ctx, p.x, p.y);
            CGPoint mid = CGPointMake((p.x + e.x) / 2 + (rand() % 20) - 10, (p.y + e.y) / 2 + (rand() % 12) - 6);
            CGContextAddLineToPoint(ctx, mid.x, mid.y); CGContextAddLineToPoint(ctx, e.x, e.y); CGContextStrokePath(ctx);
        }
        // 冲击环 + 火花
        CGFloat rr = 18 + 90 * grow;
        CGContextSetLineWidth(ctx, 2.0); CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.6 * strength].CGColor);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(p.x - rr, p.y - rr * 0.28, rr * 2, rr * 0.56));
        for (int i = 0; i < 46; i++) {
            CGFloat ang = rand() / (CGFloat)RAND_MAX * 6.2831853;
            CGFloat sp = 20 + rand() / (CGFloat)RAND_MAX * 110 * grow;
            CGFloat life = 1.0 - t / (dur * 0.8);
            CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.85 * MAX(0.0, life)].CGColor);
            CGContextFillRect(ctx, CGRectMake(p.x + cos(ang) * sp, p.y + sin(ang) * sp * 0.5, 2.0, 2.0));
        }
        // 白闪
        if (t < 0.18) {
            CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.22 * (1 - t / 0.18)].CGColor);
            CGContextFillRect(ctx, self.bounds);
        }
    } else if (self.style == 1) {
        // 钻石剑：竖直下落插地
        CGFloat fall = MIN(1.0, t / 0.55);
        CGFloat y = p.y - 260.0 * (1 - fall);
        CGPoint swTop = CGPointMake(p.x, y - 150);
        CGPoint swTip = CGPointMake(p.x, y);
        CGContextSetLineCap(ctx, kCGLineCapButt);
        CGContextSetLineWidth(ctx, 14); CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithRed:0.15 green:0.75 blue:0.9 alpha:1].CGColor);
        CGContextMoveToPoint(ctx, swTop.x, swTop.y + 20); CGContextAddLineToPoint(ctx, swTip.x, swTip.y - 20); CGContextStrokePath(ctx);
        CGContextSetLineWidth(ctx, 2); CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.9].CGColor);
        CGContextMoveToPoint(ctx, swTop.x, swTop.y + 20); CGContextAddLineToPoint(ctx, swTip.x, swTip.y - 20); CGContextStrokePath(ctx);
        CGContextSetLineWidth(ctx, 6); CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithRed:0.2 green:0.2 blue:0.25 alpha:1].CGColor);
        CGContextMoveToPoint(ctx, swTop.x - 22, swTop.y + 18); CGContextAddLineToPoint(ctx, swTop.x + 22, swTop.y + 18); CGContextStrokePath(ctx);
        if (fall >= 1.0) {
            CGFloat impact = t - 0.55;
            CGFloat a = MAX(0.0, 1.0 - impact / 0.65);
            CGFloat rr = 20 + 90 * MIN(1.0, impact * 2.0);
            CGContextSetLineWidth(ctx, 2); CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.6 * a].CGColor);
            CGContextStrokeEllipseInRect(ctx, CGRectMake(p.x - rr, p.y - rr * 0.28, rr * 2, rr * 0.56));
            for (int i = 0; i < 36; i++) {
                CGFloat ang = rand() / (CGFloat)RAND_MAX * 6.2831853;
                CGFloat sp = 15 + rand() / (CGFloat)RAND_MAX * 80 * MIN(1.0, impact * 2.0);
                CGContextSetFillColorWithColor(ctx, [UIColor colorWithRed:0.35 green:0.9 blue:1.0 alpha:0.8 * a].CGColor);
                CGContextFillRect(ctx, CGRectMake(p.x + cos(ang) * sp, p.y + sin(ang) * sp * 0.5, 2.5, 2.5));
            }
        }
    } else {
        // 星爆：颜色粒子
        CGContextSetLineWidth(ctx, 1.6);
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithRed:self.r green:self.g blue:self.b alpha:0.9].CGColor);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(p.x - 26 - 40 * grow, p.y - 8 - 10 * grow, (26 + 40 * grow) * 2, (8 + 10 * grow) * 2));
        for (int i = 0; i < 70; i++) {
            CGFloat ang = i * 2.39996 + (float)(rand() % 100) * 0.01;
            CGFloat sp = (10 + i * 2.2) * grow;
            CGFloat a = MAX(0.0, 1.0 - t / dur);
            CGContextSetFillColorWithColor(ctx, [UIColor colorWithRed:self.r green:self.g blue:self.b alpha:a * 0.9].CGColor);
            CGContextFillRect(ctx, CGRectMake(p.x + cos(ang) * sp, p.y + sin(ang) * sp * 0.55, 3.0, 3.0));
        }
    }
    // KILL
    if (t > 0.35 && t < dur - 0.2) {
        CGFloat a = MIN(1.0, MIN((t - 0.35) / 0.14, (dur - 0.2 - t) / 0.28));
        NSDictionary *attrs = @{ NSFontAttributeName: [UIFont systemFontOfSize:34 weight:UIFontWeightHeavy],
                                 NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.92 * a] };
        CGSize ts = [@"KILL" sizeWithAttributes:attrs];
        [@"KILL" drawAtPoint:CGPointMake((sz.width - ts.width) / 2, 42) withAttributes:attrs];
    }
}

@end

void CalenorKillFXOverlayPlay(int style, float wx, float wy, float wz, float duration, float r, float g, float b) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorKillFXOverlayPlay(style, wx, wy, wz, duration, r, g, b); });
        return;
    }
    if (!gOLWindow) {
        UIWindowScene *scene = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) { if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; } }
        if (scene) gOLWindow = [[UIWindow alloc] initWithWindowScene:scene];
        else gOLWindow = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        gOLWindow.windowLevel = UIWindowLevelAlert + 120.0;
        gOLWindow.backgroundColor = UIColor.clearColor;
        gOLWindow.userInteractionEnabled = NO;
        gOLWindow.rootViewController = [UIViewController new];
        gOLWindow.rootViewController.view.backgroundColor = UIColor.clearColor;
        gOLWindow.rootViewController.view.userInteractionEnabled = NO;
        gOLView = [[CalenorKillFXOverlayView alloc] initWithFrame:gOLWindow.bounds];
        gOLView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [gOLWindow.rootViewController.view addSubview:gOLView];
    }
    gOLWindow.hidden = NO;
    gOLView.frame = gOLWindow.bounds;
    gOLView.hidden = NO;
    gOLView.style = style;
    gOLView.wx = wx; gOLView.wy = wy; gOLView.wz = wz;
    gOLView.duration = duration;
    gOLView.r = r; gOLView.g = g; gOLView.b = b;
    gOLView.startedAt = CACurrentMediaTime();
    [gOLView startLink];
    [gOLView setNeedsDisplay];
}

void CalenorKillFXOverlayStop(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ CalenorKillFXOverlayStop(); }); return; }
    [gOLView stopLink];
    gOLView.hidden = YES;
    gOLWindow.hidden = YES;
}
BOOL CalenorKillFXOverlayActive(void) { return gOLView && !gOLView.hidden; }
