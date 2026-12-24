#include "session.h"

#include "pairing.h"

#include <nlohmann/json.hpp>

#include <chrono>
#include <memory>
#include <utility>

static uint64_t nowNs() {
    return (uint64_t)std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

Session::Session(std::function<void()> wake, bool allowHardware) : wake_(std::move(wake)), allowHardware_(allowHardware) {
    tailrtc_client_config_t config = {};
    config.user_data = this;
    config.defer_initial_pli = 1;  // 输入通道打开时会发 request-keyframe
    // 回调在收包线程里持锁运行，只拷贝入队，不解码、不等待。
    config.on_disconnected = [](void* p) { self(p).event("!disconnected"); };
    config.on_datachannel_open = [](void* p, const char* label) { self(p).event(std::string("!open ") + label); };
    config.on_datachannel_message = [](void* p, const char* label, const uint8_t* data, size_t size, int binary) {
        if (!binary && size && size < 128 && std::string(label) == "input") self(p).event(std::string((const char*)data, size));
    };
    config.on_video_frame = [](void* p, tailrtc_video_codec_t codec, const uint8_t* data, size_t size, uint32_t timestamp, int key) {
        self(p).onVideo(codec, data, size, timestamp, key != 0);
    };
    try { audio_ = std::make_unique<Audio>(); } catch (const std::exception&) {}  // 没有声音也能看画面
    if (audio_)
        config.on_audio_packet = [](void* p, const uint8_t* data, size_t size, uint16_t sequence, uint32_t timestamp) {
            self(p).audio_->push(data, size, sequence, timestamp);
        };
    if (!(client_ = tailrtc_client_create(&config))) throw ViewerError("无法初始化接收端。");
    decoder_ = std::thread([this] { decodeLoop(); });
}

Session::~Session() {
    {
        std::lock_guard lock(mutex_);
        gate_.stopped = true;
    }
    filled_.notify_all();
    decoder_.join();  // 解码线程会用到 client_，先结束它
    tailrtc_client_destroy(client_);
}

std::string Session::offer(const std::string& codec) {
    std::string sdp(16384, '\0');
    int n = tailrtc_client_create_offer(client_, codec.c_str(), audio_ ? 1 : 0, nullptr, sdp.data(), sdp.size());
    if (n <= 0 || (size_t)n >= sdp.size()) throw ViewerError("无法创建媒体协商请求。");
    sdp.resize((size_t)n);
    return sdp;
}

void Session::apply(const std::string& answer) {
    if (answer.find('\0') != std::string::npos || tailrtc_client_apply_answer(client_, answer.c_str()) != 0)
        throw ViewerError("无法接受主机的媒体协商应答。");
}

void Session::send(const RemoteInput::Bytes& data, bool replaceable) {
    if (!ready_) return;
    const char* channel = replaceable && mouseOpen_ ? "mouse" : "input";
    if (tailrtc_client_send(client_, channel, data.data(), data.size(), 1) != 0 && !replaceable) event("!input-lost");
}

void Session::sendText(const char* text) {
    tailrtc_client_send(client_, "input", (const uint8_t*)text, std::char_traits<char>::length(text), 0);
}

void Session::event(std::string name) {
    {
        std::lock_guard lock(mutex_);
        // 正常情况下每次唤醒都会清空，超出说明界面卡住或主机异常，只保留控制事件。
        if (gate_.stopped || (events_.size() >= 32 && name[0] != '!')) return;
        events_.push_back(std::move(name));
    }
    wake_();
}

void Session::poll() {
    std::deque<std::string> events;
    bool picture;
    {
        std::lock_guard lock(mutex_);
        events.swap(events_);
        picture = gotPicture_;
    }
    for (const std::string& e : events) {
        if (e == "!disconnected") throw RetryableError("连接已断开，请重新连接。");
        if (e == "!input-lost") throw RetryableError("输入通道中断，请重新连接。");
        if (e == "session-replaced" || e == "direction-switched") throw ViewerError("主机已切换会话。");
        if (e == "pairing-revoked") throw RevokedError();
        if (e == "!open mouse") mouseOpen_ = true;
        if (e[0] == '{') {
            const nlohmann::json j = nlohmann::json::parse(e, nullptr, false);
            if (!j.is_object()) continue;
            const auto type = j.find("type"), shape = j.find("cursor"), embedded = j.find("embedded"), id = j.find("id");
            if (type == j.end()) continue;
            if (*type == "cursor-shape" && shape != j.end() && shape->is_string()) cursor_ = shape->get<std::string>();
            if (*type == "window-display" && id != j.end() && id->is_string()) windowDisplay_ = id->get<std::string>();
            if (*type == "cursor-embedded" && embedded != j.end() && embedded->is_boolean()) embedded_ = embedded->get<bool>();
        }
        if (e == "!open input") {
            inputOpen_ = true;
            if (!picture) sendText("request-keyframe");
        }
    }
    if (!ready_ && inputOpen_ && picture) {
        sendText("video-ready");
        ready_ = true;
    }
}

Picture Session::takePicture() {
    std::lock_guard lock(mutex_);
    return std::exchange(latest_, nullptr);
}

bool Session::hardware() {
    std::lock_guard lock(mutex_);
    return hardware_;
}

tailrtc_client_stats_t Session::stats() {
    tailrtc_client_stats_t s = {};
    tailrtc_client_get_stats(client_, &s);
    return s;
}

void Session::requestKeyframe() {
    {
        std::lock_guard lock(mutex_);
        if (!gate_.reserveKeyframe(nowNs())) return;
    }
    tailrtc_client_request_keyframe(client_);
}

void Session::onVideo(tailrtc_video_codec_t codec, const uint8_t* data, size_t size, uint32_t timestamp, bool key) {
    {
        std::lock_guard lock(mutex_);
        const bool known = data && (codec == TAILRTC_CODEC_H264 || codec == TAILRTC_CODEC_H265);
        if (gate_.admit(key, known ? size : 0, nowNs())) {
            if (Packet packet = makePacket(data, size, timestamp)) {
                units_.push_back({std::move(packet), codec == TAILRTC_CODEC_H265 ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264, size});
                filled_.notify_one();
                return;
            }
            gate_.complete(size);
            gate_.lostReference = true;
        }
    }
    requestKeyframe();
}

void Session::decodeLoop() {
    std::unique_ptr<Decoder> decoder;
    AVCodecID current = AV_CODEC_ID_NONE;
    bool hardware = allowHardware_, waitKey = true;
    for (;;) {
        Unit unit;
        {
            std::unique_lock lock(mutex_);
            filled_.wait(lock, [&] { return gate_.stopped || !units_.empty(); });
            if (gate_.stopped) return;
            unit = std::move(units_.front());
            units_.pop_front();
        }
        const bool key = [&] {
            // 收包层在丢失后保证从关键帧重新交付，这里只在解码出错后需要自己判断。
            if (!waitKey) return true;
            const uint8_t* p = unit.packet->data;
            for (size_t i = 0; i + 4 < unit.size && i < 4096; ++i) {
                if (p[i] || p[i + 1] || p[i + 2] != 1) continue;
                const int type = unit.codec == AV_CODEC_ID_HEVC ? (p[i + 3] >> 1) & 63 : p[i + 3] & 31;
                if (unit.codec == AV_CODEC_ID_HEVC ? type >= 16 && type <= 21 : type == 5) return true;
            }
            return false;
        }();
        Picture picture;
        bool failed = !key;
        if (key) {
            try {
                if (!decoder || unit.codec != current) {
                    decoder = std::make_unique<Decoder>(unit.codec, hardware);
                    current = unit.codec;
                }
                picture = decoder->decode(*unit.packet);
                waitKey = false;
            } catch (const std::exception&) {
                // 硬件解码出错就改用软件，从下一个关键帧开始。
                if (decoder && decoder->hardware()) hardware = false;
                decoder.reset();
                waitKey = failed = true;
            }
        }
        bool fresh = false;
        {
            std::lock_guard lock(mutex_);
            gate_.complete(unit.size);
            if (picture && !gate_.stopped) {
                fresh = !latest_;  // 上一张还没取走就直接替换，不重复唤醒
                latest_ = std::move(picture);
                gotPicture_ = true;
                hardware_ = decoder->hardware();
            }
        }
        if (failed) requestKeyframe();
        if (fresh) wake_();
    }
}
