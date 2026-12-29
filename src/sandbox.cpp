#include "sandbox.h"

#include <dirent.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sched.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <deque>
#include <filesystem>
#include <format>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <unordered_map>
#include <utility>
#include <vector>

#include "sys.h"

namespace hx {
namespace {

constexpr uint64_t kExecute = 1ULL << 0;
constexpr uint64_t kWriteFile = 1ULL << 1;
constexpr uint64_t kReadFile = 1ULL << 2;
constexpr uint64_t kReadDir = 1ULL << 3;
constexpr uint64_t kRemoveDir = 1ULL << 4;
constexpr uint64_t kRemoveFile = 1ULL << 5;
constexpr uint64_t kMakeChar = 1ULL << 6;
constexpr uint64_t kMakeDir = 1ULL << 7;
constexpr uint64_t kMakeReg = 1ULL << 8;
constexpr uint64_t kMakeSock = 1ULL << 9;
constexpr uint64_t kMakeFifo = 1ULL << 10;
constexpr uint64_t kMakeBlock = 1ULL << 11;
constexpr uint64_t kMakeSym = 1ULL << 12;
constexpr uint64_t kRefer = 1ULL << 13;
constexpr uint64_t kTruncate = 1ULL << 14;
constexpr uint64_t kIoctlDev = 1ULL << 15;
constexpr uint64_t kResolveUnix = 1ULL << 16;

constexpr uint64_t kScopeAbstractUnixSocket = 1ULL << 0;
constexpr uint64_t kScopeSignal = 1ULL << 1;

constexpr uint32_t kCreateRulesetVersion = 1U << 0;
constexpr int kRulePathBeneath = 1;

#ifdef SYS_landlock_create_ruleset
constexpr long kCreateRuleset = SYS_landlock_create_ruleset;
constexpr long kAddRule = SYS_landlock_add_rule;
constexpr long kRestrictSelf = SYS_landlock_restrict_self;
#else
constexpr long kCreateRuleset = 444;
constexpr long kAddRule = 445;
constexpr long kRestrictSelf = 446;
#endif

struct RulesetAttr {
    uint64_t handled_access_fs;
    uint64_t handled_access_net;
    uint64_t scoped;
};

struct [[gnu::packed]] PathBeneathAttr {
    uint64_t allowed_access;
    int32_t parent_fd;
};

constexpr uint64_t kRead = kExecute | kReadFile | kReadDir | kResolveUnix;
constexpr uint64_t kWrite = kRead | kWriteFile | kRemoveDir | kRemoveFile | kMakeDir | kMakeReg |
                            kMakeSock | kMakeFifo | kMakeSym | kRefer | kTruncate;
constexpr uint64_t kDevice = kReadFile | kReadDir | kWriteFile | kIoctlDev;
constexpr uint64_t kFileRights =
    kExecute | kWriteFile | kReadFile | kTruncate | kIoctlDev | kResolveUnix;

uint64_t handled_rights(int abi) {
    uint64_t rights = kExecute | kReadFile | kReadDir | kWriteFile | kRemoveDir | kRemoveFile |
                      kMakeChar | kMakeDir | kMakeReg | kMakeSock | kMakeFifo | kMakeBlock |
                      kMakeSym;
    if (abi >= 2) {
        rights |= kRefer;
    }
    if (abi >= 3) {
        rights |= kTruncate;
    }
    if (abi >= 5) {
        rights |= kIoctlDev;
    }
    if (abi >= Sandbox::kUnixSocketAbi) {
        rights |= kResolveUnix;
    }
    return rights;
}

uint64_t rights_of(Access access) {
    switch (access) {
        case Access::Read:
            return kRead;
        case Access::Write:
            return kWrite;
        case Access::Device:
            return kDevice;
    }
    return 0;
}

[[noreturn]] void fail(std::string_view what) {
    throw SandboxError(std::format("{}: {}", what, error_text()));
}

#if (defined(__x86_64__) || defined(__aarch64__)) && !defined(__ILP32__) && \
    __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__

#ifdef __x86_64__
constexpr uint32_t kAuditArch = AUDIT_ARCH_X86_64;
#else
constexpr uint32_t kAuditArch = AUDIT_ARCH_AARCH64;
#endif
constexpr uint32_t kX32Bit = 0x40000000U;
constexpr uint32_t kIoUringSetup = 425;
constexpr auto kArch = static_cast<uint32_t>(offsetof(seccomp_data, arch));
constexpr auto kNumber = static_cast<uint32_t>(offsetof(seccomp_data, nr));
constexpr auto kFirstArg = static_cast<uint32_t>(offsetof(seccomp_data, args));
constexpr auto kSecondArg = kFirstArg + static_cast<uint32_t>(sizeof(uint64_t));

constexpr sock_filter stmt(uint32_t code, uint32_t k) {
    return {.code = static_cast<uint16_t>(code), .jt = 0, .jf = 0, .k = k};
}
constexpr sock_filter jump(uint32_t code, uint32_t k, uint8_t if_true, uint8_t if_false) {
    return {.code = static_cast<uint16_t>(code), .jt = if_true, .jf = if_false, .k = k};
}

bool install_seccomp(std::span<sock_filter> program, bool no_new_privs, bool tsync) noexcept {
    if (no_new_privs && prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
        return false;
    }
    const sock_fprog fprog{.len = static_cast<unsigned short>(program.size()),
                           .filter = program.data()};
    if (tsync) {
        return syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, &fprog) ==
               0;
    }
    return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &fprog, 0, 0) == 0;
}

