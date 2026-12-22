#include "pairing.h"

#include "cc_pairing.h"

#include <nlohmann/json.hpp>

#include <algorithm>
#include <filesystem>
#include <fstream>

#ifdef _WIN32
#include <windows.h>
#include <bcrypt.h>
#include <wincrypt.h>
#else
#include <cstdlib>
#include <openssl/rand.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace fs = std::filesystem;
using nlohmann::json;

std::string Pairing::fingerprint() const {
    uint8_t digest[32];
    char hex[CC_HEX_32];
    cc_sha256(hostKey.data(), hostKey.size(), digest);
    cc_hex32(digest, hex);
    return hex;
}

void randomBytes(void* out, size_t size) {
#ifdef _WIN32
    const bool ok = BCryptGenRandom(nullptr, (PUCHAR)out, (ULONG)size, BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0;
#else
    const bool ok = RAND_bytes((unsigned char*)out, (int)size) == 1;
#endif
    if (!ok) throw ViewerError("系统无法提供安全随机数。");
}

std::string deviceName() {
#ifdef _WIN32
    wchar_t wide[256];
    DWORD n = 256;
    char name[1024];
    if (GetComputerNameExW(ComputerNamePhysicalDnsHostname, wide, &n))
        if (int size = WideCharToMultiByte(CP_UTF8, 0, wide, (int)n, name, sizeof(name), nullptr, nullptr); size > 0) return {name, (size_t)size};
    return "Windows";
#else
    char name[256] = "";
    return gethostname(name, sizeof(name) - 1) == 0 && name[0] ? name : "Linux";
#endif
}

namespace {
fs::path statePath() {
#ifdef _WIN32
    const wchar_t* base = _wgetenv(L"LOCALAPPDATA");
    if (!base || !*base) throw ViewerError("找不到用户数据目录，无法读取配对记录。");
    return fs::path(base) / "CC Remote Viewer" / "pairings.dat";
#else
    const char* base = std::getenv("XDG_CONFIG_HOME");
    const char* home = std::getenv("HOME");
    if (base && base[0] == '/') return fs::path(base) / "cc-remote-viewer" / "pairings.json";
    if (!home || home[0] != '/') throw ViewerError("找不到用户主目录，无法读取配对记录。");
    return fs::path(home) / ".config" / "cc-remote-viewer" / "pairings.json";
#endif
}

#ifdef _WIN32
// 只有当前 Windows 用户能解开。
bool protect(std::string& data, bool encrypt) {
    DATA_BLOB in{(DWORD)data.size(), (BYTE*)data.data()}, out{};
    const BOOL ok = encrypt ? CryptProtectData(&in, L"CC Remote Viewer", nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &out)
                            : CryptUnprotectData(&in, nullptr, nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &out);
    if (!ok) return false;
    data.assign((const char*)out.pbData, out.cbData);
    SecureZeroMemory(out.pbData, out.cbData);
    LocalFree(out.pbData);
    return true;
}
#endif

Key keyField(const json& j, const char* name) {
    Key key;
    if (!cc_b64_decode(j.at(name).get<std::string>().c_str(), key.data(), key.size())) throw std::runtime_error("key");
    return key;
}

std::string base64(const Key& key) {
    char out[CC_B64_32];
    cc_b64_encode(key.data(), key.size(), out);
    return out;
}

std::vector<Pairing> load() {
    const fs::path path = statePath();
    std::error_code error;
    const fs::file_status status = fs::status(path, error);
    if (status.type() == fs::file_type::not_found) return {};
    try {
        std::ifstream file(path, std::ios::binary);
        std::string text((std::istreambuf_iterator<char>(file)), {});
        if (!file) throw std::runtime_error("read");
#ifdef _WIN32
        if (!protect(text, false)) throw std::runtime_error("decrypt");
#endif
        const json root = json::parse(text);
        if (root.at("version") != 1) throw std::runtime_error("version");
        std::vector<Pairing> list;
        for (const json& j : root.at("hosts"))
            list.push_back({keyField(j, "hostPublicKey"), keyField(j, "privateKey"), j.at("deviceID").get<std::string>(),
                            j.at("origins").get<std::vector<std::string>>()});
        return list;
    } catch (const std::exception&) {
        throw ViewerError("配对记录无法读取，已停止连接，以免连到冒充的主机。确认不再需要后可删除此文件并重新配对：" + path.u8string());
    }
}

// ponytail: 同时开两个程序并在同一瞬间配对时，后写的会覆盖先写的，丢的那台重新配对即可。
void store(const std::vector<Pairing>& list) {
    json hosts = json::array();
    for (const Pairing& p : list)
        hosts.push_back({{"hostPublicKey", base64(p.hostKey)}, {"privateKey", base64(p.seed)}, {"deviceID", p.deviceID}, {"origins", p.origins}});
    std::string text = json{{"version", 1}, {"hosts", hosts}}.dump();
    const fs::path path = statePath();
    const ViewerError failed("无法保存配对记录，请检查磁盘空间和目录权限：" + path.parent_path().u8string());
    std::error_code error;
#ifdef _WIN32
    fs::create_directories(path.parent_path(), error);
    if (!protect(text, true)) throw failed;
    const fs::path temp = path.native() + L"." + std::to_wstring(GetCurrentProcessId());
    HANDLE file = CreateFileW(temp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) throw failed;
    DWORD written = 0;
    bool ok = WriteFile(file, text.data(), (DWORD)text.size(), &written, nullptr) && written == text.size() && FlushFileBuffers(file);
    CloseHandle(file);
    ok = ok && MoveFileExW(temp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
#else
    fs::create_directories(path.parent_path().parent_path(), error);
    ::mkdir(path.parent_path().c_str(), 0700);
    std::string temp = path.string() + ".XXXXXX";
    const int file = ::mkstemp(temp.data());  // 权限固定为 0600
    if (file < 0) throw failed;
    bool ok = ::write(file, text.data(), text.size()) == (ssize_t)text.size() && ::fsync(file) == 0;
    ok = ::close(file) == 0 && ok && ::rename(temp.c_str(), path.c_str()) == 0;
#endif
    if (!ok) {
        fs::remove(temp, error);
        throw failed;
    }
}

template <typename F> std::optional<Pairing> find(F match) {
    const std::vector<Pairing> list = load();
    auto it = std::find_if(list.begin(), list.end(), match);
    return it == list.end() ? std::nullopt : std::optional<Pairing>(*it);
}
}  // namespace

std::optional<Pairing> pairings::byOrigin(const std::string& origin) {
    return find([&](const Pairing& p) { return std::count(p.origins.begin(), p.origins.end(), origin) > 0; });
}

std::optional<Pairing> pairings::byFingerprint(const std::string& fingerprint) {
    return find([&](const Pairing& p) { return p.fingerprint() == fingerprint; });
}

void pairings::save(const Pairing& pairing) {
    std::vector<Pairing> list = load();
    list.erase(std::remove_if(list.begin(), list.end(), [&](const Pairing& p) { return p.hostKey == pairing.hostKey; }), list.end());
    for (Pairing& p : list)
        for (const std::string& origin : pairing.origins)
            p.origins.erase(std::remove(p.origins.begin(), p.origins.end(), origin), p.origins.end());
    list.push_back(pairing);
    store(list);
}

void pairings::forget(const std::string& fingerprint) {
    std::vector<Pairing> list = load();
    const size_t before = list.size();
    list.erase(std::remove_if(list.begin(), list.end(), [&](const Pairing& p) { return p.fingerprint() == fingerprint; }), list.end());
    if (list.size() != before) store(list);
}
