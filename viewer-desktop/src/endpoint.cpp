#include "endpoint.h"

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <vector>

namespace {
const char* const kInvalid = "请输入主机复制的直连链接，或地址和口令。";

std::string trim(const std::string& s) {
    const char* blank = " \t\r\n";
    size_t a = s.find_first_not_of(blank);
    return a == std::string::npos ? "" : s.substr(a, s.find_last_not_of(blank) - a + 1);
}

std::string lower(std::string s) {
    for (char& c : s) c = (char)std::tolower((unsigned char)c);
    return s;
}

bool looksLikeCode(const std::string& raw) {
    int n = 0;
    for (unsigned char c : raw) {
        if (std::isspace(c) || c == '-') continue;
        if (c >= 128 || !std::isalnum(c)) return false;
        ++n;
    }
    return n == 6;
}

bool looksLikeLink(const std::string& value) {
    std::string s = lower(value);
    auto has = [&](const char* part) { return s.find(part) != std::string::npos; };
    return has("://") || ((has(".") || has(":")) && (has("/t/") || has("?token=")));
}

int hex(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    c = (char)std::tolower((unsigned char)c);
    return c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
}

std::string percentDecode(const std::string& s) {
    std::string out;
    for (size_t i = 0; i < s.size(); ++i) {
        if (s[i] != '%') { out += s[i]; continue; }
        if (i + 2 >= s.size() || hex(s[i + 1]) < 0 || hex(s[i + 2]) < 0) throw ViewerError(kInvalid);
        out += (char)(hex(s[i + 1]) * 16 + hex(s[i + 2]));
        i += 2;
    }
    return out;
}

std::vector<std::string> split(const std::string& s, char by) {
    std::vector<std::string> out;
    size_t from = 0;
    while (from <= s.size()) {
        size_t to = std::min(s.find(by, from), s.size());
        if (to > from) out.push_back(s.substr(from, to - from));
        from = to + 1;
    }
    return out;
}
}  // namespace

std::string Endpoint::origin() const {
    std::string s = scheme + "://" + host;
    return port == (scheme == "https" ? 443 : 80) ? s : s + ":" + std::to_string(port);
}

Endpoint Endpoint::parse(const std::string& address, const std::string& code) {
    const std::string raw = trim(address), given = trim(code);
    if (looksLikeLink(given)) {
        // 口令栏里粘贴了整条链接：不能把它当口令发给地址栏里的主机。
        Endpoint pasted = parse(given, "");
        if (!raw.empty() && parse(raw, "").origin() != pasted.origin())
            throw ViewerError("链接和已选主机的地址不同，请将完整链接粘贴到地址栏。");
        if (pasted.token.empty()) throw ViewerError("链接不含口令，请将地址填入地址栏。");
        return pasted;
    }
    if (raw.empty() || looksLikeCode(raw)) throw ViewerError("请输入主机地址，或粘贴主机复制的完整链接。");

    Endpoint e;
    size_t mark = raw.find("://");
    const bool bare = mark == std::string::npos;
    e.scheme = bare ? "http" : lower(raw.substr(0, mark));
    std::string rest = bare ? raw : raw.substr(mark + 3);
    if ((e.scheme != "http" && e.scheme != "https") || rest.find('#') != std::string::npos) throw ViewerError(kInvalid);

    std::string query, path;
    bool hasQuery = false;
    if (size_t q = rest.find('?'); q != std::string::npos) { hasQuery = true; query = rest.substr(q + 1); rest.resize(q); }
    if (size_t p = rest.find('/'); p != std::string::npos) { path = rest.substr(p); rest.resize(p); }
    if (rest.find('[') != std::string::npos || std::count(rest.begin(), rest.end(), ':') > 1)
        throw ViewerError("当前使用 IPv4 模式，请输入 IPv4 地址或 Tailscale 域名。");
    if (size_t c = rest.find(':'); c != std::string::npos) {
        std::string digits = rest.substr(c + 1);
        if (digits.empty() || digits.size() > 5 || !std::all_of(digits.begin(), digits.end(), [](unsigned char d) { return std::isdigit(d); }))
            throw ViewerError(kInvalid);
        e.port = std::atoi(digits.c_str());
        if (e.port < 1 || e.port > 65535) throw ViewerError(kInvalid);
        rest.resize(c);
    }
    e.host = lower(rest);
    if (e.host.empty() || e.host.size() > 253 ||
        !std::all_of(e.host.begin(), e.host.end(), [](unsigned char c) { return c < 128 && (std::isalnum(c) || c == '.' || c == '-' || c == '_'); }))
        throw ViewerError(kInvalid);

    const std::string suffix = ".ts.net";
    e.tailnet = e.host.size() > suffix.size() && e.host.compare(e.host.size() - suffix.size(), suffix.size(), suffix) == 0;
    if (e.tailnet && ((!bare && e.scheme != "https") || e.port == 7444))
        throw ViewerError("请使用 Tailscale 卡片的 HTTPS 域名链接。直连请用 IP 地址和口令。");

    std::vector<std::string> parts = split(path, '/');
    if (parts.size() == 2 && lower(parts[0]) == "t" && !hasQuery) {
        e.token = percentDecode(parts[1]);
    } else if (parts.empty()) {
        std::vector<std::string> tokens;
        for (const std::string& item : split(query, '&'))
            if (item == "token" || item.rfind("token=", 0) == 0) tokens.push_back(item.size() > 6 ? percentDecode(item.substr(6)) : "");
        if (tokens.size() > 1 || (tokens.size() == 1 && tokens[0].empty())) throw ViewerError(kInvalid);
        e.token = tokens.empty() ? given : tokens[0];
    } else {
        throw ViewerError(kInvalid);
    }
    if (e.token.size() > 256) throw ViewerError(kInvalid);
    if (e.tailnet && !e.token.empty()) throw ViewerError("Tailscale HTTPS 使用设备身份，请清空口令并粘贴完整链接。");
    if (e.tailnet) e.scheme = "https";
    if (!e.port) e.port = bare ? (e.tailnet ? 7443 : 7444) : (e.scheme == "https" ? 443 : 80);
    return e;
}
