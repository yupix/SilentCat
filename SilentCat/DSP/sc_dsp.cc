#include "sc_dsp.h"

// エコー除去・残留エコー抑圧・ノイズ抑制。外部の DSP のコードは使わず、論文の式から書いた。FFT だけ Accelerate。
// 処理の中では確保もロックもしない（確保は作るときだけ）。定数は 48 kHz・内蔵スピーカーと内蔵マイクの録音で決めた。
//
// 1. 線形: 分割ブロック周波数領域の適応フィルター（2 ch 参照）を、周波数ごとのカルマンフィルターとして更新する。
//    出典: G. Enzner, P. Vary, "Frequency-domain adaptive Kalman filter for acoustic echo control in hands-free
//    telephones", Signal Processing 86 (2006). 分割ブロックへの拡張は F. Kuech, E. Mabande, G. Enzner,
//    "State-space architecture of the partitioned-block-based acoustic echo controller", ICASSP 2014.
// 2. 残留エコー: 線形の出力とエコーの推定値のパワーの時間変動の相関から、漏れの割合を周波数ごとに見積もる。
//    出典: J.-M. Valin, "On adjusting the learning rate in frequency domain echo cancellation with double-talk",
//    IEEE Trans. ASLP 15(3), 2007（漏れの推定の考え方だけを使う）。
// 3. 抑圧: decision-directed の事前 SNR とウィーナー利得。出典: Y. Ephraim, D. Malah, IEEE Trans. ASSP 32(6), 1984。
//    雑音の底は最小値の追跡。出典: R. Martin, IEEE Trans. SAP 9(5), 2001（窓の最小値を取る部分だけ）。
#include <Accelerate/Accelerate.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <new>
#include <vector>

