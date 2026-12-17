#include "sc_apm.h"

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <memory>
#include <optional>
#include <vector>

#include "api/audio/echo_canceller3_config.h"
#include "modules/audio_processing/aec3/echo_canceller3.h"
#include "modules/audio_processing/include/audio_processing.h"

namespace {

// AEC3 の調整値はここだけ。既定のままだと、音楽が声より大きいダブルトークで声が 16 dB 痩せる。
webrtc::EchoCanceller3Config TunedConfig() {
    typedef webrtc::EchoCanceller3Config::Suppressor::MaskingThresholds Mask;
    webrtc::EchoCanceller3Config c;
    c.filter.refined.length_blocks = 30;
    c.filter.coarse.length_blocks = 30;
    c.suppressor.normal_tuning.mask_lf = Mask(2.4f, 3.2f, 0.3f);
    c.suppressor.normal_tuning.mask_hf = Mask(0.56f, 0.8f, 0.3f);
    c.suppressor.nearend_tuning.mask_lf = Mask(8.72f, 8.8f, 0.3f);
    c.suppressor.nearend_tuning.mask_hf = Mask(0.8f, 2.4f, 0.3f);
    auto &d = c.suppressor.dominant_nearend_detection;
    d.enr_threshold = 1.0f;
    d.snr_threshold = 10.0f;
    d.trigger_threshold = 4;
    d.hold_duration = 100;
    return c;
}

struct TunedAec3 : webrtc::EchoControlFactory {
    std::unique_ptr<webrtc::EchoControl> Create(int rate, int render_channels, int capture_channels) override {
        return std::make_unique<webrtc::EchoCanceller3>(TunedConfig(), std::nullopt, rate, render_channels,
                                                        capture_channels);
    }
};

constexpr int64_t kRing = 16384; // フレーム。2 のべき（48 kHz で約 341 ms）

} // namespace

struct sc_dsp {
    rtc::scoped_refptr<webrtc::AudioProcessing> apm;
    int frame = 0;               // 10 ms のフレーム数
    std::vector<float> mic, ref; // 収音側のスレッドだけが触る
    int fill = 0;

    // リング: 書き手は収音側、読み手は出力側。それぞれ自分の位置だけを書き、未読の場所は上書きしない。
    float ring[kRing] = {};
    std::atomic<int64_t> written{0};
    std::atomic<int64_t> read{0}; // 書くのは出力側だけ
    bool primed = false;          // 出力側だけが触る

    void push(const float *s, int n) {
        int64_t w = written.load(std::memory_order_relaxed);
        // 出力側が止まっていて満杯なら、新しいフレームを捨てる（読んでいる最中の場所へ書かない）
        if (w + n - read.load(std::memory_order_acquire) > kRing) return;
        for (int i = 0; i < n; i++) ring[(w + i) & (kRing - 1)] = s[i];
        written.store(w + n, std::memory_order_release);
    }
    void process(bool bypass) {
        if (!bypass) {
            webrtc::StreamConfig cfg(frame * 100, 1);
            float *r = ref.data(), *m = mic.data();
            bool ok = apm->ProcessReverseStream(&r, cfg, cfg, &r) == 0;
            apm->set_stream_delay_ms(0);
            ok = apm->ProcessStream(&m, cfg, cfg, &m) == 0 && ok;
            if (!ok) std::fill(mic.begin(), mic.end(), 0.0f); // 失敗したフレームは無音（未処理の音を流さない）
        }
        push(mic.data(), frame);
    }
};

sc_dsp *sc_dsp_create(int sample_rate, int noise_suppression) {
    if (sample_rate != 16000 && sample_rate != 32000 && sample_rate != 48000) return nullptr;
    auto dsp = std::make_unique<sc_dsp>();
    dsp->frame = sample_rate / 100;
    dsp->mic.assign(dsp->frame, 0);
    dsp->ref.assign(dsp->frame, 0);

    webrtc::AudioProcessingBuilder builder;
    builder.SetEchoControlFactory(std::make_unique<TunedAec3>());
    dsp->apm = builder.Create();
    if (!dsp->apm) return nullptr;
    webrtc::AudioProcessing::Config c;
    c.echo_canceller.enabled = true;
    c.echo_canceller.mobile_mode = false;
    c.high_pass_filter.enabled = true;
    c.noise_suppression.enabled = noise_suppression != 0;
    c.noise_suppression.level = webrtc::AudioProcessing::Config::NoiseSuppression::kLow;
    c.gain_controller1.enabled = false;
    c.gain_controller2.enabled = false;
    dsp->apm->ApplyConfig(c);
    return dsp.release();
}

void sc_dsp_destroy(sc_dsp *dsp) { delete dsp; }

void sc_dsp_capture(sc_dsp *dsp, const float *mic, int mic_channels, const float *ref, int ref_channels,
                    int frames, int bypass) {
    if (!dsp || !mic || mic_channels < 1 || frames < 0) return;
    if (!ref) ref_channels = 0;
    for (int i = 0; i < frames; i++) {
        float r = 0;
        for (int c = 0; c < ref_channels; c++) r += ref[i * ref_channels + c];
        dsp->mic[dsp->fill] = mic[i * mic_channels];
        dsp->ref[dsp->fill] = ref_channels > 0 ? r / ref_channels : 0;
        if (++dsp->fill == dsp->frame) {
            dsp->fill = 0;
            dsp->process(bypass != 0);
        }
    }
}

int sc_dsp_render(sc_dsp *dsp, float *out, int out_channels, int frames) {
    if (!out || out_channels < 1 || frames < 0) return 0;
    int got = 0;
    if (dsp) {
        const int64_t w = dsp->written.load(std::memory_order_acquire);
        const int64_t ms20 = dsp->frame * 2;
        // shortcut: 時計のずれは捨てる・無音で吸収する（100 ppm なら数分に 1 回の途切れ）。途切れが聞こえるなら残量に合わせた再標本化に替える
        int64_t r = dsp->read.load(std::memory_order_relaxed);
        if (w - r > 5 * ms20) r = w - ms20; // 100 ms を超えてたまったら、最新の 20 ms だけ残す
        // 空になったあとは 20 ms たまるまで待つ（収音側の届く間隔のゆらぎで、毎回途切れないように）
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
        dsp->read.store(r, std::memory_order_release); // 読み終えた場所だけを書き手に明け渡す
    }
    for (int i = got * out_channels; i < frames * out_channels; i++) out[i] = 0;
    return got;
}
