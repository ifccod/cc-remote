#include "HostInternal.h"
#include "I18n.h"
#include "SettingsStore.h"
#include <bcrypt.h>
#include <wtsapi32.h>
#include <ctime>
#include <thread>

// Lock order: HostState::mutex, then Pairing::mutex.
namespace tv::host_detail {
namespace {
cc_pair_time_t pairNow() {
    return {static_cast<int64_t>(_time64(nullptr)), GetTickCount64() / 1000};
}
bool pairRandom(uint8_t* out, size_t len) {
    return BCryptGenRandom(nullptr, out, static_cast<ULONG>(len), BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0;
}
bool pairSave(void* ctx, const char* text, size_t len) {
    auto* self = static_cast<Pairing*>(ctx);
    return !self->persist || settings::writePairing({text, len}, self->path);
}

// WTSSendMessage shows the dialog in the user's session, also when this host runs as the SYSTEM service.
DWORD dialogSession() {
    DWORD session = 0;
    if (!ProcessIdToSessionId(GetCurrentProcessId(), &session) || session == 0) session = WTSGetActiveConsoleSessionId();
    return session;
}
int ask(const cc_pair_pending_t& item) {
    const DWORD session = dialogSession();
    const auto lang = resolvedLanguage();
    auto title = i18n::tr(lang, i18n::Key::PairTitle);
    // The code goes in first: a device name must not be able to supply a "{code}" of its own.
    auto text = i18n::format(i18n::tr(lang, i18n::Key::PairBodyFmt), L"{code}", i18n::toWide(item.code));
    text = i18n::format(std::move(text), L"{name}", i18n::toWide(item.name));
    DWORD answer = IDTIMEOUT;
    if (!WTSSendMessageW(WTS_CURRENT_SERVER_HANDLE, session, title.data(), DWORD(title.size() * sizeof(wchar_t)),
                         text.data(), DWORD(text.size() * sizeof(wchar_t)),
                         MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2 | MB_SETFOREGROUND | MB_TOPMOST,
                         CC_PAIR_PENDING_TTL_S, &answer, TRUE)) return IDTIMEOUT;
    return static_cast<int>(answer);
}

// One dialog at a time. The thread owns a reference, so a dialog left open cannot hold up shutdown.
void askNext(const std::shared_ptr<Pairing>& pairing) {
    {
        std::lock_guard lock(pairing->mutex);
        if (!pairing->prompts || pairing->asking) return;
        pairing->asking = true;
    }
    std::thread([pairing] {
        for (;;) {
            cc_pair_pending_t item{};
            {
                std::lock_guard lock(pairing->mutex);
                cc_pair_prune(&pairing->core, pairNow());
                for (size_t i = 0; i < pairing->core.npending && !item.revealed; ++i) {
                    auto& p = pairing->core.pending[i];
                    if (p.revealed && !p.prompted) {
                        p.prompted = true;
                        item = p;
                    }
                }
                if (!item.revealed) {
                    pairing->asking = false;
                    return;
                }
            }
            const int answer = ask(item);
            std::lock_guard lock(pairing->mutex);
            const cc_pair_device_t* device = nullptr;
            if (answer == IDYES) cc_pair_confirm(&pairing->core, pairNow(), item.id, nullptr, &device);
            else if (answer == IDNO) cc_pair_reject(&pairing->core, item.id);
        }
    }).detach();
}

// Says that a device now connects without the passcode, and offers to remove it. Waits for an answer
// however long that takes, so it is still there when someone returns to this PC.
void tellNext(const std::shared_ptr<Pairing>& pairing) {
    {
        std::lock_guard lock(pairing->mutex);
        if (!pairing->prompts) {
            pairing->news.clear();
            return;
        }
        if (pairing->telling || pairing->news.empty()) return;
        pairing->telling = true;
    }
    std::thread([pairing] {
        for (;;) {
            Pairing::News item;
            {
                std::lock_guard lock(pairing->mutex);
                if (pairing->news.empty() || !pairing->prompts) {
                    pairing->telling = false;
                    return;
                }
                item = std::move(pairing->news.front());
                pairing->news.erase(pairing->news.begin());
            }
            const auto lang = resolvedLanguage();
            auto title = i18n::tr(lang, i18n::Key::TrustedDevices);
            auto text = i18n::format(i18n::tr(lang, i18n::Key::PairNewsFmt), L"{name}", i18n::toWide(item.name));
            DWORD answer = IDYES;
            if (!WTSSendMessageW(WTS_CURRENT_SERVER_HANDLE, dialogSession(), title.data(), DWORD(title.size() * sizeof(wchar_t)),
                                 text.data(), DWORD(text.size() * sizeof(wchar_t)),
                                 MB_YESNO | MB_ICONINFORMATION | MB_TOPMOST, 0, &answer, TRUE)) continue;
            if (answer != IDNO) continue;
            std::lock_guard lock(pairing->mutex);
            cc_pair_revoke(&pairing->core, item.id.c_str()); // the host's maintenance loop then ends its sessions
        }
    }).detach();
}

std::string b64(const uint8_t key[32]) {
    char out[CC_B64_32];
    cc_b64_encode(key, 32, out);
    return out;
}
std::string fingerprint(const uint8_t key[32]) {
    uint8_t digest[32];
    char out[CC_HEX_32];
    cc_sha256(key, 32, digest);
    cc_hex32(digest, out);
    return out;
}
std::string when(int64_t t) {
    char out[21];
    cc_iso8601(t, out);
    return out;
}
void writeDevice(MutJsonVal out, const cc_pair_device_t& d, bool withKey) {
    out.set("id", d.id).set("name", d.name).set("fingerprint", fingerprint(d.key)).set("pairedAt", when(d.paired_at));
    if (withKey) out.set("publicKey", b64(d.key));
}
void replyCode(Res& res, std::string_view msg, const char* code, int status, bool authRequired = false) {
    auto doc = MutJsonDoc::object();
    doc.root().set("error", msg).set("code", code);
    if (authRequired) doc.root().set("authRequired", true);
    reply(res, doc, status);
}
void replyPairingUnavailable(Res& res) {
    replyCode(res, "Pairing identity is unavailable.", "pairing_unavailable", 503);
}
const char* statusMessage(int status, std::string_view action) {
    if (status == 400) return "Invalid pairing device identity.";
    if (status == 403) return action == "reveal" ? "Pairing commitment does not match."
                                                 : "Pairing confirmation code does not match.";
    if (status == 404) return action == "revoke" ? "Trusted device not found." : "Pairing request expired.";
    if (status == 409) return action == "reveal" ? "Pairing request was already revealed."
                                                 : "Too many trusted devices. Remove one first.";
    return "The pairing change could not be saved.";
}
} // namespace

std::shared_ptr<Pairing> openPairing(bool persist, bool prompts, const std::wstring& path) {
    auto pairing = std::make_shared<Pairing>();
    pairing->persist = persist;
    pairing->prompts = prompts;
    pairing->path = path;
    std::string text;
    bool missing = !persist;
    const bool readable = persist && settings::readPairing(text, missing, path);
    if (!(readable || missing) ||
        !cc_pair_load(&pairing->core, readable ? text.data() : nullptr, text.size(), pairRandom, pairSave, pairing.get()))
        OutputDebugStringW(L"CC Remote: the stored pairing identity is unreadable; pairing is unavailable\n");
    SecureZeroMemory(text.data(), text.size());
    return pairing;
}

void closePairing(Pairing& pairing) {
    std::lock_guard lock(pairing.mutex);
    pairing.prompts = false;
    cc_pair_wipe(&pairing.core);
}

bool hasDeviceProof(const Req& r) {
    for (const char* name : {"X-TailRemote-Device-ID", "X-TailRemote-Device-Timestamp", "X-TailRemote-Device-Nonce",
                             "X-TailRemote-Device-Signature"})
        if (r.get_header_value(name).empty()) return false;
    return true;
}

// Runs once the body has been read. Returns the device ID in r.pairedDevice, or answers the request.
Proof checkDeviceProof(HostState& state, const Req& r, Res& res) {
    auto& pairing = *state.pairing;
    cc_pair_proof_t proof = CC_PROOF_INVALID;
    const auto id = r.get_header_value("X-TailRemote-Device-ID");
    // A streamed body has not been read here, so its signature cannot cover it.
    const bool complete = r.body.size() == r.contentLength && !r.has_header("Transfer-Encoding");
    {
        std::lock_guard lock(pairing.mutex);
        if (!pairing.core.ready) {
            replyPairingUnavailable(res);
            return Proof::Unavailable;
        }
        if (complete)
            proof = cc_pair_verify(&pairing.core, pairNow(), id.c_str(),
                                   r.get_header_value("X-TailRemote-Device-Timestamp").c_str(),
                                   r.get_header_value("X-TailRemote-Device-Nonce").c_str(), r.method.c_str(),
                                   r.target.c_str(), r.body.data(), r.body.size(),
                                   r.get_header_value("X-TailRemote-Device-Signature").c_str(), true);
    }
    if (proof == CC_PROOF_VALID) {
        r.pairedDevice = id;
        return Proof::Valid;
    }
    if (proof == CC_PROOF_REVOKED)
        replyCode(res, "Trusted device proof has been revoked.", "pairing_revoked", 401, true);
    else
        replyCode(res, "Trusted device proof is invalid.", "pairing_invalid", 401, true);
    return Proof::Rejected;
}

bool isPaired(HostState& state, const std::string& device) {
    std::lock_guard lock(state.pairing->mutex);
    return cc_pair_find(&state.pairing->core, device.c_str()) != nullptr;
}

void signAnswer(HostState& state, const Req& r, Res& res, const std::string& session, const std::string& offer,
                const std::string& answer) {
    char signature[CC_B64_64];
    std::lock_guard lock(state.pairing->mutex);
    if (cc_pair_sign_answer(&state.pairing->core, session.c_str(), offer.c_str(), answer.c_str(),
                            r.get_header_value("X-TailRemote-Device-Nonce").c_str(), signature))
        res.set_header("X-TailRemote-Host-Signature", signature);
}

void writePairingStatus(HostState& state, MutJsonVal out, bool direct, bool tailnet) {
    std::lock_guard lock(state.pairing->mutex);
    const bool ready = state.pairing->core.ready;
    out.set("pairingSupported", ready).set("pairingState", ready ? "ready" : "unavailable");
    if (ready) out.set("pairingHostFingerprint", fingerprint(state.pairing->core.key));
    if (ready && direct) out.set("pairingByPasscode", true);
    if (ready && tailnet) out.set("pairingByAccount", true);
}

void closeUnpairedSessions(HostState& state) {
    std::vector<std::shared_ptr<Session>> closed; // released outside the lock
    {
        std::lock_guard lock(state.mutex);
        for (auto it = state.sessions.begin(); it != state.sessions.end();) {
            if (!it->second.pairedDevice.empty() && !isPaired(state, it->second.pairedDevice)) {
                closed.push_back(std::move(it->second.session));
                it = state.sessions.erase(it);
            } else {
                ++it;
            }
        }
    }
    // Otherwise the viewer sees a frozen picture until its media times out.
    for (const auto& s : closed) s->sendMessage("pairing-revoked");
}

bool forgetDevices(HostState& state) {
    bool ok = true;
    {
        std::lock_guard lock(state.pairing->mutex);
        auto& core = state.pairing->core;
        while (ok && core.ready && core.ndevices > 0) {
            const std::string id = core.devices[core.ndevices - 1].id;
            ok = cc_pair_revoke(&core, id.c_str()) == 200;
        }
    }
    closeUnpairedSessions(state);
    return ok;
}

void registerPairingRoutes(http::Server& srv, bool isDirect, HostState& state) {
    auto isLocal = [&state, isDirect](const Req& r) { return !isDirect && state.local(r); };

    srv.Get("/api/pairing", [&state, isLocal](const Req& r, Res& res) {
        const bool local = isLocal(r);
        auto caller = r.get_header_value("X-TailRemote-Pairing-Device-ID");
        if (caller.empty()) caller = r.pairedDevice;
        std::lock_guard lock(state.pairing->mutex);
        auto& core = state.pairing->core;
        if (!core.ready) return replyPairingUnavailable(res);
        cc_pair_prune(&core, pairNow());
        auto doc = MutJsonDoc::object();
        auto out = doc.root();
        out.set("supported", true).set("hostPublicKey", b64(core.key)).set("hostFingerprint", fingerprint(core.key));
        auto devices = out.addArr("devices");
        if (local) {
            for (size_t i = 0; i < core.ndevices; ++i) writeDevice(devices.pushObj(), core.devices[i], true);
            auto pending = out.addArr("pending");
            for (size_t i = 0; i < core.npending; ++i) {
                const auto& p = core.pending[i];
                pending.pushObj().set("id", p.id).set("deviceID", p.device_id).set("name", p.name)
                    .set("fingerprint", fingerprint(p.key)).set("code", p.code).set("expiresAt", when(p.expires_at));
            }
        } else {
            const auto* self = cc_pair_find(&core, caller.c_str());
            if (self) writeDevice(devices.pushObj(), *self, false);
            out.set("trusted", self != nullptr);
        }
        reply(res, doc);
    });

    auto change = [&state, isLocal, isDirect](std::string_view action, const Req& r, Res& res) {
        if ((action == "confirm" || action == "revoke") && !isLocal(r))
            return replyError(res, "This must be done on the host.", 403);
        JsonDoc bodyDoc;
        if (action != "revoke") {
            bodyDoc = parseBody(r.body);
            if (!bodyDoc.isObject()) return replyError(res, "Invalid JSON body", 400);
        }
        auto body = bodyDoc.root();
        const bool withPasscode = action == "reveal" && body.contains("passcode");
        if (withPasscode && !body["passcode"].isString()) return replyError(res, "Invalid passcode.", 400);
        const bool withAccount = action == "reveal" && body.contains("account");
        if (withAccount && (withPasscode || !body.boolean("account", false))) return replyError(res, "Invalid account.", 400);
        const char* why = "unavailable";
        if (withAccount && !isDirect && !isLocal(r) && r.pairedDevice.empty()) {
            const auto same = sameTailscaleAccount(peerIP(r)); // the address comes from tailscaled; asked before any lock is taken
            why = !same ? "unavailable" : *same ? nullptr : "account";
        }
        auto doc = MutJsonDoc::object();
        auto out = doc.root();
        int status = 200;
        {
            // Held together, so the passcode cannot be replaced between checking it and remembering the device.
            std::unique_lock stateLock(state.mutex, std::defer_lock);
            if (withPasscode) stateLock.lock();
            std::lock_guard lock(state.pairing->mutex);
            auto& core = state.pairing->core;
            if (!core.ready) return replyPairingUnavailable(res);
            const cc_pair_pending_t* p = nullptr;
            if (action == "request") {
                status = cc_pair_request(&core, pairNow(), body.str("deviceID").c_str(), body.str("name").c_str(),
                                         body.str("publicKey").c_str(), body.str("commitment").c_str(), &p);
                if (status == 200)
                    out.set("requestID", p->id).set("deviceID", p->device_id).set("name", p->name)
                        .set("hostPublicKey", b64(core.key)).set("hostFingerprint", fingerprint(core.key))
                        .set("deviceFingerprint", fingerprint(p->key)).set("hostNonce", b64(p->host_nonce))
                        .set("expiresAt", when(p->expires_at));
            } else if (action == "reveal") {
                status = cc_pair_reveal(&core, pairNow(), r.segment.c_str(), body.str("nonce").c_str(), &p);
                out.set("requestID", r.segment).set("revealed", true);
                if (status == 200 && (withPasscode || withAccount)) {
                    // Tailnet and signed requests never proved the passcode; they must not get to guess it here.
                    if (withPasscode && isDirect && r.pairedDevice.empty())
                        why = directTokenMatches(body.str("passcode"), state.directCfg.token) ? nullptr : "passcode";
                    if (why) {
                        cc_pair_reject(&core, r.segment.c_str());
                    } else {
                        const cc_pair_device_t* fresh = nullptr;
                        why = cc_pair_remember(&core, pairNow(), r.segment.c_str(), body.num("timestamp", -1), &fresh);
                        if (fresh) state.pairing->news.push_back({fresh->id, fresh->name});
                    }
                    out.set("trusted", why == nullptr);
                    if (why) out.set("reason", why);
                }
            } else if (action == "confirm") {
                const cc_pair_device_t* d = nullptr;
                const auto code = body.str("code");
                status = cc_pair_confirm(&core, pairNow(), r.segment.c_str(), body["code"].isString() ? code.c_str() : nullptr, &d);
                if (status == 200) {
                    out.set("ok", true);
                    writeDevice(out.addObj("device"), *d, true);
                }
            } else {
                status = cc_pair_revoke(&core, r.segment.c_str());
                out.set("ok", true).set("revoked", r.segment);
            }
        }
        if (status != 200) return replyError(res, statusMessage(status, action), status);
        if (withPasscode || withAccount) tellNext(state.pairing);
        else if (action == "reveal") askNext(state.pairing);
        if (action == "revoke") closeUnpairedSessions(state);
        reply(res, doc);
    };
    srv.Post("/api/pairing/request", [change](const Req& r, Res& res) { change("request", r, res); });
    srv.Post("/api/pairing/{id}/reveal", [change](const Req& r, Res& res) { change("reveal", r, res); });
    srv.Post("/api/pairing/{id}/confirm", [change](const Req& r, Res& res) { change("confirm", r, res); });
    srv.Delete("/api/pairing/{id}/revoke", [change](const Req& r, Res& res) { change("revoke", r, res); });
}
} // namespace tv::host_detail
