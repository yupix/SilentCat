#!/bin/bash
# build/driver/SilentCat.driver を /Library/Audio/Plug-Ins/HAL に設置する。ユーザーが sudo で実行する。
# 署名は scripts/build-driver.sh が付けたものをそのまま使う（sudo の下では環境変数もキーチェーンも当てにできない）。
set -euo pipefail
readonly hal=/Library/Audio/Plug-Ins/HAL
readonly dest=$hal/SilentCat.driver
root=$(cd "$(dirname "$0")/.." && pwd)
readonly src=$root/build/driver/SilentCat.driver

if [ "$(id -u)" -ne 0 ]; then
    echo "使い方: sudo $0   （先に scripts/build-driver.sh を sudo なしで実行する）" >&2
    exit 1
fi
if [ ! -f "$src/Contents/MacOS/SilentCat" ] || [ ! -f "$src/Contents/Info.plist" ]; then
    echo "ビルドしたドライバーがありません: $src（先に scripts/build-driver.sh を sudo なしで実行する）" >&2
    exit 1
fi
codesign --verify --strict "$src" || { echo "署名が壊れています。scripts/build-driver.sh をやり直してください" >&2; exit 1; }
[ -d "$hal" ] || { echo "$hal がありません" >&2; exit 1; }

signature=$(codesign -dv "$src" 2>&1 | grep '^Signature=' || true)
cat <<MSG
次を行います:
  1. $dest を消し、$src をコピーする（所有者は root:wheel）
  2. coreaudiod を再起動する（killall coreaudiod）
全アプリの音が数秒止まります。通話中なら途切れます。
署名: ${signature:-証明書つき}
続けるなら Enter、やめるなら Ctrl-C:
MSG
read -r _ || exit 1

stage=""
swapping=0
cleanup() {
    [ -z "$stage" ] || rm -rf "$stage"
    if [ "$swapping" = 1 ]; then
        rm -rf "$dest" # 入れ替えの途中で失敗した。壊れたドライバーを残さない
        echo "設置に失敗しました。$dest は消してあります（coreaudiod は再起動していません）" >&2
    fi
}
trap cleanup EXIT

# 別の場所で仕上げて確かめてから入れ替える。ここまでで失敗しても、設置済みのドライバーには触らない
stage=$(mktemp -d)
cp -R "$src" "$stage/"
# コピーしたもの自体を確かめる: 実体のディレクトリーで、中にシンボリックリンクが無いこと（リンクだと、設置後も root の外から差し替えられる）
if [ -L "$stage/SilentCat.driver" ] || [ ! -d "$stage/SilentCat.driver" ] || [ -n "$(find "$stage/SilentCat.driver" -type l -print -quit)" ]; then
    echo "ドライバーのバンドルにシンボリックリンクが含まれています。scripts/build-driver.sh をやり直してください" >&2
    exit 1
fi
xattr -dr com.apple.quarantine "$stage/SilentCat.driver" 2>/dev/null || true
chown -R root:wheel "$stage/SilentCat.driver"
chmod -R u=rwX,go=rX "$stage/SilentCat.driver"
codesign --verify --strict "$stage/SilentCat.driver"

swapping=1
rm -rf "$dest" # 上書きコピーはしない（古い署名のページが残るとドライバーのホストが落ちる）
mv "$stage/SilentCat.driver" "$dest"
swapping=0

echo "設置しました: $dest"
echo "FineTune などの音量調整アプリを使っていて、音の大きさがおかしくなったら、Mac の音量を下げてから、そのアプリを開き直してください"
killall coreaudiod || echo "coreaudiod を再起動できませんでした。sudo launchctl kickstart -k system/com.apple.audio.coreaudiod を試すか、Mac を再起動してください" >&2
