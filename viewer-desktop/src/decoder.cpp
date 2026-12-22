#include "decoder.h"

#include <algorithm>
#include <cstring>
#include <stdexcept>
#include <thread>

extern "C" {
#include <libavutil/pixdesc.h>
}

namespace {
#ifdef _WIN32
constexpr AVHWDeviceType kDevice = AV_HWDEVICE_TYPE_D3D11VA;
constexpr AVPixelFormat kHardware = AV_PIX_FMT_D3D11;
#else
constexpr AVHWDeviceType kDevice = AV_HWDEVICE_TYPE_VAAPI;
constexpr AVPixelFormat kHardware = AV_PIX_FMT_VAAPI;
#endif

Picture makePicture() {
    AVFrame* f = av_frame_alloc();
    if (!f) throw std::bad_alloc();
    return Picture(f, [](AVFrame* p) { av_frame_free(&p); });
}
}  // namespace

Packet makePacket(const uint8_t* data, size_t size, uint32_t timestamp) {
    AVPacket* p = av_packet_alloc();
    if (!p || av_new_packet(p, (int)size) < 0) {
        av_packet_free(&p);
        return nullptr;
    }
    std::memcpy(p->data, data, size);
    p->pts = p->dts = timestamp;
    return Packet(p, [](AVPacket* q) { av_packet_free(&q); });
}

AVPixelFormat Decoder::pickFormat(AVCodecContext* context, const AVPixelFormat* formats) {
    if (context->hw_device_ctx)
        for (const AVPixelFormat* f = formats; *f != AV_PIX_FMT_NONE; ++f)
            if (*f == kHardware) return *f;
    // 硬件初始化失败时 FFmpeg 会去掉该格式再问一次，这里就落到软件格式。
    for (const AVPixelFormat* f = formats; *f != AV_PIX_FMT_NONE; ++f) {
        const AVPixFmtDescriptor* d = av_pix_fmt_desc_get(*f);
        if (d && !(d->flags & AV_PIX_FMT_FLAG_HWACCEL)) return *f;
    }
    return AV_PIX_FMT_NONE;
}

Decoder::Decoder(AVCodecID id, bool allowHardware) {
    const AVCodec* codec = avcodec_find_decoder(id);
    if (!codec || !(context_ = avcodec_alloc_context3(codec))) throw std::runtime_error("系统缺少所需的视频解码器");
    if (allowHardware && av_hwdevice_ctx_create(&device_, kDevice, nullptr, nullptr, 0) >= 0)
        context_->hw_device_ctx = av_buffer_ref(device_);
    context_->get_format = pickFormat;
    context_->flags |= AV_CODEC_FLAG_LOW_DELAY;
    // 帧级多线程会多攒几帧，只用片级。
    context_->thread_type = FF_THREAD_SLICE;
    context_->thread_count = std::clamp((int)std::thread::hardware_concurrency(), 1, 8);
    if (avcodec_open2(context_, codec, nullptr) < 0) {
        avcodec_free_context(&context_);
        av_buffer_unref(&device_);
        throw std::runtime_error("无法启动视频解码器");
    }
}

Decoder::~Decoder() {
    avcodec_free_context(&context_);
    av_buffer_unref(&device_);
}

Picture Decoder::decode(const AVPacket& packet) {
    if (avcodec_send_packet(context_, &packet) < 0) throw std::runtime_error("解码失败");
    Picture latest;
    for (;;) {
        Picture f = makePicture();
        int rc = avcodec_receive_frame(context_, f.get());
        if (rc == AVERROR(EAGAIN)) break;
        if (rc < 0 || f->decode_error_flags || (f->flags & AV_FRAME_FLAG_CORRUPT)) throw std::runtime_error("解码失败");
        latest = std::move(f);
    }
    if (!latest || latest->format != kHardware) {
        if (latest) usedHardware_ = false;
        return latest;
    }
    // ponytail: 先拷回内存再上传。4K 高帧率时开销明显，之后改为直接共享显存纹理。
    Picture copy = makePicture();
    if (av_hwframe_transfer_data(copy.get(), latest.get(), 0) < 0 || av_frame_copy_props(copy.get(), latest.get()) < 0)
        throw std::runtime_error("无法读取解码画面");
    usedHardware_ = true;
    return copy;
}