namespace sc {

constexpr int B = 256;          // 1 回に進むフレーム数（5.33 ms）
constexpr int N = 2 * B;        // 線形フィルターの FFT
constexpr int K = N / 2 + 1;
constexpr int MAXP = 96;        // 区画の上限（96 × 5.33 = 512 ms）

struct Params {
    // 線形
    float parts = 40;        // 区画の数（× 5.33 ms）。参照の先行ぶんを含む
    float a = 0.9998f;       // 状態の遷移（1 回あたり）。小さいほど速く追い、ノイズが増える
    float q = 3.0f;          // プロセス雑音の倍率（(1-a²)|W|² に掛ける）
    float qfloor = 1e-8f;    // プロセス雑音の下限（|W| が 0 の区画も動けるように）
    float p0 = 0.01f;        // 誤差分散の初期値（何も覚えていないとき）
    float pwarm = 0.00005f;  // 覚えたフィルターで始めるときの誤差分散（下限）
    float pwrel = 1.0f;      // 同、|W|² に比例するぶん（音量が変わっていても形を保ったまま合い直せるように）
    float pwnone = 1e-3f;    // 同、係数のパワーがいちばん大きい周波数のこの倍（-30 dB）より小さい周波数は、覚えていないとみて p0 から始める
    float psi = 0.8f;        // 近端パワーの平滑
    float inst = 1.0f;       // 近端パワーに瞬時値を混ぜる（1 = max(平滑, 瞬時)）
    float rm = 1.0f;         // 分母と分散の更新に掛ける係数（ブロック長 / FFT 長）
    float xch = 1;           // 1 = 左右の誤差の相関も持つ（区画・周波数ごとに 2×2）
    float rescale = 0.04f;   // 読んだフィルターの大きさを合わせ直す条件: エコーの推定が説明するマイクのパワーの割合（0 = 合わせ直さない）
    float constrain = 2;     // 1 回に拘束をかける区画の数（0 = 拘束なし）
    float refmin = 1e-7f;    // 参照の履歴のパワー（1 標本あたり）がこれ（白色で -70 dBFS 相当）以下の周波数は、観測が無いとみて係数と誤差分散を保つ。
                             // 窓を掛けたスペクトルで見る（掛けないと、鳴っている帯域からの漏れが -40〜-50 dB あり、鳴っていない帯域も鳴って見える）
    float refquiet = 1e-6f;  // 参照の 1 回ぶんのパワー（1 標本あたり）がこれ（-60 dBFS）以下の回が履歴の長さだけ続いたチャンネルも、同じ
    float probe = 3;         // 覚えたフィルターを読んでから、参照が鳴っている間のこの秒数は、合っているかを試す
    float probelim = 0.25f;  // 同、その間に 誤差 > マイク + これ × エコーの推定（パワーの合計）なら、捨てて初回の状態から始める（0.25 秒たってから）
    float probeslow = -0.2f; // 同、1 秒たってからの条件（引けてはいるが、エコーの推定の 2 割ぶんも減っていない）
    // 残り
    float n2 = 1024;         // 抑圧の FFT（遅延は n2 - 256 フレーム）
    float over = 2.0f;       // 残留エコーの見積もりに掛ける倍率
    float leakmin = 0.003f;  // 漏れの下限（-25 dB）
    float leakmax = 0.5f;
    float leakb = 0.02f;     // 漏れの推定の平滑
    float tail = 0.5f;       // エコーの推定パワーの減衰（1 回あたり）。響きの尾のぶん
    float gecho = -20;       // エコーを下げる量の下限 dB
    float gnoise = -8;       // 雑音を下げる量 dB（ns=1 のとき）
    float dd = 0.9f;         // decision-directed の係数
    float nbias = 1.5f;      // 最小値からの雑音の底の補正
    float hp = 70;           // これより下の周波数は切る Hz
    float ns = 1;
};

struct Fft {
    int n;
    vDSP_DFT_Setup f, i;
    std::vector<float> zi, tr, ti, hr, hi;
    explicit Fft(int n_) : n(n_), zi(n_, 0), tr(n_), ti(n_), hr(n_), hi(n_) {
        f = vDSP_DFT_zop_CreateSetup(nullptr, n, vDSP_DFT_FORWARD);
        i = vDSP_DFT_zop_CreateSetup(nullptr, n, vDSP_DFT_INVERSE);
    }
    ~Fft() { vDSP_DFT_DestroySetup(f); vDSP_DFT_DestroySetup(i); }
    void fwd(const float *x, float *re, float *im) {
        vDSP_DFT_Execute(f, x, zi.data(), tr.data(), ti.data());
        memcpy(re, tr.data(), sizeof(float) * (n / 2 + 1));
        memcpy(im, ti.data(), sizeof(float) * (n / 2 + 1));
    }
    void inv(const float *re, const float *im, float *x) {
        const int h = n / 2;
        for (int k = 0; k <= h; k++) { hr[k] = re[k]; hi[k] = im[k]; }
        for (int k = 1; k < h; k++) { hr[n - k] = re[k]; hi[n - k] = -im[k]; }
        hi[0] = 0; hi[h] = 0;
        vDSP_DFT_Execute(i, hr.data(), hi.data(), x, ti.data());
        const float s = 1.0f / n;
        vDSP_vsmul(x, 1, &s, x, 1, n);
    }
};

struct Aec {
    Params p;
    int P;                 // 区画の数
    int N2, K2;
    Fft fft, fft2;
    // 線形
    std::vector<float> xbuf[2], Xr[2], Xi[2], Wr[2], Wi[2], Pv[2], Pcr, Pci; // X は [区画][K] の輪。Pc は左右の相関
    // 覚えた応答: 参照が広い帯域（半分以上の周波数）で鳴っている間の係数を、2 秒の平均で追ったもの。
    // 狭い参照（通話相手の声・純音・低域だけ）が続くと、鳴っている周波数の係数は、その音で決まる向き以外を忘れていく
    // （拘束を通して隣の周波数も崩れる）。広い帯域の音が戻ったとき、覚えた応答のほうがよく引けるなら、そちらに戻す
    std::vector<float> Mr[2], Mi[2];
    //   narrow   広い帯域で鳴っていない回が続いた数（kNarrow で止まる）。止まるまで行くと「今の係数は疑わしい」（doubt）
    //   wideRun  広い帯域で鳴っている回が続いた数（2 * kTrial で止まる）。doubt の間に 1 になると比較を始め、
    //            kTrial で narrow を 0 に戻す（doubt が終わる）。2 * kTrial で、覚えた応答が今の係数を追い始める
    //   trial    比較の残りの回数。参照が鳴っている回ごとに減り、0 になる回に採るほうを決める。広い音が途切れても続ける
    //            （狭い音の上で終われば doubt のまま残り、次に広い音が来たときにまた比べる）
    //   mtrained 覚えた応答が追った回数。kMinTrained に届くまでは、覚えた応答を使わない
    // 保存するのは、doubt の間は覚えた応答、それ以外は今の係数。広い音が kTrial 回続けば、採るほうを決める回と同じ回で切り替わる
    int narrow = 0, wideRun = 0, trial = 0;
    long mtrained = 0;
    double tm = 0, tw = 0;         // 比較の間の、覚えた応答・今の係数それぞれの誤差のパワーの合計
    static constexpr int kNarrow = 2 * 48000 / B, kTrial = 47; // 2 秒、0.25 秒
    bool doubt() const { return narrow >= kNarrow && mtrained >= kMinTrained; }
    double gc = 0, gy = 0, gd = 0; // 読んでからの、エコーの推定とマイクの積・それぞれのパワーの合計
    bool rescaled = true;          // 大きさを合わせ直した（読むまでは、合わせない）
    std::vector<float> bh, Xh[2]; // 窓を掛けた参照のパワー（X と同じ輪）。どの周波数が鳴っているかを見るだけに使う
    int head = 0, cons = 0;
    std::vector<float> Yr, Yi, Er, Ei, psi, tmp, tmp2, sxx;
    double see = 0, sdd = 0;
    // 残り
    std::vector<float> win, ebuf, ybuf, ola, frame;
    std::vector<float> E2r, E2i, Y2r, Y2i, Pe, Py, Pys, Eh, Yh, Pey, Pyy, leak, Ns, Nmin, Nmin2, noise, gprev, peprev, G;
    int ncount = 0;
    bool nseeded = false;
    long trained = 0; // 参照が広い帯域（3 kHz ぶん以上）で鳴っている間に進んだ回数（発散の見張りが働いたら 0 に戻す）。保存してよいかの目安。
                      // 純音のような狭い参照は数えない（その周波数の近くしか決まらず、それだけで覚えた保存から始めると初回より悪い）
    bool adapted = false; // 作ってから（読んでから）学習が進んだ。進まなかった回は、書き出すものが無い
    long probe = 0;       // 読んだフィルターを試している残りの回数（参照が鳴っている回だけ数える）
    double pe = 0, pd = 0, py = 0; // 同、その間の誤差・マイク・エコーの推定のパワーの合計
    int age = 0;          // 作ってから進んだ回数（P まで）。参照の履歴が埋まるまでは、エコーの推定が欠ける
    int quiet[2] = {MAXP, MAXP}; // 参照が静かな回が続いた数（左右）

