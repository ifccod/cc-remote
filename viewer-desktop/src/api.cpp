#include "api.h"

#include "cc_pairing.h"

#include <nlohmann/json.hpp>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <sstream>

using nlohmann::json;

namespace {
// 带着签名被拒，主机没说清原因：可能是移除了，也可能只是时间不对。
struct UnprovenError : ViewerError {
    using ViewerError::ViewerError;
};

template <typename T> T field(const json& j, const char* name, T fallback) {
    auto it = j.find(name);
    if (it == j.end()) return fallback;
    try { return it->get<T>(); } catch (const json::exception&) { return fallback; }
}

std::string randomID() {
    char out[37];
    unsigned r[4];
    randomBytes(r, sizeof(r));
    std::snprintf(out, sizeof(out), "%08X-%04X-4%03X-%04X-%04X%08X", r[0], r[1] >> 16, r[1] & 0xfff, 0x8000 | ((r[2] >> 16) & 0x3fff), r[2] & 0xffff, r[3]);
    return out;
}

bool validSession(const std::string& id) {
    return !id.empty() && id.size() <= 128 &&
           std::all_of(id.begin(), id.end(), [](unsigned char c) { return c < 128 && (std::isalnum(c) || c == '_' || c == '-'); });
}

const char* const kIdentityChanged = "主机身份与上次不一致，可能是主机重装了 CC 远程，也可能有设备在冒充它。请先到主机上核对，确认没有问题再忘记旧记录。";
const char* const kRevoked = "主机不再记得这台电脑：可能已被移除，或这个地址换成了别的设备。确认是你要连的电脑，再输入它的口令。";

json object(const HttpResponse& r) {
    json j = json::parse(r.body, nullptr, false);
    if (!j.is_object()) throw ViewerError("主机响应无效。");
    return j;
}

const char* const kChangedMidway = "主机身份中途变了，已停止。请重新连接后再试。";

std::string base64(const Key& key) {
    char out[CC_B64_32];
    cc_b64_encode(key.data(), key.size(), out);
    return out;
}

// 主机给出的公钥必须与它声明的指纹一致。
Pairing hostIdentity(const json& j) {
    Pairing p;
    if (!cc_b64_decode(field<std::string>(j, "hostPublicKey", "").c_str(), p.hostKey.data(), 32) ||
        p.fingerprint() != field<std::string>(j, "hostFingerprint", ""))
        throw ViewerError("主机配对响应无效。");
    return p;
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
    if (field(j, "pairingSupported", false)) host.pairingFingerprint = field<std::string>(j, "pairingHostFingerprint", "");
    host.byPasscode = field(j, "pairingByPasscode", false);
    host.byAccount = field(j, "pairingByAccount", false);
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

HttpResponse HostApi::request(const std::string& method, const std::string& path, const std::string* body,
                              std::map<std::string, std::string> headers, std::string* nonce) {
    // 已被移除就不再带这条记录去问：每次被拒都算一次失败，几次就会被主机限流，重新输口令也连不上。
    if (pairing_ && pairing_->deviceID == revoked_) throw RevokedError(kRevoked, pairing_->fingerprint());
    headers["Origin"] = origin_;
    if (body) headers["Content-Type"] = "application/json";
    if (pairing_) {
        const auto now = std::chrono::system_clock::now().time_since_epoch();
        const std::string timestamp = std::to_string(std::chrono::duration_cast<std::chrono::seconds>(now).count());
        std::string once = randomID();
        once.erase(std::remove(once.begin(), once.end(), '-'), once.end());
        char signature[CC_B64_64];
        if (!cc_pair_sign_request(pairing_->seed.data(), timestamp.c_str(), once.c_str(), method.c_str(), ("/" + path).c_str(),
                                  body ? body->data() : nullptr, body ? body->size() : 0, signature))
            throw ViewerError("无法为请求签名。");
        headers["X-TailRemote-Device-ID"] = pairing_->deviceID;
        headers["X-TailRemote-Device-Timestamp"] = timestamp;
        headers["X-TailRemote-Device-Nonce"] = once;
        headers["X-TailRemote-Device-Signature"] = signature;
        if (nonce) *nonce = once;
    }
    http_.timeoutMs = 12000;
    if (deadline_ != std::chrono::steady_clock::time_point{}) {
        http_.timeoutMs = (long)std::chrono::duration_cast<std::chrono::milliseconds>(deadline_ - std::chrono::steady_clock::now()).count();
        if (http_.timeoutMs <= 0) throw RetryableError("主机没有及时回应。");
    }
    HttpResponse r = http_.request(method, origin_ + "/" + path, headers, body);
    if (r.status >= 200 && r.status < 300) return r;
    json j = json::parse(r.body, nullptr, false);
    const std::string code = j.is_object() ? field<std::string>(j, "code", "") : "";
    switch (r.status) {
    case 401:
        if (pairing_ && code == "pairing_revoked") {
            revoked_ = pairing_->deviceID;
            throw RevokedError(kRevoked, pairing_->fingerprint());
        }
        if (pairing_) throw UnprovenError("没能通过主机的验证。请检查两台电脑的时间，以及主机的“已记住的设备”。");
        if (path == "api/auth") throw ViewerError("口令不对。口令在对方电脑的 CC 远程主窗口里，是 6 位的“访问口令”，不是核对用的数字。");
        if (tailnet_) throw ViewerError("Tailscale 身份验证失败，请检查登录状态和设备访问权限。");
        throw ViewerError(passcodeAccepted_ ? "口令已通过，但主机会话失效。请重新连接这台主机。"
                                            : "此地址需要验证。请粘贴含口令的完整局域网链接，或填写主机的访问口令。");
    case 403: throw ViewerError(tailnet_ ? "主机拒绝了 Tailscale 请求，请检查分享地址和设备访问规则。" : "主机拒绝连接，请检查地址和访问权限。");
    case 409:
        if (code == "reverse-control") throw ViewerError("这台主机正在控制本机，不能再反过来控制它。请先在对方断开。");
        throw RetryableError("主机当前无法建立此会话，请检查已有连接。");
    case 429: throw ViewerError("尝试次数过多，请稍后再试。");
    case 503:
        if (code == "pairing_unavailable") throw ViewerError("主机暂时读不出已记住的设备，请在主机的“已记住的设备”中查看。");
        throw RetryableError("主机暂时不可用，请稍后重试。");
    default: throw ViewerError("主机请求失败（HTTP " + std::to_string(r.status) + "）。");
    }
}

HostInfo HostApi::load(const std::string& token) {
    pairing_ = pairings::byOrigin(origin_);
    if (!pairing_) signIn(token);
    HostInfo host = status(token);
    hostFingerprint_ = host.pairingFingerprint;
    if (pairing_ && !hostFingerprint_.empty() && hostFingerprint_ != pairing_->fingerprint()) throw PairingError(kIdentityChanged, pairing_->fingerprint());
    // 已配对的主机换了地址：先按它声明的身份取记录，真假由 offer 的签名决定。
    // 记录可能早已被移除，带上签名再问一次，主机不认就不用它。
    if (!pairing_ && !distrusted_ && !hostFingerprint_.empty() && (pairing_ = pairings::byFingerprint(hostFingerprint_))) {
        host = status(token);
        if (host.pairingFingerprint != hostFingerprint_) throw ViewerError(kChangedMidway);
    }
    remembers_ = passcodeAccepted_ && host.byPasscode && !hostFingerprint_.empty();
    byAccount_ = tailnet_ && host.byAccount && !distrusted_ && !hostFingerprint_.empty() && !pairings::accountOff(hostFingerprint_);
    return host;
}

void HostApi::signIn(const std::string& token) {
    if (token.empty() || passcodeAccepted_) return;
    const std::string body = json{{"token", token}}.dump(-1, ' ', false, json::error_handler_t::replace);
    request("POST", "api/auth", &body);
    passcodeAccepted_ = true;
}

// 主机不认本机的记录时，有口令或走 Tailscale 就不带签名再问；都没有就停下来让用户处理。
HostInfo HostApi::status(const std::string& token) {
    bool revoked = false;
    try {
        return HostInfo::parse(request("GET", "api/status").body);
    } catch (const RevokedError&) {
        if (token.empty() && !tailnet_) throw;
        revoked = true;
    } catch (const UnprovenError&) {
        if (token.empty() && !tailnet_) throw;
    }
    const std::string old = pairing_->fingerprint();
    pairing_.reset();
    signIn(token);
    HostInfo host = HostInfo::parse(request("GET", "api/status").body);
    // 地址换成了另一台主机时，它当然不认识这条记录：留着给原来那台用，按新主机继续。
    if (host.pairingFingerprint != old) return host;
    if (revoked) pairings::forget(old);
    distrusted_ = true;
    return host;
}

std::string HostApi::remember(const std::string& token) {
    if (pairing_ || (!remembers_ && !byAccount_)) return "";
    using namespace std::chrono;
    const auto now = [] { return steady_clock::now(); };
    std::string note;
    bool answered = false;
    try {
        deadline_ = now() + seconds(2);
        const Proposal p = propose();
        json reveal = {{"nonce", base64(p.nonce)}, {"timestamp", duration_cast<seconds>(system_clock::now().time_since_epoch()).count()}};
        if (remembers_) reveal["passcode"] = token;
        else reveal["account"] = true;
        const std::string body = reveal.dump(-1, ' ', false, json::error_handler_t::replace);
        pending_ = p.pairing;  // 发出去就可能已被记住
        const json j = object(request("POST", "api/pairing/" + p.requestID + "/reveal", &body));
        answered = true;
        const std::string reason = field<std::string>(j, "reason", "");
        if (field(j, "trusted", false)) {
            pairings::save(p.pairing);
            pairing_ = p.pairing;
        } else if (reason == "clock") {
            note = "主机没有记住这台电脑：两边的时间相差太多，请校准时间。这次可以照常使用。";
        } else if (reason == "storage") {
            note = std::string("主机没能保存这台电脑，") + (remembers_ ? "下次连接还要输口令" : "这次可以照常使用") + "。请到主机上查看。";
        }
    } catch (const std::exception& e) {
        if (answered) note = e.what();  // 主机记住了，本机却存不下
    }
    if (!answered && pending_) {  // 应答没等到，问一下结果
        try {
            deadline_ = now() + seconds(1);
            pollPairing();
        } catch (const std::exception&) {
        }
    }
    pending_.reset();
    deadline_ = {};
    return note;
}

Answer HostApi::offer(const Display& display, const std::string& sdp, const std::string& codec) {
    // 光标不画进画面，由本机按主机发来的形状显示，移动没有延迟。
    const std::string body = json{{"displayID", display.id}, {"sdp", sdp}, {"fps", 60}, {"showCursor", false},
                                  {"audio", sdp.find("m=audio") != std::string::npos}, {"clientId", clientID_}, {"preferredCodec", codec}}.dump();
    std::string nonce;
    HttpResponse r = request("POST", "api/offer", &body, {}, &nonce);
    const json j = object(r);
    const Answer a = {field<std::string>(j, "sessionID", ""), field<std::string>(j, "sdp", "")};
    // 校验签名的函数按 C 字符串读取，内嵌 NUL 会让后面的内容躲过校验。
    if (!validSession(a.sessionID) || a.sdp.empty() || a.sdp.find('\0') != std::string::npos) throw ViewerError("主机响应无效。");
    if (!pairing_) return a;
    if (!cc_pair_check_answer(pairing_->hostKey.data(), a.sessionID.c_str(), sdp.c_str(), a.sdp.c_str(), nonce.c_str(),
                              r.headers["x-tailremote-host-signature"].c_str())) {
        retire(a.sessionID);
        throw PairingError(kIdentityChanged, pairing_->fingerprint());
    }
    // 身份已核实，记住新地址，下次不用口令。
    if (auto& known = pairing_->origins; std::find(known.begin(), known.end(), origin_) == known.end()) {
        known.push_back(origin_);
        pairings::save(*pairing_);
    }
    return a;
}

void HostApi::switchDisplay(const std::string& sessionID, const std::string& displayID) {
    const std::string body = json{{"displayId", displayID}, {"fps", 60}}.dump(-1, ' ', false, json::error_handler_t::replace);
    request("POST", "api/sessions/" + sessionID + "/display", &body);
}

std::string HostApi::clipboard() { return field<std::string>(object(request("GET", "api/clipboard")), "text", ""); }

void HostApi::setClipboard(const std::string& text) {
    const std::string body = json{{"text", text}}.dump(-1, ' ', false, json::error_handler_t::replace);
    request("POST", "api/clipboard", &body);
}

void HostApi::retire(const std::string& sessionID) noexcept {
    try {
        if (validSession(sessionID)) request("DELETE", "api/sessions/" + sessionID);
    } catch (...) {
    }
}

HostApi::Proposal HostApi::propose() {
    Proposal p;
    Key seed, key;
    randomBytes(seed.data(), seed.size());
    randomBytes(p.nonce.data(), p.nonce.size());
    cc_pair_public_key(seed.data(), key.data());
    p.publicKey = base64(key);
    const std::string deviceID = randomID();
    char commitment[CC_HEX_32];
    cc_pair_commitment(p.publicKey.c_str(), p.nonce.data(), commitment);
    const std::string ask = json{{"deviceID", deviceID}, {"name", deviceName()}, {"publicKey", p.publicKey}, {"commitment", commitment}}
                                .dump(-1, ' ', false, json::error_handler_t::replace);
    const json j = object(request("POST", "api/pairing/request", &ask));
    p.pairing = hostIdentity(j);
    p.requestID = field<std::string>(j, "requestID", "");
    if (!validSession(p.requestID) || !cc_b64_decode(field<std::string>(j, "hostNonce", "").c_str(), p.hostNonce.data(), p.hostNonce.size()))
        throw ViewerError("主机配对响应无效。");
    if (p.pairing.fingerprint() != hostFingerprint_) throw ViewerError(kChangedMidway);
    p.pairing.seed = seed;
    p.pairing.deviceID = deviceID;
    p.pairing.origins = {origin_};
    return p;
}

std::string HostApi::requestPairing() {
    const Proposal p = propose();
    const std::string reveal = json{{"nonce", base64(p.nonce)}}.dump();
    request("POST", "api/pairing/" + p.requestID + "/reveal", &reveal);
    char code[7];
    cc_pair_code(base64(p.pairing.hostKey).c_str(), p.publicKey.c_str(), p.hostNonce.data(), p.nonce.data(), code);
    pending_ = p.pairing;
    return code;
}

bool HostApi::pollPairing() {
    if (!pending_) return false;
    const json j = object(request("GET", "api/pairing", nullptr, {{"X-TailRemote-Pairing-Device-ID", pending_->deviceID}}));
    if (hostIdentity(j).hostKey != pending_->hostKey) throw ViewerError(kChangedMidway);
    if (!field(j, "trusted", false)) return false;
    pairings::save(*pending_);
    pairing_ = std::move(pending_);
    pending_.reset();
    return true;
}
