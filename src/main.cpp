#include <curl/curl.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <exception>
#include <filesystem>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include <fmt/format.h>

#include "cli.h"
#include "embedded.h"
#include "host.h"
#include "sandbox.h"
#include "sys.h"
#include "vm.h"

namespace {

namespace fs = std::filesystem;

using hx::kExitFailure;
using hx::kExitUsage;
using hx::UsageError;

void remove_tree(const fs::path& root) noexcept {
    std::error_code ec;
    fs::permissions(root, fs::perms::owner_all, fs::perm_options::add | fs::perm_options::nofollow, ec);
    for (fs::recursive_directory_iterator it(root, fs::directory_options::skip_permission_denied, ec), end;
         !ec && it != end; it.increment(ec)) {
        std::error_code perm_ec;
        if (!it->is_symlink(perm_ec) && it->is_directory(perm_ec)) {
            fs::permissions(it->path(), fs::perms::owner_all, fs::perm_options::add | fs::perm_options::nofollow,
                            perm_ec);
        }
    }
    fs::remove_all(root, ec);
}

void sweep_unheld(const fs::path& base) noexcept {
    constexpr auto kSettled = std::chrono::minutes(1);
    std::error_code ec;
    for (fs::directory_iterator it(base, ec), end; !ec && it != end; it.increment(ec)) {
        std::error_code age_ec;
        const auto changed = fs::last_write_time(it->path(), age_ec);
        const hx::UniqueFd held(open(it->path().c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
        if (!age_ec && changed < fs::file_time_type::clock::now() - kSettled && held.valid() &&
            flock(held.get(), LOCK_EX | LOCK_NB) == 0) {
            remove_tree(it->path());
        }
    }
}

fs::path make_dir(const fs::path& base, std::string_view prefix) {
    std::error_code ec;
    fs::create_directories(base, ec);
    std::string pattern = (base / fmt::format("{}-XXXXXX", prefix)).string();
    if (mkdtemp(pattern.data()) == nullptr) {
        throw UsageError(fmt::format("cannot create a directory in {}: {}", base.string(), hx::error_text()));
    }
    fs::path resolved = fs::canonical(pattern, ec);
    if (ec) {
        const std::string why = ec.message();
        fs::remove_all(pattern, ec);
        throw UsageError(fmt::format("cannot resolve {}: {}", pattern, why));
    }
    return resolved;
}

fs::path temp_base() {
    std::error_code ec;
    fs::path base = fs::temp_directory_path(ec);
    if (ec) {
        throw UsageError(fmt::format("cannot find a temporary directory: {}", ec.message()));
    }
    return base;
}

std::optional<fs::path> cached_copies() {
    std::string cache = hx::env_or("XDG_CACHE_HOME");
    if (!cache.starts_with('/')) {
        const std::string home = hx::env_or("HOME");
        if (!home.starts_with('/')) {
            return std::nullopt;
        }
        cache = home + "/.cache";
    }
    return fs::path(cache) / "hx" / "copies";
}

hx::UniqueFd hold_dir(const fs::path& dir) {
    hx::UniqueFd fd(open(dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC));
    if (!fd.valid() || flock(fd.get(), LOCK_EX | LOCK_NB) != 0) {
        const std::string why = hx::error_text();
        remove_tree(dir);
        throw UsageError(fmt::format("cannot hold {}: {}", dir.string(), why));
    }
    return fd;
}

class SessionDirs {
  public:
    SessionDirs(const fs::path& project, bool quiet) {
        const fs::path system_tmp = temp_base();
        tmp_ = make_dir(system_tmp, "hx");
        held_[0] = hold_dir(tmp_);
        setenv("TMPDIR", tmp_.c_str(), 1);  // NOLINT(concurrency-mt-unsafe)
        try {
            if (const std::optional<fs::path> base = cached_copies()) {
                sweep_unheld(*base);
                try {
                    copies_ = make_dir(*base, project.filename().string());
                    held_[1] = hold_dir(copies_);
                } catch (const UsageError& error) {
                    copies_.clear();
                    if (!quiet) {
                        fmt::print(stderr,
                                   "hx: note: agents' copies of the project go in the temporary directory, since {}\n",
                                   error.what());
                    }
                }
            }
            if (copies_.empty()) {
                copies_ = make_dir(system_tmp, "hx-copies");
            }
        } catch (...) {
            remove_tree(tmp_);
            throw;
        }
        remover_ = start_remover({tmp_, copies_});
    }
    SessionDirs(const SessionDirs&) = delete;
    SessionDirs& operator=(const SessionDirs&) = delete;
    ~SessionDirs() {
        remove_tree(copies_);
        remove_tree(tmp_);
        held_[1].reset();
        held_[0].reset();
        if (shutdown(remover_.get(), SHUT_WR) == 0) {
            pollfd gone{.fd = remover_.get(), .events = POLLIN, .revents = 0};
            static_cast<void>(poll(&gone, 1, kRemoverWaitMs));
        }
    }

    [[nodiscard]] const fs::path& tmp() const noexcept { return tmp_; }
    [[nodiscard]] const fs::path& copies() const noexcept { return copies_; }

  private:
    static constexpr int kRemoverWaitMs = 1000;

    static hx::UniqueFd start_remover(const std::array<fs::path, 2>& dirs) noexcept {
        std::array<hx::UniqueFd, 2> parents = {
            hx::UniqueFd(open(dirs[0].parent_path().c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC)),
            hx::UniqueFd(open(dirs[1].parent_path().c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC)),
        };
        std::array<int, 2> ends{};
        if (!parents[0].valid() || !parents[1].valid() ||
            socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, ends.data()) != 0) {
            return {};
        }
        hx::UniqueFd ours(ends[0]);
        const hx::UniqueFd theirs(ends[1]);
        const pid_t pid = fork();
        if (pid == 0) {
            const pid_t remover = chdir("/") == 0 ? fork() : -1;
            if (remover != 0) {
                _exit(remover > 0 ? 0 : 1);
            }
            setsid();
            prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
            prctl(PR_SET_NAME, "hx-tmpdir", 0, 0, 0);
            dup2(theirs.get(), 0);
            dup2(parents[0].get(), 1);
            dup2(parents[1].get(), 2);
            static_cast<void>(close_range(3, ~0U, 0));
            char byte = 0;
            ssize_t got = 0;
            do {
                got = read(STDIN_FILENO, &byte, 1);
            } while (got > 0 || (got < 0 && errno == EINTR));
            if (fchdir(2) == 0) {
                remove_tree(dirs[1].filename());
            }
            if (fchdir(1) == 0) {
                remove_tree(dirs[0].filename());
            }
            _exit(0);
        }
        int status = -1;
        while (pid > 0 && waitpid(pid, &status, 0) < 0 && errno == EINTR) {
        }
        return status == 0 ? std::move(ours) : hx::UniqueFd();
    }

    fs::path tmp_;
    fs::path copies_;
    std::array<hx::UniqueFd, 2> held_;
    hx::UniqueFd remover_;
};

class CurlGlobal {
  public:
    CurlGlobal() {
        if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK) {
            throw std::runtime_error("cannot initialise libcurl");
        }
    }
    CurlGlobal(const CurlGlobal&) = delete;
    CurlGlobal& operator=(const CurlGlobal&) = delete;
    ~CurlGlobal() { curl_global_cleanup(); }
};

void close_inherited_fds() {
    while (true) {
        const int fd = ::open("/dev/null", O_RDWR);
        if (fd < 0) {
            throw std::runtime_error(fmt::format("/dev/null: {}", hx::error_text()));
        }
        if (fd > STDERR_FILENO) {
            ::close(fd);
            break;
        }
    }
    if (hx::cloexec_above_stderr() != 0) {
        throw std::runtime_error(fmt::format("cannot mark inherited descriptors close-on-exec: {}", hx::error_text()));
    }
}

class Judge {
  public:
    Judge(pid_t pid, hx::UniqueFd channel, fs::path state) noexcept
        : pid_(pid), channel_(std::move(channel)), state_(std::move(state)) {}
    Judge(Judge&& other) noexcept
        : pid_(std::exchange(other.pid_, -1)),
          channel_(std::move(other.channel_)),
          state_(std::move(other.state_)),
          pinned_(other.pinned_) {}
    Judge& operator=(const Judge&) = delete;
    Judge& operator=(Judge&&) = delete;
    Judge(const Judge&) = delete;
    ~Judge() { static_cast<void>(stop()); }

