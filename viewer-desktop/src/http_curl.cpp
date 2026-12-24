#include "http.h"

#include "endpoint.h"

#include <algorithm>
#include <cctype>
#include <curl/curl.h>

struct Http::Impl {
    CURL* curl = nullptr;
};

Http::Http() : impl_(new Impl) {
    static const CURLcode ready = curl_global_init(CURL_GLOBAL_DEFAULT);
    if (ready != CURLE_OK || !(impl_->curl = curl_easy_init())) throw ViewerError("无法初始化网络。");
}

Http::~Http() { curl_easy_cleanup(impl_->curl); }

static size_t onBody(char* data, size_t, size_t n, void* user) {
    auto& body = static_cast<HttpResponse*>(user)->body;
    if (body.size() + n > Http::kMaxBody) return 0;
    body.append(data, n);
    return n;
}

static size_t onHeader(char* data, size_t, size_t n, void* user) {
    std::string line(data, n);
    size_t colon = line.find(':');
    if (colon == std::string::npos) return n;
    std::string name = line.substr(0, colon), value = line.substr(colon + 1);
    std::transform(name.begin(), name.end(), name.begin(), [](unsigned char c) { return (char)std::tolower(c); });
    value.erase(0, value.find_first_not_of(" \t"));
    value.erase(value.find_last_not_of(" \t\r\n") + 1);
    static_cast<HttpResponse*>(user)->headers[name] = value;
    return n;
}

HttpResponse Http::request(const std::string& method, const std::string& url,
                           const std::map<std::string, std::string>& headers, const std::string* body) {
    CURL* c = impl_->curl;
    HttpResponse response;
    curl_slist* list = nullptr;
    for (const auto& [name, value] : headers) list = curl_slist_append(list, (name + ": " + value).c_str());
    curl_easy_reset(c);  // 保留连接和 Cookie
    curl_easy_setopt(c, CURLOPT_URL, url.c_str());
    curl_easy_setopt(c, CURLOPT_CUSTOMREQUEST, method.c_str());
    curl_easy_setopt(c, CURLOPT_HTTPHEADER, list);
    curl_easy_setopt(c, CURLOPT_COOKIEFILE, "");
    curl_easy_setopt(c, CURLOPT_PROXY, "");
    curl_easy_setopt(c, CURLOPT_FOLLOWLOCATION, 0L);
    curl_easy_setopt(c, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(c, CURLOPT_CONNECTTIMEOUT_MS, std::min(6000L, timeoutMs));
    curl_easy_setopt(c, CURLOPT_TIMEOUT_MS, timeoutMs);
    curl_easy_setopt(c, CURLOPT_WRITEFUNCTION, onBody);
    curl_easy_setopt(c, CURLOPT_WRITEDATA, &response);
    curl_easy_setopt(c, CURLOPT_HEADERFUNCTION, onHeader);
    curl_easy_setopt(c, CURLOPT_HEADERDATA, &response);
    if (body) {
        curl_easy_setopt(c, CURLOPT_POSTFIELDS, body->c_str());
        curl_easy_setopt(c, CURLOPT_POSTFIELDSIZE, (long)body->size());
    }
    CURLcode rc = curl_easy_perform(c);
    curl_slist_free_all(list);
    if (rc == CURLE_PEER_FAILED_VERIFICATION) throw ViewerError("HTTPS 证书校验失败，请检查主机证书和系统时间。");
    if (rc == CURLE_COULDNT_RESOLVE_HOST) throw RetryableError("找不到这台主机。请检查地址；Tailscale 域名需要两端在线并开启 MagicDNS。");
    if (rc != CURLE_OK) throw RetryableError("无法连接主机，请检查地址、端口和网络。");
    long status = 0;
    curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &status);
    response.status = (int)status;
    return response;
}
