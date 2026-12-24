// CC 远程控制端（Windows / Linux）：输入地址，连上主机，显示画面，发送键鼠。
#include "api.h"
#include "clipboard.h"
#include "session.h"
#include "state.h"

#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>
#ifdef _WIN32
#include <windows.h>
#endif
#include <backends/imgui_impl_sdl3.h>
#include <backends/imgui_impl_sdlrenderer3.h>
#include <imgui.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <map>
#include <memory>
#include <mutex>
#include <optional>

namespace {
Uint32 wakeEvent;

void wakeUp() {
    SDL_Event e = {};
    e.type = wakeEvent;
    SDL_PushEvent(&e);
}

// 正在连接的主机。网络请求在后台线程，界面随时可以取消。
struct Connection {
    std::atomic<bool> cancelled{false};
    std::unique_ptr<HostApi> api;
    std::unique_ptr<Session> session;
    std::unique_ptr<ClipboardSync> clipboard;  // 画面出来后由界面线程创建
    HostInfo host;
    std::string sessionID, title, codec;
    std::string note;  // 主机没记住本机的原因，出画面后告诉用户
    bool verified = false;  // 本次会话的主机身份已由证书或配对签名核实

    std::mutex mutex;  // 保护 done、error、forget
    bool done = false, retry = false;  // retry：错误可能是暂时的
    bool needsCode = false;            // 主机不再记得本机，要重新输口令
    std::string error, forget;  // forget 为可以忘记的旧配对指纹

    enum class Pair { None, Asking, Waiting, Done, Failed };
    std::mutex apiMutex;   // 画面出来以后，配对和结束会话都要用 api
    std::mutex pairMutex;  // 保护以下成员
    std::string displayID, displayError;
    bool switching = false;
    Pair pair = Pair::None;
    std::string pairText;  // 配对码或错误
    unsigned pairRun = 0;  // 每次发起或取消加一，旧线程据此退出
    std::atomic<bool> pairChanged{false};

    // 后台结束会话，不让界面等网络。
    static void close(std::shared_ptr<Connection> c) {
        c->cancelled = true;
        if (c->clipboard) c->clipboard->stop();
        std::thread([c = std::move(c)]() mutable {
            for (;;) {
                std::unique_lock lock(c->mutex);
                if (c->done) break;
                lock.unlock();
                SDL_Delay(20);
            }
            c->clipboard.reset();
            c->session.reset();
            std::lock_guard lock(c->apiMutex);
            if (c->api && !c->sessionID.empty()) c->api->retire(c->sessionID);
        }).detach();
    }

    // run 过期时返回 false，不改状态。
    bool setPair(unsigned run, Pair state, const std::string& text = "") {
        {
            std::lock_guard lock(pairMutex);
            if (cancelled || run != pairRun) return false;
            pair = state;
            pairText = text;
        }
        pairChanged = true;
        wakeUp();
        return true;
    }

    // 上一次切换没完成时不叠加。自动跟随失败时不打扰用户。
    static void switchDisplay(std::shared_ptr<Connection> c, const std::string& id, bool automatic) {
        {
            std::lock_guard lock(c->pairMutex);
            if (c->switching || c->displayID == id) return;
            c->switching = true;
            c->displayError.clear();
        }
        std::thread([c, id, automatic] {
            std::string error;
            try {
                std::lock_guard lock(c->apiMutex);
                if (!c->cancelled) c->api->switchDisplay(c->sessionID, id);
            } catch (const std::exception& e) {
                error = e.what();
            }
            {
                std::lock_guard lock(c->pairMutex);
                c->switching = false;
                if (error.empty()) c->displayID = id;
                else if (!automatic) c->displayError = "切换屏幕失败：" + error;
            }
            if (!automatic) c->pairChanged = true;
            wakeUp();
        }).detach();
    }

    void stopPairing() {
        std::lock_guard lock(pairMutex);
        ++pairRun;
        pair = Pair::None;
        pairText.clear();
        pairChanged = true;
    }

    static void startPairing(std::shared_ptr<Connection> c) {
        unsigned run;
        {
            std::lock_guard lock(c->pairMutex);
            run = ++c->pairRun;
        }
        c->setPair(run, Pair::Asking);
        std::thread([c, run] {
            try {
                std::string code;
                {
                    std::lock_guard lock(c->apiMutex);
                    code = c->api->requestPairing();
                }
                // 主机允许后本机出现在它的可信列表；轮询到过期为止。
                for (int second = 0; second < 300; ++second) {
                    if (!c->setPair(run, Pair::Waiting, code)) return;
                    SDL_Delay(1000);
                    std::lock_guard lock(c->apiMutex);
                    {
                        std::lock_guard state(c->pairMutex);
                        if (c->cancelled || run != c->pairRun) return;
                    }
                    if (c->api->pollPairing()) {
                        c->setPair(run, Pair::Done);
                        return;
                    }
                }
                c->setPair(run, Pair::Failed, "主机一直没有允许，请重新发起。");
            } catch (const std::exception& e) {
                c->setPair(run, Pair::Failed, e.what());
            }
        }).detach();
    }

