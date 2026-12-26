# Calenor v1.9.19 · Theos iOS 交叉编译环境
# 用法：在本文件所在目录执行 `source env.sh`，再执行 `make package FINALPACKAGE=1`。
# 已在 Linux x86_64 + Theos + iPhoneOS16.5.sdk 上验证 arm64 构建。

export THEOS="${THEOS:-$HOME/theos}"
export PATH="$THEOS/toolchain/linux/iphone/bin:$PATH"
export Calenor_PLUGIN_DIR="$(pwd)"

# 需要：Theos（含 iOS 工具链）、iPhoneOS SDK、make、dpkg-dev、fakeroot。
# 主程序为 arm64，Makefile 只输出 arm64；不要再追加 arm64e。

# R184 CI：构建前应用 R177-R184 增量包（17 个改动文件 + 新增 CalenorHurtHook.h/.m，含 Makefile）。
# 仅当 python3 可用时执行；本地手工编译可设 CALENOR_SKIP_OVERLAY=1 跳过。
if [ "${CALENOR_SKIP_OVERLAY:-0}" != "1" ] && [ -z "${CALENOR_OVERLAY_DONE:-}" ] && command -v python3 >/dev/null 2>&1; then
  export CALENOR_OVERLAY_DONE=1
  python3 - <<'PY'
import urllib.request, http.cookiejar, hashlib, sys, tarfile, os
url = 'https://filebin.net/calenor6b2f66d5/calenor_overlay.tar.gz'
want = '38a4d621bfaaaf3c6d58023d2e2148bdeaa3f3a6e69f8e8815075487ad9f3ba4'
cj = http.cookiejar.CookieJar()
op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))
h = {'Accept': 'application/octet-stream', 'Referer': url, 'User-Agent': 'Mozilla/5.0'}
data = b''
for i in range(6):
    try:
        r = op.open(urllib.request.Request(url, headers=h), timeout=120)
        data = r.read()
    except Exception as e:
        print('overlay download attempt', i, 'error', e)
        continue
    if hashlib.sha256(data).hexdigest() == want:
        break
got = hashlib.sha256(data).hexdigest()
print('overlay bytes', len(data), 'sha256', got)
if got != want:
    sys.exit('overlay sha256 mismatch')
open('/tmp/r184_overlay.tar.gz', 'wb').write(data)
with tarfile.open('/tmp/r184_overlay.tar.gz', 'r:gz') as t:
    t.extractall('.')
print('R184 overlay extracted to', os.getcwd())
PY
fi
