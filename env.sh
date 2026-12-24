# Calenor v1.9.19 · Theos iOS 交叉编译环境
# 用法：在本文件所在目录执行 `source env.sh`，再执行 `make package FINALPACKAGE=1`。
# 已在 Linux x86_64 + Theos + iPhoneOS16.5.sdk 上验证 arm64 构建。

export THEOS="${THEOS:-$HOME/theos}"
export PATH="$THEOS/toolchain/linux/iphone/bin:$PATH"
export Calenor_PLUGIN_DIR="$(pwd)"

# 需要：Theos（含 iOS 工具链）、iPhoneOS SDK、make、dpkg-dev、fakeroot。
# 主程序为 arm64，Makefile 只输出 arm64；不要再追加 arm64e。
# R174_SYNC_HOOK_START
python3 Tools/ri_sync.py || exit 1
# R174_SYNC_HOOK_END