    explicit Aec(const Params &pp)
        : p(pp), P(std::clamp(int(pp.parts), 1, MAXP)), N2(int(pp.n2)), K2(N2 / 2 + 1), fft(N), fft2(N2) {
        for (int c = 0; c < 2; c++) {
            xbuf[c].assign(N, 0);
            Xr[c].assign(size_t(P) * K, 0); Xi[c].assign(size_t(P) * K, 0);
            Wr[c].assign(size_t(P) * K, 0); Wi[c].assign(size_t(P) * K, 0);
            Mr[c].assign(size_t(P) * K, 0); Mi[c].assign(size_t(P) * K, 0);
            Pv[c].assign(size_t(P) * K, p.p0);
            Xh[c].assign(size_t(P) * K, 0);
        }
        bh.resize(N);
        // Blackman-Harris（4 項）。漏れが -92 dB で、強い音の隣（±4 本）より外は鳴って見えない
        for (int i = 0; i < N; i++) { const float t = 2 * float(M_PI) * i / N; bh[i] = 0.35875f - 0.48829f * cosf(t) + 0.14128f * cosf(2 * t) - 0.01168f * cosf(3 * t); }
        Pcr.assign(size_t(P) * K, 0); Pci.assign(size_t(P) * K, 0);
        Yr.assign(K, 0); Yi.assign(K, 0); Er.assign(K, 0); Ei.assign(K, 0); psi.assign(K, 0); sxx.assign(K, 0);
        tmp.assign(std::max(N, N2), 0); tmp2.assign(std::max(N, N2), 0);
        win.resize(N2);
        for (int i = 0; i < N2; i++) win[i] = sqrtf(0.5f - 0.5f * cosf(2 * float(M_PI) * i / N2));
        ebuf.assign(N2, 0); ybuf.assign(N2, 0); ola.assign(N2, 0); frame.assign(N2, 0);
        for (auto *v : {&E2r, &E2i, &Y2r, &Y2i, &Pe, &Py, &Pys, &Eh, &Yh, &Pey, &Pyy, &Ns, &Nmin, &Nmin2, &noise, &peprev})
            v->assign(K2, 0);
        leak.assign(K2, p.leakmin); gprev.assign(K2, 1); G.assign(K2, 1);
    }

    // 覚えたフィルター（W だけ）の書き出しと読み込み。先頭は版・区画の数・周波数の本数
    static constexpr int kStateVersion = 0x53434631; // "SCF1"。中身の並びを変えたら変える
    static constexpr long kMinTrained = 10 * 48000 / B; // 参照が鳴っている間に 10 秒ぶん進むまでは、保存しない
    size_t stateSize() const { return sizeof(int) * 3 + sizeof(float) * size_t(P) * K * 4; }
    static bool sane(const float *w, size_t n) {
        for (size_t i = 0; i < n; i++) if (!std::isfinite(w[i]) || fabsf(w[i]) > 100) return false;
        return true;
    }
    // 学習が足りない・発散の見張りが働いた直後・中身が有限でないときは書かない（前の良い保存を上書きしないように）
    bool save(char *o) const {
        if (trained < kMinTrained || !adapted) return false;
        // 狭い参照が続いた後（通話相手の声だけが続いた後など）は、音楽が戻って比べ終わるまで、崩れた今の係数ではなく覚えた応答を書く
        const std::vector<float> *wr = doubt() ? Mr : Wr, *wi = doubt() ? Mi : Wi;
        for (int c = 0; c < 2; c++) if (!sane(wr[c].data(), wr[c].size()) || !sane(wi[c].data(), wi[c].size())) return false;
        int h[3] = {kStateVersion, P, K};
        memcpy(o, h, sizeof h); o += sizeof h;
        for (int c = 0; c < 2; c++) for (auto *v : {&wr[c], &wi[c]}) { memcpy(o, v->data(), sizeof(float) * v->size()); o += sizeof(float) * v->size(); }
        return true;
    }
    // 係数を外から入れた（読んだ・覚えた応答に戻した）後の誤差分散
    void warm() {
        const size_t m = size_t(P) * K;
        float pk[2][K] = {}, top = 0;
        for (int c = 0; c < 2; c++) {
            // 形は合っているが大きさは違うかもしれない、として始める（音量が変わっていても 1〜2 秒で合い直す）
            for (size_t i = 0; i < m; i++) Pv[c][i] = p.pwarm + p.pwrel * (Wr[c][i] * Wr[c][i] + Wi[c][i] * Wi[c][i]);
            for (int q = 0; q < P; q++) for (int k = 0; k < K; k++) pk[c][k] += Pv[c][size_t(q) * K + k] - p.pwarm;
            for (int k = 0; k < K; k++) top = std::max(top, pk[c][k]);
        }
        // 参照が鳴らなかった所（声だけを流して覚えた保存の高域、片側だけで覚えた保存の反対側）は係数が 0 に近い。
        // そこを小さい誤差分散で始めると、初回より遅い。基準は左右をまたいだ最大
        for (int c = 0; c < 2; c++)
            for (int k = 0; k < K; k++) if (pk[c][k] < p.pwnone * top) for (int q = 0; q < P; q++) Pv[c][size_t(q) * K + k] = p.p0;
        std::fill(Pcr.begin(), Pcr.end(), 0.0f); std::fill(Pci.begin(), Pci.end(), 0.0f);
    }
    // 版・大きさ・中身が合わなければ、何も変えずに false
    bool load(const char *in, size_t n) {
        int h[3];
        if (n != stateSize()) return false;
        memcpy(h, in, sizeof h); in += sizeof h;
        if (h[0] != kStateVersion || h[1] != P || h[2] != K) return false;
        const size_t m = size_t(P) * K;
        std::vector<float> w(4 * m);
        memcpy(w.data(), in, sizeof(float) * 4 * m);
        if (!sane(w.data(), w.size())) return false;
        for (int c = 0; c < 2; c++) {
            memcpy(Wr[c].data(), &w[(2 * c) * m], sizeof(float) * m); memcpy(Wi[c].data(), &w[(2 * c + 1) * m], sizeof(float) * m);
            Mr[c] = Wr[c]; Mi[c] = Wi[c];
        }
        warm();
        mtrained = kMinTrained; narrow = wideRun = trial = 0;
        gc = gy = gd = 0; rescaled = false;
        trained = kMinTrained; // 読んだものは、学習済みとして扱う（書き出すのは、この後に参照が鳴ってから）
        adapted = false;
        probe = long(p.probe * 48000 / B); pe = pd = py = 0;
        return true;
    }

