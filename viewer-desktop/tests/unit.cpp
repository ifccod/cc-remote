#include "api.h"
#include "audio.h"
#include "clipboard.h"
#include "gate.h"
#include "input.h"
#include "state.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d 不成立：%s\n", __FILE__, __LINE__, #x); std::exit(1); } } while (0)

static std::string origin(const std::string& address, const std::string& code = "") { return Endpoint::parse(address, code).origin(); }
static std::string token(const std::string& address, const std::string& code = "") { return Endpoint::parse(address, code).token; }
template <typename F> static bool rejects(F f) {
    try { f(); } catch (const ViewerError&) { return true; }
    return false;
}

static void endpoints() {
    CHECK(origin("studio.local:7444", "ABC-234") == "http://studio.local:7444" && token("studio.local:7444", "ABC-234") == "ABC-234");
    CHECK(origin(" mac-studio ", "ABC234") == "http://mac-studio:7444");
    CHECK(origin("Studio.Example.ts.net") == "https://studio.example.ts.net:7443");
    CHECK(origin("https://studio.example.ts.net:7443/") == "https://studio.example.ts.net:7443");
    CHECK(origin("https://studio.example.ts.net") == "https://studio.example.ts.net");
    for (const char* path : {"/t/ABC234", "/T/ABC234/", "/?token=ABC234", "/?token=ABC%32%33%34"}) {
        const std::string link = std::string("http://127.0.0.1:7444") + path;
        CHECK(token(link, "OLD123") == "ABC234" && origin(link) == "http://127.0.0.1:7444");
        CHECK(token("", link) == "ABC234" && token("127.0.0.1:7444", link) == "ABC234");
        CHECK(rejects([&] { token("127.0.0.1:7445", link); }));
    }
    for (const char* bad : {"", "ABC-234", "123456", "http://127.0.0.1:7444/?token=", "http://127.0.0.1:7444/?token=X&token=Y",
                            "http://127.0.0.1:7444/t/XYZ?token=ABC234", "http://127.0.0.1:7444/x", "ftp://a", "http://[2001:db8::1]:7444", "2001:db8::1",
                            "http://user@host/", "host:0", "host:70000", "host:", "http://a#b", "http://a b", "http://a/t/%zz",
                            "http://studio.example.ts.net:7443", "studio.example.ts.net:7444"})
        CHECK(rejects([&] { Endpoint::parse(bad, "ABC234"); }));
    CHECK(rejects([] { Endpoint::parse("https://studio.example.ts.net:7443", "ABC234"); }));
    CHECK(rejects([] { Endpoint::parse("mac-studio", std::string(257, 'a')); }));
}

static void inputs(const char* goldenPath) {
    std::ifstream file(goldenPath);
    std::string golden((std::istreambuf_iterator<char>(file)), {}), actual;
    RemoteInput input;
    input.send = [&](const RemoteInput::Bytes& data, bool replaceable) {
        char hex[3];
        for (uint8_t b : data) { std::snprintf(hex, sizeof(hex), "%02x", b); actual += hex; }
        actual += replaceable ? " 1\n" : " 0\n";
    };
    input.move(0.25, 0.5, 0);
    input.move(-1, 2, 9);
    input.button(0.1, 0.9, 0, true, 1);
    input.move(0.2, 0.8, 1);
    input.button(0.2, 0.8, 0, false, 0);
    input.button(0.2, 0.8, 2, false, 0);
    input.key(4, true, 0, false);
    input.key(4, true, 0, true);
    input.key(4, false, 0, false);
    input.key(80, true, 2, false);
    input.wheel(1, -2.5f, 4);
    input.wheelPhase = true;
    input.wheel(-0.0f, 1, 0);  // Mac 版取反后是 -0.0
    input.button(0.3, 0.3, 1, true, 0);
    input.release();
    if (golden.empty() || golden != actual) {
        std::cerr << "键鼠字节与 Mac 版不一致\n期望：\n" << golden << "实际：\n" << actual;
        std::exit(1);
    }
    actual.clear();
    input.release();
    CHECK(actual.empty());
    CHECK(std::string(RemoteInput::codeName(29)) == "KeyZ" && std::string(RemoteInput::codeName(39)) == "Digit0");
    CHECK(std::string(RemoteInput::codeName(69)) == "F12" && std::string(RemoteInput::codeName(82)) == "ArrowUp");
    CHECK(std::string(RemoteInput::codeName(99)) == "NumpadDecimal" && std::string(RemoteInput::codeName(115)) == "F24");
    CHECK(std::string(RemoteInput::codeName(231)) == "MetaRight" && !RemoteInput::codeName(0) && !RemoteInput::codeName(102) && !input.key(400, true, 0, false));
}