    static std::shared_ptr<Connection> open(const Endpoint& endpoint) {
        auto c = std::make_shared<Connection>();
        c->title = endpoint.host;
        c->verified = endpoint.scheme == "https";
        std::thread([c, endpoint] {
            std::string error, forget;
            bool retry = false, needsCode = false;
            try {
                c->api = std::make_unique<HostApi>(endpoint);
                c->host = c->api->load(endpoint.token);
                if (!c->host.name.empty()) c->title = c->host.name;
                if (!c->cancelled) c->note = c->api->remember(endpoint.token);
                if (!c->cancelled) {
                    c->session = std::make_unique<Session>(wakeUp);
                    const std::string offer = c->session->offer("H265");
                    const Display& display = c->host.defaultDisplay();
                    c->displayID = display.id;
                    Answer answer = c->api->offer(display, offer, "H265");
                    c->sessionID = answer.sessionID;
                    c->codec = answer.sdp.find(" H265/90000") != std::string::npos ? "H.265" : "H.264";
                    c->verified |= c->api->paired();
                    if (!c->cancelled) c->session->apply(ipv4Answer(answer.sdp));
                }
            } catch (const RevokedError& e) {
                error = e.what();
                needsCode = true;
            } catch (const PairingError& e) {
                error = e.what();
                forget = e.fingerprint;
            } catch (const RetryableError& e) {
                error = e.what();
                retry = true;
            } catch (const std::exception& e) {
                error = e.what();
            }
            {
                std::lock_guard lock(c->mutex);
                c->error = error;
                c->forget = forget;
                c->retry = retry;
                c->needsCode = needsCode;
                c->done = true;
            }
            wakeUp();
        }).detach();
        return c;
    }
};

std::string findFont() {
#ifdef _WIN32
    const char* root = SDL_getenv("WINDIR");
    const std::string fonts = std::string(root ? root : "C:\\Windows") + "\\Fonts\\";
    const std::string candidates[] = {fonts + "msyh.ttc", fonts + "simhei.ttf", fonts + "simsun.ttc", fonts + "segoeui.ttf"};
#else
    if (FILE* p = popen("fc-match -f '%{file}' ':lang=zh-cn' 2>/dev/null", "r")) {
        char path[1024] = "";
        size_t n = fread(path, 1, sizeof(path) - 1, p);
        pclose(p);
        path[n] = 0;
        if (SDL_GetPathInfo(path, nullptr)) return path;
    }
    const std::string candidates[] = {"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
                                      "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc"};
#endif
    for (const std::string& f : candidates)
        if (SDL_GetPathInfo(f.c_str(), nullptr)) return f;
    return "";
}

// 本机剪贴板里可以交给主机的文本。密码管理器标记的内容不离开本机。
std::optional<std::string> shareableText() {
#ifdef _WIN32
    if (IsClipboardFormatAvailable(RegisterClipboardFormatW(L"ExcludeClipboardContentFromMonitorProcessing"))) return std::nullopt;
    if (const UINT history = RegisterClipboardFormatW(L"CanIncludeInClipboardHistory"); IsClipboardFormatAvailable(history)) {
        if (!OpenClipboard(nullptr)) return std::nullopt;
        const HANDLE h = GetClipboardData(history);
        const DWORD* allowed = h && GlobalSize(h) >= sizeof(DWORD) ? (const DWORD*)GlobalLock(h) : nullptr;
        const bool secret = allowed && *allowed == 0;
        if (allowed) GlobalUnlock(h);
        CloseClipboard();
        if (secret) return std::nullopt;
    }
#else
    if (SDL_HasClipboardData("x-kde-passwordManagerHint")) return std::nullopt;
#endif
    char* text = SDL_GetClipboardText();
    std::string out = text ? text : "";
    SDL_free(text);
    return out;
}

uint8_t remoteMods(SDL_Keymod m) {
    return (uint8_t)((m & SDL_KMOD_SHIFT ? RemoteInput::Shift : 0) | (m & SDL_KMOD_CTRL ? RemoteInput::Control : 0) |
                     (m & SDL_KMOD_ALT ? RemoteInput::Alt : 0) | (m & SDL_KMOD_GUI ? RemoteInput::Meta : 0) |
                     (m & SDL_KMOD_CAPS ? RemoteInput::CapsLock : 0));
}

class App {
public:
    bool start() {
        SDL_SetAppMetadata("CC 远程控制端", CC_VERSION, "com.ifccod.ccremote.viewer");
        if (!SDL_Init(SDL_INIT_VIDEO)) return false;
        settings_ = Settings::load();
        SDL_InitSubSystem(SDL_INIT_AUDIO);  // 没有声音设备也能用
        wakeEvent = SDL_RegisterEvents(1);
        // 按可用工作区缩小，标题栏和任务栏都要留出来。
        SDL_Rect area = {0, 0, 1280, 800};
        SDL_GetDisplayUsableBounds(SDL_GetPrimaryDisplay(), &area);
        const int title = 40, w = std::min(1100, area.w - 40), h = std::min(700, area.h - title - 40);
        if (!SDL_CreateWindowAndRenderer("CC 远程", w, h, SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY | SDL_WINDOW_HIDDEN, &window_, &renderer_)) return false;
        SDL_SetWindowPosition(window_, area.x + (area.w - w) / 2, area.y + title + (area.h - title - h) / 2);  // 位置不含标题栏
        SDL_ShowWindow(window_);
        SDL_SetRenderVSync(renderer_, 1);
        ImGui::CreateContext();
        ImGui::GetIO().IniFilename = nullptr;
        ImGui::StyleColorsDark();
        ImGuiStyle& style = ImGui::GetStyle();
        style.WindowRounding = style.FrameRounding = 6;
        style.FramePadding = {10, 7};
        const float scale = std::max(1.f, SDL_GetWindowDisplayScale(window_) / SDL_GetWindowPixelDensity(window_));
        style.ScaleAllSizes(scale);
        style.FontScaleDpi = scale;
        style.FontSizeBase = 18;
        if (std::string font = findFont(); !font.empty()) ImGui::GetIO().Fonts->AddFontFromFileTTF(font.c_str());
        ImGui_ImplSDL3_InitForSDLRenderer(window_, renderer_);
        ImGui_ImplSDLRenderer3_Init(renderer_);
        input_.send = [this](const RemoteInput::Bytes& data, bool replaceable) {
            if (streaming()) connection_->session->send(data, replaceable);
        };
        return true;
    }