    // エコーの推定（tmp の後ろ半分に B フレーム）
    void estimate(const std::vector<float> *w_r, const std::vector<float> *w_i) {
        std::fill(Yr.begin(), Yr.end(), 0.0f); std::fill(Yi.begin(), Yi.end(), 0.0f);
        for (int c = 0; c < 2; c++)
            for (int q = 0; q < P; q++) {
                const float *xr = &Xr[c][size_t((head + q) % P) * K], *xi = &Xi[c][size_t((head + q) % P) * K];
                const float *wr = &w_r[c][size_t(q) * K], *wi = &w_i[c][size_t(q) * K];
                for (int k = 0; k < K; k++) {
                    Yr[k] += wr[k] * xr[k] - wi[k] * xi[k];
                    Yi[k] += wr[k] * xi[k] + wi[k] * xr[k];
                }
            }
        fft.inv(Yr.data(), Yi.data(), tmp.data());
    }

    // mic・refL・refR は B フレーム。out に B フレーム（N2 - B フレーム = 16 ms 遅れた音）
    void process(const float *mic, const float *refL, const float *refR, float *out) {
        // 有限でない標本は 0 に、極端に大きい標本は ±8 にする（1 つでも入ると、パワーの積があふれて状態が NaN のまま残る）
        auto safe = [](float v) { return std::isfinite(v) ? std::clamp(v, -8.0f, 8.0f) : 0.0f; };
        float cm[B], cl[B], cr[B];
        double pw[2] = {0, 0};
        for (int i = 0; i < B; i++) {
            cm[i] = safe(mic[i]); cl[i] = safe(refL[i]); cr[i] = safe(refR[i]);
            pw[0] += double(cl[i]) * cl[i]; pw[1] += double(cr[i]) * cr[i];
        }
        const bool refActive = pw[0] + pw[1] > 2e-6 * B; // 左右の合計が -57 dBFS より大きい
        for (int c = 0; c < 2; c++) quiet[c] = pw[c] > p.refquiet * B ? 0 : std::min(quiet[c] + 1, P);
        const bool live[2] = {quiet[0] < P, quiet[1] < P};
        mic = cm; refL = cl; refR = cr;
        const float *ref[2] = {refL, refR};
        head = (head + P - 1) % P;
        for (int c = 0; c < 2; c++) {
            memmove(xbuf[c].data(), xbuf[c].data() + B, sizeof(float) * B);
            memcpy(xbuf[c].data() + B, ref[c], sizeof(float) * B);
            fft.fwd(xbuf[c].data(), &Xr[c][size_t(head) * K], &Xi[c][size_t(head) * K]);
            vDSP_vmul(xbuf[c].data(), 1, bh.data(), 1, tmp.data(), 1, N);
            fft.fwd(tmp.data(), Er.data(), Ei.data());
            float *xh = &Xh[c][size_t(head) * K];
            for (int k = 0; k < K; k++) xh[k] = Er[k] * Er[k] + Ei[k] * Ei[k];
        }
        // 参照が鳴っている所（左右・周波数ごと）
        float m[2][K] = {};
        int wide = 0;
        if (live[0] || live[1]) {
            for (int c = 0; c < 2; c++) {
                float xp[K] = {};
                for (int q = 0; q < P; q++) {
                    const float *xh = &Xh[c][size_t(q) * K];
                    for (int k = 0; k < K; k++) xp[k] += xh[k];
                }
                const float thr = p.refmin * 0.258f * N * P; // 0.258 = 窓の 2 乗の平均
                for (int k = 0; k < K; k++) m[c][k] = live[c] && xp[k] > thr ? 1.0f : 0.0f;
            }
            for (int k = 0; k < K; k++) wide += m[0][k] + m[1][k] > 0;
        }
        // 広い帯域の音が戻ったら、覚えた応答と今の係数を 0.25 秒比べる
        if (refActive && wide >= K / 2) {
            if (wideRun == 0 && doubt() && trial == 0) { trial = kTrial; tm = tw = 0; }
            if (wideRun < 2 * kTrial) wideRun++;
            if (wideRun >= kTrial) narrow = 0;
        } else {
            wideRun = 0;
            if (narrow < kNarrow) narrow++;
        }
        const bool comparing = trial > 0 && refActive;
        double em = 0;
        if (comparing) {
            estimate(Mr, Mi);
            for (int i = 0; i < B; i++) { const double v = mic[i] - tmp[B + i]; em += v * v; }
        }
        estimate(Wr, Wi);
        float *y = tmp.data() + B; // 後ろ半分が有効
        float e[B];
        double ee = 0, dd = 0;
        double yy = 0, yd = 0;
        for (int i = 0; i < B; i++) { e[i] = mic[i] - y[i]; ee += double(e[i]) * e[i]; dd += double(mic[i]) * mic[i]; yy += double(y[i]) * y[i]; yd += double(y[i]) * mic[i]; }
        float yk[B];
        memcpy(yk, y, sizeof yk);
        // 発散の見張り: 誤差がマイクより大きい状態が続いたら捨ててやり直す
        see = 0.98 * see + 0.02 * ee; sdd = 0.98 * sdd + 0.02 * dd;
        if (comparing) {
            tm += em; tw += ee;
            if (--trial == 0 && tm < 0.8 * tw) { // 覚えた応答のほうが 1 dB 以上よく引ける（手元の声が重なると両方に同じだけ乗り、差が縮んで戻さない側に倒れる）
                for (int c = 0; c < 2; c++) { memcpy(Wr[c].data(), Mr[c].data(), sizeof(float) * Wr[c].size()); memcpy(Wi[c].data(), Mi[c].data(), sizeof(float) * Wi[c].size()); }
                warm();
            }
        }
        // 読んだフィルターを試す。合っていれば 誤差 ≈ マイク − エコーの推定、まるで合っていなければ 誤差 ≈ マイク + エコーの推定
        // （パワー。声はエコーの推定と相関が無いので、重なっていても同じ）。後者に近ければ捨てる: 参照の遅れが変わった後の
        // フィルターは、持ち続けると 10 秒以上、初回より悪い。響きや音量だけが変わったものは前者に近く、持ち続けたほうが良い。
        // はっきり後者なら 0.25 秒で、あいまいなら 1 秒待って判断する（音量が 12 dB 下がっただけのものは、最初の 1 秒は
        // あいまいに見えるが、合い直して前者に近づく）
        if (age < P) age++;
        const long probeLen = long(p.probe * 48000 / B);
        if (probe > 0 && refActive && age >= P) { probe--; pe += ee; pd += dd; py += yy; }
        const long probed = probeLen - probe;
        const bool stale = probe > 0 && probed >= 47 && pe > pd + (probed >= 188 ? p.probeslow : p.probelim) * py;
        // 読んだフィルターが大きすぎる（覚えたときより音量を 10 dB 以上下げた）と、すぐに発散の見張りにかかる。形は合っているので、
        // 捨てずに大きさだけを合わせる（1 回だけ）。形が合っているかは、エコーの推定がマイクのパワーをどれだけ説明するかで見る
        // （見張りにかかるのは読んで 0.05 秒ほど後で、参照の履歴がまだ埋まっていないので、合っていても 1 割ほど。合っていなければ捨てる）
        if (probe > 0 && !rescaled && refActive) { gc += yd; gy += yy; gd += dd; }
        bool wdog = see > 4 * sdd && sdd > 1e-9;
        if (wdog && p.rescale > 0 && probe > 0 && !rescaled && std::isfinite(ee) && gc > 0 && gc * gc > p.rescale * gy * gd) {
            const float g = float(gc / gy);
            for (int c = 0; c < 2; c++) {
                vDSP_vsmul(Wr[c].data(), 1, &g, Wr[c].data(), 1, Wr[c].size()); vDSP_vsmul(Wi[c].data(), 1, &g, Wi[c].data(), 1, Wi[c].size());
                Mr[c] = Wr[c]; Mi[c] = Wi[c];
            }
            warm();
            for (int i = 0; i < B; i++) { yk[i] *= g; e[i] = mic[i] - yk[i]; }
            rescaled = true; wdog = false;
            see = sdd = 0; pe = pd = py = 0; probe = probeLen;
        }
        if (!std::isfinite(ee) || stale || wdog) {
            for (int c = 0; c < 2; c++) { std::fill(Wr[c].begin(), Wr[c].end(), 0.0f); std::fill(Wi[c].begin(), Wi[c].end(), 0.0f); std::fill(Pv[c].begin(), Pv[c].end(), p.p0); std::fill(Mr[c].begin(), Mr[c].end(), 0.0f); std::fill(Mi[c].begin(), Mi[c].end(), 0.0f); }
            std::fill(Pcr.begin(), Pcr.end(), 0.0f); std::fill(Pci.begin(), Pci.end(), 0.0f);
            std::fill(psi.begin(), psi.end(), 0.0f);
            see = sdd = 0;
            trained = 0; probe = 0; mtrained = 0; trial = 0;
            memcpy(e, mic, sizeof e); memset(yk, 0, sizeof yk);
        } else if (live[0] || live[1]) {
            // 参照が鳴っている所（左右・周波数ごと）だけを更新する。鳴っていない所は、係数も誤差分散もそのまま保つ。
            // 理由: 観測が無いまま予測（係数を a 倍にして忘れ、誤差分散を増やす）だけを続けると、係数が 1 秒に 0.33 dB ずつ消える。
            // ごく小さい参照で更新を続けると、声と雑音に合わせて係数が動く。誤差分散を増やしておくと、再開の最初の音で係数が大きく動く
            // （声と重なると乱れる）。保っておけば、音楽が続いていたときと同じ速さで合い直す
            if (refActive && wide >= K / 8) { trained++; adapted = true; }
            // カルマンの更新
            memset(tmp2.data(), 0, sizeof(float) * B);
            memcpy(tmp2.data() + B, e, sizeof(float) * B);
            fft.fwd(tmp2.data(), Er.data(), Ei.data());
            std::fill(sxx.begin(), sxx.end(), 0.0f);
            const bool x2x2 = p.xch > 0;
            // g = P·conj(x)（区画ごとに左右の 2 本）。sxx = Σ xᵀ P x*
            for (int q = 0; q < P; q++) {
                const size_t xo = size_t((head + q) % P) * K, o = size_t(q) * K;
                const float *xlr = &Xr[0][xo], *xli = &Xi[0][xo], *xrr = &Xr[1][xo], *xri = &Xi[1][xo];
                for (int k = 0; k < K; k++) {
                    const float lr = xlr[k] * m[0][k], li = xli[k] * m[0][k], rr = xrr[k] * m[1][k], ri = xri[k] * m[1][k];
                    float cr = x2x2 ? Pcr[o + k] : 0, ci = x2x2 ? Pci[o + k] : 0;
                    float glr = Pv[0][o + k] * lr + cr * rr + ci * ri, gli = -Pv[0][o + k] * li - cr * ri + ci * rr;
                    float grr = cr * lr - ci * li + Pv[1][o + k] * rr, gri = -cr * li - ci * lr - Pv[1][o + k] * ri;
                    sxx[k] += lr * glr - li * gli + rr * grr - ri * gri;
                }
            }
            float den[K];
            for (int k = 0; k < K; k++) {
                float e2 = Er[k] * Er[k] + Ei[k] * Ei[k];
                psi[k] = p.psi * psi[k] + (1 - p.psi) * e2;
                float s = std::max(psi[k], p.inst * e2);
                den[k] = 1.0f / (p.rm * std::max(sxx[k], 0.0f) + s + 1e-10f);
            }
            const float a2 = p.a * p.a, qn = (1 - a2) * p.q;
            // 覚えた応答は、広い帯域で 0.5 秒続いてから、鳴っている所だけ追う。16 回に 1 回（毎回やると処理時間が 8 割増える）
            if (wideRun == 2 * kTrial && trial == 0) {
                mtrained++;
                if (mtrained % 16 == 0) {
                    const float mb = 16 * B / (2.0f * 48000);
                    for (int c = 0; c < 2; c++)
                        for (int q = 0; q < P; q++) {
                            float *mr = &Mr[c][size_t(q) * K], *mi = &Mi[c][size_t(q) * K];
                            const float *wr = &Wr[c][size_t(q) * K], *wi = &Wi[c][size_t(q) * K];
                            for (int k = 0; k < K; k++) { const float g = mb * m[c][k]; mr[k] += g * (wr[k] - mr[k]); mi[k] += g * (wi[k] - mi[k]); }
                        }
                }
            }
            for (int q = 0; q < P; q++) {
                const size_t xo = size_t((head + q) % P) * K, o = size_t(q) * K;
                const float *xlr = &Xr[0][xo], *xli = &Xi[0][xo], *xrr = &Xr[1][xo], *xri = &Xi[1][xo];
                for (int k = 0; k < K; k++) {
                    const float ml = m[0][k], mr = m[1][k];
                    const float lr = xlr[k] * ml, li = xli[k] * ml, rr = xrr[k] * mr, ri = xri[k] * mr;
                    float pl = Pv[0][o + k], pr = Pv[1][o + k], cr = x2x2 ? Pcr[o + k] : 0, ci = x2x2 ? Pci[o + k] : 0;
                    // 鳴っていない側は、左右の相関を通した更新もしない（× 0）
                    float glr = ml * (pl * lr + cr * rr + ci * ri), gli = ml * (-pl * li - cr * ri + ci * rr);
                    float grr = mr * (cr * lr - ci * li + pr * rr), gri = mr * (-cr * li - ci * lr - pr * ri);
                    const float d = den[k], er = Er[k], ei = Ei[k];
                    // W += (g / den) · E
                    float wl_r = Wr[0][o + k] + d * (glr * er - gli * ei), wl_i = Wi[0][o + k] + d * (glr * ei + gli * er);
                    float wr_r = Wr[1][o + k] + d * (grr * er - gri * ei), wr_i = Wi[1][o + k] + d * (grr * ei + gri * er);
                    // P -= rm · g gᴴ / den
                    const float h = p.rm * d;
                    pl = std::max(pl - h * (glr * glr + gli * gli), 0.0f);
                    pr = std::max(pr - h * (grr * grr + gri * gri), 0.0f);
                    cr -= h * (glr * grr + gli * gri); ci -= h * (gli * grr - glr * gri);
                    const bool ul = ml > 0, ur = mr > 0; // 予測も、鳴っている所だけ
                    if (ul) { pl = a2 * pl + qn * (wl_r * wl_r + wl_i * wl_i) + p.qfloor; wl_r *= p.a; wl_i *= p.a; }
                    if (ur) { pr = a2 * pr + qn * (wr_r * wr_r + wr_i * wr_i) + p.qfloor; wr_r *= p.a; wr_i *= p.a; }
                    if (ul && ur) { cr *= a2; ci *= a2; }
                    if (x2x2) { // 半正定値を保つ
                        float lim = 0.999f * pl * pr, c2 = cr * cr + ci * ci;
                        if (c2 > lim) { float sgn = sqrtf(lim / c2); cr *= sgn; ci *= sgn; }
                        Pcr[o + k] = cr; Pci[o + k] = ci;
                    }
                    Wr[0][o + k] = wl_r; Wi[0][o + k] = wl_i; Wr[1][o + k] = wr_r; Wi[1][o + k] = wr_i;
                    Pv[0][o + k] = pl; Pv[1][o + k] = pr;
                }
            }
            // 拘束: 区画の時間応答の後ろ半分を 0 にする（回り込みを消す）。1 回に数区画ずつ
            for (int n = 0; n < int(p.constrain); n++) {
                int c = cons % 2, q = (cons / 2) % P; cons++;
                float *wr = &Wr[c][size_t(q) * K], *wi = &Wi[c][size_t(q) * K];
                fft.inv(wr, wi, tmp2.data());
                memset(tmp2.data() + B, 0, sizeof(float) * B);
                fft.fwd(tmp2.data(), wr, wi);
            }
        }
        suppress(e, yk, out);
    }