static void gates() {
    const uint64_t ms = Gate::kMs;
    Gate g;
    CHECK(g.admit(true, 100, 0));
    for (int i = 1; i < 48; ++i) CHECK(g.admit(false, 100, i * ms));  // 启动时最多 48 帧
    CHECK(!g.admit(false, 100, 60 * ms) && g.lostReference);
    for (int i = 0; i < 48; ++i) g.complete(100);
    CHECK(!g.admit(false, 100, 70 * ms));                             // 丢了参考帧，只等关键帧
    CHECK(g.admit(true, 100, 80 * ms));
    for (int i = 0; i < 3; ++i) CHECK(g.admit(false, 100, 81 * ms));
    CHECK(!g.admit(false, 100, 82 * ms));                             // 平时最多 4 帧
    for (int i = 0; i < 4; ++i) g.complete(100);
    CHECK(g.admit(true, 100, 200 * ms));                              // 空闲后中断 40 ms，再放宽到 12 帧
    for (int i = 1; i < 12; ++i) CHECK(g.admit(false, 100, 201 * ms));
    CHECK(!g.admit(false, 100, 202 * ms));

    Gate late;
    CHECK(late.admit(true, 1, 0));
    for (int i = 0; i < 3; ++i) CHECK(late.admit(false, 1, ms));
    CHECK(!late.admit(false, 1, 400 * ms));                           // 启动余量只有 400 ms
    Gate size;
    CHECK(!size.admit(true, 0, 0) && !size.admit(true, Gate::kUnitLimit + 1, 0) && size.admit(true, Gate::kUnitLimit, 0));
    CHECK(size.reserveKeyframe(0) && !size.reserveKeyframe(199 * ms) && size.reserveKeyframe(200 * ms));
    size.stopped = true;
    CHECK(!size.admit(true, 1, 300 * ms) && !size.reserveKeyframe(900 * ms));
}

static AudioJitter::Packet sound(int n, int extra = 0) {
    return {(uint16_t)(65534 + n), (uint32_t)(0u - 960u + (uint32_t)(n * 960 + extra)), std::string(1, (char)n)};
}

static bool plays(const AudioJitter::Output& o, const AudioJitter::Packet& p, bool discontinuity = false, int64_t skipped = 0) {
    return o.kind == AudioJitter::Kind::Packet && o.packet.sequence == p.sequence && o.packet.timestamp == p.timestamp &&
           o.packet.payload == p.payload && o.discontinuity == discontinuity && o.skippedSamples == skipped;
}