    void pin(const std::vector<int>& session_cpus) {
        hx::pin_cpus(session_cpus);
        pinned_ = true;
    }
    [[nodiscard]] bool pinned() const noexcept { return pinned_; }
    [[nodiscard]] hx::UniqueFd share_channel() const {
        hx::UniqueFd shared(fcntl(channel_.get(), F_DUPFD_CLOEXEC, 0));
        if (!shared.valid()) {
            throw std::runtime_error(fmt::format("judge channel: {}", hx::error_text()));
        }
        return shared;
    }
    void finish() {
        if (!stop()) {
            fmt::print(stderr, "hx: the judge did not finish; its state is in {}\n", state_.string());
        }
    }

  private:
    bool stop() noexcept {
        if (pid_ < 0) {
            return true;
        }
        const pid_t pid = std::exchange(pid_, -1);
        if (channel_.valid()) {
            shutdown(channel_.get(), SHUT_WR);
            channel_.reset();
        }
        constexpr int kWaitTicks = 300;
        for (int tick = 0; tick < kWaitTicks; ++tick) {
            const pid_t done = waitpid(pid, nullptr, WNOHANG);
            if (done == pid || (done < 0 && errno == ECHILD)) {
                return true;
            }
            hx::nap(100);
        }
        return false;
    }

