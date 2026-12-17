#!/bin/bash
# 設置したドライバーを取り外す。ユーザーが sudo で実行する。全アプリの音が数秒止まる。
set -euo pipefail
readonly dest=/Library/Audio/Plug-Ins/HAL/SilentCat.driver

if [ "$(id -u)" -ne 0 ]; then
    echo "使い方: sudo $0" >&2
    exit 1
fi
rm -rf "$dest"
echo "消しました: $dest"
echo "FineTune などの音量調整アプリを使っていて、音の大きさがおかしくなったら、Mac の音量を下げてから、そのアプリを開き直してください"
killall coreaudiod || echo "coreaudiod を再起動できませんでした。sudo launchctl kickstart -k system/com.apple.audio.coreaudiod を試すか、Mac を再起動してください" >&2
