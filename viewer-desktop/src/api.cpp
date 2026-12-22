#include "api.h"

#include "monocypher-ed25519.h"

#include <nlohmann/json.hpp>

#include <algorithm>
#include <cctype>
#include <random>
#include <sstream>

#ifdef _WIN32
#include <windows.h>
#include <bcrypt.h>
#else
#include <openssl/evp.h>
#endif

using nlohmann::json;

namespace {
template <typename T> T field(const json& j, const char* name, T fallback) {
    auto it = j.find(name);
    if (it == j.end()) return fallback;
    try { return it->get<T>(); } catch (const json::exception&) { return fallback; }
}

std::string randomID() {
    std::random_device rd;
    char out[37];
    unsigned r[4] = {rd(), rd(), rd(), rd()};
    std::snprintf(out, sizeof(out), "%08X-%04X-4%03X-%04X-%04X%08X", r[0], r[1] >> 16, r[1] & 0xfff, 0x8000 | ((r[2] >> 16) & 0x3fff), r[2] & 0xffff, r[3]);
    return out;
}

bool validSession(const std::string& id) {
    return !id.empty() && id.size() <= 128 &&
           std::all_of(id.begin(), id.end(), [](unsigned char c) { return c < 128 && (std::isalnum(c) || c == '_' || c == '-'); });
}

std::string base64Decode(const std::string& s) {
    std::string out;
    unsigned bits = 0;
    int have = 0;
    for (char c : s) {
        if (c == '=') break;
        int v = c >= 'A' && c <= 'Z' ? c - 'A' : c >= 'a' && c <= 'z' ? c - 'a' + 26 : c >= '0' && c <= '9' ? c - '0' + 52 : c == '+' ? 62 : c == '/' ? 63 : -1;
        if (v < 0) return "";
        bits = bits << 6 | (unsigned)v;
        if ((have += 6) >= 8) out += (char)(bits >> (have -= 8));
    }
    return out;
}

std::vector<std::string> lines(const std::string& text) {
    std::vector<std::string> out;
    std::istringstream in(text);
    for (std::string line; std::getline(in, line);) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (!line.empty()) out.push_back(line);
    }
    return out;
}
}  // namespace

std::string sha256Hex(const std::string& data) {
    unsigned char hash[32];
#ifdef _WIN32
    if (BCryptHash(BCRYPT_SHA256_ALG_HANDLE, nullptr, 0, (PUCHAR)data.data(), (ULONG)data.size(), hash, 32) != 0)
        throw ViewerError("无法计算校验和。");
#else
    if (!EVP_Digest(data.data(), data.size(), hash, nullptr, EVP_sha256(), nullptr)) throw ViewerError("无法计算校验和。");
#endif
    std::string out;
    for (unsigned char b : hash) {
        out += "0123456789abcdef"[b >> 4];
        out += "0123456789abcdef"[b & 15];
    }
    return out;
}

void verifyHostSignature(const std::string& publicKey, const std::string& sessionID, const std::string& offerSDP,
                         const std::string& answerSDP, const std::string& signatureBase64, const std::string& nonce) {
    const ViewerError changed("主机身份与配对时不同，已断开。请在主机上核对后重新配对。");
    std::set<std::string> fingerprints;
    for (const std::string& line : lines(answerSDP))
        if (line.rfind("a=fingerprint:", 0) == 0) fingerprints.insert(line);
    const std::string signature = base64Decode(signatureBase64);
    if (fingerprints.size() != 1 || nonce.empty() || publicKey.size() != 32 || signature.size() != 64) throw changed;
    const std::string message = "cc-offer-answer-v1\n" + sessionID + "\n" + sha256Hex(offerSDP) + "\n" + sha256Hex(answerSDP) + "\n" + nonce;
    if (crypto_ed25519_check((const uint8_t*)signature.data(), (const uint8_t*)publicKey.data(), (const uint8_t*)message.data(), message.size()) != 0)
        throw changed;
}

std::string ipv4Answer(const std::string& sdp) {
    std::string out;
    bool usable = false;
    for (std::string line : lines(sdp)) {
        if (line.rfind("a=remote-candidates:", 0) == 0) continue;
        if (line.rfind("a=candidate:", 0) == 0) {
            if (line.find(':', 12) != std::string::npos) continue;
            usable = true;
        }
        if (line.rfind("o=", 0) == 0 || line.rfind("c=", 0) == 0 || line.rfind("a=rtcp:", 0) == 0)
            if (size_t p = line.find("IN IP6 "); p != std::string::npos) line = line.substr(0, p) + "IN IP4 0.0.0.0";
        out += line + "\r\n";
    }
    if (!usable) throw ViewerError("主机没有提供可用的 IPv4 媒体地址。请检查局域网或 Tailscale 连接。");
    return out;
}

