// CalenorUISfx.h — R23 UI 音效：4 个「碎裂清脆」音（点按 / 开关 / 翻页 / 面板），incbin 内嵌，AVAudioPlayer 复用池。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, CalenorSfxKind) {
    CalenorSfxOpen   = 0, // 面板打开 / 悬浮窗打开
    CalenorSfxClose  = 1, // 面板关闭 / 悬浮窗关闭
    CalenorSfxOn     = 2, // 开关拨到开
    CalenorSfxOff    = 3, // 开关拨到关
    CalenorSfxClick  = 4, // 任意按钮 / 选项点按
    CalenorSfxPage   = 5, // 页面切换
    CalenorSfxSlider = 6, // 滑条拖动
    CalenorSfxSuccess= 7, // 操作成功
    CalenorSfxTrack  = 8, // R25：上一首 / 下一首 —— 更轻更快（52ms，比 tap 还短，响度低约 3dB）
    CalenorSfxPlay   = 9, // R25：播放 / 暂停 —— 带低频咚（210ms，低频能量约 1/3）
};

@interface CalenorUISfx : NSObject
+ (instancetype)shared;
+ (void)play:(CalenorSfxKind)kind;

/// 全局兜底：插件高层级窗里任何 UIControl 点按都补一声（自绘 UI 由 Dango 命中表在 mouseClicked 收口）
+ (void)installGlobalTapHook;

/// 时间戳 / 静默判断：动作内部已经发过声，就不再补一声
+ (NSTimeInterval)now;
+ (void)playClickIfSilentSince:(NSTimeInterval)mark;

- (void)playKind:(CalenorSfxKind)kind;
@end

NS_ASSUME_NONNULL_END
