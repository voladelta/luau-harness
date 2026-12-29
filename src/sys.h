#ifndef HX_SYS_H_
#define HX_SYS_H_

#include <fcntl.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <array>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <expected>
#include <filesystem>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>

namespace hx {

[[noreturn]] inline void assertion_failed(const char* expression, const char* file,
                                          int line) noexcept {
    static_cast<void>(
        std::fprintf(stderr, "hx: assertion failed: %s at %s:%d\n", expression, file, line));
    std::abort();
}

// NOLINTNEXTLINE(cppcoreguidelines-macro-usage)
#define HX_ASSERT(condition)                                        \
    do {                                                            \
        if (!(condition)) [[unlikely]] {                            \
            ::hx::assertion_failed(#condition, __FILE__, __LINE__); \
        }                                                           \
    } while (false)

inline constexpr int kExitFailure = 1;
inline constexpr int kExitUsage = 2;
static_assert(kExitFailure != 0);
static_assert(kExitUsage != 0);
static_assert(kExitFailure != kExitUsage);

class UsageError : public std::runtime_error {
  public:
    using std::runtime_error::runtime_error;
};

inline constexpr std::size_t kBufferSize = 65536;
static_assert(kBufferSize > 0);

class UniqueFd {
  public:
    UniqueFd() noexcept = default;
    explicit UniqueFd(int fd) noexcept : fd_(fd) {}
    UniqueFd(UniqueFd&& other) noexcept : fd_(std::exchange(other.fd_, -1)) {}
    UniqueFd& operator=(UniqueFd&& other) noexcept {
        if (this != &other) {
            reset();
            fd_ = std::exchange(other.fd_, -1);
        }
        return *this;
    }
    UniqueFd(const UniqueFd&) = delete;
    UniqueFd& operator=(const UniqueFd&) = delete;
    ~UniqueFd() { reset(); }

    [[nodiscard]] int get() const noexcept { return fd_; }
    [[nodiscard]] bool valid() const noexcept { return fd_ >= 0; }

    void reset() noexcept {
        if (fd_ >= 0) {
            ::close(fd_);
            fd_ = -1;
        }
    }

  private:
    int fd_ = -1;
};

struct FreeDeleter {
    // NOLINTNEXTLINE(cppcoreguidelines-no-malloc)
    void operator()(void* memory) const noexcept { std::free(memory); }
};

[[nodiscard]] inline std::string error_text(int code = errno) {
    return std::generic_category().message(code);
}

[[nodiscard]] inline std::string env_or(const char* name, std::string_view fallback = {}) {
    // NOLINTNEXTLINE(concurrency-mt-unsafe)
    const char* value = std::getenv(name);
    return std::string(value != nullptr && *value != '\0' ? value : fallback);
}

[[nodiscard]] inline std::optional<std::filesystem::path> xdg_dir(
    const char* env_name, std::string_view fallback_suffix) {
    if (std::string dir = env_or(env_name); dir.starts_with('/')) {
        return std::filesystem::path(std::move(dir));
    }
    if (std::string home = env_or("HOME"); home.starts_with('/')) {
        return std::filesystem::path(std::move(home)) / fallback_suffix;
    }
    return std::nullopt;
}

[[nodiscard]] inline bool is_clean_absolute(std::string_view text) noexcept {
    if (text.empty() || text.front() != '/') {
        return false;
    }
    if (text.size() == 1) {
        return true;
    }
    if (text.back() == '/') {
        return false;
    }
    for (std::size_t i = 0; i < text.size(); ++i) {
        if (text[i] == '/') {
            if (i + 1 < text.size() && (text[i + 1] == '/' || text[i + 1] == '.')) {
                return false;
            }
        }
    }
    return true;
}

[[nodiscard]] inline bool beneath(const std::filesystem::path& path,
                                  const std::filesystem::path& dir) {
    const std::string_view p = path.native();
    const std::string_view d = dir.native();
    if (is_clean_absolute(p) && is_clean_absolute(d)) {
        if (d.size() == 1) {
            return true;
        }
        return p.size() >= d.size() && p.starts_with(d) &&
               (p.size() == d.size() || p[d.size()] == '/');
    }
    const std::filesystem::path inside = path.lexically_relative(dir);
    return !inside.empty() && *inside.begin() != "..";
}

enum class ReadAll : std::uint8_t {
    Done,
    Failed,
    TooLarge,
};

[[nodiscard]] inline ReadAll read_all(int fd, std::string& data,
                                      std::size_t limit = std::string::npos) {
    HX_ASSERT(fd >= 0);
    std::array<char, kBufferSize> buffer{};
    for (;;) {
        const ssize_t n = ::read(fd, buffer.data(), buffer.size());
        if (n == 0) {
            return ReadAll::Done;
        }
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return ReadAll::Failed;
        }
        const auto bytes_read = static_cast<std::size_t>(n);
        HX_ASSERT(bytes_read <= buffer.size());
        if (bytes_read > limit || data.size() > limit - bytes_read) {
            return ReadAll::TooLarge;
        }
        data.append(buffer.data(), bytes_read);
    }
}

[[nodiscard]] inline std::expected<std::string, std::error_code> read_file(
    const std::filesystem::path& path) {
    const UniqueFd fd(::open(path.c_str(), O_RDONLY | O_CLOEXEC));
    std::string text;
    if (!fd.valid() || read_all(fd.get(), text) != ReadAll::Done) {
        return std::unexpected(std::error_code(errno, std::generic_category()));
    }
    return text;
}

[[nodiscard]] inline bool write_all(int fd, std::string_view data) {
    HX_ASSERT(fd >= 0);
    while (!data.empty()) {
        const ssize_t n = ::write(fd, data.data(), data.size());
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        HX_ASSERT(n > 0);
        const auto bytes_written = static_cast<std::size_t>(n);
        HX_ASSERT(bytes_written <= data.size());
        data.remove_prefix(bytes_written);
    }
    return true;
}

inline long cloexec_above_stderr() noexcept {
#ifdef CLOSE_RANGE_CLOEXEC
    return close_range(3, ~0U, CLOSE_RANGE_CLOEXEC);
#else
    constexpr long kCloseRange = 436;
    constexpr unsigned kCloexec = 4;
    return syscall(kCloseRange, 3U, ~0U, kCloexec);
#endif
}

inline timespec timespec_of(double seconds) noexcept {
    if (seconds <= 0) {
        return {.tv_sec = 0, .tv_nsec = 0};
    }
    constexpr long kNanosPerSecond = 1'000'000'000;
    auto whole = static_cast<time_t>(seconds);
    auto nanos = static_cast<long>((seconds - static_cast<double>(whole)) * 1e9);
    if (nanos >= kNanosPerSecond) {
        ++whole;
        nanos -= kNanosPerSecond;
    } else if (nanos < 0) {
        nanos = 0;
    }
    return {.tv_sec = whole, .tv_nsec = nanos};
}

inline void nap(long milliseconds) noexcept {
    if (milliseconds <= 0) {
        return;
    }
    const timespec duration{
        .tv_sec = milliseconds / 1000,
        .tv_nsec = (milliseconds % 1000) * 1'000'000,
    };
    nanosleep(&duration, nullptr);
}

}

#endif