    void run() {
        int redraw = 3;  // ImGui 需要多画几帧才稳定
        while (!quit_) {
            SDL_Event e;
            // 有输入框时按 500 ms 刷新光标；看画面时只在有事件时醒来。
            bool woke = SDL_WaitEventTimeout(&e, redraw > 0 ? 0 : streaming() ? 1000 : 500);
            checkClipboard();
            if (woke) do handle(e); while (SDL_PollEvent(&e));
            if (update() || !streaming()) redraw = std::max(redraw, 1);
            if (interface_) redraw = 3;
            interface_ = false;
            if (redraw > 0) { --redraw; draw(); }
        }
        disconnect("");
        SDL_Delay(300);  // 给结束会话的请求一点时间
        SDL_DestroyTexture(texture_);
        ImGui_ImplSDLRenderer3_Shutdown();
        ImGui_ImplSDL3_Shutdown();
        ImGui::DestroyContext();
        SDL_Quit();
    }

private:
    bool streaming() const { return live_ && connection_; }

    void connect() {
        try {
            const Endpoint endpoint = Endpoint::parse(address_, code_);
            // 链接里可能带口令，只留下地址。
            SDL_memset(address_, 0, sizeof(address_));
            SDL_strlcpy(address_, endpoint.origin().c_str(), sizeof(address_));
            status_ = "正在连接…";
            forget_.clear();
            connection_ = Connection::open(endpoint);
            started_ = SDL_GetTicks();
            endpoint_ = endpoint;
            endpoint_.token.clear();  // 重连只靠配对或 HTTPS，不留口令
        } catch (const std::exception& e) {
            status_ = e.what();
        }
        SDL_memset(code_, 0, sizeof(code_));  // 口令只用一次，不留在界面里
    }

    // 在声音设备的线程里运行，按实际播放进度取数据；多备 20 ms，取不到就让设备播静音。
    static void SDLCALL feedAudio(void* session, SDL_AudioStream* stream, int, int total) {
        const int target = total + AudioJitter::kSamples * 8;
        for (int queued; (queued = SDL_GetAudioStreamQueued(stream)) < target;) {
            const std::vector<float> pcm = static_cast<Session*>(session)->pullAudio(queued > 0);
            if (pcm.empty() || !SDL_PutAudioStreamData(stream, pcm.data(), (int)(pcm.size() * sizeof(float)))) break;
        }
    }

    // 把本机新复制的文本交给主机。只在窗口有焦点、也就是正在控制主机时调用。
    void pushClipboard() {
        if (streaming() && connection_->clipboard && (SDL_GetWindowFlags(window_) & SDL_WINDOW_INPUT_FOCUS)) connection_->clipboard->push(clipChange_, shareableText);
    }

    // SDL 在 Windows 上只在窗口得失焦点时检查剪贴板，所以每次醒来自己比对序号。别的程序还占着剪贴板时下次再看。
    void checkClipboard() {
#ifdef _WIN32
        const DWORD now = GetClipboardSequenceNumber();
        if (now == clipSeq_ || !OpenClipboard(nullptr)) return;
        CloseClipboard();
        clipSeq_ = now;
        ++clipChange_;
        pushClipboard();
#endif
    }

    void pullClipboard() {
        if (connection_->clipboard) connection_->clipboard->pull(clipChange_);
    }

    void writeClipboard(const std::string& text) {
        SDL_SetClipboardText(text.c_str());
#ifdef _WIN32
        clipSeq_ = GetClipboardSequenceNumber();  // 自己写入的不算本机新复制
#endif
    }