HostInfo HostInfo::parse(const std::string& text) {
    json j = json::parse(text, nullptr, false);
    if (!j.is_object()) throw ViewerError("主机响应无效。");
    if (field(j, "sameDevice", false)) throw ViewerError("请在另一台电脑上连接这台主机。");
    if (!field(j, "screenRecording", true)) throw ViewerError("请先在主机授权屏幕录制。");
    HostInfo host;
    host.name = field<std::string>(j, "name", "");
    host.platform = field<std::string>(j, "platform", "");
    if (j.contains("inputFeatures") && j["inputFeatures"].is_array())
        for (const json& f : j["inputFeatures"])
            if (f.is_string()) host.inputFeatures.insert(f.get<std::string>());
    if (j.contains("displays") && j["displays"].is_array())
        for (const json& d : j["displays"]) {
            if (!d.is_object()) continue;
            Display x{field<std::string>(d, "id", ""), field<std::string>(d, "name", ""), field(d, "pixelWidth", 0),
                      field(d, "pixelHeight", 0), field(d, "primary", false), field(d, "isVirtual", false)};
            if (!x.id.empty() && x.width >= 2 && x.width <= 65536 && x.height >= 2 && x.height <= 65536) host.displays.push_back(x);
        }
    if (host.displays.empty()) throw ViewerError("主机没有可用显示器。");
    return host;
}

const Display& HostInfo::defaultDisplay() const {
    auto pick = [&](auto match) { return std::find_if(displays.begin(), displays.end(), match); };
    auto it = pick([](const Display& d) { return d.primary && !d.isVirtual; });
    if (it == displays.end()) it = pick([](const Display& d) { return !d.isVirtual; });
    return it == displays.end() ? displays.front() : *it;
}

HostApi::HostApi(const Endpoint& endpoint) : origin_(endpoint.origin()), clientID_(randomID()), tailnet_(endpoint.tailnet) {}

HttpResponse HostApi::request(const std::string& method, const std::string& path, const std::string* body) {
    std::map<std::string, std::string> headers = {{"Origin", origin_}};
    if (body) headers["Content-Type"] = "application/json";
    HttpResponse r = http_.request(method, origin_ + "/" + path, headers, body);
    if (r.status >= 200 && r.status < 300) return r;
    json j = json::parse(r.body, nullptr, false);
    const std::string code = j.is_object() ? field<std::string>(j, "code", "") : "";
    switch (r.status) {
    case 401:
        if (path == "api/auth") throw ViewerError("主机未接受访问口令。请核对主机当前的六位口令，或重新复制局域网链接。");
        if (tailnet_) throw ViewerError("Tailscale 身份验证失败，请检查登录状态和设备访问权限。");
        throw ViewerError(passcodeAccepted_ ? "口令已通过，但主机会话失效。请重新连接这台主机。"
                                            : "此地址需要验证。请粘贴含口令的完整局域网链接，或填写主机的访问口令。");
    case 403: throw ViewerError(tailnet_ ? "主机拒绝了 Tailscale 请求，请检查分享地址和设备访问规则。" : "主机拒绝连接，请检查地址和访问权限。");
    case 409:
        throw ViewerError(code == "reverse-control" ? "这台主机正在控制本机，不能再反过来控制它。请先在对方断开。"
                                                    : "主机当前无法建立此会话，请检查已有连接。");
    case 429: throw ViewerError("尝试次数过多，请稍后再试。");
    case 503: throw ViewerError("主机暂时不可用，请稍后重试。");
    default: throw ViewerError("主机请求失败（HTTP " + std::to_string(r.status) + "）。");
    }
}

HostInfo HostApi::load(const std::string& token) {
    if (!token.empty()) {
        const std::string body = json{{"token", token}}.dump(-1, ' ', false, json::error_handler_t::replace);
        request("POST", "api/auth", &body);
        passcodeAccepted_ = true;
    }
    return HostInfo::parse(request("GET", "api/status").body);
}

Answer HostApi::offer(const Display& display, const std::string& sdp, const std::string& codec) {
    // 光标先由主机画进画面，本地光标形状以后再做。
    const std::string body = json{{"displayID", display.id}, {"sdp", sdp}, {"fps", 60}, {"showCursor", true},
                                  {"audio", false}, {"clientId", clientID_}, {"preferredCodec", codec}}.dump();
    json j = json::parse(request("POST", "api/offer", &body).body, nullptr, false);
    Answer a;
    if (j.is_object()) a = {field<std::string>(j, "sessionID", ""), field<std::string>(j, "sdp", "")};
    if (!validSession(a.sessionID) || a.sdp.empty()) throw ViewerError("主机响应无效。");
    return a;
}

void HostApi::retire(const std::string& sessionID) noexcept {
    try {
        if (validSession(sessionID)) request("DELETE", "api/sessions/" + sessionID);
    } catch (...) {
    }
}
