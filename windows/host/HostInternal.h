#pragma once
#include "DirectNetwork.h"
#include "rtc/Session.h"
#include "Tailnet.h"
#include "transfer/Transfer.h"
#include "updater/Updater.h"
#include "TailHTTP.h"
#include "SmallContainers.h"
#include "cc_pairing.h"
#include <chrono>
#include <cstdint>
#include <functional>
#include <mutex>
#include <optional>
#include <string>

namespace tv::host_detail {
using Req = http::Request;
using Res = http::Response;
struct Active {
    std::string owner, hostIP, clientId;
    bool direct = false;
    std::shared_ptr<Session> session;
    std::string pairedDevice; // proven by signature, empty otherwise
};
using SessionMap = tv::FlatMap<std::string, Active>;
struct AuthFailures {
    tv::FlatMap<std::string, std::vector<std::chrono::steady_clock::time_point>> byPeer;
    void clear() {
        byPeer.clear();
    }
};
struct Pairing {
    std::mutex mutex;
    cc_pairing_t core{};
    bool persist = false, prompts = false, asking = false;
    std::wstring path; // empty for the default location
    struct News { std::string id, name; };
    std::vector<News> news; // remembered, not yet announced
    bool telling = false;
};
struct HostState {
    bool test = false;
    bool physicalModes = false;
    int port = 0;
    std::string localHost;
    std::string localKey;
    std::wstring web;
    std::mutex mutex;
    Tailnet net;
    DirectConfig directCfg;
    std::string directError;
    std::string lastSessionError;
    std::string lastSessionErrorCode;
    uint64_t lastSessionErrorAtMs = 0;
    std::string lastVddInstallError;
    AuthFailures authFailures;
    Rtc rtc;
    Transfer transfer;
    updater::RemoteManager updaterMgr;
    SessionMap sessions;
    std::shared_ptr<Pairing> pairing;
    bool restorePending = false;
    std::optional<std::chrono::steady_clock::time_point> idleSince;
    std::function<bool(const Req&)> local;
    std::function<std::vector<Display>()> available;

    explicit HostState(std::wstring transferDir = {}) : transfer(std::move(transferDir)) {}
};
inline void recordSessionDiagLocked(HostState& state, const SessionDiag& d) {
    if (!d.error.empty()) {
        state.lastSessionError = d.error;
        state.lastSessionErrorCode = d.errorCode;
        state.lastSessionErrorAtMs = GetTickCount64();
    } else if (d.connectedAtMs > state.lastSessionErrorAtMs) {
        state.lastSessionError.clear();
        state.lastSessionErrorCode.clear();
    }
}
void reply(Res& res, const MutJsonDoc& body, int status = 200);
void replyEmpty(Res& res, int status = 200);
void replyError(Res& res, std::string_view msg, int status = 400);
void writeUpdateStatus(MutJsonVal out, const updater::RemoteSnapshot& s);
JsonDoc parseBody(const std::string& text);
std::string peerIP(const Req& req);
std::string directPeerIP(const Req& req);
bool isDirectCookieValid(const Req& req, const std::string& token);
// Cookie, or a device signature that is still trusted. Call with state.mutex held.
bool isDirectAuthorizedLocked(const Req& req, HostState& state);
void registerTailnetAuth(http::Server& server, HostState& state);
void registerDirectAuth(http::Server& srv, HostState& state);
void expireAuthFailures(HostState& state);
void registerSessionRoutes(http::Server& srv, bool isDirect, HostState& state);
void registerCommonRoutes(http::Server& srv, bool isDirect, HostState& state);

// HostPairing.cpp
enum class Proof { Valid, Rejected, Unavailable };
std::shared_ptr<Pairing> openPairing(bool persist, bool prompts, const std::wstring& path);
void closePairing(Pairing& pairing);
bool hasDeviceProof(const Req& r);
Proof checkDeviceProof(HostState& state, const Req& r, Res& res);
bool isPaired(HostState& state, const std::string& device);
void signAnswer(HostState& state, const Req& r, Res& res, const std::string& session, const std::string& offer,
                const std::string& answer);
void writePairingStatus(HostState& state, MutJsonVal out, bool direct, bool tailnet);
// Ends the sessions of devices that are no longer trusted.
void closeUnpairedSessions(HostState& state);
// Call after the passcode was replaced. False if a device could not be removed.
bool forgetDevices(HostState& state);
void registerPairingRoutes(http::Server& srv, bool isDirect, HostState& state);
} // namespace tv::host_detail