    // 画面上用本机的硬件光标显示远端形状；工具条和黑边上用普通箭头。
    void showCursor() {
        std::string shape = "default";
        if (streaming() && inside_ && onPicture_ && !overBar_) shape = connection_->session->cursor();
        if (shape == shape_) return;
        shape_ = shape;
        if (shape == "none") { SDL_HideCursor(); return; }
        static const std::map<std::string, SDL_SystemCursor> known = {
            {"text", SDL_SYSTEM_CURSOR_TEXT}, {"pointer", SDL_SYSTEM_CURSOR_POINTER}, {"crosshair", SDL_SYSTEM_CURSOR_CROSSHAIR},
            {"wait", SDL_SYSTEM_CURSOR_WAIT}, {"progress", SDL_SYSTEM_CURSOR_PROGRESS}, {"not-allowed", SDL_SYSTEM_CURSOR_NOT_ALLOWED},
            {"move", SDL_SYSTEM_CURSOR_MOVE}, {"grab", SDL_SYSTEM_CURSOR_POINTER}, {"grabbing", SDL_SYSTEM_CURSOR_MOVE},
            {"ew-resize", SDL_SYSTEM_CURSOR_EW_RESIZE}, {"ns-resize", SDL_SYSTEM_CURSOR_NS_RESIZE},
            {"nwse-resize", SDL_SYSTEM_CURSOR_NWSE_RESIZE}, {"nesw-resize", SDL_SYSTEM_CURSOR_NESW_RESIZE}};
        const auto it = known.find(shape);
        const SDL_SystemCursor id = it == known.end() ? SDL_SYSTEM_CURSOR_DEFAULT : it->second;
        if (!cursors_[id]) cursors_[id] = SDL_CreateSystemCursor(id);  // 随程序退出释放
        SDL_SetCursor(cursors_[id] ? cursors_[id] : SDL_GetDefaultCursor());
        SDL_ShowCursor();
    }

    void openAudio(Session& session) {
        if (!session.hasAudio()) return;
        const SDL_AudioSpec spec = {SDL_AUDIO_F32, 2, 48000};
        speaker_ = SDL_OpenAudioDeviceStream(SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, feedAudio, &session);
        if (!speaker_) return;
        SDL_SetAudioStreamGain(speaker_, settings_.muted ? 0.f : 1.f);
        SDL_ResumeAudioStreamDevice(speaker_);
    }

    // 能核实主机身份才自动重连，免得换了网络后连到同一地址上的别人的设备。
    bool canReconnect() {
        if (attempt_) return SDL_GetTicks() - lostAt_ < 5 * 60 * 1000;
        if (!live_) return false;
        std::lock_guard lock(connection_->pairMutex);
        return connection_->verified || connection_->pair == Connection::Pair::Done;
    }

    void reconnectLater() {
        if (!attempt_) lostAt_ = SDL_GetTicks();
        const int seconds = std::min(15, 1 << std::min(attempt_, 4));
        ++attempt_;
        endSession();
        SDL_SetWindowKeyboardGrab(window_, false);
        reconnectAt_ = SDL_GetTicks() + seconds * 1000;
        status_ = "连接中断，正在自动重连…（第 " + std::to_string(attempt_) + " 次）";
    }

    void disconnect(const std::string& reason) {
        endSession();
        SDL_SetWindowKeyboardGrab(window_, false);
        SDL_SetWindowFullscreen(window_, false);
        SDL_SetWindowTitle(window_, "CC 远程");
        attempt_ = 0;
        reconnectAt_ = 0;
        status_ = reason;
    }

    // 只结束会话，窗口保持原样。
    void endSession() {
        SDL_DestroyAudioStream(speaker_);  // 会等回调结束，之后才能销毁会话
        speaker_ = nullptr;
        if (connection_) {
            input_.release();
            Connection::close(std::move(connection_));
        }
        connection_.reset();
        live_ = bar_ = overBar_ = false;
        showCursor();
        SDL_DestroyTexture(texture_);
        texture_ = nullptr;
        interface_ = true;
    }