// 用例与 viewer-macos/Tests/NativeReceiver.swift 的 jitter() 相同。
static void jitter() {
    using Kind = AudioJitter::Kind;
    AudioJitter q;
    q.push(sound(1));
    CHECK(q.pop().kind == Kind::Buffering);
    for (int n : {0, 3, 2, 2}) q.push(sound(n));
    for (int n = 0; n < 4; ++n) CHECK(plays(q.pop(), sound(n)));
    q.push(sound(2));
    q.push(sound(20000));
    q.push(sound(4));
    CHECK(plays(q.pop(), sound(4)));
    CHECK(q.pop().kind == Kind::Buffering);
    for (int n = 0; n < 3; ++n) q.push(sound(500 + n));
    CHECK(plays(q.pop(), sound(500), true, 495 * 960));
    for (int n = 0; n < 3; ++n) q.push(sound(-10000 + n));
    CHECK(plays(q.pop(), sound(-10000), true, 0));

    AudioJitter swapped;
    swapped.push(sound(0));
    swapped.push(sound(2));
    CHECK(plays(swapped.pop(), sound(0)));
    CHECK(swapped.pop(true).kind == Kind::Buffering && swapped.count() == 1);
    AudioJitter missing = swapped, confirmed = swapped;
    swapped.push(sound(1));
    CHECK(plays(swapped.pop(true), sound(1)) && plays(swapped.pop(), sound(2)));
    CHECK(missing.pop(false).kind == Kind::Silence);
    missing.push(sound(1));
    CHECK(plays(missing.pop(), sound(2)));
    confirmed.push(sound(3));
    CHECK(confirmed.pop(true).kind == Kind::Silence);
    CHECK(plays(confirmed.pop(), sound(2)));

    for (int loss = 0; loss < 10; ++loss)
        for (int burst : {1, 2, 8, 9, 11, 18, 22, 24}) {
            AudioJitter b;
            const int pause = (loss + burst) % 3 * 4800;
            b.push(sound(0));
            b.push(sound(1));
            b.pop();
            b.pop();
            for (int n = 0; n < burst; ++n) {
                b.push(sound(2 + loss + n, pause));
                CHECK(b.count() <= 8);
            }
            int silence = 0;
            AudioJitter::Output o;
            while ((o = b.pop()).kind == Kind::Silence) CHECK(++silence <= 4);
            const int lost = loss + std::max(burst - 8, 0), gap = (lost - silence) * 960 + pause;
            CHECK(plays(o, sound(2 + lost, pause), gap != 0, gap));
        }
}

static void clipboard() {
    std::mutex m;  // 保护 host
    std::string host = "旧内容";
    std::atomic<int> posts{0}, gets{0}, delay{0};
    std::atomic<bool> fail{false};
    ClipboardSync sync([&] { ++gets; std::lock_guard lock(m); return host; },
                       [&](const std::string& text) {
                           ++posts;
                           std::this_thread::sleep_for(std::chrono::milliseconds(delay));
                           if (fail) throw ViewerError("x");
                           std::lock_guard lock(m);
                           host = text;
                       }, [] {});
    auto copy = [](std::string s) { return [s]() -> std::optional<std::string> { return s; }; };
    auto settle = [](int ms) { std::this_thread::sleep_for(std::chrono::milliseconds(ms)); };
    auto remote = [&](const char* s) { std::lock_guard lock(m); host = s; };
    auto is = [&](const char* s) { std::lock_guard lock(m); return host == s; };

    sync.push(0, copy("本机"));  // 连接前就有的内容也要上传，只传一次
    sync.push(0, copy("本机"));
    settle(100);
    CHECK(posts == 1 && is("本机"));
    sync.pull(0);
    settle(400);
    CHECK(gets == 1 && !sync.take(0));  // 主机没有新内容
    remote("远端");
    sync.pull(0);
    settle(400);
    CHECK(sync.take(0) == "远端" && !sync.take(0));
    sync.push(0, [] { CHECK(false); return std::nullopt; });  // 刚从主机取回的不再传回去
    remote("远端2");
    sync.pull(0);
    settle(400);
    CHECK(!sync.take(1));  // 拉取期间本机又复制过，不能覆盖

    delay = 200;  // 上传没完就拉：先传完再拉，不会取回旧内容；连续复制只留最新
    sync.push(1, copy("甲"));
    settle(50);
    sync.push(2, copy("乙"));
    sync.push(3, copy("丙"));
    sync.pull(3);
    settle(900);
    CHECK(posts == 3 && is("丙") && !sync.take(3));
    delay = 0;

    const int before = gets;  // 马上又回到窗口，拉取作废
    remote("远端3");
    sync.pull(3);
    settle(50);
    sync.push(3, copy(""));
    settle(400);
    CHECK(gets == before && !sync.take(3));

    sync.push(4, [] { return std::nullopt; });  // 敏感、空和超长的不上传，但不影响拉取
    sync.push(5, copy(""));
    sync.push(6, copy(std::string(ClipboardSync::kMaxBytes + 1, 'x')));
    sync.pull(6);
    settle(400);
    CHECK(posts == 3 && sync.take(6) == "远端3");

    fail = true;  // 没传成功的本机内容不能被主机的覆盖，下次再传
    sync.push(7, copy("丁"));
    remote("远端4");
    sync.pull(7);
    settle(400);
    CHECK(posts == 4 && !sync.take(7));
    fail = false;
    sync.push(7, copy("丁"));
    settle(100);
    CHECK(posts == 5 && is("丁"));
    sync.stop();
    sync.push(8, copy("戊"));
    sync.pull(8);
    settle(300);
    CHECK(posts == 5);
}