    pid_t pid_;
    hx::UniqueFd channel_;
    fs::path state_;
    bool pinned_ = false;
};

bool reaches(const std::vector<hx::Rule>& rules, const fs::path& path) {
    return std::ranges::any_of(rules, [&](const hx::Rule& rule) {
        std::error_code ec;
        const fs::path dir = fs::weakly_canonical(rule.path, ec);
        return !ec && hx::beneath(path, dir);
    });
}

fs::path make_judge_state(const fs::path& project) {
    std::string base = hx::env_or("XDG_STATE_HOME");
    if (!base.starts_with('/')) {
        base = hx::env_or("HOME") + "/.local/state";
    }
    const fs::path parent = fs::path(base) / "hx" / "judge";
    std::error_code ec;
    fs::create_directories(parent, ec);
    const std::time_t now = std::time(nullptr);
    std::tm local{};
    localtime_r(&now, &local);
    std::array<char, 32> stamp{};
    const std::size_t length = std::strftime(stamp.data(), stamp.size(), "%Y%m%d-%H%M%S", &local);
    std::string pattern =
        (parent / fmt::format("{}-{}-XXXXXX", project.filename().string(), std::string_view(stamp.data(), length)))
            .string();
    if (ec || mkdtemp(pattern.data()) == nullptr) {
        throw UsageError(fmt::format("cannot make the judge's state directory in {}: {}", parent.string(),
                                     ec ? ec.message() : hx::error_text()));
    }
    return fs::canonical(pattern);
}

std::vector<int> await_judge(int channel) {
    std::string line;
    char c = 0;
    while (line.size() < 4096) {
        const ssize_t n = read(channel, &c, 1);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0 || c == '\n') {
            break;
        }
        line += c;
    }
    std::vector<int> session_cpus;
    std::istringstream words(line);
    std::string first;
    words >> first;
    for (int cpu = 0; words >> cpu;) {
        session_cpus.push_back(cpu);
    }
    if (first != "ready" || !words.eof()) {
        throw UsageError(line.empty() ? "the judge did not start" : fmt::format("the judge cannot start: {}", line));
    }
    return session_cpus;
}

