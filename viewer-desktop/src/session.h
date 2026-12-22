#pragma once
#include "audio.h"
#include "decoder.h"
#include "gate.h"
#include "input.h"
#include "tailrtc_client.h"

#include <condition_variable>
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <utility>

// 一次收流。除回调外都在同一个线程（界面线程）使用。
class Session {
public:
    // wake 可能在任意线程调用，用来提醒界面线程调用 poll()。
    explicit Session(std::function<void()> wake, bool allowHardware = true);
    ~Session();
    Session(const Session&) = delete;

    std::string offer(const std::string& codec);
    void apply(const std::string& answer);
    void send(const RemoteInput::Bytes& data, bool replaceable);

    // 处理事件。连接失败时抛 ViewerError。
    void poll();
    // 取走最新画面，没有新画面时为空。
    Picture takePicture();
    // 下一段声音，规则同 Audio::pull。只由一个线程调用。
    std::vector<float> pullAudio(bool queuedPCM) { return audio_ ? audio_->pull(queuedPCM) : std::vector<float>(); }
    bool hasAudio() const { return audio_ != nullptr; }
    bool ready() const { return ready_; }
    bool hardware();
    // 主机上刚点开的窗口只在另一块屏幕时，取走那块屏幕的标识，否则为空。
    std::string takeWindowDisplay() { return std::exchange(windowDisplay_, {}); }
    // 主机光标的形状（CSS 名称），“none” 表示主机已画进画面或隐藏了光标。
    std::string cursor() const { return embedded_ ? "none" : cursor_; }
    tailrtc_client_stats_t stats();

private:
    struct Unit {
        Packet packet;
        AVCodecID codec;
        size_t size;
    };
    static Session& self(void* p) { return *static_cast<Session*>(p); }
    void onVideo(tailrtc_video_codec_t codec, const uint8_t* data, size_t size, uint32_t timestamp, bool key);
    void event(std::string name);
    void requestKeyframe();
    void decodeLoop();
    void sendText(const char* text);

    const std::function<void()> wake_;
    const bool allowHardware_;
    tailrtc_client_t* client_ = nullptr;
    std::unique_ptr<Audio> audio_;

    std::mutex mutex_;  // 保护以下成员
    std::condition_variable filled_;
    Gate gate_;
    std::deque<Unit> units_;
    std::deque<std::string> events_;
    Picture latest_;
    bool gotPicture_ = false, hardware_ = false;

    bool inputOpen_ = false, mouseOpen_ = false, ready_ = false, embedded_ = false;
    std::string cursor_ = "default", windowDisplay_;
    std::thread decoder_;
};
