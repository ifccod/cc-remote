#pragma once
#include <stdexcept>
#include <string>

struct ViewerError : std::runtime_error {
    using std::runtime_error::runtime_error;
};

// 网络一时不通之类，过一会儿再试可能成功。
struct RetryableError : ViewerError {
    using ViewerError::ViewerError;
};

// 规则与 viewer-macos/Connection.swift 的 Endpoint 一致。
struct Endpoint {
    std::string scheme, host, token;
    int port = 0;
    bool tailnet = false;

    static Endpoint parse(const std::string& address, const std::string& code);
    std::string origin() const;
};