Judge spawn_judge(const hx::WallPolicy& policy, const hx::Options& options, const std::string& kit_dir,
                  const fs::path& project, const fs::path& tmp) {
    const std::string path = policy.unwritable_path();
    const hx::JudgeWalls walls = policy.judge_walls(tmp);
    std::error_code ec;
    const fs::path kit = fs::canonical(kit_dir, ec);
    if (ec || !fs::is_directory(kit)) {
        throw UsageError(fmt::format("--judge {}: not a directory", kit_dir));
    }
    for (const char* name : {"run", "build", "check"}) {
        const fs::path script = kit / name;
        if ((std::string_view(name) == "run" || fs::exists(script)) &&
            (!fs::is_regular_file(script) || access(script.c_str(), X_OK) != 0)) {
            throw UsageError(fmt::format("--judge {}: {} must be an executable file", kit.string(), name));
        }
    }
    if (fs::exists(kit / "kit.json") && !fs::is_regular_file(kit / "kit.json")) {
        throw UsageError(fmt::format("--judge {}: kit.json must be a file", kit.string()));
    }
    if (reaches(walls.agent, kit)) {
        throw UsageError(
            fmt::format("--judge {}: the agent could read the kit there; keep it outside the project, the "
                        "system directories and every --ro and --rw path",
                        kit.string()));
    }
    fs::path state = make_judge_state(project);
    if (reaches(walls.agent, state)) {
        fs::remove(state, ec);
        throw UsageError(
            fmt::format("the judge's state directory {} would be within the agent's reach", state.string()));
    }
    std::array<int, 2> ends{};
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, ends.data()) != 0) {
        throw std::runtime_error(fmt::format("socketpair: {}", hx::error_text()));
    }
    hx::UniqueFd parent_end(ends[0]);
    hx::UniqueFd child_end(ends[1]);
    static_cast<void>(std::fflush(nullptr));
    const pid_t pid = fork();
    if (pid < 0) {
        throw std::runtime_error(fmt::format("fork: {}", hx::error_text()));
    }
    if (pid == 0) {
        parent_end.reset();
        int status = kExitFailure;
        try {
            setsid();
            if (dup2(child_end.get(), STDIN_FILENO) < 0 || dup2(child_end.get(), STDOUT_FILENO) < 0) {
                throw std::runtime_error(fmt::format("judge: dup2: {}", hx::error_text()));
            }
            child_end.reset();
            std::clearerr(stdin);
            static_cast<void>(std::setvbuf(stdout, nullptr, _IOLBF, 0));
            const fs::path judge_tmp = state / "tmp";
            fs::create_directories(judge_tmp);
            setenv("TMPDIR", judge_tmp.c_str(), 1);  // NOLINT(concurrency-mt-unsafe)
            setenv("PATH", path.c_str(), 1);         // NOLINT(concurrency-mt-unsafe)

            std::vector<hx::Rule> rules = walls.system;
            rules.push_back({.path = project.string(), .access = hx::Access::Read, .required = true});
            rules.push_back({.path = kit.string(), .access = hx::Access::Read, .required = true});
            rules.push_back({.path = state.string(), .access = hx::Access::Write, .required = true});
            rules.insert(rules.end(), walls.user.begin(), walls.user.end());
            const hx::Sandbox wall = hx::Sandbox::confine(rules, walls.unix_sockets);
            prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);

            hx::HostConfig config;
            config.args = {kit.string(), state.string()};
            for (const hx::Rule& rule : walls.user) {
                config.args.emplace_back(rule.access == hx::Access::Write ? "--rw" : "--ro");
                config.args.push_back(rule.path);
            }
            config.quiet = options.quiet;
            config.system_rules = policy.system_rules();
            status = hx::run_module(std::move(config), wall, hx::kJudge, "=judge");
        } catch (const std::exception& error) {
            fmt::print(stderr, "hx: judge: {}\n", error.what());
        }
        static_cast<void>(std::fflush(stderr));
        _exit(status);
    }
    child_end.reset();
    const int channel = parent_end.get();
    Judge judge(pid, std::move(parent_end), std::move(state));
    if (const std::vector<int> session_cpus = await_judge(channel); !session_cpus.empty()) {
        judge.pin(session_cpus);
    }
    return judge;
}

