#!/bin/bash
# ドライバー（Loop の自己検査を含む）→ webrtc → アプリのビルドとテスト。設置もアプリの起動もしない。
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
log=$root/build/verify.log
mkdir -p "$root/build"
cd "$root" || exit 1
{
    scripts/build-driver.sh &&
        scripts/build-apm.sh &&
        xcodegen generate &&
        xcodebuild -project SilentCat.xcodeproj -scheme SilentCat -destination 'platform=macOS,arch=arm64' \
            -derivedDataPath build/xcode build test
} >"$log" 2>&1
status=$?
grep -E "error:|warning: unre|FAILED|failed|Test Case .*(passed|failed)|\*\* " "$log" | tail -40
tail -5 "$log"
echo "verify: $([ $status -eq 0 ] && echo pass || echo fail)（全体は $log）"
exit $status
