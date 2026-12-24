#pragma once
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "CalenorEasing.h"
// Imported in exactly one implementation. Unit-length ribbon: 256pt between anchors.
@interface CLNAurora : CALayer
- (void)beginAt:(double)t tint:(CGFloat)hue density:(int)n lean:(BOOL)lean;
- (void)sample:(double)t start:(CGPoint)a end:(CGPoint)b strength:(CGFloat)s alpha:(CGFloat)alpha length:(CGFloat)length;
@end
@implementation CLNAurora {
    CAShapeLayer *_lines[4]; CALayer *_dust[12]; CAShapeLayer *_ring;
    int _count; double _epoch; BOOL _lean;
}
- (instancetype)init {
    if ((self=[super init])) {
        self.hidden=YES; self.anchorPoint=CGPointMake(0,.5); self.bounds=CGRectMake(0,0,256,64);
        for(int i=0;i<4;i++) {
            CAShapeLayer *l=[CAShapeLayer layer]; _lines[i]=l; l.frame=self.bounds;
            l.lineCap=kCALineCapRound; l.fillColor=nil; l.lineWidth=(CGFloat[]){6.4,1.85,1.1,.8}[i];
            UIBezierPath *p=[UIBezierPath bezierPath]; [p moveToPoint:CGPointMake(0,32)];
            CGFloat arc=(CGFloat[]){-14,-14,10,-22}[i];
            [p addCurveToPoint:CGPointMake(256,32) controlPoint1:CGPointMake(90,32+arc) controlPoint2:CGPointMake(170,32+arc*.48)];
            l.path=p.CGPath; [self addSublayer:l];
        }
        for(int i=0;i<12;i++) {
            CALayer *star=[CALayer layer]; _dust[i]=star;
            CGFloat d=(i%4==0)?2.5:1.45; star.bounds=CGRectMake(0,0,d,d); star.cornerRadius=d*.5;
            [self addSublayer:star];
        }
        _ring=[CAShapeLayer layer]; _ring.bounds=CGRectMake(0,0,26,26);
        _ring.position=CGPointMake(246,32); _ring.path=[UIBezierPath bezierPathWithOvalInRect:CGRectMake(1,1,24,24)].CGPath;
        _ring.fillColor=nil; _ring.lineWidth=1.1; [self addSublayer:_ring];
    } return self;
}
- (void)beginAt:(double)t tint:(CGFloat)hue density:(int)n lean:(BOOL)lean {
    _epoch=t; _lean=lean; _count=lean?0:MIN(12,MAX(0,n));
    UIColor *ice=[UIColor colorWithHue:hue saturation:.34 brightness:1 alpha:1];
    UIColor *pearl=[UIColor colorWithHue:fmod(hue+.075,1) saturation:.10 brightness:1 alpha:1];
    for(int i=0;i<4;i++) {
        _lines[i].strokeColor=(i==1?UIColor.whiteColor:i==2?pearl:ice).CGColor;
        _lines[i].hidden=lean && i>1;
    }
    for(int i=0;i<12;i++){_dust[i].hidden=i>=_count; _dust[i].backgroundColor=(i%2?ice:pearl).CGColor;}
    _ring.strokeColor=ice.CGColor; _ring.hidden=lean; self.hidden=NO;
}
- (void)sample:(double)t start:(CGPoint)a end:(CGPoint)b strength:(CGFloat)s alpha:(CGFloat)alpha length:(CGFloat)length {
    CGFloat dx=b.x-a.x,dy=b.y-a.y,d=hypot(dx,dy);
    float u=(float)((t-_epoch)/(_lean?.24:.48));
    if(u>=1 || u<0 || !isfinite(d) || d<16){self.hidden=YES;return;}
    self.position=a;
    CGFloat yScale=MIN(1.25,d/170);
    self.affineTransform=CGAffineTransformMake(dx/256,dy/256,-dy*yScale/d,dx*yScale/d,0,0);
    float head=CalenorEaseOutCubic(u*1.44f);
    float dissolve=1-CalenorEaseOutCubic(fmaxf(0,(u-.54f)/.46f));
    self.opacity=(float)(alpha*dissolve);
    for(int i=0;i<(_lean?2:4);i++) {
        CGFloat h=MAX(0,head-MAX(0,i-1)*.045);
        _lines[i].lineWidth=((CGFloat[]){7.8,2.15,1.25,.85})[i]*(1-.42*u);
        _lines[i].strokeEnd=h; _lines[i].strokeStart=MIN(h,MAX(u*u,h-length));
        _lines[i].opacity=(float)MIN(1,s*((CGFloat[]){.21,1,.66,.41})[i]);
    }
    for(int i=0;i<_count;i++) {
        CGFloat f=((i*7)%13+1)/14.; CGFloat age=head-f;
        _dust[i].affineTransform=CGAffineTransformMakeScale(256/d,1/yScale);
        _dust[i].opacity=age<=0?0:(float)MIN(1,s*(1-u)*MIN(1,age*8));
        _dust[i].position=CGPointMake(256*f+age*6,32-28*f*(1-f)+(i%2?1:-1)*(2+(i%5)*4*u));
    }
    if(!_lean){_ring.opacity=MAX(0,head-.58f)*1.7f; _ring.affineTransform=CGAffineTransformMakeScale((.45+u)*256/d,(.45+u)/yScale);}
}
@end
