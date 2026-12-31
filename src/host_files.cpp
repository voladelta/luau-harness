#include <dirent.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <linux/openat2.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <cmath>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <format>
#include <memory>
#include <ranges>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include "host.h"
#include "host_internal.h"
#include "lua.h"
#include "lualib.h"
#include "sys.h"

namespace hx {
namespace {

constexpr std::size_t kMaxFile = std::size_t{64} << 20;
constexpr double kNoReaderPoll = 0.05;
constexpr std::size_t kMaxWalk = 100000;
static_assert(kMaxFile > 0);
static_assert(kMaxWalk > 0);

bool wait_ready(lua_State* L, int fd, short events, double until) {
    for (;;) {
        raise_if_signaled(L);
        const double left = until - now();
        if (left <= 0) {
            return false;
        }
        pollfd waiter{.fd = fd, .events = events, .revents = 0};
        wait_for({&waiter, 1}, left);
        if (waiter.revents != 0) {
            return true;
        }
    }
}

ReadAll read_waiting(lua_State* L, int fd, std::string& data, double until, std::size_t limit) {
    std::array<char, kBufferSize> buffer{};
    for (;;) {
        if (!wait_ready(L, fd, POLLIN, until)) {
            errno = ETIMEDOUT;
            return ReadAll::Failed;
        }
        const ssize_t n = ::read(fd, buffer.data(), buffer.size());
        if (n == 0) {
            return ReadAll::Done;
        }
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) {
                continue;
            }
            return ReadAll::Failed;
        }
        if (data.size() + static_cast<std::size_t>(n) > limit) {
            return ReadAll::TooLarge;
        }
        data.append(buffer.data(), static_cast<std::size_t>(n));
    }
}

UniqueFd open_in_place(lua_State* L, const char* path, bool fifo, double until) {
    for (;;) {
        UniqueFd file(open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NONBLOCK | O_CLOEXEC, 0666));
        if (file.valid() || errno != ENXIO || !fifo) {
            return file;
        }
        raise_if_signaled(L);
        const double left = until - now();
        if (left <= 0) {
            errno = ETIMEDOUT;
            return file;
        }
        wait_for({}, std::min(left, kNoReaderPoll));
    }
}

void block(int fd) {
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK);
}

int fail_wait(lua_State* L, std::string_view path) {
    return errno == ETIMEDOUT ? fail(L, std::format("{}: timed out", path)) : fail_errno(L, path);
}

int fail_file(lua_State* L, std::string_view path, Access access) {
    const int error = errno;
    Host::file_denied(L, path, access, error);
    errno = error;
    return fail_wait(L, path);
}

bool write_waiting(lua_State* L, int fd, std::string_view data, double until) {
    while (!data.empty()) {
        const ssize_t n = ::write(fd, data.data(), data.size());
        if (n >= 0) {
            data.remove_prefix(static_cast<std::size_t>(n));
            continue;
        }
        if (errno != EINTR && errno != EAGAIN) {
            return false;
        }
        if (!wait_ready(L, fd, POLLOUT, until)) {
            errno = ETIMEDOUT;
            return false;
        }
    }
    return true;
}

mode_t new_file_mode() {
    const mode_t mask = umask(0);
    umask(mask);
    return 0666 & ~mask;
}

bool replace_file(const std::filesystem::path& target, mode_t mode, std::string_view data,
                  bool& unable) {
    std::string temp =
        (target.parent_path() / std::format(".{}.hx-XXXXXX", target.filename().string())).string();
    const UniqueFd file(mkostemp(temp.data(), O_CLOEXEC));
    unable = !file.valid() || fchmod(file.get(), mode) != 0;
    if (unable || !write_all(file.get(), data) || rename(temp.c_str(), target.c_str()) != 0) {
        const int error = errno;
        if (file.valid()) {
            unlink(temp.c_str());
        }
        errno = error;
        return false;
    }
    return true;
}

struct DirCloser {
    void operator()(DIR* dir) const noexcept {
        if (dir != nullptr) {
            closedir(dir);
        }
    }
};

using UniqueDir = std::unique_ptr<DIR, DirCloser>;

ReadAll read_regular(int fd, std::string& data, std::size_t size_hint, std::size_t limit) {
    if (size_hint > 0) {
        const std::size_t initial = std::min(size_hint, limit);
        data.resize(initial);
        std::size_t got = 0;
        while (got < initial) {
            const ssize_t n = ::read(fd, data.data() + got, initial - got);
            if (n == 0) {
                data.resize(got);
                return ReadAll::Done;
            }
            if (n < 0) {
                if (errno == EINTR) {
                    continue;
                }
                return ReadAll::Failed;
            }
            got += static_cast<std::size_t>(n);
        }
    }
    return read_all(fd, data, limit);
}

