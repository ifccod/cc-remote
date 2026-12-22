#pragma once
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

// 文本剪贴板同步，规则与 viewer-macos/Clipboard.swift 一致：窗口拿到焦点时把本机新复制的内容交给主机，
// 失去焦点时取回主机的新内容。change 是本机剪贴板的变化计数。除构造时传入的函数外，都在界面线程调用。
class ClipboardSync {
public:
    static constexpr size_t kMaxBytes = 2 * 1024 * 1024;  // 与主机上限一致

    // get、post 在后台线程运行，失败时抛异常；wake 提醒界面线程调用 take()。
    ClipboardSync(std::function<std::string()> get, std::function<void(const std::string&)> post, std::function<void()> wake);
    ~ClipboardSync();  // 会等正在进行的请求结束
    ClipboardSync(const ClipboardSync&) = delete;

    // read 只在需要上传时调用，返回空表示内容敏感、为空或过长，不能离开本机。
    void push(int64_t change, const std::function<std::optional<std::string>()>& read);
    void pull(int64_t change);
    // 取走要写入本机的主机内容。本机期间又复制过东西时为空。
    std::optional<std::string> take(int64_t change);
    void stop();  // 立即返回，之后不再发出请求

private:
    struct Text {
        int64_t change;
        std::string text;
    };
    void run();

    const std::function<std::string()> get_;
    const std::function<void(const std::string&)> post_;
    const std::function<void()> wake_;
    std::mutex mutex_;  // 保护以下成员
    std::condition_variable changed_;
    std::optional<Text> next_, result_;
    std::optional<int64_t> pull_;
    int64_t pushed_ = -1, uploading_ = -1;  // 连接前已复制的内容也要能粘到远端
    std::string lastRemote_;                // 最近一次确认的主机文本
    unsigned pullRun_ = 0;                  // 发起或取消拉取时加一，作废正在进行的拉取
    bool stopped_ = false;
    std::thread worker_;
};