    // 返回画面是否变化。
    bool update() {
        if (reconnectAt_ && SDL_GetTicks() >= reconnectAt_) {
            reconnectAt_ = 0;
            connection_ = Connection::open(endpoint_);
            started_ = SDL_GetTicks();
        }
        if (!connection_) return false;
        try {
            {
                std::lock_guard lock(connection_->mutex);
                if (!connection_->done) return false;
                if (!connection_->error.empty()) {
                    forget_ = connection_->forget;
                    focusCode_ = connection_->needsCode;
                    if (connection_->retry) throw RetryableError(connection_->error);
                    throw ViewerError(connection_->error);
                }
            }
            connection_->api->checkRevoked();  // 剪贴板等请求被拒时当场断开，不等画面超时
            Session& session = *connection_->session;
            session.poll();
            showCursor();
            if (const std::string id = session.takeWindowDisplay(); !id.empty())
                for (const Display& d : connection_->host.displays)
                    if (d.id == id) Connection::switchDisplay(connection_, id, true);
            bool changed = false;
            if (Picture picture = session.takePicture()) { upload(*picture); changed = true; }
            if (!live_ && session.ready()) {
                live_ = true;
                attempt_ = 0;
                settings_.remember(endpoint_.origin(), connection_->title);
                settings_.save();
                openAudio(session);
                if (settings_.clipboard) {
                    Connection* c = connection_.get();  // 会话结束时先停掉同步再释放
                    c->clipboard = std::make_unique<ClipboardSync>(
                        [c] { std::lock_guard lock(c->apiMutex); return c->api->clipboard(); },
                        [c](const std::string& text) { std::lock_guard lock(c->apiMutex); c->api->setClipboard(text); }, wakeUp);
                    pushClipboard();
                }
                input_.wheelPhase = connection_->host.inputFeatures.count("wheel-phase") > 0;
                SDL_SetWindowTitle(window_, (connection_->title + " - CC 远程").c_str());
                SDL_SetWindowKeyboardGrab(window_, (SDL_GetWindowFlags(window_) & SDL_WINDOW_INPUT_FOCUS) != 0);
                bar_ = true;
                barUntil_ = SDL_GetTicks() + 3000;
                // 画面出来后后台线程已结束，之后只有配对线程会改 api。
                canPair_ = connection_->api->canPair();
                if (!connection_->note.empty()) barUntil_ = SDL_GetTicks() + 10000;
                status_.clear();
            }
            if (!live_ && SDL_GetTicks() - started_ > 25000) throw RetryableError("未收到画面或输入通道未就绪，请检查 UDP 网络后重试。");
            if (connection_->clipboard)
                if (std::optional<std::string> text = connection_->clipboard->take(clipChange_)) writeClipboard(*text);
            if (connection_->pairChanged.exchange(false)) {
                interface_ = bar_ = true;
                barUntil_ = SDL_GetTicks() + 8000;
            }
            if (bar_ && SDL_GetTicks() > barUntil_ && !overBar_) { bar_ = false; interface_ = true; }
            return changed;
        } catch (const RetryableError& e) {
            if (canReconnect()) reconnectLater();
            else disconnect(attempt_ ? "自动重连没有成功。" + std::string(e.what()) : std::string(e.what()));
            return true;
        } catch (const RevokedError& e) {
            focusCode_ = true;
            disconnect(e.what());
            return true;
        } catch (const std::exception& e) {
            disconnect(std::string(e.what()));
            return true;
        }
    }

    void upload(const AVFrame& f) {
        const bool nv12 = f.format == AV_PIX_FMT_NV12;
        if (!nv12 && f.format != AV_PIX_FMT_YUV420P && f.format != AV_PIX_FMT_YUVJ420P) throw ViewerError("主机使用了不支持的画面格式。");
        const bool full = f.color_range == AVCOL_RANGE_JPEG || f.format == AV_PIX_FMT_YUVJ420P;
        const bool bt601 = f.colorspace == AVCOL_SPC_SMPTE170M || f.colorspace == AVCOL_SPC_BT470BG;
        const SDL_Colorspace color = bt601 ? (full ? SDL_COLORSPACE_BT601_FULL : SDL_COLORSPACE_BT601_LIMITED)
                                           : (full ? SDL_COLORSPACE_BT709_FULL : SDL_COLORSPACE_BT709_LIMITED);
        const SDL_PixelFormat format = nv12 ? SDL_PIXELFORMAT_NV12 : SDL_PIXELFORMAT_IYUV;
        if (!texture_ || texture_->w != f.width || texture_->h != f.height || texture_->format != format || color != color_) {
            SDL_DestroyTexture(texture_);
            SDL_PropertiesID p = SDL_CreateProperties();
            SDL_SetNumberProperty(p, SDL_PROP_TEXTURE_CREATE_FORMAT_NUMBER, format);
            SDL_SetNumberProperty(p, SDL_PROP_TEXTURE_CREATE_ACCESS_NUMBER, SDL_TEXTUREACCESS_STREAMING);
            SDL_SetNumberProperty(p, SDL_PROP_TEXTURE_CREATE_WIDTH_NUMBER, f.width);
            SDL_SetNumberProperty(p, SDL_PROP_TEXTURE_CREATE_HEIGHT_NUMBER, f.height);
            SDL_SetNumberProperty(p, SDL_PROP_TEXTURE_CREATE_COLORSPACE_NUMBER, color);
            texture_ = SDL_CreateTextureWithProperties(renderer_, p);
            SDL_DestroyProperties(p);
            color_ = color;
            if (!texture_) throw ViewerError(std::string("无法显示画面：") + SDL_GetError());
        }
        if (nv12) SDL_UpdateNVTexture(texture_, nullptr, f.data[0], f.linesize[0], f.data[1], f.linesize[1]);
        else SDL_UpdateYUVTexture(texture_, nullptr, f.data[0], f.linesize[0], f.data[1], f.linesize[1], f.data[2], f.linesize[2]);
    }

    // 画面在窗口里的位置，单位为像素，保持比例居中。
    SDL_FRect picture() const {
        int w = 0, h = 0;
        SDL_GetCurrentRenderOutputSize(renderer_, &w, &h);
        if (!texture_) return {0, 0, (float)w, (float)h};
        const float s = std::min(w / (float)texture_->w, h / (float)texture_->h);
        const float pw = std::round(texture_->w * s), ph = std::round(texture_->h * s);
        return {std::floor((w - pw) / 2), std::floor((h - ph) / 2), pw, ph};
    }