class PathGlob {
  public:
    explicit PathGlob(std::string_view glob) {
        for (const auto part : std::views::split(glob, '/')) {
            if (!part.empty()) {
                pattern_.emplace_back(part.begin(), part.end());
            }
        }
    }

    bool matches(const std::vector<std::string>& ancestors, const char* leaf) {
        const std::size_t count = ancestors.size() + 1;
        row_.assign(count + 1, 0);
        row_.back() = 1;
        for (const auto& segment : std::views::reverse(pattern_)) {
            if (segment == "**") {
                for (std::size_t j = count; j-- > 0;) {
                    row_[j] |= row_[j + 1];
                }
            } else {
                for (std::size_t j = 0; j < count; ++j) {
                    const char* part = j < ancestors.size() ? ancestors[j].c_str() : leaf;
                    row_[j] = row_[j + 1] != 0 && fnmatch(segment.c_str(), part, 0) == 0 ? 1 : 0;
                }
            }
            row_.back() = 0;
        }
        return row_.front() != 0;
    }

  private:
    std::vector<std::string> pattern_;
    std::vector<unsigned char> row_;
};

const char* kind_of(mode_t mode) {
    if (S_ISREG(mode)) {
        return "file";
    }
    if (S_ISDIR(mode)) {
        return "dir";
    }
    if (S_ISLNK(mode)) {
        return "link";
    }
    if (S_ISFIFO(mode)) {
        return "fifo";
    }
    if (S_ISSOCK(mode)) {
        return "socket";
    }
    return "device";
}

}

int read_file_lua(lua_State* L, double deadline) {
    const char* path = check_cstring(L, 1);
    const double until = now() + within_limit(deadline, kLongest);
    constexpr int flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC;
    bool beneath = false;
    std::size_t limit = kMaxFile;
    if (!lua_isnoneornil(L, 2)) {
        check_options(L, 2, "host.read", {"beneath", "max_bytes"});
        lua_getfield(L, 2, "beneath");
        luaL_checktype(L, -1, LUA_TBOOLEAN);
        beneath = lua_toboolean(L, -1) != 0;
        lua_pop(L, 1);
        lua_getfield(L, 2, "max_bytes");
        if (!lua_isnil(L, -1)) {
            if (!beneath) {
                luaL_error(L, "host.read: max_bytes requires beneath");
            }
            const double bytes = luaL_checknumber(L, -1);
            if (!(bytes >= 0 && bytes <= static_cast<double>(kMaxFile) &&
                  bytes == std::floor(bytes))) {
                luaL_error(L, "host.read: max_bytes must be a byte limit from 0 to 64 MiB");
            }
            limit = static_cast<std::size_t>(bytes);
        }
        lua_pop(L, 1);
    }
    const open_how how{.flags = static_cast<std::uint64_t>(flags),
                       .mode = 0,
                       .resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS};
    const UniqueFd file(
        beneath ? static_cast<int>(syscall(SYS_openat2, AT_FDCWD, path, &how, sizeof(how)))
                : ::open(path, flags));
    if (!file.valid()) {
        return fail_file(L, path, Access::Read);
    }
    struct stat st{};
    if (fstat(file.get(), &st) != 0) {
        return fail_errno(L, path);
    }
    if (beneath && !S_ISREG(st.st_mode)) {
        return fail(L, std::format("{}: expected a regular file", path));
    }
    if (S_ISDIR(st.st_mode)) {
        return fail(L, std::format("{}: is a directory", path));
    }
    std::string data;
    ReadAll read = ReadAll::Done;
    if (S_ISREG(st.st_mode)) {
        block(file.get());
        const std::size_t hint = st.st_size > 0 ? static_cast<std::size_t>(st.st_size) : 0;
        read = read_regular(file.get(), data, hint, limit);
    } else {
        read = read_waiting(L, file.get(), data, until, limit);
    }
    switch (read) {
        case ReadAll::Done:
            break;
        case ReadAll::Failed:
            return fail_wait(L, path);
        case ReadAll::TooLarge:
            if (beneath) {
                return fail(L, std::format("{}: larger than {} bytes", path, limit));
            }
            return fail(L, std::format("{}: larger than 64 MiB", path));
    }
    lua_pushlstring(L, data.data(), data.size());
    return 1;
}

template <typename T>
char* append_dec(char* out, char* end, T value) noexcept {
    const auto [ptr, ec] = std::to_chars(out, end, value);
    HX_ASSERT(ec == std::errc{});
    return ptr;
}