fs::path project_path() {
    std::error_code ec;
    fs::path project = fs::canonical(fs::current_path(ec), ec);
    if (ec) {
        throw UsageError(fmt::format("cannot resolve the current directory: {}", ec.message()));
    }
    return project;
}

void sweep_worker_copies(const fs::path& dir) noexcept {
    std::error_code ec;
    const fs::file_status status = fs::symlink_status(dir, ec);
    if (ec || fs::is_symlink(status) || !fs::is_directory(status)) {
        return;
    }
    bool kept = false;
    for (fs::directory_iterator it(dir, ec), end; !ec && it != end; it.increment(ec)) {
        std::error_code entry_ec;
        const bool is_patch =
            !it->is_symlink(entry_ec) && it->is_regular_file(entry_ec) && it->path().extension() == ".patch";
        if (is_patch) {
            kept = true;
            continue;
        }
        remove_tree(it->path());
    }
    if (!kept) {
        remove_tree(dir);
    }
}

int run_worker(const hx::Options& options, const SessionDirs* shared = nullptr, const fs::path& worker_copies = {},
               hx::UniqueFd permission_channel = {}, std::string permission_resume = {}) {
    if (options.mode == hx::Mode::Help) {
        fmt::print("{}", hx::usage());
        return 0;
    }
    if (options.mode == hx::Mode::Version) {
        fmt::print("hx {}\n", hx::kVersion);
        return 0;
    }
    if (options.mode == hx::Mode::Init) {
        return hx::init_project(options.full);
    }

    hx::HostConfig config = hx::build_host_config(options);
    const std::optional<std::string> script = hx::read_script(options);

    const fs::path project = project_path();
    const hx::WallPolicy policy(project, options.read_paths, options.write_paths, options.unix_sockets);
    std::optional<SessionDirs> owned;
    if (shared == nullptr) {
        shared = &owned.emplace(project, options.quiet);
    }
    const SessionDirs& dirs = *shared;
    const fs::path& copies = worker_copies.empty() ? dirs.copies() : worker_copies;
    const fs::path copies_read = worker_copies.empty() ? fs::path{} : dirs.copies();
    if (permission_channel.valid()) {
        config.permission_channel = std::move(permission_channel);
        config.permission_resume = std::move(permission_resume);
        std::error_code ec;
        for (hx::Rule& rule : policy.agent_rules(dirs.tmp(), copies, copies_read)) {
            const fs::path path = fs::canonical(rule.path, ec);
            if (!ec) {
                rule.path = path.string();
                config.file_grants.push_back(std::move(rule));
            }
        }
    }

    static_cast<void>(std::setvbuf(stdout, nullptr, _IOLBF, 0));
    if (options.judge) {
        policy.check();
    }
    std::optional<Judge> judge =
        options.judge ? std::optional(spawn_judge(policy, options, *options.judge, project, dirs.tmp())) : std::nullopt;
    const CurlGlobal curl;
    const hx::Sandbox sandbox = options.sandbox ? policy.confine(dirs.tmp(), copies, copies_read) : hx::Sandbox::none();
    if (sandbox.confined() && !sandbox.blocks_unix_sockets()) {
        fmt::print(stderr,
                   "hx: note: this kernel's Landlock (ABI {}) cannot stop commands from connecting to unix sockets "
                   "such as the D-Bus session bus or ssh-agent; ABI {} can. See docs/wall.md.\n",
                   sandbox.abi(), hx::Sandbox::kUnixSocketAbi);
    }
    prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
    config.system_rules = policy.system_rules();
    config.confined_rules = policy.confined_rules();
    config.project = project;
    config.copies = copies;
    if (judge) {
        config.judge = judge->share_channel();
        config.judge_pinned = judge->pinned();
    }
    const auto finish_judge = [&] {
        if (judge) {
            judge->finish();
        }
    };
    if (script) {
        return hx::run_module(std::move(config), sandbox, *script, fmt::format("={}", options.script), finish_judge);
    }
    return hx::run_loop(std::move(config), sandbox, options.built_in_loop, finish_judge);
}