    SDL_FPoint remote(float x, float y) const {
        const SDL_FRect r = picture();
        const float d = SDL_GetWindowPixelDensity(window_);
        return {(x * d - r.x) / std::max(1.f, r.w), (y * d - r.y) / std::max(1.f, r.h)};
    }

    void handle(const SDL_Event& e) {
        if (e.type == wakeEvent) return;
        if (e.type == SDL_EVENT_QUIT) { quit_ = true; return; }
        if (e.type == SDL_EVENT_CLIPBOARD_UPDATE) {
#ifndef _WIN32  // Windows 由 checkClipboard() 负责
            if (!e.clipboard.owner) { ++clipChange_; pushClipboard(); }  // 自己写入的不算
#endif
            return;
        }
        if (!streaming()) {
            ImGui_ImplSDL3_ProcessEvent(&e);
            interface_ = true;
            return;
        }
        const bool mouse = e.type >= SDL_EVENT_MOUSE_MOTION && e.type <= SDL_EVENT_MOUSE_WHEEL;
        const bool keyboard = e.type >= SDL_EVENT_KEY_DOWN && e.type <= SDL_EVENT_TEXT_INPUT;
        if (!keyboard) ImGui_ImplSDL3_ProcessEvent(&e);
        if (mouse ? bar_ : !keyboard) interface_ = true;  // 画面静止时，点按工具条也要重画
        if (e.type == SDL_EVENT_MOUSE_MOTION) {
            // 鼠标贴住窗口顶边时显示工具条。
            if (e.motion.y <= 2 && !e.motion.state) { bar_ = true; barUntil_ = SDL_GetTicks() + 1500; }
            overBar_ = bar_ && e.motion.x >= barRect_.x && e.motion.x < barRect_.x + barRect_.w && e.motion.y < barRect_.y + barRect_.h;
            if (bar_) interface_ = true;  // 可能刚由这次移动呼出
            inside_ = true;
            const SDL_FPoint p = remote(e.motion.x, e.motion.y);
            onPicture_ = p.x >= 0 && p.x < 1 && p.y >= 0 && p.y < 1;
            showCursor();
        }
        const uint8_t mods = remoteMods(SDL_GetModState());
        switch (e.type) {
        case SDL_EVENT_KEY_DOWN:
        case SDL_EVENT_KEY_UP:
            input_.key(e.key.scancode, e.key.down, remoteMods(e.key.mod), e.key.repeat);
            // 有的 Wayland 桌面不许失去焦点的窗口写剪贴板，所以在远端按下复制时也取一次。
            if (e.key.down && (e.key.mod & (SDL_KMOD_CTRL | SDL_KMOD_GUI)) && (e.key.scancode == SDL_SCANCODE_C || e.key.scancode == SDL_SCANCODE_X)) pullClipboard();
            break;
        case SDL_EVENT_MOUSE_MOTION:
            if (!overBar_) { SDL_FPoint p = remote(e.motion.x, e.motion.y); input_.move(p.x, p.y, mods); }
            break;
        case SDL_EVENT_MOUSE_BUTTON_DOWN:
        case SDL_EVENT_MOUSE_BUTTON_UP:
            if (e.button.button >= 1 && e.button.button <= 5 && (!overBar_ || !e.button.down)) {
                SDL_FPoint p = remote(e.button.x, e.button.y);
                input_.button(p.x, p.y, (uint8_t)(e.button.button - 1), e.button.down, mods);
            }
            break;
        case SDL_EVENT_MOUSE_WHEEL:
            if (!overBar_) input_.wheel(e.wheel.x, -e.wheel.y, mods);
            break;
        case SDL_EVENT_WINDOW_FOCUS_LOST:
            input_.release();
            SDL_SetWindowKeyboardGrab(window_, false);
            pullClipboard();
            break;
        case SDL_EVENT_WINDOW_FOCUS_GAINED:
            SDL_SetWindowKeyboardGrab(window_, true);
            pushClipboard();
            break;
        case SDL_EVENT_WINDOW_MOUSE_LEAVE:
            inside_ = false;
            showCursor();
            break;
        default: break;
        }
    }

    void draw() {
        ImGui_ImplSDLRenderer3_NewFrame();
        ImGui_ImplSDL3_NewFrame();
        if (streaming()) ImGui::GetIO().ConfigFlags |= ImGuiConfigFlags_NoMouseCursorChange;
        else ImGui::GetIO().ConfigFlags &= ~ImGuiConfigFlags_NoMouseCursorChange;
        ImGui::NewFrame();
        streaming() ? bar() : form();
        ImGui::Render();
        SDL_SetRenderDrawColor(renderer_, 16, 17, 20, 255);
        SDL_RenderClear(renderer_);
        if (streaming() && texture_) {
            const SDL_FRect r = picture();
            SDL_RenderTexture(renderer_, texture_, nullptr, &r);
        }
        const ImVec2 scale = ImGui::GetIO().DisplayFramebufferScale;
        SDL_SetRenderScale(renderer_, scale.x, scale.y);
        ImGui_ImplSDLRenderer3_RenderDrawData(ImGui::GetDrawData(), renderer_);
        SDL_SetRenderScale(renderer_, 1, 1);
        SDL_RenderPresent(renderer_);
    }

