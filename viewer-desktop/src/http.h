#pragma once
#include <map>
#include <memory>
#include <string>

struct HttpResponse {
    int status = 0;
    std::string body;
    std::map<std::string, std::string> headers;  // 名称为小写
};

// 一个主机一个实例，Cookie 只留在内存里。不走代理、不跟随重定向，HTTPS 总是校验证书。
class Http {
public:
    Http();
    ~Http();
    // 网络失败时抛 ViewerError。body 为空指针表示没有请求体。
    HttpResponse request(const std::string& method, const std::string& url,
                         const std::map<std::string, std::string>& headers, const std::string* body);

    long timeoutMs = 12000;  // 每个请求最多等多久
    static constexpr size_t kMaxBody = 4 * 1024 * 1024;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