int report(const char* message, int status) noexcept {
    static_cast<void>(std::fputs("hx: ", stderr));
    static_cast<void>(std::fputs(message, stderr));
    static_cast<void>(std::fputc('\n', stderr));
    return status;
}

// NOLINTNEXTLINE(cppcoreguidelines-avoid-non-const-global-variables)
volatile std::sig_atomic_t permission_worker = 0;

// NOLINTNEXTLINE(misc-const-correctness)
void forward_permission_signal(int sig, siginfo_t* info, void* /*context*/) {
    const int error = errno;
    if (permission_worker > 0 && info->si_code != SI_KERNEL) {
        static_cast<void>(kill(permission_worker, sig));
    }
    errno = error;
}

struct PermissionRequest {
    std::string path;
    std::string log;
    bool write;
};

std::optional<PermissionRequest> permission_request(std::string_view message, const hx::Options& options,
                                                    const fs::path& copies_root) {
    const std::size_t split = message.find('\0');
    if (split == std::string_view::npos || split < 2 || (message.front() != 'r' && message.front() != 'w')) {
        return std::nullopt;
    }
    PermissionRequest request{
        .path = std::string(message.substr(1, split - 1)),
        .log = std::string(message.substr(split + 1)),
        .write = message.front() == 'w',
    };
    std::error_code ec;
    const fs::path path = fs::canonical(request.path, ec);
    constexpr std::string_view kLog = ".hx/log/";
    const std::string_view log(request.log);
    if (ec || path != request.path || !log.starts_with(kLog) || !log.ends_with(".json") ||
        log.substr(kLog.size()).find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.") !=
            std::string_view::npos) {
        return std::nullopt;
    }
    if (request.write &&
        hx::allows_file({{.path = copies_root.string(), .access = hx::Access::Write, .required = true}}, path,
                        hx::Access::Write)) {
        return std::nullopt;
    }
    auto reads = options.read_paths;
    auto writes = options.write_paths;
    (request.write ? writes : reads).push_back(request.path);
    const fs::path project = fs::current_path(ec);
    if (ec) {
        return std::nullopt;
    }
    try {
        hx::WallPolicy(project, std::move(reads), std::move(writes), options.unix_sockets).check();
    } catch (const UsageError&) {
        return std::nullopt;
    }
    return request;
}

bool confirm_permission(const PermissionRequest& request) {
    fmt::print(stderr, "hx: grant {} {:?} and resume? [y/N] ", request.write ? "--rw" : "--ro", request.path);
    static_cast<void>(std::fflush(stderr));
    char first = 0;
    if (read(STDIN_FILENO, &first, 1) != 1 || first == '\n') {
        return false;
    }
    bool yes = first == 'y' || first == 'Y';
    for (char byte = 0; read(STDIN_FILENO, &byte, 1) == 1;) {
        if (byte == '\n') {
            return yes;
        }
        yes = false;
    }
    return false;
}