std::string_view format_stat_revision(const struct stat& st, std::array<char, 160>& buf) noexcept {
    char* out = buf.data();
    char* const end = buf.data() + buf.size();
    out = append_dec(out, end, st.st_dev);
    *out++ = ':';
    out = append_dec(out, end, st.st_ino);
    *out++ = ':';
    out = append_dec(out, end, st.st_size);
    *out++ = ':';
    out = append_dec(out, end, st.st_mtim.tv_sec);
    *out++ = ':';
    out = append_dec(out, end, st.st_mtim.tv_nsec);
    *out++ = ':';
    out = append_dec(out, end, st.st_ctim.tv_sec);
    *out++ = ':';
    out = append_dec(out, end, st.st_ctim.tv_nsec);
    HX_ASSERT(out <= end);
    return {buf.data(), static_cast<std::size_t>(out - buf.data())};
}

std::string_view format_octal_mode(mode_t mode, std::array<char, 16>& buf) noexcept {
    const auto [ptr, ec] = std::to_chars(buf.data(), buf.data() + buf.size(), mode & 07777U, 8);
    HX_ASSERT(ec == std::errc{});
    return {buf.data(), static_cast<std::size_t>(ptr - buf.data())};
}

struct WriteCondition {
    bool create_only = false;
    bool has_expected_revision = false;
    std::string expected_revision;
};

WriteCondition parse_write_condition(lua_State* L, int index) {
    HX_ASSERT(L != nullptr);
    WriteCondition condition;
    if (lua_isnoneornil(L, index)) {
        return condition;
    }
    check_options(L, index, "host.write", {"create_only", "expected_revision"});
    lua_getfield(L, index, "create_only");
    if (!lua_isnil(L, -1)) {
        luaL_checktype(L, -1, LUA_TBOOLEAN);
        condition.create_only = lua_toboolean(L, -1) != 0;
    }
    lua_pop(L, 1);
    lua_getfield(L, index, "expected_revision");
    if (!lua_isnil(L, -1)) {
        std::size_t len = 0;
        const char* raw = luaL_checklstring(L, -1, &len);
        condition.has_expected_revision = true;
        condition.expected_revision.assign(raw, len);
    }
    lua_pop(L, 1);
    return condition;
}

int write_file_conditional(lua_State* L, const char* path, const std::filesystem::path& parent,
                           std::string_view data, const WriteCondition& condition) {
    HX_ASSERT(L != nullptr);
    HX_ASSERT(path != nullptr);
    const std::filesystem::path lock_path = parent.empty() ? std::filesystem::path(".") : parent;
    const UniqueFd dir_fd(open(lock_path.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC));
    if (!dir_fd.valid()) {
        return fail_file(L, path, Access::Write);
    }
    while (flock(dir_fd.get(), LOCK_EX) != 0) {
        if (errno != EINTR) {
            return fail_file(L, path, Access::Write);
        }
    }
    struct stat entry{};
    const bool exists = lstat(path, &entry) == 0;
    if (!exists && errno != ENOENT) {
        return fail_file(L, path, Access::Write);
    }
    if (condition.create_only && exists) {
        return fail(L, std::format("{}: File exists", path));
    }
    if (condition.has_expected_revision) {
        std::array<char, 160> rev_buf{};
        if (!exists || format_stat_revision(entry, rev_buf) != condition.expected_revision) {
            return fail(L, std::format("{}: revision mismatch", path));
        }
    }
    if (exists && !S_ISREG(entry.st_mode)) {
        return fail(L, std::format("{}: not a regular file", path));
    }
    std::error_code ec;
    const std::filesystem::path target = exists ? std::filesystem::canonical(path, ec) : path;
    bool unable = false;
    const mode_t mode = exists ? (entry.st_mode & 07777) : new_file_mode();
    if (ec || !replace_file(target, mode, data, unable)) {
        if (!ec && !unable) {
            return fail_file(L, path, Access::Write);
        }
        return fail(L, std::format("{}: {}", path, ec ? ec.message() : std::strerror(errno)));
    }
    lua_pushboolean(L, 1);
    return 1;
}

