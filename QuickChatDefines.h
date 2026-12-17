// ============================================================
// QuickChatDefines.h
// 快捷发言 · 全局常量与视觉规范
// R47：支持多条话术保存/选择/删除；悬浮按钮固定显示「快捷发言」，点一下直接调用
// 游戏真实发送入口（sendChatMsg 内部实现，见 QuickChatSender.mm）。
// ============================================================
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// ---------------- 视觉规范 ----------------
static const CGFloat QCButtonH          = 36.0f;   // 胶囊高度（最小32 / 最大40）
static const CGFloat QCButtonFontSize   = 14.0f;   // 字号，字重 Medium
static const CGFloat QCMaxWidthRatio    = 0.55f;   // 最大宽度 = 屏宽 55%
static const CGFloat QCAlphaNormal      = 0.95f;   // 常态透明度
static const CGFloat QCAlphaEditing     = 1.0f;   // 编辑（拖拽定位）态透明度
static const CGFloat QCScaleEditing     = 1.05f;  // 编辑态缩放
static const CGFloat QCScalePressed     = 0.96f;  // 按压缩放
static const NSTimeInterval QCDurPress   = 0.08;   // 80ms 按下
static const NSTimeInterval QCDurRebound = 0.18;   // 回弹时长

// 胶囊底色（深色实心，不依赖毛玻璃衬底）
static inline UIColor *QCButtonBackgroundColor(void) {
    return [UIColor colorWithRed:38.0f / 255.0f
                           green:38.0f / 255.0f
                            blue:40.0f / 255.0f
                           alpha:0.95f];
}

// 阴影
static const CGFloat QCShadowRadius  = 6.0f;
static const CGFloat QCShadowOpacity = 0.25f;
static const CGSize  QCShadowOffset  = {0, 2};

// ---------------- 行为参数 ----------------
static const CGFloat       QCScreenMargin        = 8.0f;   // 越界钳制：safeArea + 8pt
static const CGFloat       QCMinTouch            = 44.0f;  // 触控下限
static const NSTimeInterval QCLongPressDuration  = 0.5;

// 「完成设置」按钮（编辑态出现在屏幕中上方）
static NSString * const QCDoneButtonTitle = @"完成设置";
static const CGFloat QCDoneButtonH        = 40.0f;
static const CGFloat QCDoneButtonWidth    = 132.0f;
static const CGFloat QCDoneButtonTopInset = 64.0f;   // 距安全区顶部

// ---------------- 存储 ----------------
static NSString * const QCStorageKey   = @"QuickChatItems";
static NSString * const QCEntryXKey    = @"QuickChatEntryX";
static NSString * const QCEntryYKey    = @"QuickChatEntryY";
// 当前选中的话术下标（多条话术中哪一条由悬浮按钮发送）
static NSString * const QCQuickChatCurrentIndexKey = @"QuickChatCurrentIndex";

// 单条话术 UTF-8 上限（游戏聊天栏单条长度上限内留余量，发送前按字符边界截断）
static const NSUInteger QCMaxPhraseUTF8Bytes = 240;

// ---------------- 主程序锁定（UUID 不对 = 版本不对，全部锚点作废） ----------------
static NSString * const QCExpectedBundleUUID = @"FFF6C31F-D057-3D25-B8D7-D1C298B2CF74";

// ---------------- 通知 ----------------
// 数据变化（保存/清空）后广播，QuickChatPanel 监听刷新。
static NSString * const QuickChatItemsDidChangeNotification = @"QuickChatItemsDidChange";

NS_ASSUME_NONNULL_END
