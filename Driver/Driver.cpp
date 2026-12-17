// SilentCat のドライバー: 隠した出力デバイス「SilentCat Bridge」に書かれた音を、
// 入力デバイス「SilentCat Microphone」に出すだけ。処理はアプリの側で行う。
#include "Loop.h"
#include <CoreAudio/AudioServerPlugIn.h>
#include <aspl/Driver.hpp>

namespace {
constexpr UInt32 kRate = 48000, kChannels = 1;

struct Handler : aspl::ControlRequestHandler, aspl::IORequestHandler {
    Loop loop;
    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream> &, Float64, Float64, const void *bytes,
                            UInt32 bytesCount) override {
        loop.write(static_cast<const float *>(bytes), bytesCount / sizeof(float) / kChannels);
    }
    void OnReadClientInput(const std::shared_ptr<aspl::Client> &, const std::shared_ptr<aspl::Stream> &, Float64,
                           Float64 timestamp, void *bytes, UInt32 bytesCount) override {
        loop.read(static_cast<SInt64>(timestamp), static_cast<float *>(bytes),
                  bytesCount / sizeof(float) / kChannels);
    }
};

std::shared_ptr<aspl::Device> makeDevice(const std::shared_ptr<aspl::Context> &context, const char *name,
                                         const char *uid, aspl::Direction direction,
                                         const std::shared_ptr<Handler> &handler, bool hidden) {
    aspl::DeviceParameters dp;
    dp.Name = name;
    dp.DeviceUID = uid;
    dp.ModelUID = "app.silentcat.driver";
    dp.Manufacturer = "SilentCat";
    dp.SampleRate = kRate;
    dp.ChannelCount = kChannels;
    dp.EnableMixing = true;
    dp.CanBeDefault = !hidden;
    dp.CanBeDefaultForSystemSounds = false;
    auto device = std::make_shared<aspl::Device>(context, dp);

    aspl::StreamParameters sp;
    sp.Direction = direction;
    sp.Format.mSampleRate = kRate;
    sp.Format.mFormatID = kAudioFormatLinearPCM;
    sp.Format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    sp.Format.mBitsPerChannel = 32;
    sp.Format.mChannelsPerFrame = kChannels;
    sp.Format.mBytesPerFrame = 4 * kChannels;
    sp.Format.mFramesPerPacket = 1;
    sp.Format.mBytesPerPacket = 4 * kChannels;
    device->AddStreamAsync(sp); // 音量・消音のコントロールは付けない

    device->SetControlHandler(handler);
    device->SetIOHandler(handler);
    if (hidden) device->SetIsHidden(true);
    return device;
}

std::shared_ptr<aspl::Driver> makeDriver() {
    // 既定の Tracer は Release でも全呼び出しを syslog に書く。何も書かないものに替える
    auto context = std::make_shared<aspl::Context>(std::make_shared<aspl::Tracer>(aspl::Tracer::Mode::Noop));
    auto handler = std::make_shared<Handler>();
    auto plugin = std::make_shared<aspl::Plugin>(context);
    plugin->AddDevice(makeDevice(context, "SilentCat Bridge", "app.silentcat.bridge", aspl::Direction::Output,
                                 handler, true));
    plugin->AddDevice(makeDevice(context, "SilentCat Microphone", "app.silentcat.mic", aspl::Direction::Input,
                                 handler, false));
    return std::make_shared<aspl::Driver>(context, plugin);
}
} // namespace

extern "C" void *SilentCatDriverEntry(CFAllocatorRef, CFUUIDRef typeUUID) {
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) return nullptr;
    static std::shared_ptr<aspl::Driver> driver = makeDriver();
    return driver->GetReference();
}