static void settings() {
    const auto dir = std::filesystem::temp_directory_path() / ("cc-viewer-unit-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
#ifdef _WIN32
    _wputenv_s(L"LOCALAPPDATA", dir.c_str());
#else
    setenv("XDG_CONFIG_HOME", dir.c_str(), 1);
#endif
    Settings s = Settings::load();
    CHECK(s.hosts.empty() && s.clipboard && !s.muted);
    for (int i = 0; i < 8; ++i) s.remember("http://h" + std::to_string(i) + ":7444", "主机" + std::to_string(i));
    s.remember("http://h5:7444", "改名");
    s.forget("http://h4:7444");
    s.clipboard = false;
    s.save();
    const Settings r = Settings::load();
    CHECK(r.hosts.size() == 5 && r.hosts[0].name == "改名" && r.hosts[1].origin == "http://h7:7444" && r.hosts[4].origin == "http://h2:7444" && !r.clipboard);
    std::ofstream(statePath("settings.json")) << "{\"hosts\":[";
    CHECK(Settings::load().hosts.empty());
    std::ofstream(statePath("settings.json")) << R"({"clipboard":true,"muted":false,"hosts":[{"origin":"","name":"a"},{"origin":"box","name":"b"},)"
                                                 R"({"origin":"http://192.0.2.1:7444","name":"c"}]})";
    CHECK(Settings::load().hosts.size() == 1 && Settings::load().hosts[0].name == "c");
    std::filesystem::remove_all(dir);
}

static void responses() {
    const HostInfo h = HostInfo::parse(R"({"name":"x","platform":"macos","inputFeatures":["wheel-phase",1],"displays":[
        {"id":"v","pixelWidth":800,"pixelHeight":600,"isVirtual":true,"primary":true},{"id":"bad","pixelWidth":0,"pixelHeight":1},
        {"id":"a","pixelWidth":800,"pixelHeight":600},{"id":"b","pixelWidth":800,"pixelHeight":600,"primary":true}]})");
    CHECK(h.displays.size() == 3 && h.defaultDisplay().id == "b" && h.inputFeatures.count("wheel-phase"));
    for (const char* bad : {"", "[]", "{}", R"({"displays":[]})", R"({"sameDevice":true,"displays":[{"id":"a","pixelWidth":8,"pixelHeight":6}]})",
                            R"({"screenRecording":false,"displays":[{"id":"a","pixelWidth":8,"pixelHeight":6}]})"})
        CHECK(rejects([&] { HostInfo::parse(bad); }));
    const std::string v4 = "a=candidate:1 1 udp 1 192.0.2.1 5000 typ host";
    const std::string sdp = ipv4Answer("v=0\r\nc=IN IP6 2001:db8::1\r\n" + v4 + "\r\na=candidate:2 1 udp 1 2001:db8::2 5001 typ host\r\n");
    CHECK(sdp == "v=0\r\nc=IN IP4 0.0.0.0\r\n" + v4 + "\r\n");
    CHECK(rejects([] { ipv4Answer("v=0\r\na=candidate:2 1 udp 1 2001:db8::2 5001 typ host\r\n"); }));
}

int main(int argc, char** argv) {
    CHECK(argc == 2);
    endpoints();
    inputs(argv[1]);
    gates();
    jitter();
    clipboard();
    settings();
    responses();
    std::puts("控制端单元测试通过");
}
