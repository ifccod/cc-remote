#pragma once
#include "endpoint.h"

#include <array>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

using Key = std::array<uint8_t, 32>;

// 一台已允许本机的主机。以主机公钥认人，地址只用来找记录。
struct Pairing {
    Key hostKey{}, seed{};
    std::string deviceID;
    std::vector<std::string> origins;

    std::string fingerprint() const;
};

// 需要用户决定是否忘记旧配对的错误：主机换了身份，或不再认得本机。
struct PairingError : ViewerError {
    PairingError(const std::string& message, std::string fp) : ViewerError(message), fingerprint(std::move(fp)) {}
    std::string fingerprint;
};

// 主机明确说已不认得本机。输入它的口令可以继续。
struct RevokedError : ViewerError {
    RevokedError() : ViewerError("主机不再记得这台电脑：可能已被移除，或这个地址换成了别的设备。确认是你要连的电脑，再输入它的口令。") {}
};

// 存放配对私钥的文件：Windows 用 DPAPI 加密，Linux 为仅本人可读。
// 文件存在但读不出来时抛 ViewerError，绝不当成“没有配对”，也不覆盖。
namespace pairings {
std::optional<Pairing> byOrigin(const std::string& origin);
std::optional<Pairing> byFingerprint(const std::string& fingerprint);
void save(const Pairing& pairing);  // 替换同一主机的记录，并让它独占自己的地址
void forget(const std::string& fingerprint);
// 被主机移除过，或用户自己忘记的主机，不再按 Tailscale 账号自动记住，否则一连又记回来。重新记住后清掉。
bool accountOff(const std::string& fingerprint);
}  // namespace pairings

void randomBytes(void* out, size_t size);
std::string deviceName();
