// 隠しデバイス（書き手 1）から仮想マイク（読み手は複数）へ音を渡すリング。48 kHz・モノ・Float32。
// IO スレッドから呼ぶので、確保・ロック・システムコールをしない。
#pragma once
#include <atomic>
#include <cstdint>
#include <time.h>

struct Loop {
    static constexpr int64_t kRing = 16384;          // フレーム。2 のべき（約 341 ms）
    static constexpr int64_t kLatency = 960;         // 書き手と読み手の間に空ける量（20 ms）
    static constexpr int64_t kMaxRead = kRing / 2;   // 1 回に読める上限。超えたら無音
    static constexpr int64_t kMaxLag = kRing - 4096; // これより遅れた読み手は合わせ直す（書き手が上書き中の場所を読まない）
    static constexpr int64_t kStaleNs = 100'000'000; // 書き手がこれより長く止まったら無音
    static constexpr int64_t kAliveNs = 15'000'000;  // 書き手がこれより長く書いていない間は、追いついても戻らない

    void write(const float *samples, uint32_t frames) { writeAt(samples, frames, now()); }
    // timestamp は仮想マイクの標本時刻。同じ時刻で読めば、どの読み手も同じ標本を得る。
    void read(int64_t timestamp, float *dst, uint32_t frames) { readAt(timestamp, dst, frames, now()); }

    // テストから時刻（ns）を差し替えるための入口。
    void writeAt(const float *s, uint32_t n, uint64_t nowNs) {
        int64_t w = written.load(std::memory_order_relaxed);
        for (uint32_t i = 0; i < n; i++) buf[(w + i) & (kRing - 1)].store(s[i], std::memory_order_relaxed);
        written.store(w + n, std::memory_order_release);
        lastWrite.store(nowNs, std::memory_order_relaxed);
    }
    void readAt(int64_t ts, float *d, uint32_t n, uint64_t nowNs) {
        auto silence = [&] { for (uint32_t i = 0; i < n; i++) d[i] = 0; };
        int64_t w = written.load(std::memory_order_acquire);
        // 符号つきの差で比べる: 書き手の時刻が読み手より少し先でも無音にしない
        int64_t idle = int64_t(nowNs - lastWrite.load(std::memory_order_relaxed));
        if (idle > kStaleNs || n > kMaxRead) return silence();
        int64_t off = offset.load(std::memory_order_relaxed);
        int64_t pos = off == INT64_MIN ? 0 : ts + off;
        // 書き手が止まっている間に追いついたら無音。戻って合わせ直すと、最後の 20 ms を繰り返してしまう
        if (off != INT64_MIN && pos + n > w && idle > kAliveNs) return silence();
        // 未設定・書き手に追いついた・遅れすぎた → 書き位置の 20 ms 手前に合わせ直す
        if (off == INT64_MIN || pos + n > w || pos < w - kMaxLag) {
            pos = w - kLatency - n;
            offset.store(pos - ts, std::memory_order_relaxed);
        }
        for (uint32_t i = 0; i < n; i++) {
            int64_t p = pos + i;
            d[i] = p < 0 ? 0 : buf[p & (kRing - 1)].load(std::memory_order_relaxed);
        }
        // 読んでいる間に書き手が一周して追いついていたら、新旧の混ざった音は出さない（1 回の書き込みは 4096 フレームまでと見る）
        if (written.load(std::memory_order_acquire) - pos > kMaxLag) silence();
    }

private:
    // mach_absolute_time を ns にしたもの。確保もロックもしない。
    static uint64_t now() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

    std::atomic<float> buf[kRing] = {}; // arm64 では素の読み書きと同じ命令になる
    std::atomic<int64_t> written{0};          // 書いたフレームの総数
    std::atomic<int64_t> offset{INT64_MIN};   // リング上の位置 = 仮想マイクの時刻 + offset
    std::atomic<uint64_t> lastWrite{0};       // 最後に書いた時刻（ns）
};