int supervise_permissions(hx::Options options) {
    const SessionDirs dirs(project_path(), options.quiet);
    constexpr std::array kSignals{SIGINT, SIGTERM, SIGHUP};
    struct sigaction relay{};
    relay.sa_sigaction = forward_permission_signal;
    relay.sa_flags = SA_SIGINFO;
    sigemptyset(&relay.sa_mask);
    std::array<struct sigaction, kSignals.size()> original{};
    for (std::size_t i = 0; i < kSignals.size(); ++i) {
        sigaction(kSignals.at(i), &relay, &original.at(i));
    }
    prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
    const pid_t supervisor = getpid();
    std::string resume;
    while (true) {
        const fs::path worker_copies = make_dir(dirs.copies(), "worker");
        std::array<int, 2> ends{};
        if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, ends.data()) != 0) {
            throw std::runtime_error(fmt::format("socketpair: {}", hx::error_text()));
        }
        hx::UniqueFd parent(ends[0]);
        hx::UniqueFd child(ends[1]);
        const pid_t pid = fork();
        if (pid < 0) {
            throw std::runtime_error(fmt::format("fork: {}", hx::error_text()));
        }
        if (pid == 0) {
            parent.reset();
            for (std::size_t i = 0; i < kSignals.size(); ++i) {
                sigaction(kSignals.at(i), &original.at(i), nullptr);
            }
            if (prctl(PR_SET_PDEATHSIG, SIGTERM) != 0 || getppid() != supervisor) {
                _exit(kExitFailure);
            }
            int status = kExitFailure;
            try {
                status = run_worker(options, &dirs, worker_copies, std::move(child), resume);
            } catch (const UsageError& error) {
                status = report(error.what(), kExitUsage);
            } catch (const std::exception& error) {
                status = report(error.what(), kExitFailure);
            }
            static_cast<void>(std::fflush(nullptr));
            _exit(status);
        }
        permission_worker = pid;
        child.reset();
        std::optional<PermissionRequest> approved;
        bool restart = false;
        std::array<char, 8192> buffer{};
        while (true) {
            const ssize_t got = recv(parent.get(), buffer.data(), buffer.size(), MSG_TRUNC);
            if (got < 0 && errno == EINTR) {
                continue;
            }
            if (got <= 0) {
                break;
            }
            if (std::cmp_less_equal(got, buffer.size())) {
                const std::string_view message(buffer.data(), static_cast<std::size_t>(got));
                if (message == "+" && approved) {
                    restart = true;
                    break;
                }
                approved = permission_request(message, options, dirs.copies());
                if (approved && !confirm_permission(*approved)) {
                    approved.reset();
                }
            } else {
                approved.reset();
            }
            const char reply = approved ? 'y' : 'n';
            if (send(parent.get(), &reply, 1, MSG_NOSIGNAL) != 1) {
                break;
            }
        }
        parent.reset();
        int status = 0;
        pid_t waited = 0;
        do {
            waited = waitpid(pid, &status, 0);
        } while (waited < 0 && errno == EINTR);
        permission_worker = 0;
        if (waited < 0) {
            throw std::runtime_error(fmt::format("waitpid: {}", hx::error_text()));
        }
        if (!restart || !approved || status != 0) {
            return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
        }
        sweep_worker_copies(worker_copies);
        resume = fmt::format("{} {:?}", approved->write ? "--rw" : "--ro", approved->path);
        (approved->write ? options.write_paths : options.read_paths).push_back(std::move(approved->path));
        options.resume = std::move(approved->log);
    }
}

int run(const std::vector<std::string_view>& argv) {
    close_inherited_fds();
    hx::Options options = hx::parse_args(argv);
    if (options.mode == hx::Mode::Config) {
        std::optional<fs::path> project;
        if (!options.config.help) {
            std::error_code ec;
            if (fs::path cwd = fs::canonical(fs::current_path(ec), ec); !ec) {
                project = std::move(cwd);
            } else if (options.config.scope != hx::ConfigScope::Global) {
                throw UsageError(fmt::format("cannot resolve the current directory: {}", ec.message()));
            }
        }
        return hx::run_config(options.config, project);
    }
    if (options.mode == hx::Mode::Agent || options.mode == hx::Mode::Script) {
        const fs::path project = project_path();
        hx::apply_config(options, hx::load_config(project, options.write_paths), project);
    }
    if (options.mode == hx::Mode::Agent && !options.no_input && !options.judge && options.sandbox &&
        isatty(STDIN_FILENO) != 0) {
        return supervise_permissions(std::move(options));
    }
    return run_worker(options);
}

}  // namespace

int main(int argc, char** argv) {
    try {
        // NOLINTNEXTLINE(cppcoreguidelines-pro-bounds-pointer-arithmetic)
        return run(std::vector<std::string_view>(argv + std::min(argc, 1), argv + argc));
    } catch (const UsageError& error) {
        return report(error.what(), kExitUsage);
    } catch (const std::exception& error) {
        return report(error.what(), kExitFailure);
    } catch (...) {
        return report("unknown error", kExitFailure);
    }
}
