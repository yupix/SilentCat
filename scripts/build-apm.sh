#!/bin/bash
# webrtc-audio-processing 2.1 を vendor/ に取得・検証・ビルドし、vendor/lib/libsc_webrtc_apm.a にまとめる。
# meson と ninja は vendor/venv に入れる（システムには入れない）。済みなら何もしない。
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
v=$root/vendor
name=webrtc-audio-processing-2.1
url=https://freedesktop.org/software/pulseaudio/webrtc-audio-processing/$name.tar.xz
sha=ae9302824b2038d394f10213cab05312c564a038434269f11dbf68f511f9f9fe
lib=$v/lib/libsc_webrtc_apm.a

[ -f "$lib" ] && { echo "ok: $lib（ビルド済み）"; exit 0; }
mkdir -p "$v/dl" "$v/src" "$v/lib"
log=$v/apm-build.log
: >"$log"
fail() { tail -30 "$log" >&2; echo "失敗: 全体は $log" >&2; exit 1; }

tar=$v/dl/$name.tar.xz
[ -f "$tar" ] || curl -fsSL -o "$tar" "$url"
[ "$(shasum -a 256 "$tar" | cut -d' ' -f1)" = "$sha" ] || { echo "sha256 が違います: $tar" >&2; exit 1; }
[ -d "$v/src/$name" ] || tar -xf "$tar" -C "$v/src"

[ -x "$v/venv/bin/meson" ] || {
    python3 -m venv "$v/venv"
    "$v/venv/bin/pip" install --quiet meson==1.12.1 ninja >>"$log" 2>&1 || fail
}
export PATH="$v/venv/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=14.2
[ -f "$v/apm-build/build.ninja" ] || meson setup "$v/apm-build" "$v/src/$name" --prefix="$v/prefix" \
    --default-library=static --buildtype=release -Dcpp_std=c++17 >>"$log" 2>&1 || fail
ninja -C "$v/apm-build" install >>"$log" 2>&1 || fail

absl=()
while IFS= read -r f; do absl+=("$f"); done < <(find "$v/apm-build/subprojects" -name 'libabsl*.a' | sort)
[ "${#absl[@]}" -gt 0 ] || { echo "abseil のライブラリが見つかりません" >&2; exit 1; }
libtool -static -o "$lib.tmp" "$v/prefix/lib/libwebrtc-audio-processing-2.a" "${absl[@]}" >>"$log" 2>&1 || fail
mv "$lib.tmp" "$lib"
echo "ok: $lib（abseil ${#absl[@]} 個を含む）"