    void form() {
        const ImVec2 size = ImGui::GetIO().DisplaySize;
        const float width = std::min(size.x - 32, ImGui::GetFontSize() * 26);
        ImGui::SetNextWindowPos({size.x / 2, size.y * 0.42f}, ImGuiCond_Always, {0.5f, 0.5f});
        ImGui::SetNextWindowSize({width, 0});
        ImGui::Begin("连接", nullptr, ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoMove | ImGuiWindowFlags_NoSavedSettings);
        const bool busy = connection_ || reconnectAt_;
        bool go = false;
        ImGui::BeginDisabled(busy);
        ImGui::TextUnformatted("主机地址或链接");
        ImGui::SetNextItemWidth(-1);
        if (ImGui::IsWindowAppearing() && !attempt_) ImGui::SetKeyboardFocusHere();
        go |= ImGui::InputTextWithHint("##address", "192.168.1.8:7444 或 https://主机名.ts.net:7443", address_, sizeof(address_), ImGuiInputTextFlags_EnterReturnsTrue);
        ImGui::TextUnformatted("访问口令（Tailscale 和已记住的主机不用填）");
        ImGui::SetNextItemWidth(-1);
        if (std::exchange(focusCode_, false)) ImGui::SetKeyboardFocusHere();
        go |= ImGui::InputText("##code", code_, sizeof(code_), ImGuiInputTextFlags_EnterReturnsTrue | ImGuiInputTextFlags_Password);
        if (ImGui::Checkbox("同步剪贴板文本", &settings_.clipboard)) settings_.save();
        ImGui::EndDisabled();
        ImGui::Spacing();
        if (busy) {
            if (ImGui::Button("取消", {-1, 0})) disconnect("");
        } else if (ImGui::Button("连接", {-1, 0}) || go) {
            connect();
        }
        if (!status_.empty()) ImGui::TextWrapped("%s", status_.c_str());
        if (!busy && !forget_.empty() && ImGui::Button("忘记旧记录", {-1, 0})) {
            try {
                pairings::forget(forget_);
                status_ = "已忘记旧记录。请用主机当前的口令或 Tailscale 链接重新连接。";
            } catch (const std::exception& e) {
                status_ = e.what();
            }
            forget_.clear();
        }
        if (!busy) recent();
        ImGui::End();
    }

    // 连过的主机：点一下就连，需要口令时先填好地址。
    void recent() {
        if (settings_.hosts.empty()) return;
        ImGui::SeparatorText("最近连接");
        const Settings::Host *open = nullptr, *remove = nullptr;
        for (const Settings::Host& h : settings_.hosts) {
            ImGui::PushID(h.origin.c_str());
            const float side = ImGui::GetFrameHeight();
            const std::string address = h.origin.substr(h.origin.find("//") + 2);
            if (ImGui::Button((h.name == address.substr(0, address.rfind(':')) ? address : h.name + "  " + address).c_str(),
                              {ImGui::GetContentRegionAvail().x - side - ImGui::GetStyle().ItemSpacing.x, 0})) open = &h;
            ImGui::SameLine();
            if (ImGui::Button("×", {side, 0})) remove = &h;
            ImGui::PopID();
        }
        if (open) {
            const std::string origin = open->origin;
            SDL_strlcpy(address_, origin.c_str(), sizeof(address_));
            try {
                if (origin.rfind("https:", 0) == 0 || pairings::byOrigin(origin)) {
                    connect();
                } else {
                    status_ = "请输入这台主机的访问口令，连上后会自动记住。";
                    focusCode_ = true;
                }
            } catch (const std::exception& e) {
                status_ = e.what();
            }
        } else if (remove) {
            settings_.forget(std::string(remove->origin));
            settings_.save();
        }
    }

