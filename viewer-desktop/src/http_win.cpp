#include "http.h"

#include "endpoint.h"

#include <windows.h>
#include <winhttp.h>

#include <algorithm>
#include <cctype>

namespace {
std::wstring wide(const std::string& s) {
    int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
    std::wstring w((size_t)n, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), n);
    return w;
}

std::string narrow(const std::wstring& w) {
    int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), nullptr, 0, nullptr, nullptr);
    std::string s((size_t)n, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), s.data(), n, nullptr, nullptr);
    return s;
}

struct Handle {
    HINTERNET h;
    ~Handle() { if (h) WinHttpCloseHandle(h); }
    operator HINTERNET() const { return h; }
};

[[noreturn]] void fail() {
    switch (GetLastError()) {
    case ERROR_WINHTTP_SECURE_FAILURE: throw ViewerError("HTTPS 证书校验失败，请检查主机证书和系统时间。");
    case ERROR_WINHTTP_NAME_NOT_RESOLVED: throw RetryableError("找不到这台主机。请检查地址；Tailscale 域名需要两端在线并开启 MagicDNS。");
    default: throw RetryableError("无法连接主机，请检查地址、端口和网络。");
    }
}
}  // namespace

struct Http::Impl {
    Handle session;
};

// Cookie 由 WinHTTP 按会话句柄保存在内存里。
Http::Http() : impl_(new Impl{{WinHttpOpen(L"CC-Remote-Viewer", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0)}}) {
    if (!impl_->session) throw ViewerError("无法初始化网络。");
}

Http::~Http() = default;

HttpResponse Http::request(const std::string& method, const std::string& url,
                           const std::map<std::string, std::string>& headers, const std::string* body) {
    std::wstring target = wide(url), host(256, L'\0');
    URL_COMPONENTS parts = {};
    parts.dwStructSize = sizeof(parts);
    parts.lpszHostName = host.data();
    parts.dwHostNameLength = (DWORD)host.size();
    parts.dwUrlPathLength = (DWORD)-1;
    if (!WinHttpCrackUrl(target.c_str(), 0, 0, &parts)) throw ViewerError("主机地址无效。");
    const bool https = parts.nScheme == INTERNET_SCHEME_HTTPS;
    Handle connection{WinHttpConnect(impl_->session, host.c_str(), parts.nPort, 0)};
    if (!connection) fail();
    Handle request{WinHttpOpenRequest(connection, wide(method).c_str(), parts.lpszUrlPath, nullptr, nullptr, nullptr, https ? WINHTTP_FLAG_SECURE : 0)};
    if (!request) fail();
    const int limit = (int)timeoutMs, connecting = std::min(6000, limit);  // 解析、连接、发送、接收各自计时
    WinHttpSetTimeouts(request, connecting, connecting, limit, limit);
    // 默认会用当前 Windows 用户自动回应 NTLM 质询，冒充的主机能借此拿到凭据摘要，必须关掉。
    DWORD off = WINHTTP_DISABLE_REDIRECTS | WINHTTP_DISABLE_AUTHENTICATION;
    if (!WinHttpSetOption(request, WINHTTP_OPTION_DISABLE_FEATURE, &off, sizeof(off))) fail();
    std::wstring lines;
    for (const auto& [name, value] : headers) lines += wide(name + ": " + value + "\r\n");
    const DWORD size = body ? (DWORD)body->size() : 0;
    if (!WinHttpSendRequest(request, lines.empty() ? nullptr : lines.c_str(), (DWORD)-1L, body ? (void*)body->data() : nullptr, size, size, 0) ||
        !WinHttpReceiveResponse(request, nullptr))
        fail();

    HttpResponse response;
    DWORD status = 0, length = sizeof(status);
    if (!WinHttpQueryHeaders(request, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, nullptr, &status, &length, nullptr)) fail();
    response.status = (int)status;
    length = 0;
    WinHttpQueryHeaders(request, WINHTTP_QUERY_RAW_HEADERS_CRLF, nullptr, nullptr, &length, nullptr);
    std::wstring raw(length / sizeof(wchar_t), L'\0');
    if (length && WinHttpQueryHeaders(request, WINHTTP_QUERY_RAW_HEADERS_CRLF, nullptr, raw.data(), &length, nullptr)) {
        std::string text = narrow(raw);
        for (size_t from = 0, to; (to = text.find("\r\n", from)) != std::string::npos; from = to + 2) {
            std::string line = text.substr(from, to - from);
            size_t colon = line.find(':');
            if (colon == std::string::npos) continue;
            std::string name = line.substr(0, colon), value = line.substr(colon + 1);
            std::transform(name.begin(), name.end(), name.begin(), [](unsigned char c) { return (char)std::tolower(c); });
            value.erase(0, value.find_first_not_of(" \t"));
            response.headers[name] = value;
        }
    }
    for (char buffer[16384];;) {
        DWORD n = 0;
        if (!WinHttpReadData(request, buffer, sizeof(buffer), &n)) fail();
        if (!n) break;
        if (response.body.size() + n > kMaxBody) throw ViewerError("主机响应无效。");
        response.body.append(buffer, n);
    }
    return response;
}
