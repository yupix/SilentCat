// エコー除去（WebRTC AEC3）とノイズ抑制の C の境界。音声は 1 チャンネルの Float32。
#pragma once
#ifdef __cplusplus
extern "C" {
#endif

typedef struct sc_dsp sc_dsp;

// sample_rate: 収音側のレート（16000・32000・48000）。noise_suppression: 0 = 無効、1 = low。失敗で NULL。
sc_dsp *sc_dsp_create(int sample_rate, int noise_suppression);
void sc_dsp_destroy(sc_dsp *dsp);
// 収音側のスレッド。mic と ref はインターリーブ（mic は ch0 を使い、ref は先頭の 2 チャンネルを左右として使う。1 チャンネルなら左右同じ）。
// 10 ms たまるごとに処理してリングに積む。bypass が真なら処理せずに積む。
void sc_dsp_capture(sc_dsp *dsp, const float *mic, int mic_channels, const float *ref, int ref_channels,
                    int frames, int bypass);
// 出力側のスレッド。out（インターリーブ、全チャンネル同じ値）を frames 分うめる。
// リングから取れたフレーム数を返し、残りは 0。
int sc_dsp_render(sc_dsp *dsp, float *out, int out_channels, int frames);

// UI スレッドが書き、IO スレッドが読む 1 つの値（bypass）の受け渡し。ロックしない。
static inline void sc_flag_store(int *flag, int value) { __atomic_store_n(flag, value, __ATOMIC_RELAXED); }
static inline int sc_flag_load(const int *flag) { return __atomic_load_n(flag, __ATOMIC_RELAXED); }

#ifdef __cplusplus
}
#endif
