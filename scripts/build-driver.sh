#!/bin/bash
# ドライバーを組み、Loop の自己検査を走らせる。成果物は build/driver/SilentCat.driver。
# sudo は使わない。署名に証明書を使うときは SC_CODESIGN_ID="Apple Development" を付ける（既定は ad-hoc）。
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
aspl=$root/vendor/libaspl
aspl_rev=47f688ed6bb637ab8b7f4b36864734b2b1f69b6b # libASPL v3.1.2

# .git の無いディレクトリで git -C すると、このリポジトリ自身を操作してしまう
[ -d "$aspl/.git" ] || git clone --quiet https://github.com/gavv/libASPL "$aspl"
git -C "$aspl" checkout --quiet --detach "$aspl_rev"
[ "$(git -C "$aspl" rev-parse HEAD)" = "$aspl_rev" ] || { echo "libASPL の版が $aspl_rev ではありません: $aspl" >&2; exit 1; }

out=$root/build/driver
mkdir -p "$out"
clang++ -std=c++17 -g -fsanitize=address,undefined "$root/Driver/loop_test.cc" -o "$out/loop_test"
"$out/loop_test"

cmake -S "$root/Driver" -B "$out" -DCMAKE_BUILD_TYPE=Release >"$out/cmake.log" 2>&1 ||
    { tail -30 "$out/cmake.log" >&2; exit 1; }
cmake --build "$out" >>"$out/cmake.log" 2>&1 || { tail -30 "$out/cmake.log" >&2; exit 1; }

# 毎回ここで署名する（証明書を替えたときも確実に付け替わる）
codesign --force --sign "${SC_CODESIGN_ID:--}" "$out/SilentCat.driver"
codesign --verify --strict "$out/SilentCat.driver"
echo "ok: $out/SilentCat.driver"
codesign -dv "$out/SilentCat.driver" 2>&1 | grep -E '^(Signature|TeamIdentifier)=' || true
