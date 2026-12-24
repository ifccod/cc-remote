#pragma once
#include "endpoint.h"
#include "http.h"
#include "pairing.h"

#include <atomic>
#include <chrono>
#include <set>
#include <string>
#include <vector>

struct Display {
    std::string id, name;
    int width = 0, height = 0;
    bool primary = false, isVirtual = false;
};

struct HostInfo {
    std::string name, platform;
    std::vector<Display> displays;
    std::set<std::string> inputFeatures;
    std::string pairingFingerprint;  // 为空表示主机不支持配对
    bool byPasscode = false, byAccount = false;  // 主机可以凭口令、同一 Tailscale 账号直接记住本机

    static HostInfo parse(const std::string& json);  // 主机不能连接时抛 ViewerError
    const Display& defaultDisplay() const;
};

struct Answer {
    std::string sessionID, sdp;
};

// 登录、状态、配对和媒体协商，流程同 viewer-macos/Connection.swift 的 HostAPI。
class HostApi {
public:
    explicit HostApi(const Endpoint& endpoint);
    // 这个地址已配对时只用签名，不发口令；主机不认旧记录时，才用这次的口令或 Tailscale 身份继续。
    HostInfo load(const std::string& token);
    // 刚用口令登录，或走 Tailscale 而且是同一个账号的，让主机记住本机，以后不用口令。要在 offer 之前，offer 才会核对主机签名。
    // 最多约 3 秒，没记住也照常连接；返回需要告诉用户的话，没有就为空。
    std::string remember(const std::string& token);
    // 已配对时会核对主机对协商内容的签名，不符就结束会话并抛 PairingError。
    Answer offer(const Display& display, const std::string& sdp, const std::string& codec);
    void switchDisplay(const std::string& sessionID, const std::string& displayID);  // 会话不断，画面随后变成新屏幕
    void retire(const std::string& sessionID) noexcept;

    std::string clipboard();  // 主机剪贴板里的文本，可能为空
    void setClipboard(const std::string& text);

    bool paired() const { return pairing_.has_value(); }
    void checkRevoked() const;  // 主机说过已移除本机就抛 RevokedError。任何线程都能调用
    bool canPair() const { return !hostFingerprint_.empty() && !pairing_ && !remembers_; }  // 可以手动记住
    std::string requestPairing();  // 返回要与主机核对的 6 位码
    bool pollPairing();            // 主机已允许时保存配对并返回 true

private:
    struct Proposal {
        Pairing pairing;
        std::string requestID, publicKey;
        Key nonce{}, hostNonce{};
    };
    Proposal propose();  // 用新的设备编号和密钥提出配对
    void signIn(const std::string& token);
    HostInfo status(const std::string& token);
    HttpResponse request(const std::string& method, const std::string& path, const std::string* body = nullptr,
                         std::map<std::string, std::string> headers = {}, std::string* nonce = nullptr);

    Http http_;
    std::string origin_, clientID_, hostFingerprint_;
    std::optional<Pairing> pairing_, pending_;
    bool tailnet_, passcodeAccepted_ = false;
    bool distrusted_ = false;  // 主机不认本机的记录，又没说清原因：这次不用它，也不另建新的
    bool remembers_ = false, byAccount_ = false;
    std::atomic<bool> revoked_{false};  // 主机说已移除 pairing_，不再用它发请求
    std::chrono::steady_clock::time_point deadline_{};  // 自动记住时的期限，平时不用
};

// 去掉 IPv6 候选。没有可用候选时抛 ViewerError。
std::string ipv4Answer(const std::string& sdp);
