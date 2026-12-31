#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <csignal>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <format>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include "host.h"
#include "host_internal.h"
#include "lua.h"
#include "lualib.h"
#include "sandbox.h"
#include "sys.h"

namespace hx {
namespace {

namespace fs = std::filesystem;

constexpr std::size_t kCaptureHalf = std::size_t{8} << 20;
constexpr double kNoPidfdPoll = 0.05;
constexpr int kKillRounds = 100;
constexpr std::size_t kMaxKilled = 4096;
static_assert(kCaptureHalf > 0);
static_assert(kKillRounds > 0);
static_assert(kMaxKilled > 0);

struct LimitTimer {
    timer_t timer{};
    bool made = false;
};

LimitTimer make_limit_timer() noexcept {
    LimitTimer timer;
    sigevent event{};
    event.sigev_notify = SIGEV_SIGNAL;
    event.sigev_signo = SIGALRM;
    timer.made = timer_create(CLOCK_MONOTONIC, &event, &timer.timer) == 0;
    return timer;
}

LimitTimer& limit_timer() noexcept {
    static LimitTimer timer = make_limit_timer();
    return timer;
}

pid_t parent_of(int proc, std::string_view pid) {
    constexpr std::string_view kStat = "/stat";
    std::array<char, 64> path{};
    if (pid.size() + kStat.size() >= path.size()) {
        return 0;
    }
    std::memcpy(path.data(), pid.data(), pid.size());
    std::memcpy(path.data() + pid.size(), kStat.data(), kStat.size());
    const UniqueFd file(openat(proc, path.data(), O_RDONLY | O_CLOEXEC));
    std::array<char, 512> buffer{};
    const ssize_t n = file.valid() ? read(file.get(), buffer.data(), buffer.size()) : -1;
    if (n <= 0) {
        return 0;
    }
    const std::string_view stat(buffer.data(), static_cast<std::size_t>(n));
    const std::size_t close = stat.rfind(')');
    if (close == std::string_view::npos || stat.size() < close + 4) {
        return 0;
    }
    const std::string_view fields = stat.substr(close + 4);
    pid_t parent = 0;
    std::from_chars(fields.data(), fields.data() + fields.size(), parent);
    return parent;
}

template <typename Fn>
bool for_each_process(const Fn& fn) noexcept {
    const UniqueFd proc(open("/proc", O_RDONLY | O_DIRECTORY | O_CLOEXEC));
    if (!proc.valid()) {
        return false;
    }
    alignas(dirent64) std::array<char, 4096> entries{};
    for (;;) {
        const ssize_t n = getdents64(proc.get(), entries.data(), entries.size());
        if (n <= 0) {
            return true;
        }
        std::size_t at = 0;
        while (std::cmp_less(at, n)) {
            unsigned short size = 0;
            std::memcpy(&size, entries.data() + at + offsetof(dirent64, d_reclen), sizeof(size));
            const std::string_view name(entries.data() + at + offsetof(dirent64, d_name));
            at += size;
            pid_t pid = 0;
            const auto [stop, error] = std::from_chars(name.data(), name.data() + name.size(), pid);
            if (error == std::errc() && stop == name.data() + name.size()) {
                fn(proc.get(), name, pid);
            }
        }
    }
}

void on_signal(int sig) {
    if (g_pending_signal != 0) {
        kill_descendants();
        _exit(128 + sig);
    }
    g_pending_signal = sig;
}

void on_alarm(int) {
    g_limit_expired = 1;
}

std::vector<pid_t> descendants_now() {
    std::vector<std::pair<pid_t, pid_t>> parents;
    for_each_process([&](int proc, std::string_view name, pid_t pid) {
        parents.emplace_back(pid, parent_of(proc, name));
    });
    std::vector<pid_t> found{getpid()};
    for (std::size_t at = 0; at < found.size(); ++at) {
        for (const auto& [pid, parent] : parents) {
            if (parent == found[at]) {
                found.push_back(pid);
            }
        }
    }
    found.erase(found.begin());
    std::sort(found.begin(), found.end());
    return found;
}

struct Captured {
    std::string text;
    std::size_t omitted;
};

class OutputPipe {
  public:
    explicit OutputPipe(UniqueFd pipe = {}) noexcept : pipe_(std::move(pipe)) {
        if (pipe_.valid()) {
            fcntl(pipe_.get(), F_SETFL, O_NONBLOCK);
        }
    }

