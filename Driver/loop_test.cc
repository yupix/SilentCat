// Loop の自己検査。scripts/build-driver.sh が ASan・UBSan つきで組んで走らせる。
#undef NDEBUG
#include "Loop.h"
#include <cassert>
#include <cstdio>
#include <memory>
#include <vector>

namespace {
const uint64_t ms = 1'000'000;
int64_t total = 0; // 書いた標本の通し番号。標本 k（0 始まり）の値は k + 1

void put(Loop &l, uint32_t n, uint64_t now) {
    std::vector<float> s(n);
    for (auto &v : s) v = float(++total);
    l.writeAt(s.data(), n, now);
}
std::vector<float> get(Loop &l, int64_t ts, uint32_t n, uint64_t now) {
    std::vector<float> d(n, -1);
    l.readAt(ts, d.data(), n, now);
    return d;
}
// d が、標本 first から始まる連番か（書かれる前の位置は 0）
bool isRun(const std::vector<float> &d, int64_t first) {
    for (size_t i = 0; i < d.size(); i++) {
        int64_t k = first + int64_t(i);
        if (d[i] != (k < 0 ? 0 : float(k + 1))) return false;
    }
    return true;
}
bool isZero(const std::vector<float> &d) {
    for (float v : d) if (v != 0) return false;
    return true;
}
} // namespace

int main() {
    { // 1. 20 ms 遅れで、書いた順に読める
        auto l = std::make_unique<Loop>(); total = 0;
        for (int i = 0; i < 10; i++) put(*l, 480, 0);
        assert(isRun(get(*l, 1000, 480, 0), 4800 - 960 - 480));
        put(*l, 480, 0);
        assert(isRun(get(*l, 1480, 480, 0), 4800 - 960));
        put(*l, 512, 0); // 10 ms の倍数でない大きさ
        assert(isRun(get(*l, 1960, 512, 0), 4800 - 960 + 480));
    }
    { // 2. 同じ時刻なら同じ標本（読み手が複数。間に書き込みが入っても同じ）
        auto l = std::make_unique<Loop>(); total = 0;
        put(*l, 4800, 0);
        auto a = get(*l, 7, 480, 0);
        put(*l, 480, 0);
        assert(get(*l, 7, 480, 0) == a && !isZero(a));
    }
    { // 3. 何も書いていなければ 0
        auto l = std::make_unique<Loop>();
        assert(isZero(get(*l, 0, 480, 0)));
        assert(isZero(get(*l, 123456, 512, 0)));
    }
    { // 4. 追いつく・遅れすぎる・時刻が飛ぶ → 合わせ直す。範囲外は ASan が見る
        auto l = std::make_unique<Loop>(); total = 0;
        put(*l, 4800, 0);
        int64_t ts = 0;
        for (int i = 0; i < 10; i++, ts += 480) // 書き手が進まないまま読み続ける（100 ms 以内）
            assert(isRun(get(*l, ts, 480, 0), 3360 + ts % 1440));
        put(*l, 40000, 0); // リングの容量を超えて遅れる
        assert(isRun(get(*l, ts, 480, 0), total - 960 - 480));
        assert(isRun(get(*l, ts - 4805, 480, 0), total - 960 - 480 - 4805)); // 少し巻き戻る → 同じ対応のまま古い標本
        assert(isRun(get(*l, int64_t(1) << 50, 480, 0), total - 960 - 480)); // 時刻が大きく進む
        assert(isRun(get(*l, 0, Loop::kMaxRead, 0), total - 960 - Loop::kMaxRead));
        assert(isZero(get(*l, 0, Loop::kMaxRead + 1, 0)));
        assert(isZero(get(*l, 0, 3 * Loop::kRing, 0)));
        get(*l, 0, 0, 0);
        auto fresh = std::make_unique<Loop>(); total = 0; // 書き始めの 20 ms は 0 で埋まる
        put(*fresh, 480, 0);
        assert(isRun(get(*fresh, 0, 480, 0), 480 - 960 - 480));
    }
    { // 5. 書き手が止まって 100 ms を超えたら 0（最後の音を繰り返さない）。書き直せば戻る
        auto l = std::make_unique<Loop>(); total = 0;
        put(*l, 4800, 1000 * ms);
        assert(!isZero(get(*l, 0, 480, 1100 * ms)));
        assert(isZero(get(*l, 480, 480, 1101 * ms)));
        assert(isZero(get(*l, 960, 480, 9999 * ms)));
        put(*l, 480, 10000 * ms);
        assert(!isZero(get(*l, 1440, 480, 10000 * ms)));
        assert(!isZero(get(*l, 1440, 480, 9999 * ms))); // 書き手の時刻が読み手より少し先でも無音にしない
    }
    { // 6. 書き手が止まったあと（15 ms 超）は、残りを読み切ったら 0。戻って同じ音を繰り返さない
        auto l = std::make_unique<Loop>(); total = 0;
        put(*l, 4800, 0);
        assert(isRun(get(*l, 0, 480, 0), 3360));
        assert(isRun(get(*l, 480, 480, 30 * ms), 3840));
        assert(isRun(get(*l, 960, 480, 30 * ms), 4320)); // 書いてある分は最後まで出す
        assert(isZero(get(*l, 1440, 480, 30 * ms)));
        assert(isZero(get(*l, 1920, 480, 30 * ms)));
        put(*l, 480, 50 * ms); // 書き手が戻れば、合わせ直して続く
        assert(isRun(get(*l, 2400, 480, 50 * ms), total - 960 - 480));
    }
    { // 7. 書く間隔が 15 ms より長いだけの書き手を、止まったと見ない（追いついたら合わせ直して続く）
        auto l = std::make_unique<Loop>(); total = 0;
        put(*l, 4800, 0);
        assert(isRun(get(*l, 0, 480, 0), 3360));
        put(*l, 480, 10 * ms);                                            // 前の読みのあとで書き位置が進んでいる
        assert(isRun(get(*l, 2400, 480, 30 * ms), total - 960 - 480));    // 最後の書き込みから 20 ms。追いついても無音にしない
    }
    puts("loop_test: ok");
    return 0;
}
