#include "clipboard.h"

#include <algorithm>
#include <chrono>
#include <utility>

ClipboardSync::ClipboardSync(std::function<std::string()> get, std::function<void(const std::string&)> post, std::function<void()> wake)
    : get_(std::move(get)), post_(std::move(post)), wake_(std::move(wake)), worker_([this] { run(); }) {}

ClipboardSync::~ClipboardSync() {
    stop();
    worker_.join();
}

void ClipboardSync::stop() {
    {
        std::lock_guard lock(mutex_);
        stopped_ = true;
        next_.reset();
        pull_.reset();
        result_.reset();
    }
    changed_.notify_all();
}

void ClipboardSync::push(int64_t change, const std::function<std::optional<std::string>()>& read) {
    {
        std::lock_guard lock(mutex_);
        ++pullRun_;
        pull_.reset();
        result_.reset();
        if (stopped_ || change == pushed_ || change == uploading_ || (next_ && next_->change == change)) return;
        std::optional<std::string> text = read();
        if (!text || text->empty() || text->size() > kMaxBytes) {
            // 不上传，也不阻止之后的拉取。
            pushed_ = change;
            next_.reset();
        } else {
            next_ = Text{change, std::move(*text)};  // 只留最新一次复制
        }
    }
    changed_.notify_all();
}

void ClipboardSync::pull(int64_t change) {
    {
        std::lock_guard lock(mutex_);
        if (stopped_) return;
        ++pullRun_;
        pull_ = change;
        result_.reset();
    }
    changed_.notify_all();
}

std::optional<std::string> ClipboardSync::take(int64_t change) {
    std::lock_guard lock(mutex_);
    std::optional<Text> r = std::exchange(result_, std::nullopt);
    if (!r || r->change != change || r->text == lastRemote_) return std::nullopt;
    lastRemote_ = r->text;
    return std::move(r->text);
}

void ClipboardSync::run() {
    std::unique_lock lock(mutex_);
    for (;;) {
        changed_.wait(lock, [&] { return stopped_ || next_ || pull_; });
        if (stopped_) return;
        if (next_) {  // 先传完再拉，否则会读到主机的旧内容
            const Text job = *std::exchange(next_, std::nullopt);
            uploading_ = job.change;
            lock.unlock();
            bool ok = true;
            try { post_(job.text); } catch (...) { ok = false; }
            lock.lock();
            uploading_ = -1;
            if (ok) {
                pushed_ = std::max(pushed_, job.change);
                lastRemote_ = job.text;
            }
            continue;
        }
        const unsigned id = pullRun_;
        const int64_t change = *pull_;
        // 给远端应用一点时间完成复制。
        if (changed_.wait_for(lock, std::chrono::milliseconds(150), [&] { return stopped_ || next_ || id != pullRun_; })) continue;
        pull_.reset();
        if (pushed_ != change) continue;  // 本机还有没传成功的新内容，不能被覆盖
        lock.unlock();
        std::string text;
        try { text = get_(); } catch (...) {}
        lock.lock();
        if (stopped_ || id != pullRun_ || text.empty() || text.size() > kMaxBytes) continue;
        result_ = Text{change, std::move(text)};
        lock.unlock();
        wake_();
        lock.lock();
    }
}