    void drain() {
        if (!pipe_.valid() || at_end_) {
            return;
        }
        std::array<char, kBufferSize> buffer;
        while (!at_end_) {
            const ssize_t n = read(pipe_.get(), buffer.data(), buffer.size());
            if (n > 0) {
                std::string_view data(buffer.data(), static_cast<std::size_t>(n));
                if (head_.size() < kCaptureHalf) {
                    const std::size_t take = std::min(data.size(), kCaptureHalf - head_.size());
                    head_.append(data.substr(0, take));
                    data.remove_prefix(take);
                }
                if (!data.empty()) {
                    tail_.append(data);
                    if (tail_.size() > 2 * kCaptureHalf) {
                        const std::size_t cut = tail_.size() - kCaptureHalf;
                        dropped_ += cut;
                        tail_.erase(0, cut);
                    }
                }
            } else if (n == 0) {
                at_end_ = true;
            } else if (errno != EINTR) {
                break;
            }
        }
    }

    [[nodiscard]] int fd() const noexcept { return at_end_ ? -1 : pipe_.get(); }
    [[nodiscard]] bool valid() const noexcept { return pipe_.valid(); }

    [[nodiscard]] Captured result() const {
        if (dropped_ == 0 && head_.size() + tail_.size() <= 2 * kCaptureHalf) {
            return {.text = head_ + tail_, .omitted = 0};
        }
        const std::string_view head = cut_head(head_);
        const std::string_view tail =
            cut_tail(std::string_view(tail_).substr(tail_.size() - kCaptureHalf));
        const std::size_t omitted =
            dropped_ + head_.size() + tail_.size() - head.size() - tail.size();
        return {
            .text = std::format("{}{}[... {} bytes of output omitted ...]\n{}", head,
                                head.ends_with('\n') ? "" : "\n", omitted, tail),
            .omitted = omitted,
        };
    }

  private:
    UniqueFd pipe_;
    std::string head_;
    std::string tail_;
    std::size_t dropped_ = 0;
    bool at_end_ = false;
};

class InputPipe {
  public:
    InputPipe(UniqueFd pipe, std::string_view data) noexcept : pipe_(std::move(pipe)), rest_(data) {
        if (pipe_.valid()) {
            fcntl(pipe_.get(), F_SETFL, O_NONBLOCK);
            feed();
        }
    }

    void feed() noexcept {
        while (pipe_.valid() && !rest_.empty()) {
            const ssize_t n = write(pipe_.get(), rest_.data(), rest_.size());
            if (n > 0) {
                rest_.remove_prefix(static_cast<std::size_t>(n));
            } else if (n < 0 && errno == EAGAIN) {
                return;
            } else if (n < 0 && errno != EINTR) {
                break;
            }
        }
        pipe_.reset();
    }

    [[nodiscard]] int fd() const noexcept { return pipe_.get(); }