int write_file_lua(lua_State* L, double deadline) {
    const char* path = check_cstring(L, 1);
    const double until = now() + within_limit(deadline, kLongest);
    std::size_t length = 0;
    const char* raw = luaL_checklstring(L, 2, &length);
    const std::string_view data(raw, length);
    const WriteCondition condition = parse_write_condition(L, 3);

    std::error_code ec;
    const std::filesystem::path parent = std::filesystem::path(path).parent_path();
    if (!parent.empty()) {
        std::filesystem::create_directories(parent, ec);
        if (ec) {
            Host::file_denied(L, path, Access::Write, ec.value());
            return fail(L, std::format("{}: {}", parent.string(), ec.message()));
        }
    }

    if (condition.create_only || condition.has_expected_revision) {
        return write_file_conditional(L, path, parent, data, condition);
    }

    struct stat st{};
    struct stat entry{};
    const bool exists = stat(path, &st) == 0;
    const bool missing = !exists && errno == ENOENT && lstat(path, &entry) != 0;
    if ((exists && S_ISREG(st.st_mode) && st.st_nlink == 1 && access(path, W_OK) == 0) || missing) {
        const std::filesystem::path target = exists ? std::filesystem::canonical(path, ec) : path;
        bool unable = false;
        if (!ec &&
            replace_file(target, exists ? st.st_mode & 07777 : new_file_mode(), data, unable)) {
            lua_pushboolean(L, 1);
            return 1;
        }
        if (!ec && !unable) {
            return fail_file(L, path, Access::Write);
        }
    }

    const UniqueFd file = open_in_place(L, path, exists && S_ISFIFO(st.st_mode), until);
    struct stat opened{};
    if (!file.valid() || fstat(file.get(), &opened) != 0) {
        return fail_file(L, path, Access::Write);
    }
    bool written = false;
    if (S_ISREG(opened.st_mode)) {
        block(file.get());
        written = write_all(file.get(), data);
    } else {
        written = write_waiting(L, file.get(), data, until);
    }
    if (!written) {
        return fail_wait(L, path);
    }
    lua_pushboolean(L, 1);
    return 1;
}

int l_list(lua_State* L) {
    const char* path = check_cstring(L, 1);
    std::error_code ec;
    std::vector<std::string> names;
    for (std::filesystem::directory_iterator it(path, ec), end; !ec && it != end;
         it.increment(ec)) {
        std::string name = it->path().filename().string();
        std::error_code type_ec;
        if (it->is_directory(type_ec)) {
            name.push_back('/');
        }
        names.push_back(std::move(name));
    }
    if (ec) {
        Host::file_denied(L, path, Access::Read, ec.value());
        return fail(L, std::format("{}: {}", path, ec.message()));
    }
    std::sort(names.begin(), names.end());
    push_strings(L, names);
    return 1;
}

int l_stat(lua_State* L) {
    const char* path = check_cstring(L, 1);
    struct stat st{};
    if (lstat(path, &st) != 0) {
        return fail_errno(L, path);
    }
    lua_createtable(L, 0, 6);
    set_text(L, "type", kind_of(st.st_mode));
    set_number(L, "size", static_cast<double>(st.st_size));
    set_number(
        L, "mtime",
        static_cast<double>(st.st_mtim.tv_sec) + (static_cast<double>(st.st_mtim.tv_nsec) * 1e-9));
    std::array<char, 160> rev_buf{};
    std::array<char, 16> mode_buf{};
    set_text(L, "revision", format_stat_revision(st, rev_buf));
    set_text(L, "mode", format_octal_mode(st.st_mode, mode_buf));
    if (S_ISLNK(st.st_mode)) {
        std::error_code ec;
        const std::string target = std::filesystem::read_symlink(path, ec).string();
        if (!ec) {
            set_text(L, "target", target);
        }
    }
    return 1;
}

