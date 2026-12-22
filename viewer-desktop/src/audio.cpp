#include "audio.h"

#include <algorithm>
#include <cmath>
#include <stdexcept>
#include <utility>

#include "decoder.h"

void AudioJitter::push(Packet packet) {
    const uint16_t seq = packet.sequence;
    if (packets_.count(seq)) return;
    const uint16_t next = expected_.value_or(seq);
    const int delta = diff(seq, next);
    if (delta > kCapacity * 4 || delta < -1024) {
        // 单独一个离得很远的包不能打断正常的流，连续三个才认为重新开始。
        if (!candidates_.empty() && seq != (uint16_t)(candidates_.back().sequence + 1)) candidates_.clear();
        candidates_.push_back(std::move(packet));
        if (candidates_.size() < 3) return;
        packets_.clear();
        expected_ = candidates_.front().sequence;
        for (Packet& p : candidates_) packets_.emplace(p.sequence, std::move(p));
        candidates_.clear();
        if (delta < 0 || delta > 1024) {
            lastTimestamp_.reset();
            concealed_ = 0;
            restarted_ = true;
        }
        return;
    }
    if (delta < 0) {
        if (!starting_ || -delta >= kCapacity) return;
        expected_ = seq;
    } else if (!expected_) {
        expected_ = seq;
    }
    candidates_.clear();
    packets_.emplace(seq, std::move(packet));
    if (delta >= kCapacity || packets_.size() > (size_t)kCapacity) {
        // 只留最新的一段，突发到达不能变成同样长的延迟。
        uint16_t newest = seq;
        for (const auto& [s, p] : packets_)
            if (diff(s, next) > diff(newest, next)) newest = s;
        uint16_t oldest = newest;
        for (auto it = packets_.begin(); it != packets_.end();) {
            if (diff(newest, it->first) >= kCapacity) { it = packets_.erase(it); continue; }
            if (diff(newest, it->first) > diff(newest, oldest)) oldest = it->first;
            ++it;
        }
        expected_ = oldest;
    }
}

AudioJitter::Output AudioJitter::pop(bool queuedPCM) {
    if (!expected_ || packets_.empty() || (starting_ && packets_.size() < 2)) return {};
    uint16_t seq = *expected_;
    starting_ = false;
    if (!packets_.count(seq)) {
        // 后一个包可能只是先到了。还有没播完的声音时再等一次。
        if (queuedPCM && concealed_ == 0 && packets_.size() == 1 && packets_.count((uint16_t)(seq + 1))) return {};
        if (concealed_ < 4) {
            expected_ = (uint16_t)(seq + 1);
            ++concealed_;
            return {Kind::Silence};
        }
        seq = std::min_element(packets_.begin(), packets_.end(), [&](const auto& a, const auto& b) {
                  return diff(a.first, *expected_) < diff(b.first, *expected_);
              })->first;
    }
    Output out{Kind::Packet, std::move(packets_.extract(seq).mapped())};
    expected_ = (uint16_t)(seq + 1);
    const int64_t covered = (int64_t)(1 + concealed_) * kSamples;
    const int64_t elapsed = lastTimestamp_ ? (int32_t)(out.packet.timestamp - *lastTimestamp_) : covered;
    out.discontinuity = std::exchange(restarted_, false) || elapsed != covered;
    out.skippedSamples = std::max<int64_t>(0, elapsed - covered);
    lastTimestamp_ = out.packet.timestamp;
    concealed_ = 0;
    return out;
}

Audio::Audio() {
    const AVCodec* codec = avcodec_find_decoder_by_name("opus");  // FFmpeg 自带的，不用 libopus
    if (!codec || !(context_ = avcodec_alloc_context3(codec))) throw std::runtime_error("缺少 Opus 解码器");
    context_->sample_rate = 48000;
    av_channel_layout_default(&context_->ch_layout, 2);
    if (avcodec_open2(context_, codec, nullptr) < 0) {
        avcodec_free_context(&context_);
        throw std::runtime_error("无法启动 Opus 解码器");
    }
}

Audio::~Audio() { avcodec_free_context(&context_); }

void Audio::push(const uint8_t* data, size_t size, uint16_t sequence, uint32_t timestamp) {
    if (!data || size < 1 || size > 1275) return;
    std::lock_guard lock(mutex_);
    jitter_.push({sequence, timestamp, std::string((const char*)data, size)});
}

std::vector<float> Audio::pull(bool queuedPCM) {
    AudioJitter::Output next;
    {
        std::lock_guard lock(mutex_);
        next = jitter_.pop(queuedPCM);
    }
    if (next.kind == AudioJitter::Kind::Buffering) return {};
    std::vector<float> pcm;
    if (next.kind == AudioJitter::Kind::Packet) {
        if (next.discontinuity) avcodec_flush_buffers(context_);
        pcm = decode(next.packet.payload);
        if (pcm.empty()) avcodec_flush_buffers(context_);
    }
    if (pcm.empty()) pcm.resize(AudioJitter::kSamples * 2);
    return pcm;
}

std::vector<float> Audio::decode(const std::string& payload) {
    const Packet packet = makePacket((const uint8_t*)payload.data(), payload.size(), 0);
    AVFrame* raw = av_frame_alloc();
    const Picture frame(raw, [](AVFrame* f) { av_frame_free(&f); });
    std::vector<float> pcm;
    if (!packet || !frame || avcodec_send_packet(context_, packet.get()) < 0) return pcm;
    while (avcodec_receive_frame(context_, raw) >= 0) {
        if (raw->format != AV_SAMPLE_FMT_FLTP || raw->ch_layout.nb_channels != 2 || raw->sample_rate != 48000) return {};
        const float* left = (const float*)raw->extended_data[0];
        const float* right = (const float*)raw->extended_data[1];
        for (int i = 0; i < raw->nb_samples; ++i) {
            if (!std::isfinite(left[i]) || !std::isfinite(right[i])) return {};
            pcm.push_back(left[i]);
            pcm.push_back(right[i]);
        }
    }
    return pcm;
}