  private:
    UniqueFd pipe_;
    std::string_view rest_;
};

enum class Ending : std::uint8_t { Exited, TimedOut, Signaled, HungUp };

struct Outcome {
    Ending ending = Ending::Exited;
    int status = 0;
    bool reaped = true;
    double ended = 0;
};

[[noreturn]] void quit(int fd, std::string_view message, int status) {
    if (write(fd, message.data(), message.size()) < 0) {
    }
    _exit(status);
}

const char* cstring_at(lua_State* L, int idx) {
    std::size_t length = 0;
    const char* text = lua_type(L, idx) == LUA_TSTRING ? lua_tolstring(L, idx, &length) : nullptr;
    return text != nullptr && std::strlen(text) == length ? text : nullptr;
}

std::string command_of(lua_State* L) {
    if (!lua_istable(L, 1)) {
        return check_cstring(L, 1);
    }
    std::string command;
    for (int i = 1; lua_rawgeti(L, 1, i) != LUA_TNIL; ++i) {
        std::size_t length = 0;
        const char* word = lua_isstring(L, -1) != 0 ? lua_tolstring(L, -1, &length) : nullptr;
        if (word == nullptr) {
            luaL_error(L, "host.sh: command[%d] is a %s, not a string", i, luaL_typename(L, -1));
        }
        if (std::strlen(word) != length) {
            luaL_error(L, "host.sh: command[%d] contains a NUL byte", i);
        }
        if (i > 1) {
            command += ' ';
        }
        command += '\'';
        for (const char c : std::string_view(word, length)) {
            command += c == '\'' ? std::string_view("'\\''") : std::string_view(&c, 1);
        }
        command += '\'';
        lua_pop(L, 1);
    }
    lua_pop(L, 1);
    if (command.empty()) {
        luaL_error(L, "host.sh: the command list is empty; give the program and its arguments");
    }
    return command;
}

std::optional<std::string> cwd_of(lua_State* L, int idx) {
    lua_getfield(L, idx, "cwd");
    if (lua_isnil(L, -1)) {
        lua_pop(L, 1);
        return std::nullopt;
    }
    const char* path = cstring_at(L, -1);
    if (path == nullptr) {
        luaL_error(L, "host.sh: cwd is the path of a directory");
    }
    std::string cwd(path);
    lua_pop(L, 1);
    struct stat st{};
    if (stat(cwd.c_str(), &st) != 0) {
        luaL_error(L, "host.sh: cwd %s: %s", cwd.c_str(), error_text().c_str());
    }
    if (!S_ISDIR(st.st_mode)) {
        luaL_error(L, "host.sh: cwd %s is not a directory", cwd.c_str());
    }
    return cwd;
}

std::optional<std::vector<std::string>> environment_of(lua_State* L, int idx) {
    lua_getfield(L, idx, "env");
    if (lua_isnil(L, -1)) {
        lua_pop(L, 1);
        return std::nullopt;
    }
    if (!lua_istable(L, -1)) {
        luaL_error(L, "host.sh: env is a table of names and values");
    }
    using Change = std::pair<std::string, std::optional<std::string>>;
    std::vector<Change> changes;
    lua_pushnil(L);
    while (lua_next(L, -2) != 0) {
        const char* name = cstring_at(L, -2);
        if (name == nullptr || *name == '\0' || std::strchr(name, '=') != nullptr) {
            luaL_error(L, "host.sh: env has a name that is not a variable's");
        }
        std::size_t length = 0;
        const char* value = lua_type(L, -1) == LUA_TSTRING || lua_type(L, -1) == LUA_TNUMBER
                                ? lua_tolstring(L, -1, &length)
                                : nullptr;
        const bool removed = lua_type(L, -1) == LUA_TBOOLEAN && lua_toboolean(L, -1) == 0;
        if (value == nullptr && !removed) {
            luaL_error(L, "host.sh: env.%s is text, or false to remove it", name);
        }
        if (value != nullptr && std::strlen(value) != length) {
            luaL_error(L, "host.sh: env.%s contains a NUL byte", name);
        }
        changes.emplace_back(name,
                             value == nullptr ? std::nullopt : std::optional<std::string>(value));
        lua_pop(L, 1);
    }
    lua_pop(L, 1);
    std::vector<std::string> entries;
    for (char* const* each = environ; *each != nullptr; ++each) {
        const std::string_view entry(*each);
        const std::string_view name = entry.substr(0, entry.find('='));
        if (!std::ranges::contains(changes, name, &Change::first)) {
            entries.emplace_back(entry);
        }
    }
    for (const auto& [name, value] : changes) {
        if (value) {
            entries.push_back(name + "=" + *value);
        }
    }
    return entries;
}

template <typename Fn>
bool for_each_path(lua_State* L, int idx, const char* field, const Fn& fn) {
    lua_getfield(L, idx, field);
    const bool given = !lua_isnil(L, -1);
    if (given) {
        if (!lua_istable(L, -1)) {
            luaL_error(L, "host.sh: %s is a list of paths", field);
        }
        for (int i = 1; lua_rawgeti(L, -1, i) != LUA_TNIL; ++i) {
            const char* path = cstring_at(L, -1);
            if (path == nullptr) {
                luaL_error(L, "host.sh: %s[%d] is not a path", field, i);
            }
            fn(i, path);
            lua_pop(L, 1);
        }
        lua_pop(L, 1);
    }
    lua_pop(L, 1);
    return given;
}

std::optional<Wall> narrower_wall(lua_State* L, int idx, const std::vector<Rule>& system_rules) {
    if (!lua_istable(L, idx)) {
        return std::nullopt;
    }
    std::vector<Rule> rules = system_rules;
    std::vector<fs::path> inert;
    const auto allow = [&rules](Access access) {
        return [&rules, access](int, const char* path) {
            rules.push_back({.path = path, .access = access, .required = true});
        };
    };
    const bool reads = for_each_path(L, idx, "read", allow(Access::Read));
    const bool writes = for_each_path(L, idx, "write", allow(Access::Write));
    const bool inerts = for_each_path(L, idx, "inert", [&](int i, const char* path) {
        std::error_code ec;
        inert.push_back(fs::weakly_canonical(path, ec));
        if (ec) {
            luaL_error(L, "host.sh: inert[%d]: %s", i, ec.message().c_str());
        }
    });
    if (!reads && !writes && !inerts) {
        return std::nullopt;
    }
    for (Rule& rule : rules) {
        std::error_code ec;
        const fs::path whole = inert.empty() ? fs::path() : fs::weakly_canonical(rule.path, ec);
        rule.inert = ec || std::ranges::any_of(inert, [&whole](const fs::path& other) {
                         return beneath(whole, other) || beneath(other, whole);
                     });
    }
    try {
        return Wall::prepare(rules);
    } catch (const SandboxError& error) {
        luaL_error(L, "host.sh: %s", error.what());
    }
}

bool flag(lua_State* L, int idx, const char* name) {
    lua_getfield(L, idx, name);
    const bool set = lua_toboolean(L, -1) != 0;
    lua_pop(L, 1);
    return set;
}

bool network_of(lua_State* L, int idx) {
    lua_getfield(L, idx, "network");
    if (lua_isnil(L, -1)) {
        lua_pop(L, 1);
        return true;
    }
    if (!lua_isboolean(L, -1)) {
        luaL_error(L, "host.sh: network must be a boolean");
    }
    const bool allowed = lua_toboolean(L, -1) != 0;
    lua_pop(L, 1);
    return allowed;
}

}

double now() noexcept {
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<double>(ts.tv_sec) + (static_cast<double>(ts.tv_nsec) * 1e-9);
}

int pending_signal() noexcept {
    return g_pending_signal;
}

void forget_signal() noexcept {
    g_pending_signal = 0;
}

void arm_limit(double deadline) noexcept {
    const LimitTimer& limit = limit_timer();
    if (!limit.made) {
        return;
    }
    const itimerspec at{.it_interval = {.tv_sec = 0, .tv_nsec = 0},
                        .it_value = timespec_of(deadline)};
    timer_settime(limit.timer, TIMER_ABSTIME, &at, nullptr);
}

bool take_limit_check() noexcept {
    if (g_limit_expired == 0) {
        return false;
    }
    g_limit_expired = limit_timer().made ? 0 : 1;
    return true;
}

void keep_limit_check() noexcept {
    g_limit_expired = 1;
}

void renew_limit_timer() noexcept {
    limit_timer() = make_limit_timer();
    keep_limit_check();
}

const sigset_t& stop_signal_mask() noexcept {
    static const sigset_t stops = [] {
        sigset_t set;
        sigemptyset(&set);
        for (const int sig : {SIGINT, SIGTERM, SIGHUP}) {
            sigaddset(&set, sig);
        }
        return set;
    }();
    return stops;
}

void wait_for(std::span<pollfd> fds, double seconds) noexcept {
    if (seconds == 0.0) {
        if (!fds.empty()) {
            poll(fds.data(), fds.size(), 0);
        }
        return;
    }
    sigset_t before;
    const sigset_t& stops = stop_signal_mask();
    pthread_sigmask(SIG_BLOCK, &stops, &before);
    if (g_pending_signal == 0) {
        seconds = std::min(seconds, kLongest);
        const timespec limit = timespec_of(seconds);
        ppoll(fds.data(), fds.size(), seconds < 0 ? nullptr : &limit, &before);
    }
    pthread_sigmask(SIG_SETMASK, &before, nullptr);
}

void kill_descendants(std::span<const pid_t> spared) noexcept {
    const pid_t self = getpid();
    std::array<pid_t, kMaxKilled> killed{};
    std::size_t count = 0;
    const auto was_killed = [&](pid_t pid) {
        return std::ranges::contains(std::span(killed).first(count), pid);
    };
    for (int round = 0; round < kKillRounds; ++round) {
        bool found = false;
        const bool listed = for_each_process([&](int proc, std::string_view name, pid_t pid) {
            if (was_killed(pid) || std::binary_search(spared.begin(), spared.end(), pid)) {
                return;
            }
            const pid_t parent = parent_of(proc, name);
            if (parent != self && !was_killed(parent)) {
                return;
            }
            found = true;
            kill(pid, SIGKILL);
            if (count < killed.size()) {
                killed.at(count++) = pid;
            }
        });
        if (!listed || !found) {
            break;
        }
    }
    const double deadline = now() + kReapSeconds;
    for (;;) {
        reap_exited();
        const bool left = std::ranges::any_of(std::span(killed).first(count),
                                              [](pid_t pid) { return kill(pid, 0) == 0; });
        if (!left || now() >= deadline) {
            return;
        }
        nap(10);
    }
}

void reap_exited() noexcept {
    while (waitpid(-1, nullptr, WNOHANG) > 0) {
    }
}

void install_signal_handlers() {
    struct sigaction action{};
    action.sa_handler = on_signal;
    sigemptyset(&action.sa_mask);
    for (const int sig : {SIGINT, SIGTERM, SIGHUP}) {
        sigaction(sig, &action, nullptr);
    }
    action.sa_handler = on_alarm;
    action.sa_flags = SA_RESTART;
    sigaction(SIGALRM, &action, nullptr);
    static_cast<void>(std::signal(SIGPIPE, SIG_IGN));
}

namespace {

struct ShOptions {
    std::string command;
    double timeout_secs = 120.0;
    std::optional<Wall> wall;
    std::optional<std::string> cwd;
    std::optional<std::vector<std::string>> env_entries;
    std::optional<std::string_view> input_data;
    bool hangup = false;
    bool split = false;
    bool network = true;
};

ShOptions parse_sh_options(lua_State* L, double deadline, const std::vector<Rule>& system_rules) {
    HX_ASSERT(L != nullptr);
    ShOptions opts;
    opts.command = command_of(L);
    check_options(
        L, 2, "host.sh",
        {"timeout", "input", "cwd", "env", "read", "write", "inert", "hangup", "split", "network"});
    opts.timeout_secs = within_limit(deadline, option(L, 2, "timeout", 120));
    opts.wall = narrower_wall(L, 2, system_rules);
    if (lua_istable(L, 2)) {
        opts.cwd = cwd_of(L, 2);
        opts.env_entries = environment_of(L, 2);
        opts.hangup = flag(L, 2, "hangup");
        opts.split = flag(L, 2, "split");
        opts.network = network_of(L, 2);
        lua_getfield(L, 2, "input");
        if (lua_isnil(L, -1)) {
            lua_pop(L, 1);
        } else {
            std::size_t length = 0;
            const char* text = lua_isstring(L, -1) != 0 ? lua_tolstring(L, -1, &length) : nullptr;
            if (text == nullptr) {
                luaL_error(L, "host.sh: input is the text to send to the command's stdin");
            }
            opts.input_data = std::string_view(text, length);
        }
    }
    return opts;
}

#if defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 34))
struct SpawnActionsGuard {
    posix_spawn_file_actions_t actions{};
    bool valid = false;