bool filter_unix_sockets() {
    constexpr uint32_t kTypeMask = 0xf;
    std::array<sock_filter, 18> program{
        stmt(BPF_LD | BPF_W | BPF_ABS, kArch),
        jump(BPF_JMP | BPF_JEQ | BPF_K, kAuditArch, 0, 14),
        stmt(BPF_LD | BPF_W | BPF_ABS, kNumber),
        jump(BPF_JMP | BPF_JGE | BPF_K, kX32Bit, 12, 0),
        jump(BPF_JMP | BPF_JEQ | BPF_K, kIoUringSetup, 11, 0),
        jump(BPF_JMP | BPF_JEQ | BPF_K, SYS_socket, 0, 2),
        stmt(BPF_LD | BPF_W | BPF_ABS, kFirstArg),
        jump(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 9, 7),
        jump(BPF_JMP | BPF_JEQ | BPF_K, SYS_socketpair, 0, 6),
        stmt(BPF_LD | BPF_W | BPF_ABS, kFirstArg),
        jump(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 0, 4),
        stmt(BPF_LD | BPF_W | BPF_ABS, kSecondArg),
        stmt(BPF_ALU | BPF_AND | BPF_K, kTypeMask),
        jump(BPF_JMP | BPF_JEQ | BPF_K, SOCK_STREAM, 1, 0),
        jump(BPF_JMP | BPF_JEQ | BPF_K, SOCK_SEQPACKET, 0, 2),
        stmt(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        stmt(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
        stmt(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES),
    };
    if (!install_seccomp(program, false, false)) {
        fail("PR_SET_SECCOMP");
    }
    return true;
}

bool ignore_affinity_changes() {
    std::array<sock_filter, 8> program{
        stmt(BPF_LD | BPF_W | BPF_ABS, kArch),
        jump(BPF_JMP | BPF_JEQ | BPF_K, kAuditArch, 0, 5),
        stmt(BPF_LD | BPF_W | BPF_ABS, kNumber),
        jump(BPF_JMP | BPF_JGE | BPF_K, kX32Bit, 3, 0),
        jump(BPF_JMP | BPF_JEQ | BPF_K, SYS_sched_setaffinity, 1, 0),
        stmt(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        stmt(BPF_RET | BPF_K, SECCOMP_RET_ERRNO),
        stmt(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
    };
    if (!install_seccomp(program, true, true)) {
        fail("seccomp");
    }
    return true;
}

bool block_network_impl() noexcept {
    std::array<sock_filter, 14> program{
        stmt(BPF_LD | BPF_W | BPF_ABS, kArch),
        jump(BPF_JMP | BPF_JEQ | BPF_K, kAuditArch, 0, 10),
        stmt(BPF_LD | BPF_W | BPF_ABS, kNumber),
        jump(BPF_JMP | BPF_JGE | BPF_K, kX32Bit, 8, 0),
        jump(BPF_JMP | BPF_JEQ | BPF_K, kIoUringSetup, 7, 0),
        jump(BPF_JMP | BPF_JEQ | BPF_K, SYS_socket, 0, 2),
        stmt(BPF_LD | BPF_W | BPF_ABS, kFirstArg),
        jump(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 3, 5),
        jump(BPF_JMP | BPF_JEQ | BPF_K, SYS_socketpair, 0, 2),
        stmt(BPF_LD | BPF_W | BPF_ABS, kFirstArg),
        jump(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 0, 2),
        stmt(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        stmt(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
        stmt(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES),
    };
    return install_seccomp(program, true, false);
}

#else

bool filter_unix_sockets() {
    return false;
}

bool ignore_affinity_changes() {
    return false;
}

bool block_network_impl() noexcept {
    return false;
}

#endif

std::pair<UniqueFd, int> make_ruleset(const std::vector<Rule>& rules) {
    const long version = syscall(kCreateRuleset, nullptr, 0, kCreateRulesetVersion);
    if (version < 1) {
        throw SandboxError(
            "this kernel has no Landlock (needs Linux 5.13 or later with the landlock LSM "
            "enabled)");
    }
    const int abi = static_cast<int>(version);

    RulesetAttr attr{};
    attr.handled_access_fs = handled_rights(abi);
    if (abi >= 6) {
        attr.scoped = kScopeAbstractUnixSocket | kScopeSignal;
    }
    size_t attr_size = sizeof(uint64_t);
    if (abi >= 6) {
        attr_size = sizeof(RulesetAttr);
    } else if (abi >= 4) {
        attr_size = 2 * sizeof(uint64_t);
    }

    UniqueFd ruleset(static_cast<int>(syscall(kCreateRuleset, &attr, attr_size, 0)));
    if (!ruleset.valid()) {
        fail("landlock_create_ruleset");
    }

    for (const Rule& rule : rules) {
        HX_ASSERT(!rule.path.empty());
        const UniqueFd target(open(rule.path.c_str(), O_PATH | O_CLOEXEC));
        if (!target.valid()) {
            if (!rule.required && (errno == ENOENT || errno == ENOTDIR || errno == EACCES)) {
                continue;
            }
            fail(rule.path);
        }
        struct stat st{};
        if (fstat(target.get(), &st) != 0) {
            fail(rule.path);
        }

        uint64_t rights = rights_of(rule.access) & attr.handled_access_fs;
        if (!S_ISDIR(st.st_mode)) {
            rights &= kFileRights;
        }
        if (rule.inert) {
            rights &= ~kExecute;
        }
        if (rights == 0) {
            continue;
        }

        const PathBeneathAttr beneath{.allowed_access = rights, .parent_fd = target.get()};
        if (syscall(kAddRule, ruleset.get(), kRulePathBeneath, &beneath, 0) != 0) {
            fail(std::format("landlock_add_rule {}", rule.path));
        }
    }
    HX_ASSERT(ruleset.valid());
    HX_ASSERT(abi >= 1);
    return {std::move(ruleset), abi};
}

bool restrict_self(int ruleset) noexcept {
    HX_ASSERT(ruleset >= 0);
    return prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0 && syscall(kRestrictSelf, ruleset, 0) == 0;
}

}

Sandbox Sandbox::confine(const std::vector<Rule>& rules, bool unix_sockets) {
    const auto [ruleset, abi] = make_ruleset(rules);
    HX_ASSERT(ruleset.valid());
    HX_ASSERT(abi >= 1);
    if (!restrict_self(ruleset.get())) {
        fail("landlock_restrict_self");
    }
    const bool filtered = abi < kUnixSocketAbi && !unix_sockets && filter_unix_sockets();
    return Sandbox(abi, filtered);
}

Wall Wall::prepare(const std::vector<Rule>& rules) {
    UniqueFd ruleset = make_ruleset(rules).first;
    HX_ASSERT(ruleset.valid());
    return Wall(std::move(ruleset));
}

bool Wall::enter() const noexcept {
    HX_ASSERT(ruleset_.valid());
    return restrict_self(ruleset_.get());
}

std::vector<int> usable_cpus() {
    cpu_set_t set;
    CPU_ZERO(&set);
    if (sched_getaffinity(0, sizeof(set), &set) != 0) {
        fail("sched_getaffinity");
    }
    std::vector<int> cpus;
    for (std::size_t cpu = 0; cpu < CPU_SETSIZE; ++cpu) {
        if (CPU_ISSET(cpu, &set)) {
            cpus.push_back(static_cast<int>(cpu));
        }
    }
    return cpus;
}

void pin_cpus(const std::vector<int>& cpus) {
    static bool pinned = false;
    if (pinned) {
        throw SandboxError("the CPUs are held fixed already");
    }
    cpu_set_t set;
    CPU_ZERO(&set);
    for (const int cpu : cpus) {
        if (cpu < 0 || cpu >= CPU_SETSIZE) {
            throw SandboxError(std::format("{} is not a CPU number", cpu));
        }
        CPU_SET(static_cast<std::size_t>(cpu), &set);
    }
    std::error_code ec;
    for (const auto& task : std::filesystem::directory_iterator("/proc/self/task", ec)) {
        const pid_t tid = static_cast<pid_t>(std::stol(task.path().filename().string()));
        if (sched_setaffinity(tid, sizeof(set), &set) != 0 && errno != ESRCH) {
            fail("sched_setaffinity");
        }
    }
    if (ec) {
        throw SandboxError(std::format("/proc/self/task: {}", ec.message()));
    }
    if (!ignore_affinity_changes()) {
        throw SandboxError("CPUs cannot be held fixed on this architecture");
    }
    pinned = true;
}

namespace {

namespace fs = std::filesystem;

bool within(const fs::path& path, const std::vector<fs::path>& roots) {
    return std::ranges::any_of(roots, [&](const fs::path& root) { return beneath(path, root); });
}

enum class LinkKind : std::uint8_t { Plain, Symlink, Error };

struct LinkEntry {
    LinkKind kind = LinkKind::Plain;
    fs::path target;
};

using LinkCache = std::unordered_map<std::string, LinkEntry>;

LinkEntry probe_link(const fs::path& path) {
    std::array<char, 256> small{};
    ssize_t n = readlink(path.c_str(), small.data(), small.size());
    if (n < 0) {
        if (errno == EINVAL || errno == ENOENT || errno == ENOTDIR) {
            return {};
        }
        std::error_code ec;
        return fs::is_symlink(path, ec) ? LinkEntry{.kind = LinkKind::Error, .target = {}}
                                        : LinkEntry{};
    }
    if (static_cast<std::size_t>(n) < small.size()) {
        return {.kind = LinkKind::Symlink,
                .target = fs::path(std::string_view(small.data(), static_cast<std::size_t>(n)))};
    }
    std::string large(1024, '\0');
    for (;;) {
        n = readlink(path.c_str(), large.data(), large.size());
        if (n < 0) {
            return {.kind = LinkKind::Error, .target = {}};
        }
        if (static_cast<std::size_t>(n) < large.size()) {
            large.resize(static_cast<std::size_t>(n));
            return {.kind = LinkKind::Symlink, .target = fs::path(std::move(large))};
        }
        large.resize(large.size() * 2);
    }
}

struct DirCloser {
    void operator()(DIR* dir) const noexcept { closedir(dir); }
};

std::optional<fs::path> resolve_trusted_from(fs::path resolved, const fs::path& tail,
                                             const std::vector<fs::path>& writable,
                                             LinkCache* cache = nullptr) {
    constexpr int kMaxLinks = 40;
    std::deque<fs::path> pending(std::from_range, tail);
    int links = 0;
    while (!pending.empty()) {
        const fs::path part = std::move(pending.front());
        pending.pop_front();
        if (part.empty() || part == "/" || part == ".") {
            continue;
        }
        if (part == "..") {
            std::error_code ec;
            if (within(resolved, writable) || !fs::is_directory(resolved, ec)) {
                return std::nullopt;
            }
            resolved = resolved.parent_path();
            continue;
        }
        fs::path next = resolved / part;
        LinkEntry entry;
        if (cache != nullptr) {
            const auto [it, inserted] = cache->try_emplace(next.native());
            if (inserted) {
                it->second = probe_link(next);
            }
            entry = it->second;
        } else {
            entry = probe_link(next);
        }
        if (entry.kind == LinkKind::Plain) {
            resolved = std::move(next);
            continue;
        }
        if (entry.kind == LinkKind::Error || within(resolved, writable) || ++links > kMaxLinks) {
            return std::nullopt;
        }
        if (entry.target.is_absolute()) {
            resolved = "/";
        }
        pending.prepend_range(entry.target);
    }
    return resolved;
}

struct PathRuleContext {
    const std::vector<fs::path>* writable = nullptr;
    std::vector<fs::path> readable;
    fs::path home_dir;
    bool has_home = false;
    LinkCache link_cache;
    std::set<fs::path> opened;
    std::set<fs::path> checked_dirs;
};

[[nodiscard]] std::optional<fs::path> path_rule_trusted_dir(PathRuleContext& ctx,
                                                            const fs::path& dir) {
    HX_ASSERT(ctx.writable != nullptr);
    std::optional<fs::path> whole = resolve_trusted_from("/", dir, *ctx.writable, &ctx.link_cache);
    std::error_code ec;
    const bool holds_home_dir = ctx.has_home && whole && beneath(ctx.home_dir, *whole);
    if (!whole || !fs::is_directory(*whole, ec) || *whole == "/" || holds_home_dir) {
        return std::nullopt;
    }
    return whole;
}

void path_rule_open_dir(PathRuleContext& ctx, const fs::path& dir) {
    if (!ctx.checked_dirs.insert(dir).second) {
        return;
    }
    if (const std::optional<fs::path> whole = path_rule_trusted_dir(ctx, dir);
        whole && !within(*whole, ctx.readable)) {
        ctx.opened.insert(*whole);
    }
}

void scan_path_dir_symlinks(const fs::path& dir, PathRuleContext& ctx,
                            std::set<fs::path>& checked_homes) {
    HX_ASSERT(ctx.writable != nullptr);
    const std::unique_ptr<DIR, DirCloser> handle(opendir(dir.c_str()));
    if (!handle) {
        return;
    }
    for (const dirent* item = readdir(handle.get()); item != nullptr;
         item = readdir(handle.get())) {
        const std::string_view name(item->d_name);
        if (name == "." || name == "..") {
            continue;
        }
        if (item->d_type != DT_LNK && item->d_type != DT_UNKNOWN) {
            continue;
        }
        const fs::path entry_path = dir / name;
        const auto [it, inserted] = ctx.link_cache.try_emplace(entry_path.native());
        if (inserted) {
            it->second = probe_link(entry_path);
        }
        if (it->second.kind != LinkKind::Symlink) {
            continue;
        }
        const std::optional<fs::path> target =
            resolve_trusted_from(dir, name, *ctx.writable, &ctx.link_cache);
        if (!target) {
            continue;
        }
        const fs::path home = target->parent_path();
        if (checked_homes.contains(home)) {
            continue;
        }
        std::error_code link_ec;
        if (!fs::exists(*target, link_ec)) {
            continue;
        }
        checked_homes.insert(home);
        path_rule_open_dir(ctx, home);
        if (home.filename() == "bin") {
            for (const char* sibling : {"lib", "lib64", "libexec"}) {
                path_rule_open_dir(ctx, home.parent_path() / sibling);
            }
        }
    }
}

void add_path_rules(std::vector<Rule>& rules, const std::vector<fs::path>& writable) {
    std::error_code home_ec;
    const fs::path home_dir = fs::canonical(env_or("HOME", ""), home_ec);
    PathRuleContext ctx{
        .writable = &writable,
        .readable = writable,
        .home_dir = home_dir,
        .has_home = !home_ec && !home_dir.empty(),
        .link_cache = {},
        .opened = {},
        .checked_dirs = {},
    };
    ctx.readable.reserve(writable.size() + rules.size());
    for (const Rule& rule : rules) {
        std::error_code ec;
        if (fs::path whole = fs::canonical(rule.path, ec); !ec) {
            ctx.readable.push_back(std::move(whole));
        }
    }
    ctx.link_cache.reserve(512);

    std::set<fs::path> listed;
    std::set<std::string_view> seen_entries;
    const std::string path_env = env_or("PATH", "");
    for (const auto part : std::views::split(path_env, ':')) {
        if (const std::string_view entry(part);
            entry.starts_with('/') && seen_entries.insert(entry).second) {
            if (const std::optional<fs::path> whole = path_rule_trusted_dir(ctx, entry);
                whole && !within(*whole, writable)) {
                listed.insert(*whole);
                if (!within(*whole, ctx.readable)) {
                    ctx.opened.insert(*whole);
                }
            }
        }
    }
    std::set<fs::path> checked_homes;
    for (const fs::path& dir : listed) {
        scan_path_dir_symlinks(dir, ctx, checked_homes);
    }
    for (const fs::path& dir : ctx.opened) {
        rules.push_back({.path = dir.string(), .access = Access::Read, .required = false});
    }
}

void keep_off(std::vector<Rule>& rules, Rule rule, const fs::path& project) {
    std::error_code ec;
    const fs::path whole = fs::weakly_canonical(rule.path, ec);
    if (ec || beneath(whole, project)) {
        return;
    }
    if (!beneath(project, whole)) {
        rules.push_back(std::move(rule));
        return;
    }
    fs::path dir = whole;
    for (const fs::path& part : project.lexically_relative(whole)) {
        for (fs::directory_iterator it(dir, ec), end; !ec && it != end; it.increment(ec)) {
            std::error_code link_ec;
            const fs::path real = fs::canonical(it->path(), link_ec);
            if (it->path().filename() != part && !link_ec && !beneath(real, project) &&
                !beneath(project, real)) {
                rules.push_back({.path = real.string(),
                                 .access = rule.access,
                                 .required = false,
                                 .inert = rule.inert});
            }
        }
        dir /= part;
    }
}

}

bool holds_home(const fs::path& project) {
    std::error_code ec;
    const fs::path home = fs::canonical(env_or("HOME", ""), ec);
    return !ec && !home.empty() && beneath(home, project);
}

std::optional<fs::path> resolve_trusted(const fs::path& path,
                                        const std::vector<fs::path>& writable) {
    return resolve_trusted_from("/", path, writable);
}

std::vector<fs::path> writable_roots(const fs::path& project,
                                     const std::vector<std::string>& write_paths) {
    std::vector<fs::path> roots{project};
    for (const std::string& path : write_paths) {
        std::error_code ec;
        if (fs::path whole = fs::canonical(path, ec); !ec) {
            roots.push_back(std::move(whole));
        }
    }
    return roots;
}

WallPolicy::WallPolicy(fs::path project, std::vector<std::string> read_paths,
                       std::vector<std::string> write_paths, bool unix_sockets)
    : project_(std::move(project)),
      read_paths_(std::move(read_paths)),
      write_paths_(std::move(write_paths)),
      unix_sockets_(unix_sockets) {}

void WallPolicy::check() const {
    if (project_ == "/" || holds_home(project_)) {
        throw UsageError(std::format(
            "refusing to treat {} as a project: the sandbox would leave your home directory open. "
            "Run hx inside a project directory.",
            project_.string()));
    }
    for (const auto& [flag, paths] :
         {std::pair{"--ro", &read_paths_}, std::pair{"--rw", &write_paths_}}) {
        for (const std::string& path : *paths) {
            std::error_code ec;
            if (!fs::exists(path, ec)) {
                throw UsageError(std::format("{} {}: {}", flag, path,
                                             ec ? ec.message() : "no such file or directory"));
            }
            const fs::path whole = fs::canonical(path, ec);
            if (!ec && (whole == "/" || holds_home(whole))) {
                throw UsageError(
                    std::format("refusing {} {}: it would open your whole home directory. Name the "
                                "directories inside it that the task needs, or pass --no-sandbox.",
                                flag, path));
            }
        }
    }
}

std::vector<Rule> WallPolicy::system_rules() const {
    if (cached_system_rules_) {
        return *cached_system_rules_;
    }
    std::vector<Rule> rules;
    for (const char* path : {
             "/usr",
             "/bin",
             "/sbin",
             "/lib",
             "/lib32",
             "/lib64",
             "/libx32",
             "/etc",
             "/opt",
             "/proc",
             "/sys",
             "/nix/store",
             "/run/systemd/resolve",
         }) {
        rules.push_back({.path = path, .access = Access::Read, .required = false});
    }
    for (const char* path :
         {"/dev/null", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom"}) {
        rules.push_back({.path = path, .access = Access::Device, .required = false});
    }
    const std::string home = env_or("HOME", "");
    if (home.starts_with('/')) {
        rules.push_back({.path = home + "/.gitconfig", .access = Access::Read, .required = false});
    }
    if (const std::optional<fs::path> config = xdg_dir("XDG_CONFIG_HOME", ".config")) {
        for (const char* name : {"config", "ignore", "attributes"}) {
            rules.push_back({.path = (*config / "git" / name).string(),
                             .access = Access::Read,
                             .required = false});
        }
    }
    for (const char* name : {
             "SSL_CERT_FILE",
             "SSL_CERT_DIR",
             "CURL_CA_BUNDLE",
             "REQUESTS_CA_BUNDLE",
             "NODE_EXTRA_CA_CERTS",
             "GIT_SSL_CAINFO",
             "CARGO_HTTP_CAINFO",
             "AWS_CA_BUNDLE",
             "NIX_SSL_CERT_FILE",
         }) {
        if (std::string path = env_or(name, ""); path.starts_with('/')) {
            rules.push_back({.path = std::move(path), .access = Access::Read, .required = false});
        }
    }
    const std::vector<fs::path> writable = writable_roots(project_, write_paths_);
    std::vector<Rule> settled;
    settled.reserve(rules.size() + 1);
    const auto resolver = resolve_trusted("/etc/resolv.conf", writable);
    std::error_code ec;
    if (resolver && *resolver == "/mnt/wsl/resolv.conf" && fs::is_regular_file(*resolver, ec)) {
        settled.push_back({.path = resolver->string(), .access = Access::Read, .required = false});
    }
    for (Rule& rule : rules) {
        const std::optional<fs::path> whole = resolve_trusted(rule.path, writable);
        if (whole && !within(*whole, writable)) {
            rule.path = whole->string();
            settled.push_back(std::move(rule));
        }
    }
    add_path_rules(settled, writable);
    cached_system_rules_ = settled;
    return settled;
}

std::vector<Rule> WallPolicy::user_rules() const {
    std::vector<Rule> rules;
    rules.reserve(read_paths_.size() + write_paths_.size());
    for (const std::string& path : read_paths_) {
        rules.push_back({.path = path, .access = Access::Read, .required = true});
    }
    for (const std::string& path : write_paths_) {
        rules.push_back({.path = path, .access = Access::Write, .required = true});
    }
    return rules;
}

std::vector<Rule> WallPolicy::agent_rules(const fs::path& tmp) const {
    std::vector<Rule> rules = system_rules();
    rules.push_back({.path = project_.string(), .access = Access::Write, .required = true});
    rules.push_back({.path = tmp.string(), .access = Access::Write, .required = true});
    rules.append_range(user_rules() | std::views::as_rvalue);
    return rules;
}

ConfinedRules WallPolicy::confined_rules() const {
    ConfinedRules rules;
    for (Rule& rule : system_rules()) {
        keep_off(rules.system, std::move(rule), project_);
    }
    for (Rule& rule : user_rules()) {
        keep_off(rules.grants, std::move(rule), project_);
    }
    return rules;
}

Sandbox WallPolicy::confine(const fs::path& tmp, const fs::path& copies,
                            const fs::path& copies_read) const {
    check();
    try {
        return Sandbox::confine(agent_rules(tmp, copies, copies_read), unix_sockets_);
    } catch (const SandboxError& error) {
        throw UsageError(
            std::format("no sandbox: {}. Pass --no-sandbox to run without one.", error.what()));
    }
}

std::vector<Rule> WallPolicy::agent_rules(const fs::path& tmp, const fs::path& copies,
                                          const fs::path& copies_read) const {
    std::vector<Rule> rules = agent_rules(tmp);
    rules.push_back({.path = copies.string(), .access = Access::Write, .required = true});
    if (!copies_read.empty()) {
        rules.push_back({.path = copies_read.string(), .access = Access::Read, .required = true});
    }
    return rules;
}

bool allows_file(const std::vector<Rule>& rules, const fs::path& path, Access access) {
    return std::ranges::any_of(rules, [&](const Rule& rule) {
        return (access == Access::Read || rule.access != Access::Read) &&
               beneath(path, fs::path(rule.path));
    });
}

bool block_network() noexcept {
    return block_network_impl();
}

}
