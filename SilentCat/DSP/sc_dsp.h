// エコー除去・残留エコー抑圧・ノイズ抑制の C の境界。音声は 1 チャンネルの Float32、48 kHz。
#pragma once
#ifdef __cplusplus
extern "C" {
#endif

typedef struct sc_dsp sc_dsp;

// sample_rate: 48000 だけ。noise_suppression: 0 = 無効、1 = 弱め（最大 8 dB）。失敗で NULL。
sc_dsp *sc_dsp_create(int sample_rate, int noise_suppression);
void sc_dsp_destroy(sc_dsp *dsp);
// 収音側のスレッド。mic と ref はインターリーブ（mic は ch0 を使い、ref は先頭の 2 チャンネルを左右として使う。1 チャンネルなら左右同じ）。
// 256 フレームたまるごとに処理してリングに積む（処理の遅れは 16 ms）。
// bypass が真なら未処理のマイクを積む。その間も処理は回して、フィルターを合わせ続ける。
void sc_dsp_capture(sc_dsp *dsp, const float *mic, int mic_channels, const float *ref, int ref_channels,
                    int frames, int bypass);
// 出力側のスレッド。out（インターリーブ、全チャンネル同じ値）を frames 分うめる。
// リングから取れたフレーム数を返し、残りは 0。
int sc_dsp_render(sc_dsp *dsp, float *out, int out_channels, int frames);

// 覚えたフィルター（スピーカーからマイクまでの伝わり方の係数。音は入っていない）。
// 収音側が止まっている間（作った直後・壊す直前）にだけ呼ぶ。
int sc_dsp_state_size(const sc_dsp *dsp); // バイト数
// 書いたバイト数。buf が足りないとき、学習が足りない・発散した直後で保存する価値が無いときは 0
int sc_dsp_state_export(const sc_dsp *dsp, void *buf, int size);
// 1 = 使った。0 = 版・大きさが合わない、中身が有限でない（何も変えない）
int sc_dsp_state_import(sc_dsp *dsp, const void *buf, int size);

// UI スレッドが書き、IO スレッドが読む 1 つの値（bypass）の受け渡し。ロックしない。
static inline void sc_flag_store(int *flag, int value) { __atomic_store_n(flag, value, __ATOMIC_RELAXED); }
static inline int sc_flag_load(const int *flag) { return __atomic_load_n(flag, __ATOMIC_RELAXED); }

#ifdef __cplusplus
}
#endif
