#pragma once
#include <filesystem>
#include <string>
#include <vector>

// 本机保存的文件，目录仅本人可用。
std::filesystem::path statePath(const char* name);  // 找不到用户目录时抛 ViewerError
bool writeState(const std::filesystem::path& path, const std::string& data);  // 写完再替换，中途失败不影响旧文件

// 连过的主机和界面选项，不含口令和密钥。读不出来就用默认值。
struct Settings {
    struct Host {
        std::string origin, name;
    };
    static constexpr size_t kMaxHosts = 6;

    std::vector<Host> hosts;  // 最近用过的在前
    bool clipboard = true, muted = false;

    static Settings load();
    void save() const;  // 失败时忽略
    void remember(const std::string& origin, const std::string& name);
    void forget(const std::string& origin);
};