    SpawnActionsGuard() noexcept : valid(posix_spawn_file_actions_init(&actions) == 0) {}
    ~SpawnActionsGuard() {
        if (valid) {
            posix_spawn_file_actions_destroy(&actions);
        }
    }
    SpawnActionsGuard(const SpawnActionsGuard&) = delete;
    SpawnActionsGuard& operator=(const SpawnActionsGuard&) = delete;
};

struct SpawnAttrGuard {
    posix_spawnattr_t attr{};
    bool valid = false;

    SpawnAttrGuard() noexcept : valid(posix_spawnattr_init(&attr) == 0) {}
    ~SpawnAttrGuard() {
        if (valid) {
            posix_spawnattr_destroy(&attr);
        }
    }
    SpawnAttrGuard(const SpawnAttrGuard&) = delete;
    SpawnAttrGuard& operator=(const SpawnAttrGuard&) = delete;
};

pid_t try_spawn_sh_child(ShOptions& opts, std::vector<char*>& env_ptrs, const UniqueFd& in_r,
                         const UniqueFd& out_w, const UniqueFd& err_w) noexcept {
    HX_ASSERT(out_w.valid());
    if (opts.wall || !opts.network) {
        return -1;
    }
    const int err_fd = opts.split ? err_w.get() : out_w.get();
    if (out_w.get() <= STDERR_FILENO || err_fd <= STDERR_FILENO ||
        (in_r.valid() && in_r.get() <= STDERR_FILENO)) {
        return -1;
    }
    SpawnActionsGuard actions;
    SpawnAttrGuard attr;
    if (!actions.valid || !attr.valid) {
        return -1;
    }
    if (opts.cwd &&
        posix_spawn_file_actions_addchdir_np(&actions.actions, opts.cwd->c_str()) != 0) {
        return -1;
    }
    const int in_ok =
        in_r.valid()
            ? posix_spawn_file_actions_adddup2(&actions.actions, in_r.get(), STDIN_FILENO)
            : posix_spawn_file_actions_addopen(&actions.actions, STDIN_FILENO, "/dev/null",
                                               O_RDONLY, 0);
    if (in_ok != 0 ||
        posix_spawn_file_actions_adddup2(&actions.actions, out_w.get(), STDOUT_FILENO) != 0 ||
        posix_spawn_file_actions_adddup2(&actions.actions, err_fd, STDERR_FILENO) != 0 ||
        posix_spawn_file_actions_addclosefrom_np(&actions.actions, STDERR_FILENO + 1) != 0) {
        return -1;
    }
    sigset_t defaults;
    sigemptyset(&defaults);
    for (const int sig : {SIGINT, SIGTERM, SIGHUP, SIGPIPE}) {
        sigaddset(&defaults, sig);
    }
    if (posix_spawnattr_setflags(&attr.attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF) != 0 ||
        posix_spawnattr_setsigdefault(&attr.attr, &defaults) != 0) {
        return -1;
    }
    std::array<char, 5> argv0{'b', 'a', 's', 'h', '\0'};
    std::array<char, 3> argv1{'-', 'c', '\0'};
    std::array<char*, 4> argv{argv0.data(), argv1.data(), opts.command.data(), nullptr};
    char** const envp = opts.env_entries ? env_ptrs.data() : environ;
    pid_t pid = -1;
    if (posix_spawnp(&pid, "bash", &actions.actions, &attr.attr, argv.data(), envp) != 0) {
        return -1;
    }
    HX_ASSERT(pid > 0);
    return pid;
}
#else
pid_t try_spawn_sh_child(ShOptions&, std::vector<char*>&, const UniqueFd&, const UniqueFd&,
                         const UniqueFd&) noexcept {
    return -1;
}
#endif

[[noreturn]] void exec_sh_child(const ShOptions& opts, std::vector<char*>& env_ptrs,
                                const UniqueFd& in_r, const UniqueFd& out_w,
                                const UniqueFd& err_w) noexcept {
    HX_ASSERT(out_w.valid());
    setsid();
    const int err_fd = opts.split ? err_w.get() : out_w.get();
    if (opts.wall && !opts.wall->enter()) {
        quit(err_fd, "hx: cannot put up the command's wall\n", 126);
    }
    if (!opts.network && !block_network()) {
        quit(err_fd, "hx: cannot block network for command\n", 126);
    }
    if (opts.cwd && chdir(opts.cwd->c_str()) != 0) {
        quit(err_fd, "hx: cannot enter the command's cwd\n", 126);
    }
    if (opts.env_entries) {
        environ = env_ptrs.data();
    }
    const int in_fd = in_r.valid() ? in_r.get() : open("/dev/null", O_RDONLY);
    if (in_fd > STDIN_FILENO) {
        dup2(in_fd, STDIN_FILENO);
    }
    dup2(out_w.get(), STDOUT_FILENO);
    dup2(err_fd, STDERR_FILENO);
    static_cast<void>(cloexec_above_stderr());
    for (const int sig : {SIGINT, SIGTERM, SIGHUP, SIGPIPE}) {
        static_cast<void>(std::signal(sig, SIG_DFL));
    }
    execlp("bash", "bash", "-c", opts.command.c_str(), static_cast<char*>(nullptr));
    quit(STDERR_FILENO, "hx: cannot run bash\n", 127);
}

void give_up_sh_child(pid_t pid, Ending ending, Outcome& outcome) noexcept {
    HX_ASSERT(pid > 0);
    outcome.ending = ending;
    if (kill(-pid, SIGKILL) != 0) {
        kill(pid, SIGKILL);
    }
    const double reap_until = now() + kReapSeconds;
    outcome.reaped = false;
    for (;;) {
        const pid_t done = waitpid(pid, &outcome.status, WNOHANG);
        if (done == pid) {
            outcome.reaped = true;
            break;
        }
        if ((done < 0 && errno != EINTR) || now() >= reap_until) {
            break;
        }
        nap(10);
    }
    outcome.ended = now();
}

Outcome wait_sh_child(pid_t pid, double limit, bool hangup, OutputPipe& output, OutputPipe& errors,
                      InputPipe& input) {
    HX_ASSERT(pid > 0);
    const UniqueFd exited(static_cast<int>(syscall(SYS_pidfd_open, pid, 0)));
    Outcome outcome;
    output.drain();
    errors.drain();
    for (;;) {
        if (waitpid(pid, &outcome.status, WNOHANG) == pid) {
            outcome.ended = now();
            break;
        }
        if (pending_signal() != 0 || now() >= limit) {
            give_up_sh_child(pid, pending_signal() != 0 ? Ending::Signaled : Ending::TimedOut,
                             outcome);
            break;
        }
        std::array<pollfd, 5> waiters{
            pollfd{.fd = exited.get(), .events = POLLIN, .revents = 0},
            pollfd{.fd = hangup ? STDIN_FILENO : -1, .events = POLLRDHUP, .revents = 0},
            pollfd{.fd = output.fd(), .events = POLLIN, .revents = 0},
            pollfd{.fd = input.fd(), .events = POLLOUT, .revents = 0},
            pollfd{.fd = errors.fd(), .events = POLLIN, .revents = 0},
        };
        const double left = std::max(limit - now(), 0.0);
        wait_for(waiters, exited.valid() ? left : std::min(left, kNoPidfdPoll));
        if (waiters[2].revents != 0) {
            output.drain();
        }
        if (waiters[4].revents != 0) {
            errors.drain();
        }
        if ((waiters[1].revents & (POLLRDHUP | POLLHUP)) != 0) {
            give_up_sh_child(pid, Ending::HungUp, outcome);
            break;
        }
        if (waiters[3].revents != 0) {
            input.feed();
        }
    }
    return outcome;
}

int push_sh_result(lua_State* L, const Outcome& outcome, double started, OutputPipe& output,
                   OutputPipe& errors) {
    HX_ASSERT(L != nullptr);
    const Captured out_cap = output.result();
    lua_createtable(L, 0, 8);
    set_text(L, "out", out_cap.text);
    if (out_cap.omitted > 0) {
        set_number(L, "omitted", static_cast<double>(out_cap.omitted));
    }
    if (errors.valid()) {
        const Captured err_cap = errors.result();
        set_text(L, "err", err_cap.text);
        if (err_cap.omitted > 0) {
            set_number(L, "err_omitted", static_cast<double>(err_cap.omitted));
        }
    }
    if (!outcome.reaped) {
        set_number(L, "signal", SIGKILL);
    } else if (WIFEXITED(outcome.status)) {
        set_number(L, "code", WEXITSTATUS(outcome.status));
    } else if (WIFSIGNALED(outcome.status)) {
        set_number(L, "signal", WTERMSIG(outcome.status));
    }
    set_flag(L, "timed_out", outcome.ending == Ending::TimedOut);
    set_number(L, "seconds", outcome.ended - started);
    return 1;
}

}

int run_sh(lua_State* L, double deadline, const std::vector<Rule>& system_rules) {
    ShOptions opts = parse_sh_options(L, deadline, system_rules);
    const std::vector<pid_t> before = opts.wall ? descendants_now() : std::vector<pid_t>{};
    raise_if_signaled(L);
    if (opts.hangup) {
        pollfd already{.fd = STDIN_FILENO, .events = POLLRDHUP, .revents = 0};
        if (poll(&already, 1, 0) > 0 && (already.revents & (POLLRDHUP | POLLHUP)) != 0) {
            raise_error(L, "hung up");
        }
    }
    reap_exited();

    std::vector<char*> env_ptrs;
    if (opts.env_entries) {
        env_ptrs.reserve(opts.env_entries->size() + 1);
        for (std::string& entry : *opts.env_entries) {
            env_ptrs.push_back(entry.data());
        }
        env_ptrs.push_back(nullptr);
    }

    auto [out_r, out_w] = make_pipe(L);
    auto [err_r, err_w] = opts.split ? make_pipe(L) : std::pair<UniqueFd, UniqueFd>{};
    auto [in_r, in_w] = opts.input_data ? make_pipe(L) : std::pair<UniqueFd, UniqueFd>{};
    const double started = now();
    pid_t pid = try_spawn_sh_child(opts, env_ptrs, in_r, out_w, err_w);
    if (pid < 0) {
        pid = fork();
        if (pid < 0) {
            luaL_error(L, "fork: %s", error_text().c_str());
        }
        if (pid == 0) {
            exec_sh_child(opts, env_ptrs, in_r, out_w, err_w);
        }
    }
    out_w.reset();
    err_w.reset();
    in_r.reset();

    OutputPipe output(std::move(out_r));
    OutputPipe errors(std::move(err_r));
    InputPipe input(std::move(in_w), opts.input_data.value_or(std::string_view{}));
    const Outcome outcome =
        wait_sh_child(pid, now() + opts.timeout_secs, opts.hangup, output, errors, input);
    if (opts.wall) {
        kill_descendants(before);
    }
    output.drain();
    errors.drain();
    if (outcome.ending == Ending::Signaled) {
        raise_if_signaled(L);
    }
    if (outcome.ending == Ending::HungUp) {
        raise_error(L, "hung up");
    }
    if (outcome.ending == Ending::TimedOut && deadline > 0 && now() >= deadline) {
        keep_limit_check();
        raise_error(L, "timeout");
    }
    return push_sh_result(L, outcome, started, output, errors);
}

}
