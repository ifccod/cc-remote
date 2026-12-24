// 模拟主机的媒体端：从标准输入读 offer，写出 answer，然后循环发送图案和声音（左 1000 Hz、右 1500 Hz）。
// 用法：media_host <H264|H265> <Annex B 文件>。收到的数据通道消息以 “M 十六进制” 输出；标准输入收到 Q 或关闭时主动断开。
extern "C" {
#include "tailrtc.h"
#include "TailOpus.h"
}
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

static std::mutex outputMutex;
static std::atomic<bool> connected{false}, restart{false}, quit{false}, shape{false};

static void line(const std::string& s) {
    std::lock_guard lock(outputMutex);
    std::fwrite(s.data(), 1, s.size(), stdout);
    std::fflush(stdout);
}

int main(int argc, char** argv) {
    if (argc != 3) return 2;
#ifdef _WIN32
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
#endif
    const bool h265 = std::string(argv[1]) == "H265";
    std::ifstream file(argv[2], std::ios::binary);
    const std::string stream((std::istreambuf_iterator<char>(file)), {});
    // 每帧以 AUD 开头。
    const std::string aud = h265 ? std::string("\0\0\0\1\x46", 5) : std::string("\0\0\0\1\x09", 5);
    std::vector<std::string> frames;
    for (size_t at = stream.find(aud); at != std::string::npos;) {
        size_t next = stream.find(aud, at + 1);
        frames.push_back(stream.substr(at, next == std::string::npos ? next : next - at));
        at = next;
    }
    if (frames.size() != 30) return 3;

    tailrtc_config_t config = {};
    config.on_connected = [](void*) { connected = true; };
    config.on_request_keyframe = [](void*) { restart = true; };
    config.on_datachannel_message = [](void*, const uint8_t* data, size_t size) {
        std::string s = "M ";
        for (size_t i = 0; i < size; ++i) { s += "0123456789abcdef"[data[i] >> 4]; s += "0123456789abcdef"[data[i] & 15]; }
        if (std::string((const char*)data, size) == "request-keyframe") restart = true;
        if (std::string((const char*)data, size) == "video-ready") shape = true;
        line(s + "\n");
    };
    tailrtc_t* host = tailrtc_create(&config);
    unsigned char n[2];
    if (!host || std::fread(n, 1, 2, stdin) != 2) return 4;
    std::string offer((size_t)n[0] * 256 + n[1], '\0'), answer(16384, '\0');
    if (std::fread(offer.data(), 1, offer.size(), stdin) != offer.size()) return 4;
    const char* ip = "127.0.0.1";
    tailrtc_set_preferred_codec(host, argv[1]);
    if (tailrtc_handle_offer(host, offer.c_str(), &ip, 1, answer.data(), answer.size()) != 0) return 5;
    answer.resize(answer.find('\0'));
    line(std::string{(char)(answer.size() >> 8), (char)answer.size()} + answer);

    // Q：直接断开。R：先通知本机已被移除，再断开。
    std::thread input([host] {
        int c;
        while ((c = std::getchar()) != EOF && c != 'Q' && c != 'R') {}
        if (c == 'R') tailrtc_send_datachannel(host, "pairing-revoked", 15);
        quit = true;
    });
    std::thread sound([host] {
        TailOpusEncoder* encoder = tailopus_create(48000, 2, 96000);
        auto due = std::chrono::steady_clock::now();
        for (uint32_t n = 0; !quit; ++n) {
            due += std::chrono::milliseconds(20);
            std::this_thread::sleep_until(due);
            float pcm[1920];
            for (int i = 0; i < 960; ++i) {
                const double t = 2 * 3.14159265358979 * (i % 960) / 48000;  // 20 ms 正好是整数个周期
                pcm[i * 2] = (float)std::sin(t * 1000) / 2;
                pcm[i * 2 + 1] = (float)std::sin(t * 1500) / 2;
            }
            uint8_t packet[1275];
            const int size = tailopus_encode_float(encoder, pcm, 960, packet, sizeof(packet));
            if (size > 0 && connected) tailrtc_send_audio_packet(host, packet, (size_t)size, n * 960);
        }
        tailopus_destroy(encoder);
    });
    uint32_t tick = 0;
    size_t index = 0;
    auto due = std::chrono::steady_clock::now();
    while (!quit) {
        due += std::chrono::microseconds(33333);
        std::this_thread::sleep_until(due);
        if (!connected) continue;
        if (restart.exchange(false)) index = 0;
        if (shape.exchange(false))
            for (const std::string m : {R"({"type":"cursor-embedded","embedded":true})", R"({"type":"cursor-shape","cursor":"text"})", "{坏的", R"({"type":"cursor-embedded","embedded":false})", R"({"type":"window-display","id":"d2"})"})
                tailrtc_send_datachannel(host, m.c_str(), m.size());
        tailrtc_video_frame_t f = {};
        f.codec = h265 ? TAILRTC_CODEC_H265 : TAILRTC_CODEC_H264;
        f.data = (const uint8_t*)frames[index].data();
        f.len = frames[index].size();
        f.is_keyframe = index == 0;
        f.rtp_timestamp_90khz = ++tick * 3000 + (uint32_t)index;  // 低位带帧号，供接收方核对
        tailrtc_send_video_frame_ex(host, &f);
        index = (index + 1) % frames.size();
    }
    sound.join();
    tailrtc_destroy(host);
    input.join();
    return 0;
}
