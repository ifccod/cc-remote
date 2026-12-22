#pragma once
#include <cstdint>
#include <deque>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

struct AVCodecContext;

// Opus 48 kHz、每包 20 ms 的排队规则，与 viewer-macos/TailRTC/AudioJitter.swift 一致。
class AudioJitter {
public:
    struct Packet {
        uint16_t sequence;
        uint32_t timestamp;
        std::string payload;
    };
    enum class Kind { Packet, Silence, Buffering };
    struct Output {
        Kind kind = Kind::Buffering;
        Packet packet{};
        bool discontinuity = false;
        int64_t skippedSamples = 0;
    };

    static constexpr int kSamples = 960, kCapacity = 8;

    void push(Packet packet);
    Output pop(bool queuedPCM = false);
    size_t count() const { return packets_.size(); }

private:
    static int diff(uint16_t a, uint16_t b) { return (int16_t)(uint16_t)(a - b); }

    std::map<uint16_t, Packet> packets_;
    std::vector<Packet> candidates_;
    std::optional<uint16_t> expected_;
    std::optional<uint32_t> lastTimestamp_;
    int concealed_ = 0;
    bool starting_ = true, restarted_ = false;
};

// 收包线程放入，声音设备按实际播放进度来取，中间没有定时器。
class Audio {
public:
    Audio();  // 系统没有 Opus 解码器时抛 std::runtime_error
    ~Audio();
    Audio(const Audio&) = delete;

    void push(const uint8_t* data, size_t size, uint16_t sequence, uint32_t timestamp);
    // 下一段 48 kHz 双声道交错浮点数据，暂时没有时为空。queuedPCM 表示设备里还有没播完的。
    std::vector<float> pull(bool queuedPCM);

private:
    std::vector<float> decode(const std::string& payload);

    std::mutex mutex_;  // 保护 jitter_
    AudioJitter jitter_;
    AVCodecContext* context_ = nullptr;  // 只在取数据的线程使用
};
