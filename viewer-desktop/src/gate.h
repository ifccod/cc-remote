#pragma once
#include <cstddef>
#include <cstdint>
#include <optional>

// 解码排队规则，照 viewer-macos/TailRTC/NativeTransport.swift 的 Gate。时间单位为纳秒。
// 调用方负责加锁。
class Gate {
public:
    static constexpr size_t kUnitLimit = 8 * 1024 * 1024;
    static constexpr uint64_t kMs = 1'000'000;

    bool stopped = false;
    bool lostReference = false;

    bool admit(bool key, size_t size, uint64_t now) {
        if (stopped) return false;
        // 首次启动解码器要几十到一百多毫秒，期间多收一些，免得丢参考帧。
        // 之后只在队列已空、组帧中断过时再开一次窗口，积压时不开。
        if (!lastArrival_) burstStart_ = now;
        else if (!starting_ && count_ == 0 && now - *lastArrival_ >= 40 * kMs) burstStart_ = now;
        lastArrival_ = now;
        const uint64_t window = (starting_ ? 400 : 40) * kMs;
        const bool burst = burstStart_ && now - *burstStart_ < window;
        const bool room = burst && count_ < (starting_ ? 48 : 12) && size <= kUnitLimit - bytes_;
        if (size < 1 || size > kUnitLimit || !(count_ < 4 || room) || !(key || !lostReference)) {
            lostReference = true;
            return false;
        }
        ++count_;
        bytes_ += size;
        lostReference = false;
        return true;
    }

    void complete(size_t size) {
        --count_;
        bytes_ -= size;
        if (starting_ && count_ < 4) {
            starting_ = false;
            burstStart_.reset();
        }
    }

    // 关键帧请求最多 200 ms 一次。
    bool reserveKeyframe(uint64_t now) {
        if (stopped || (lastRequest_ && now - *lastRequest_ < 200 * kMs)) return false;
        lastRequest_ = now;
        return true;
    }

private:
    int count_ = 0;
    size_t bytes_ = 0;
    bool starting_ = true;
    std::optional<uint64_t> lastArrival_, burstStart_, lastRequest_;
};
