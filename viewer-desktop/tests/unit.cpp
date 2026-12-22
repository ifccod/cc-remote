#include "api.h"
#include "gate.h"
#include "input.h"

#include "monocypher-ed25519.h"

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

static std::string base64(const uint8_t* p, size_t n) {
    static const char* t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    for (size_t i = 0; i < n; i += 3) {
        unsigned v = p[i] << 16 | (i + 1 < n ? p[i + 1] << 8 : 0) | (i + 2 < n ? p[i + 2] : 0);
        out += t[v >> 18];
        out += t[v >> 12 & 63];
        out += i + 1 < n ? t[v >> 6 & 63] : '=';
        out += i + 2 < n ? t[v & 63] : '=';
    }
    return out;
}

static void signatures() {
    CHECK(sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    uint8_t seed[32], secret[64], key[32], sig[64];
    for (int i = 0; i < 32; ++i) seed[i] = (uint8_t)i;
    crypto_ed25519_key_pair(secret, key, seed);
    const std::string offer = "v=0\r\n", answer = "v=0\r\na=fingerprint:sha-256 AA\r\na=fingerprint:sha-256 AA\r\n";
    const std::string message = "cc-offer-answer-v1\ns_1\n" + sha256Hex(offer) + "\n" + sha256Hex(answer) + "\nnonce";
    crypto_ed25519_sign(sig, secret, (const uint8_t*)message.data(), message.size());
    const std::string pub((char*)key, 32), good = base64(sig, 64);
    verifyHostSignature(pub, "s_1", offer, answer, good, "nonce");
    CHECK(rejects([&] { verifyHostSignature(pub, "s_2", offer, answer, good, "nonce"); }));
    CHECK(rejects([&] { verifyHostSignature(pub, "s_1", offer + " ", answer, good, "nonce"); }));
    CHECK(rejects([&] { verifyHostSignature(pub, "s_1", offer, answer + "a=fingerprint:sha-256 BB\r\n", good, "nonce"); }));
    CHECK(rejects([&] { verifyHostSignature(pub, "s_1", offer, answer, good, "other"); }));
    CHECK(rejects([&] { verifyHostSignature(pub, "s_1", offer, answer, "", "nonce"); }));
    CHECK(rejects([&] { verifyHostSignature("", "s_1", offer, answer, good, "nonce"); }));
    sig[5] ^= 1;
    CHECK(rejects([&] { verifyHostSignature(pub, "s_1", offer, answer, base64(sig, 64), "nonce"); }));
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
    signatures();
    responses();
    std::puts("控制端单元测试通过");
}
