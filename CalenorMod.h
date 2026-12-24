// CalenorMod.h — 我的世界音乐播放插件 · 定向魔改公共头（不改变 Theos 构建标识/产物名/LC_ID）
// 仅放跨模块通用定义与配置头；各模块内部接口在各自 *.h。
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import "CalenorConfig.h"

// Expand a renamed class token before stringifying it for Objective-C reflection.
#define CLN_RUNTIME_CLASS_IMPL(T) @#T
#define CLN_RUNTIME_CLASS(T) CLN_RUNTIME_CLASS_IMPL(T)
#ifndef CLN_PRIVATE_CLASS_PREFIX
#define CLN_PRIVATE_CLASS_PREFIX @"Calenor"
#define CLN_PRIVATE_BALL_PREFIX @"FloatingBall"
#endif

// 说明：github 上的 main 停在 R154；本轮 R174 只同步了 3 个改过的源文件和 3 个新增模块文件。
// 如果 Makefile 引用了旧的 R154 列表，编译请以本地完整源码树 Calenor_R173_src 为准（含 R174 修改）。
#define Calenor_DEB_VERSION @"1.9.22-134-R174"
#define Calenor_MOD_VERSION @"1.9.22.20261224R174"

// 统一视觉常量：R5 主面板浅白液态玻璃；调试日志浮层保留深底例外。
static inline UIColor *CalenorPanelBackgroundColor(void) {
    return [UIColor colorWithRed:(244.0/255.0) green:(246.0/255.0) blue:(250.0/255.0) alpha:0.54];
}
static inline UIColor *CalenorPanelBorderColor(void) {
    return [UIColor colorWithWhite:1.0 alpha:0.12];
}