    void suppress(const float *e, const float *y, float *out) {
        memmove(ebuf.data(), ebuf.data() + B, sizeof(float) * (N2 - B)); memcpy(ebuf.data() + N2 - B, e, sizeof(float) * B);
        memmove(ybuf.data(), ybuf.data() + B, sizeof(float) * (N2 - B)); memcpy(ybuf.data() + N2 - B, y, sizeof(float) * B);
        vDSP_vmul(ebuf.data(), 1, win.data(), 1, frame.data(), 1, N2); fft2.fwd(frame.data(), E2r.data(), E2i.data());
        vDSP_vmul(ybuf.data(), 1, win.data(), 1, frame.data(), 1, N2); fft2.fwd(frame.data(), Y2r.data(), Y2i.data());
        const float hz = 48000.0f / N2, ge2 = powf(10, p.gecho / 10), gn2 = p.ns > 0 ? powf(10, p.gnoise / 10) : 1.0f;
        // 雑音の底: 平滑したパワーの、約 1.5 秒の窓の最小値
        const int win_blocks = 140; // 0.75 秒
        bool roll = ++ncount >= win_blocks;
        if (roll) ncount = 0;
        for (int k = 0; k < K2; k++) {
            Pe[k] = E2r[k] * E2r[k] + E2i[k] * E2i[k];
            Py[k] = Y2r[k] * Y2r[k] + Y2i[k] * Y2i[k];
        }
        for (int k = 0; k < K2; k++) {
            float pe = Pe[k], py = Py[k];
            Ns[k] = nseeded ? 0.9f * Ns[k] + 0.1f * pe : pe;
            if (!nseeded) { Nmin[k] = Nmin2[k] = Ns[k]; }
            if (roll) { Nmin2[k] = Nmin[k]; Nmin[k] = Ns[k]; } else Nmin[k] = std::min(Nmin[k], Ns[k]);
            noise[k] = p.nbias * std::min(Nmin[k], Nmin2[k]);
            // 漏れ: パワーの時間変動どうしの相関
            float de = pe - Eh[k], dy = py - Yh[k];
            Eh[k] += 0.1f * de; Yh[k] += 0.1f * dy;
            Pey[k] = (1 - p.leakb) * Pey[k] + p.leakb * de * dy;
            Pyy[k] = (1 - p.leakb) * Pyy[k] + p.leakb * dy * dy;
            Pys[k] = std::max(py, p.tail * Pys[k]);
        }
        nseeded = true;
        for (int k = 0; k < K2; k++) {
            // 漏れは周波数方向に 5 本で平均（1 本ずつだと推定が暴れる）
            float a = 0, b = 1e-20f;
            for (int j = std::max(0, k - 2); j <= std::min(K2 - 1, k + 2); j++) { a += Pey[j]; b += Pyy[j]; }
            leak[k] = std::clamp(a / b, p.leakmin, p.leakmax);
            float res = p.over * (leak[k] * Pys[k]);
            float nn = noise[k];
            float dist = res + nn + 1e-16f;
            float postsnr = Pe[k] / dist;
            float prio = p.dd * gprev[k] * gprev[k] * peprev[k] / dist + (1 - p.dd) * std::max(postsnr - 1, 0.0f);
            float g = prio / (1 + prio);
            float gmin = sqrtf((gn2 * nn + ge2 * res + 1e-16f) / dist);
            g = std::max(g, std::min(gmin, 1.0f));
            if (k * hz < p.hp) g = 0;
            G[k] = g;
            gprev[k] = g; peprev[k] = Pe[k];
        }
        for (int k = 0; k < K2; k++) { E2r[k] *= G[k]; E2i[k] *= G[k]; }
        fft2.inv(E2r.data(), E2i.data(), frame.data());
        const float sc = float(B) * 2 / N2; // sqrt-hann² の重なりの和 = N2/(2B)
        for (int i = 0; i < N2; i++) ola[i] += frame[i] * win[i] * sc;
        memcpy(out, ola.data(), sizeof(float) * B);
        memmove(ola.data(), ola.data() + B, sizeof(float) * (N2 - B));
        memset(ola.data() + N2 - B, 0, sizeof(float) * B);
    }
};

} // namespace sc


