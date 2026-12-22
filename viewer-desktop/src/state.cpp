#include "state.h"

#include "endpoint.h"

#include <nlohmann/json.hpp>

#include <algorithm>
#include <fstream>

#ifdef _WIN32
#include <windows.h>
#else
#include <cstdlib>
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace fs = std::filesystem;
using nlohmann::json;

fs::path statePath(const char* name) {
#ifdef _WIN32
    const wchar_t* base = _wgetenv(L"LOCALAPPDATA");
    if (!base || !*base) throw ViewerError("找不到用户数据目录，无法读取本机记录。");
    return fs::path(base) / "CC Remote Viewer" / name;
#else
    const char* base = std::getenv("XDG_CONFIG_HOME");
    const char* home = std::getenv("HOME");
    if (base && base[0] == '/') return fs::path(base) / "cc-remote-viewer" / name;
    if (!home || home[0] != '/') throw ViewerError("找不到用户主目录，无法读取本机记录。");
    return fs::path(home) / ".config" / "cc-remote-viewer" / name;
#endif
}

bool writeState(const fs::path& path, const std::string& data) {
    std::error_code error;
#ifdef _WIN32
    fs::create_directories(path.parent_path(), error);
    const fs::path temp = path.native() + L"." + std::to_wstring(GetCurrentProcessId());
    HANDLE file = CreateFileW(temp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    DWORD written = 0;
    bool ok = WriteFile(file, data.data(), (DWORD)data.size(), &written, nullptr) && written == data.size() && FlushFileBuffers(file);
    CloseHandle(file);
    ok = ok && MoveFileExW(temp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
#else
    fs::create_directories(path.parent_path().parent_path(), error);
    ::mkdir(path.parent_path().c_str(), 0700);
    std::string temp = path.string() + ".XXXXXX";
    const int file = ::mkstemp(temp.data());  // 权限固定为 0600
    if (file < 0) return false;
    bool ok = ::write(file, data.data(), data.size()) == (ssize_t)data.size() && ::fsync(file) == 0;
    ok = ::close(file) == 0 && ok && ::rename(temp.c_str(), path.c_str()) == 0;
#endif
    if (!ok) fs::remove(temp, error);
    return ok;
}

Settings Settings::load() {
    try {
        std::ifstream file(statePath("settings.json"), std::ios::binary);
        const json j = json::parse(file);
        Settings s;
        s.clipboard = j.at("clipboard").get<bool>();
        s.muted = j.at("muted").get<bool>();
        for (const json& h : j.at("hosts")) {
            const std::string origin = h.at("origin").get<std::string>();
            try {
                if (Endpoint::parse(origin, "").origin() != origin) continue;  // 文件可能被手改过，界面只认规范的地址
            } catch (const ViewerError&) {
                continue;
            }
            if (s.hosts.size() < kMaxHosts) s.hosts.push_back({origin, h.at("name").get<std::string>()});
        }
        return s;
    } catch (const std::exception&) {
        return {};
    }
}

void Settings::save() const {
    try {
        json list = json::array();
        for (const Host& h : hosts) list.push_back({{"origin", h.origin}, {"name", h.name}});
        writeState(statePath("settings.json"),
                   json{{"clipboard", clipboard}, {"muted", muted}, {"hosts", list}}.dump(1, ' ', false, json::error_handler_t::replace));
    } catch (const std::exception&) {
    }
}

void Settings::remember(const std::string& origin, const std::string& name) {
    forget(origin);
    hosts.insert(hosts.begin(), {origin, name});
    if (hosts.size() > kMaxHosts) hosts.resize(kMaxHosts);
}

void Settings::forget(const std::string& origin) {
    hosts.erase(std::remove_if(hosts.begin(), hosts.end(), [&](const Host& h) { return h.origin == origin; }), hosts.end());
}
