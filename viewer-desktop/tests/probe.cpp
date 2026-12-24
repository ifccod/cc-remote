// 无窗口控制端：登录、收流、软件解码并核对图案，再发送键鼠。
// 用法：probe <地址> <目标帧数> <秒数> [pair|account]，口令从标准输入读一行。结果以一行 JSON 输出，错误码 1 表示连接失败。
// 带 pair 时只配对：先输出一行 6 位码，再等主机允许。带 account 时把地址当作 Tailscale 的。
#include "api.h"
#include "session.h"

#include <nlohmann/json.hpp>

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <iostream>

using Clock = std::chrono::steady_clock;

// 像声音设备一样每 20 ms 取一次，统计有声的比例，并核对左右声道的音高。
struct Listener {
    explicit Listener(Session& session) : thread([this, &session] {
        for (auto due = Clock::now(); !stop; std::this_thread::sleep_until(due += std::chrono::milliseconds(20))) {
            const std::vector<float> pcm = session.pullAudio(false);
            if (!started && pcm.empty()) continue;
            started = true;
            ++chunks;
            float peak = 0;
            for (float s : pcm) peak = std::max(peak, std::abs(s));
            if (peak > 0.3f && peak < 0.8f) ++audible;
            if (chunks > 10 && pcm.size() == 1920 && peak > 0.3f && power(pcm, 0, 1000) > 100 * power(pcm, 0, 1500) && power(pcm, 1, 1500) > 100 * power(pcm, 1, 1000)) ++tones;
        }
    }) {}
    ~Listener() { finish(); }
    void finish() { stop = true; if (thread.joinable()) thread.join(); }
    static double power(const std::vector<float>& pcm, int channel, double hz) {
        double x = 0, y = 0;
        for (int i = 0; i < 960; ++i) {
            const double angle = 2 * 3.14159265358979 * hz * i / 48000;
            x += pcm[(size_t)(i * 2 + channel)] * std::cos(angle);
            y += pcm[(size_t)(i * 2 + channel)] * std::sin(angle);
        }
        return x * x + y * y;
    }
    std::atomic<bool> stop{false};
    bool started = false;
    int chunks = 0, audible = 0, tones = 0;
    std::thread thread;
};

int main(int argc, char** argv) {
    if (argc != 4 && argc != 5) return 2;
    std::string code;
    std::getline(std::cin, code);
    nlohmann::json out = {{"frames", 0}, {"wrong", 0}, {"error", ""}, {"maxGapMs", 0}, {"firstMs", -1}};
    int frames = 0, wrong = 0;
    std::string sessionID;
    std::unique_ptr<HostApi> api;
    try {
        std::mutex mutex;
        std::condition_variable woken;
        bool wake = false;
        const std::string mode = argc == 5 ? argv[4] : "";
        Endpoint endpoint = Endpoint::parse(argv[1], code);
        if (mode == "account") endpoint.tailnet = true;
        api = std::make_unique<HostApi>(endpoint);
        const HostInfo host = api->load(endpoint.token);
        if (mode == "pair") {
            std::cout << api->requestPairing() << std::endl;
            const auto end = Clock::now() + std::chrono::seconds(std::atoi(argv[3]));
            while (!api->pollPairing()) {
                if (Clock::now() > end) throw ViewerError("主机没有允许");
                std::this_thread::sleep_for(std::chrono::milliseconds(200));
            }
            std::cout << out.dump() << std::endl;
            return 0;
        }
        const auto asked = Clock::now();
        out["note"] = api->remember(endpoint.token);
        out["rememberMs"] = (int)std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - asked).count();
        out["canPair"] = api->canPair();
        Session session([&] { std::lock_guard lock(mutex); wake = true; woken.notify_one(); }, false);
        const std::string offer = session.offer("H265");
        const Answer answer = api->offer(host.defaultDisplay(), offer, "H265");
        sessionID = answer.sessionID;
        out["paired"] = api->paired();
        const auto start = Clock::now();
        Listener listener(session);
        session.apply(ipv4Answer(answer.sdp));
        RemoteInput input;
        input.wheelPhase = host.inputFeatures.count("wheel-phase") > 0;
        input.send = [&](const RemoteInput::Bytes& data, bool replaceable) { session.send(data, replaceable); };
        const int target = std::atoi(argv[2]);
        const auto deadline = start + std::chrono::seconds(std::atoi(argv[3]));
        auto last = start;
        bool typed = false;
        while (frames < target && Clock::now() < deadline) {
            {
                std::unique_lock lock(mutex);
                woken.wait_for(lock, std::chrono::milliseconds(100), [&] { return wake; });
                wake = false;
            }
            session.poll();
            if (Picture p = session.takePicture()) {
                const auto now = Clock::now();
                const int gap = (int)std::chrono::duration_cast<std::chrono::milliseconds>(now - last).count();
                if (!frames) out["firstMs"] = gap;
                else out["maxGapMs"] = std::max(out["maxGapMs"].get<int>(), gap);
                last = now;
                ++frames;
                // 帧号来自时间戳低位，亮度和颜色都要与这一帧一致，说明没有错帧、花屏或延迟输出。
                const int n = (int)((uint32_t)p->pts % 3000), group = n / 5;
                auto near = [](int a, int b) { return std::abs(a - b) <= 4; };
                const int corner = p->data[0][32 * p->linesize[0] + 32], left = p->data[0][200 * p->linesize[0] + 160];
                const int cb = p->data[1][100 * p->linesize[1] + 80], cr = p->data[2][100 * p->linesize[2] + 80];
                if (p->width != 640 || p->height != 360 || p->format != AV_PIX_FMT_YUV420P || !near(corner, 40 + n * 6) ||
                    !near(left, 60 + group % 6 * 25) || !near(cb, 110 + group % 3 * 15) || !near(cr, 146 - group % 3 * 15))
                    ++wrong;
            }
            if (session.ready() && !typed) {
                typed = true;
                input.key(4, true, 0, false);
                input.key(4, false, 0, false);
                input.move(0.25f, 0.5f, 0);
                input.button(0.25f, 0.5f, 0, true, 0);
                input.button(0.25f, 0.5f, 0, false, 0);
                input.wheel(0, 1, 0);
                input.key(225, true, RemoteInput::Shift, false);
                input.release();
            }
        }
        listener.finish();
        out["cursor"] = session.cursor();
        const std::string follow = session.takeWindowDisplay();
        if (!follow.empty()) api->switchDisplay(sessionID, follow);
        out["audio"] = {{"chunks", listener.chunks}, {"audible", listener.audible}, {"tones", listener.tones}};
        const std::string copied = "剪贴板 \"引号\"\n第二行\t😀";
        api->setClipboard(copied);
        if (api->clipboard() != copied + "!") throw ViewerError("剪贴板往返内容不符");
        const tailrtc_client_stats_t s = session.stats();
        out["lost"] = s.packets_lost;
        out["nacks"] = s.nacks_sent;
        out["plis"] = s.plis_sent;
        out["codec"] = s.codec == TAILRTC_CODEC_H265 ? "H265" : "H264";
        std::this_thread::sleep_for(std::chrono::milliseconds(300));  // 等键鼠送达
    } catch (const std::exception& e) {
        out["error"] = e.what();
    }
    if (api) api->retire(sessionID);
    out["frames"] = frames;
    out["wrong"] = wrong;
    std::cout << out.dump() << std::endl;
    return out["error"] == "" ? 0 : 1;
}