namespace {

struct WalkOptions {
    const char* root = nullptr;
    double depth = kLongest;
    std::string glob;
    bool by_name = true;
};

struct WalkFrame {
    UniqueDir dir;
    int fd = -1;
    std::size_t rel_len = 0;
};

WalkOptions parse_walk_options(lua_State* L) {
    HX_ASSERT(L != nullptr);
    WalkOptions options;
    options.root = check_cstring(L, 1);
    check_options(L, 2, "host.walk", {"glob", "depth"});
    options.depth = option(L, 2, "depth", kLongest);
    if (!std::isfinite(options.depth) || options.depth < 1 ||
        std::floor(options.depth) != options.depth) {
        luaL_error(L, "host.walk: depth is a whole number, 1 or more");
    }
    if (lua_istable(L, 2)) {
        lua_getfield(L, 2, "glob");
        if (!lua_isnil(L, -1)) {
            options.glob = check_cstring(L, -1);
        }
        lua_pop(L, 1);
    }
    options.by_name = !options.glob.contains('/');
    HX_ASSERT(options.root != nullptr);
    return options;
}

bool walk_entry_is_dir(const WalkFrame& frame, const dirent* entry) {
    HX_ASSERT(frame.fd >= 0);
    HX_ASSERT(entry != nullptr);
    if (entry->d_type == DT_DIR) {
        return true;
    }
    if (entry->d_type == DT_UNKNOWN) {
        struct stat st{};
        return fstatat(frame.fd, entry->d_name, &st, AT_SYMLINK_NOFOLLOW) == 0 &&
               S_ISDIR(st.st_mode);
    }
    return false;
}

int walk_descend(lua_State* L, const char* root, const char* name, std::vector<WalkFrame>& stack,
                 std::vector<std::string>& ancestors, std::string& rel) {
    HX_ASSERT(!stack.empty());
    const std::string_view root_view(root);
    const char* sep = (!root_view.empty() && root_view.back() == '/') ? "" : "/";
    const int sub_fd =
        openat(stack.back().fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (sub_fd < 0) {
        const int error = errno;
        if (error == ENOENT || error == ENOTDIR || error == ELOOP) {
            return 0;
        }
        return fail(L, std::format("{}{}{}{}: {}", root_view, sep, rel, name, error_text(error)));
    }
    UniqueDir sub_dir(fdopendir(sub_fd));
    if (!sub_dir) {
        const int error = errno;
        ::close(sub_fd);
        return fail(L, std::format("{}{}{}{}: {}", root_view, sep, rel, name, error_text(error)));
    }
    const std::size_t prev_len = rel.size();
    rel.append(name);
    rel.push_back('/');
    ancestors.emplace_back(name);
    stack.push_back({.dir = std::move(sub_dir), .fd = sub_fd, .rel_len = prev_len});
    HX_ASSERT(ancestors.size() + 1 == stack.size());
    return 0;
}

int walk_collect_entries(lua_State* L, const WalkOptions& options, UniqueDir root_dir,
                         int root_raw) {
    PathGlob pattern(options.glob);
    std::vector<WalkFrame> stack;
    stack.reserve(16);
    stack.push_back({.dir = std::move(root_dir), .fd = root_raw, .rel_len = 0});
    std::vector<std::string> ancestors;
    ancestors.reserve(16);
    std::string rel;
    rel.reserve(256);
    std::vector<std::string> paths;

    while (!stack.empty()) {
        const WalkFrame& frame = stack.back();
        errno = 0;
        const dirent* entry = readdir(frame.dir.get());
        if (entry == nullptr) {
            const int error = errno;
            if (error != 0) {
                return fail(L, std::format("{}: {}", options.root, error_text(error)));
            }
            rel.resize(frame.rel_len);
            if (!ancestors.empty()) {
                ancestors.pop_back();
            }
            stack.pop_back();
            continue;
        }
        const char* name = entry->d_name;
        if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) {
            continue;
        }
        Host::check_deadline(L);

        const bool dir = walk_entry_is_dir(frame, entry);
        if (dir && std::strcmp(name, ".git") == 0) {
            continue;
        }
        const bool matched =
            options.by_name ? (options.glob.empty() || fnmatch(options.glob.c_str(), name, 0) == 0)
                            : pattern.matches(ancestors, name);
        if (matched) {
            if (paths.size() == kMaxWalk) {
                return fail(L, std::format("{}: more than {} entries; narrow it with depth or glob",
                                           options.root, kMaxWalk));
            }
            const std::size_t name_len = std::strlen(name);
            std::string relative;
            relative.reserve(rel.size() + name_len + (dir ? 1 : 0));
            relative.append(rel);
            relative.append(name, name_len);
            if (dir) {
                relative.push_back('/');
            }
            paths.push_back(std::move(relative));
        }
        if (dir && static_cast<double>(stack.size()) < options.depth) {
            if (const int failed = walk_descend(L, options.root, name, stack, ancestors, rel);
                failed != 0) {
                return failed;
            }
        }
    }
    std::sort(paths.begin(), paths.end());
    push_strings(L, paths);
    return 1;
}

}

int l_walk(lua_State* L) {
    const WalkOptions options = parse_walk_options(L);
    const int root_raw = ::open(options.root, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (root_raw < 0) {
        const int error = errno;
        if (error == EACCES || error == EPERM) {
            Host::file_denied(L, options.root, Access::Read, error);
        }
        return fail(L, std::format("{}: {}", options.root, error_text(error)));
    }
    UniqueDir root_dir(fdopendir(root_raw));
    if (!root_dir) {
        const int error = errno;
        ::close(root_raw);
        return fail(L, std::format("{}: {}", options.root, error_text(error)));
    }
    return walk_collect_entries(L, options, std::move(root_dir), root_raw);
}

}
