#pragma once
#include <memory>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
}

using Picture = std::shared_ptr<AVFrame>;
using Packet = std::shared_ptr<AVPacket>;

Packet makePacket(const uint8_t* data, size_t size, uint32_t timestamp);

// H.264/H.265 解码。优先硬件，不可用时用软件。输出总在内存里，格式为 NV12 或 I420。
class Decoder {
public:
    explicit Decoder(AVCodecID codec, bool allowHardware = true);
    ~Decoder();
    Decoder(const Decoder&) = delete;

    // 返回这次输入得到的最新画面，可能为空。失败时抛 std::runtime_error，之后应等关键帧。
    Picture decode(const AVPacket& packet);
    bool hardware() const { return usedHardware_; }

private:
    static AVPixelFormat pickFormat(AVCodecContext* context, const AVPixelFormat* formats);

    AVCodecContext* context_ = nullptr;
    AVBufferRef* device_ = nullptr;
    bool usedHardware_ = false;
};
