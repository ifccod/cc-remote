#pragma once
#include "endpoint.h"
#include "http.h"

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

    static HostInfo parse(const std::string& json);  // 主机不能连接时抛 ViewerError
    const Display& defaultDisplay() const;
};

struct Answer {
    std::string sessionID, sdp;
};

// 登录、状态和媒体协商，流程同 viewer-macos/Connection.swift 的 HostAPI。
class HostApi {
public:
    explicit HostApi(const Endpoint& endpoint);
    HostInfo load(const std::string& token);
    Answer offer(const Display& display, const std::string& sdp, const std::string& codec);
    void retire(const std::string& sessionID) noexcept;

private:
    HttpResponse request(const std::string& method, const std::string& path, const std::string* body = nullptr);

    Http http_;
    std::string origin_, clientID_;
    bool tailnet_, passcodeAccepted_ = false;
};

// 已配对主机对 offer/answer 的签名，不符时抛 ViewerError。公钥为 32 字节原始数据。
void verifyHostSignature(const std::string& publicKey, const std::string& sessionID, const std::string& offerSDP,
                         const std::string& answerSDP, const std::string& signatureBase64, const std::string& nonce);

// 去掉 IPv6 候选。没有可用候选时抛 ViewerError。
std::string ipv4Answer(const std::string& sdp);
std::string sha256Hex(const std::string& data);
