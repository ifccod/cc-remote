#pragma once
#include "endpoint.h"
#include "http.h"
#include "pairing.h"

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
    // 这个地址已配对时只用签名，不发口令。
    HostInfo load(const std::string& token);
    // 已配对时会核对主机对协商内容的签名，不符就结束会话并抛 PairingError。
    Answer offer(const Display& display, const std::string& sdp, const std::string& codec);
    void switchDisplay(const std::string& sessionID, const std::string& displayID);  // 会话不断，画面随后变成新屏幕
    void retire(const std::string& sessionID) noexcept;

    std::string clipboard();  // 主机剪贴板里的文本，可能为空
    void setClipboard(const std::string& text);

    bool paired() const { return pairing_.has_value(); }
    std::string requestPairing();  // 返回要与主机核对的 6 位码
    bool pollPairing();            // 主机已允许时保存配对并返回 true

private:
    HttpResponse request(const std::string& method, const std::string& path, const std::string* body = nullptr,
                         std::map<std::string, std::string> headers = {}, std::string* nonce = nullptr);

    Http http_;
    std::string origin_, clientID_, hostFingerprint_;
    std::optional<Pairing> pairing_, pending_;
    bool tailnet_, passcodeAccepted_ = false;
};

// 去掉 IPv6 候选。没有可用候选时抛 ViewerError。
std::string ipv4Answer(const std::string& sdp);