// ---- C の入口（sc_dsp.h）。リングは収音側と出力側の受け渡し ----
namespace { constexpr int64_t kRing = 16384; } // フレーム。2 のべき（48 kHz で約 341 ms）

struct sc_dsp {
    sc::Aec aec;
    float mic[sc::B], l[sc::B], r[sc::B], out[sc::B]; // 収音側のスレッドだけが触る
    int fill = 0;
    // リング: 書き手は収音側、読み手は出力側。それぞれ自分の位置だけを書き、未読の場所は上書きしない。
    float ring[kRing] = {};
    std::atomic<int64_t> written{0};
    std::atomic<int64_t> read{0}; // 書くのは出力側だけ
    bool primed = false;          // 出力側だけが触る
    explicit sc_dsp(const sc::Params &p) : aec(p) {}
    void push(const float *s, int n) {
        int64_t w = written.load(std::memory_order_relaxed);
        if (w + n - read.load(std::memory_order_acquire) > kRing) return; // 満杯なら新しいフレームを捨てる
        for (int i = 0; i < n; i++) ring[(w + i) & (kRing - 1)] = s[i];
        written.store(w + n, std::memory_order_release);
    }
};

sc_dsp *sc_dsp_create(int sample_rate, int noise_suppression) {
    if (sample_rate != 48000) return nullptr; // 定数（ブロック長・帯域の境目）は 48 kHz で決めてある
    sc::Params p;
    p.ns = noise_suppression ? 1.0f : 0.0f;
    return new (std::nothrow) sc_dsp(p);
}
void sc_dsp_destroy(sc_dsp *dsp) { delete dsp; }
void sc_dsp_capture(sc_dsp *dsp, const float *mic, int mic_channels, const float *ref, int ref_channels, int frames, int bypass) {
    if (!dsp || !mic || mic_channels < 1 || frames < 0) return;
    if (!ref) ref_channels = 0;
    for (int i = 0; i < frames; i++) {
        dsp->mic[dsp->fill] = mic[i * mic_channels];
        dsp->l[dsp->fill] = ref_channels > 0 ? ref[i * ref_channels] : 0;
        dsp->r[dsp->fill] = ref_channels > 1 ? ref[i * ref_channels + 1] : dsp->l[dsp->fill];
        if (++dsp->fill == sc::B) {
            dsp->fill = 0;
            // bypass 中も処理は回す（フィルターを合わせ続け、戻したときにすぐ消えるように）。出すのは未処理のマイク
            dsp->aec.process(dsp->mic, dsp->l, dsp->r, dsp->out);
            dsp->push(bypass ? dsp->mic : dsp->out, sc::B);
        }
    }
}
int sc_dsp_render(sc_dsp *dsp, float *out, int out_channels, int frames) {
    if (!out || out_channels < 1 || frames < 0) return 0;
    int got = 0;
    if (dsp) {
        const int64_t w = dsp->written.load(std::memory_order_acquire);
        const int64_t ms20 = 960;
        // shortcut: 時計のずれは捨てる・無音で吸収する（100 ppm なら数分に 1 回の途切れ）。途切れが聞こえるなら残量に合わせた再標本化に替える
        int64_t r = dsp->read.load(std::memory_order_relaxed);
        if (w - r > 5 * ms20) r = w - ms20;
        if (!dsp->primed && w - r >= ms20) dsp->primed = true;
        if (dsp->primed) {
            got = int(std::min<int64_t>(w - r, frames));
            for (int i = 0; i < got; i++) {
                float v = dsp->ring[(r + i) & (kRing - 1)];
                for (int c = 0; c < out_channels; c++) out[i * out_channels + c] = v;
            }
            r += got;
            if (got < frames) dsp->primed = false;
        }
        dsp->read.store(r, std::memory_order_release);
    }
    for (int i = got * out_channels; i < frames * out_channels; i++) out[i] = 0;
    return got;
}
int sc_dsp_state_size(const sc_dsp *dsp) { return dsp ? int(dsp->aec.stateSize()) : 0; }
int sc_dsp_state_export(const sc_dsp *dsp, void *buf, int size) {
    if (!dsp || !buf || size < int(dsp->aec.stateSize())) return 0;
    return dsp->aec.save((char *)buf) ? int(dsp->aec.stateSize()) : 0;
}
int sc_dsp_state_import(sc_dsp *dsp, const void *buf, int size) {
    return dsp && buf && size > 0 && dsp->aec.load((const char *)buf, size_t(size)) ? 1 : 0;
}