    void bar() {
        if (!bar_) { barRect_ = {}; return; }
        ImGui::SetNextWindowPos({ImGui::GetIO().DisplaySize.x / 2, 0}, ImGuiCond_Always, {0.5f, 0});
        ImGui::Begin("工具条", nullptr, ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_AlwaysAutoResize | ImGuiWindowFlags_NoMove |
                                          ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoFocusOnAppearing);
        ImGui::AlignTextToFramePadding();
        ImGui::Text("%s  %s%s", connection_->title.c_str(), connection_->codec.c_str(), connection_->session->hardware() ? "" : " 软件解码");
        Connection::Pair pair;
        std::string text, displayID, displayError;
        bool switching;
        {
            std::lock_guard lock(connection_->pairMutex);
            pair = connection_->pair;
            text = connection_->pairText;
            displayID = connection_->displayID;
            displayError = connection_->displayError;
            switching = connection_->switching;
        }
        const ImVec4 amber = {1, 0.75f, 0.3f, 1};
        if (!connection_->verified) {
            ImGui::SameLine();
            // 刚配对时，这次会话仍是配对前建立的。
            ImGui::TextColored(amber, pair == Connection::Pair::Done ? "下次连接起核实主机身份" : "还没记住，无法核实主机身份");
        }
        if (canPair_ && (pair == Connection::Pair::None || pair == Connection::Pair::Failed)) {
            ImGui::SameLine();
            if (ImGui::Button("记住这台电脑")) Connection::startPairing(connection_);
        }
        if (speaker_) {
            ImGui::SameLine();
            if (ImGui::Button(settings_.muted ? "取消静音" : "静音")) {
                settings_.muted = !settings_.muted;
                settings_.save();
                SDL_SetAudioStreamGain(speaker_, settings_.muted ? 0.f : 1.f);
            }
        }
        ImGui::SameLine();
        const bool full = SDL_GetWindowFlags(window_) & SDL_WINDOW_FULLSCREEN;
        if (ImGui::Button(full ? "退出全屏" : "全屏")) SDL_SetWindowFullscreen(window_, !full);
        ImGui::SameLine();
        const bool leave = ImGui::Button("断开");
        if (const auto& displays = connection_->host.displays; displays.size() > 1) {
            ImGui::BeginDisabled(switching);
            for (size_t i = 0; i < displays.size(); ++i) {
                const Display& d = displays[i];
                if (i % 4) ImGui::SameLine();  // 每行四块，屏幕多时不会超出窗口
                const std::string name = (d.name.empty() ? "屏幕 " + std::to_string(i + 1) : d.name) + " " + std::to_string(d.width) + "×" + std::to_string(d.height);
                const bool current = d.id == displayID;
                if (current) ImGui::PushStyleColor(ImGuiCol_Button, ImGui::GetStyleColorVec4(ImGuiCol_ButtonActive));
                if (ImGui::Button((name + "##display" + std::to_string(i)).c_str())) Connection::switchDisplay(connection_, d.id, false);
                if (current) ImGui::PopStyleColor();
            }
            ImGui::EndDisabled();
            if (!displayError.empty()) ImGui::TextColored(amber, "%s", displayError.c_str());
        }
        if (!connection_->note.empty()) ImGui::TextColored(amber, "%s", connection_->note.c_str());
        switch (pair) {
        case Connection::Pair::None: break;
        case Connection::Pair::Asking: ImGui::TextUnformatted("正在请主机确认…"); break;
        case Connection::Pair::Waiting:
            ImGui::PushFont(nullptr, ImGui::GetStyle().FontSizeBase * 2);
            ImGui::TextUnformatted((text.substr(0, 3) + " " + text.substr(3)).c_str());
            ImGui::PopFont();
            ImGui::TextUnformatted("主机会弹出确认窗口。两边数字一致，才在主机上点“允许”；不一致请取消。5 分钟内有效。");
            if (ImGui::Button("取消")) connection_->stopPairing();
            break;
        case Connection::Pair::Done: ImGui::TextUnformatted("已记住这台主机，以后连接不用口令。"); break;
        case Connection::Pair::Failed: ImGui::TextColored(amber, "%s", text.c_str()); break;
        }
        const ImVec2 p = ImGui::GetWindowPos(), s = ImGui::GetWindowSize();
        barRect_ = {p.x, p.y, s.x, s.y};
        ImGui::End();
        if (leave) disconnect("已断开。");
    }

    SDL_Window* window_ = nullptr;
    SDL_Renderer* renderer_ = nullptr;
    SDL_Texture* texture_ = nullptr;
    SDL_AudioStream* speaker_ = nullptr;
    SDL_Colorspace color_ = SDL_COLORSPACE_UNKNOWN;
    RemoteInput input_;
    std::shared_ptr<Connection> connection_;
    std::string status_, forget_;
    Settings settings_;
    Endpoint endpoint_;  // 正在连接的主机，不含口令
    int attempt_ = 0;    // 已自动重连的次数
    Uint64 lostAt_ = 0, reconnectAt_ = 0;
    char address_[512] = "", code_[512] = "";
    int64_t clipChange_ = 0;  // 本机剪贴板的变化次数
#ifdef _WIN32
    DWORD clipSeq_ = 0;  // 上次看到的系统剪贴板序号
#endif
    Uint64 started_ = 0, barUntil_ = 0;
    SDL_FRect barRect_ = {};
    std::map<SDL_SystemCursor, SDL_Cursor*> cursors_;
    std::string shape_ = "default";  // 正在显示的光标
    bool inside_ = false, onPicture_ = false;
    bool live_ = false, bar_ = false, canPair_ = false, focusCode_ = false, overBar_ = false, interface_ = true, quit_ = false;
};
}  // namespace

int main(int, char**) {
    App app;
    if (!app.start()) {
        SDL_ShowSimpleMessageBox(SDL_MESSAGEBOX_ERROR, "CC 远程", SDL_GetError(), nullptr);
        return 1;
    }
    app.run();
    return 0;
}
