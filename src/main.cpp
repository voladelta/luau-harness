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
#include <exception>
#include <filesystem>
#include <format>
#include <optional>
#include <print>
#include <ranges>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include "chatsub.h"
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
    fs::permissions(root, fs::perms::owner_all, fs::perm_options::add | fs::perm_options::nofollow,
                    ec);
    for (fs::recursive_directory_iterator
             it(root, fs::directory_options::skip_permission_denied, ec),
         end;
         !ec && it != end; it.increment(ec)) {
        std::error_code perm_ec;
        if (!it->is_symlink(perm_ec) && it->is_directory(perm_ec)) {
            fs::permissions(it->path(), fs::perms::owner_all,
                            fs::perm_options::add | fs::perm_options::nofollow, perm_ec);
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
        const hx::UniqueFd held(
            open(it->path().c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
        if (!age_ec && changed < fs::file_time_type::clock::now() - kSettled && held.valid() &&
            flock(held.get(), LOCK_EX | LOCK_NB) == 0) {
            remove_tree(it->path());
        }
    }
}

fs::path make_dir(const fs::path& base, std::string_view prefix) {
    std::error_code ec;
    fs::create_directories(base, ec);
    std::string pattern = (base / std::format("{}-XXXXXX", prefix)).string();
    if (mkdtemp(pattern.data()) == nullptr) {
        throw UsageError(
            std::format("cannot create a directory in {}: {}", base.string(), hx::error_text()));
    }
    fs::path resolved = fs::canonical(pattern, ec);
    if (ec) {
        const std::string why = ec.message();
        fs::remove_all(pattern, ec);
        throw UsageError(std::format("cannot resolve {}: {}", pattern, why));
    }
    return resolved;
}

fs::path temp_base() {
    std::error_code ec;
    fs::path base = fs::temp_directory_path(ec);
    if (ec) {
        throw UsageError(std::format("cannot find a temporary directory: {}", ec.message()));
    }
    return base;
}

std::optional<fs::path> cached_copies() {
    if (const std::optional<fs::path> dir = hx::xdg_dir("XDG_CACHE_HOME", ".cache")) {
        return *dir / "hx" / "copies";
    }
    return std::nullopt;
}

hx::UniqueFd hold_dir(const fs::path& dir) {
    hx::UniqueFd fd(open(dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC));
    if (!fd.valid() || flock(fd.get(), LOCK_EX | LOCK_NB) != 0) {
        const std::string why = hx::error_text();
        remove_tree(dir);
        throw UsageError(std::format("cannot hold {}: {}", dir.string(), why));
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
                        std::println(stderr,
                                     "hx: note: agents' copies of the project go in the temporary "
                                     "directory, since {}",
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
            throw std::runtime_error(std::format("/dev/null: {}", hx::error_text()));
        }
        if (fd > STDERR_FILENO) {
            ::close(fd);
            break;
        }
    }
    if (hx::cloexec_above_stderr() != 0) {
        throw std::runtime_error(
            std::format("cannot mark inherited descriptors close-on-exec: {}", hx::error_text()));
    }
}

fs::path project_path() {
    std::error_code ec;
    fs::path project = fs::canonical(fs::current_path(ec), ec);
    if (ec) {
        throw UsageError(std::format("cannot resolve the current directory: {}", ec.message()));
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
        const bool is_patch = !it->is_symlink(entry_ec) && it->is_regular_file(entry_ec) &&
                              it->path().extension() == ".patch";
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

int run_worker(const hx::Options& options, const fs::path& project,
               const SessionDirs* shared = nullptr, const fs::path& worker_copies = {},
               hx::UniqueFd permission_channel = {}, std::string permission_resume = {}) {
    hx::HostConfig config = hx::build_host_config(options);
    const std::optional<std::string> script = hx::read_script(options);

    const hx::WallPolicy policy(project, options.read_paths, options.write_paths,
                                options.unix_sockets);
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
    const CurlGlobal curl;
    if (config.provider == "chatsub") {
        if (!options.sandbox) {
            throw UsageError("chatsub requires the sandbox");
        }
        config.chat =
            hx::chatsub::start(config.model, policy.agent_rules(dirs.tmp(), copies, copies_read));
    }
    const hx::Sandbox sandbox =
        options.sandbox ? policy.confine(dirs.tmp(), copies, copies_read) : hx::Sandbox::none();
    if (sandbox.confined() && !sandbox.blocks_unix_sockets()) {
        std::println(stderr,
                     "hx: note: this kernel's Landlock (ABI {}) cannot stop commands from "
                     "connecting to unix sockets "
                     "such as the D-Bus session bus or ssh-agent; ABI {} can. See docs/wall.md.",
                     sandbox.abi(), hx::Sandbox::kUnixSocketAbi);
    }
    prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
    config.system_rules = policy.system_rules();
    config.confined_rules = policy.confined_rules();
    config.project = project;
    config.copies = copies;
    if (script) {
        return hx::run_module(std::move(config), sandbox, *script,
                              std::format("={}", options.script));
    }
    return hx::run_loop(std::move(config), sandbox, options.built_in_loop);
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
void forward_permission_signal(int sig, siginfo_t* info, void*) {
    const int error = errno;
    if (permission_worker > 0 && info->si_code != SI_KERNEL) {
        static_cast<void>(kill(permission_worker, sig));
    }
    errno = error;
}

class SignalRelay {
  public:
    SignalRelay() noexcept {
        sigemptyset(&stops_);
        for (const int sig : kSignals) {
            sigaddset(&stops_, sig);
        }
        pthread_sigmask(SIG_BLOCK, &stops_, &before_);
        struct sigaction relay{};
        relay.sa_sigaction = forward_permission_signal;
        relay.sa_flags = SA_SIGINFO;
        sigemptyset(&relay.sa_mask);
        for (auto [signal, action] : std::views::zip(kSignals, original_)) {
            sigaction(signal, &relay, &action);
        }
    }
    SignalRelay(const SignalRelay&) = delete;
    SignalRelay& operator=(const SignalRelay&) = delete;
    ~SignalRelay() {
        permission_worker = 0;
        restore_handlers();
        pthread_sigmask(SIG_SETMASK, &before_, nullptr);
    }

    void block() const noexcept { pthread_sigmask(SIG_BLOCK, &stops_, nullptr); }

    void attach(pid_t pid) const noexcept {
        permission_worker = pid;
        pthread_sigmask(SIG_SETMASK, &before_, nullptr);
    }

    void detach() const noexcept { permission_worker = 0; }

    void reset_in_child() const noexcept {
        permission_worker = 0;
        restore_handlers();
        pthread_sigmask(SIG_SETMASK, &before_, nullptr);
    }

  private:
    static constexpr std::array kSignals{SIGINT, SIGTERM, SIGHUP};

    void restore_handlers() const noexcept {
        for (auto [signal, action] : std::views::zip(kSignals, original_)) {
            sigaction(signal, &action, nullptr);
        }
    }

    sigset_t stops_{};
    sigset_t before_{};
    std::array<struct sigaction, kSignals.size()> original_{};
};

struct PermissionRequest {
    std::string path;
    std::string log;
    bool write;
};

enum class SupervisorPhase : std::uint8_t { Idle, Approved, Restarting };

std::optional<PermissionRequest> permission_request(std::string_view message,
                                                    const hx::Options& options,
                                                    const fs::path& project,
                                                    const fs::path& copies_root) {
    const std::size_t split = message.find('\0');
    if (split == std::string_view::npos || split < 2 ||
        (message.front() != 'r' && message.front() != 'w')) {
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
        log.substr(kLog.size())
                .find_first_not_of(
                    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.") !=
            std::string_view::npos) {
        return std::nullopt;
    }
    if (request.write && hx::beneath(path, copies_root)) {
        return std::nullopt;
    }
    auto reads = options.read_paths;
    auto writes = options.write_paths;
    (request.write ? writes : reads).push_back(request.path);
    try {
        hx::WallPolicy(project, std::move(reads), std::move(writes), options.unix_sockets).check();
    } catch (const UsageError&) {
        return std::nullopt;
    }
    return request;
}

bool confirm_permission(const PermissionRequest& request) {
    std::print(stderr, "hx: grant {} {:?} and resume? [y/N] ", request.write ? "--rw" : "--ro",
               request.path);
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

std::pair<SupervisorPhase, std::optional<PermissionRequest>> handle_permission_channel(
    int parent_fd, const SignalRelay& relay, const hx::Options& options, const fs::path& project,
    const fs::path& copies) {
    HX_ASSERT(parent_fd >= 0);
    SupervisorPhase phase = SupervisorPhase::Idle;
    std::optional<PermissionRequest> approved;
    std::array<char, 8192> buffer{};
    for (;;) {
        const ssize_t got = recv(parent_fd, buffer.data(), buffer.size(), MSG_TRUNC);
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got <= 0) {
            break;
        }
        if (std::cmp_less_equal(got, buffer.size())) {
            const std::string_view message(buffer.data(), static_cast<std::size_t>(got));
            if (message == "+" && phase == SupervisorPhase::Approved) {
                relay.block();
                phase = SupervisorPhase::Restarting;
                break;
            }
            approved = permission_request(message, options, project, copies);
            if (approved && !confirm_permission(*approved)) {
                approved.reset();
            }
            phase = approved ? SupervisorPhase::Approved : SupervisorPhase::Idle;
        } else {
            approved.reset();
            phase = SupervisorPhase::Idle;
        }
        const char reply = phase == SupervisorPhase::Approved ? 'y' : 'n';
        if (send(parent_fd, &reply, 1, MSG_NOSIGNAL) != 1) {
            break;
        }
    }
    return {phase, std::move(approved)};
}

int supervise_permissions(hx::Options options, const fs::path& project) {
    const SessionDirs dirs(project, options.quiet);
    const SignalRelay relay;
    prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
    const pid_t supervisor = getpid();
    std::string resume;
    for (;;) {
        const fs::path worker_copies = make_dir(dirs.copies(), "worker");
        std::array<int, 2> ends{};
        if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, ends.data()) != 0) {
            throw std::runtime_error(std::format("socketpair: {}", hx::error_text()));
        }
        hx::UniqueFd parent(ends[0]);
        hx::UniqueFd child(ends[1]);
        HX_ASSERT(parent.valid());
        HX_ASSERT(child.valid());
        const pid_t pid = fork();
        if (pid < 0) {
            throw std::runtime_error(std::format("fork: {}", hx::error_text()));
        }
        if (pid == 0) {
            parent.reset();
            relay.reset_in_child();
            if (prctl(PR_SET_PDEATHSIG, SIGTERM) != 0 || getppid() != supervisor) {
                _exit(kExitFailure);
            }
            int status = kExitFailure;
            try {
                status =
                    run_worker(options, project, &dirs, worker_copies, std::move(child), resume);
            } catch (const UsageError& error) {
                status = report(error.what(), kExitUsage);
            } catch (const std::exception& error) {
                status = report(error.what(), kExitFailure);
            }
            static_cast<void>(std::fflush(nullptr));
            _exit(status);
        }
        relay.attach(pid);
        child.reset();
        auto [phase, approved] =
            handle_permission_channel(parent.get(), relay, options, project, dirs.copies());
        parent.reset();
        int status = 0;
        pid_t waited = 0;
        do {
            waited = waitpid(pid, &status, 0);
        } while (waited < 0 && errno == EINTR);
        relay.detach();
        if (waited < 0) {
            throw std::runtime_error(std::format("waitpid: {}", hx::error_text()));
        }
        if (phase != SupervisorPhase::Restarting || !approved || status != 0) {
            return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
        }
        sweep_worker_copies(worker_copies);
        resume = std::format("{} {:?}", approved->write ? "--rw" : "--ro", approved->path);
        (approved->write ? options.write_paths : options.read_paths)
            .push_back(std::move(approved->path));
        options.resume = std::move(approved->log);
    }
}

int run(const std::vector<std::string_view>& argv) {
    close_inherited_fds();
    if (!argv.empty() && argv.front() == "chatsub") {
        if (argv.size() != 3) {
            throw UsageError("hx chatsub login|status|logout|forget|models PROFILE");
        }
        const CurlGlobal curl;
        return hx::chatsub::command(argv[1], std::string(argv[2]));
    }
    hx::Options options = hx::parse_args(argv);
    if (options.mode == hx::Mode::Help) {
        std::print("{}", hx::usage());
        return 0;
    }
    if (options.mode == hx::Mode::Version) {
        std::println("hx {}", hx::kVersion);
        return 0;
    }
    if (options.mode == hx::Mode::Init) {
        return hx::init_project(options.full);
    }
    if (options.mode == hx::Mode::Config) {
        std::optional<fs::path> project;
        if (!options.config.help) {
            std::error_code ec;
            if (fs::path cwd = fs::canonical(fs::current_path(ec), ec); !ec) {
                project = std::move(cwd);
            } else if (options.config.scope != hx::ConfigScope::Global) {
                throw UsageError(
                    std::format("cannot resolve the current directory: {}", ec.message()));
            }
        }
        return hx::run_config(options.config, project);
    }
    const fs::path project = project_path();
    hx::apply_config(options, hx::load_config(project, options.write_paths), project);
    if (options.mode == hx::Mode::Agent && !options.no_input && options.sandbox &&
        isatty(STDIN_FILENO) != 0) {
        return supervise_permissions(std::move(options), project);
    }
    return run_worker(options, project);
}

}

int main(int argc, char** argv) {
    try {
        return run(std::vector<std::string_view>(argv + std::min(argc, 1), argv + argc));
    } catch (const UsageError& error) {
        return report(error.what(), kExitUsage);
    } catch (const std::exception& error) {
        return report(error.what(), kExitFailure);
    } catch (...) {
        return report("unknown error", kExitFailure);
    }
}
