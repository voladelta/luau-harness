#include "host.h"

#include <curl/curl.h>
#include <fcntl.h>
#include <poll.h>
#include <sched.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cerrno>
#include <cmath>
#include <csignal>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <expected>
#include <filesystem>
#include <format>
#include <iostream>
#include <memory>
#include <new>
#include <optional>
#include <print>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include "chatsub.h"
#include "host_internal.h"
#include "http_response.h"
#include "lua.h"
#include "luacode.h"
#include "lualib.h"
#include "sys.h"

namespace hx {

int fail(lua_State* L, std::string_view message) {
    lua_pushnil(L);
    lua_pushlstring(L, message.data(), message.size());
    return 2;
}

int fail_errno(lua_State* L, std::string_view path) {
    return fail(L, std::format("{}: {}", path, error_text()));
}

const char* check_cstring(lua_State* L, int idx) {
    std::size_t length = 0;
    const char* text = luaL_checklstring(L, idx, &length);
    if (std::strlen(text) != length) {
        luaL_argerror(L, idx, "contains a NUL byte");
    }
    return text;
}

double option(lua_State* L, int idx, const char* name, double fallback) {
    if (lua_isnoneornil(L, idx)) {
        return fallback;
    }
    luaL_checktype(L, idx, LUA_TTABLE);
    lua_getfield(L, idx, name);
    const double value = lua_isnil(L, -1) ? fallback : luaL_checknumber(L, -1);
    lua_pop(L, 1);
    return value;
}

void check_options(lua_State* L, int idx, const char* function,
                   std::initializer_list<std::string_view> names) {
    HX_ASSERT(L != nullptr);
    HX_ASSERT(idx > 0);
    HX_ASSERT(function != nullptr);
    HX_ASSERT(names.size() > 0);
    if (lua_isnoneornil(L, idx)) {
        return;
    }
    luaL_checktype(L, idx, LUA_TTABLE);
    lua_pushnil(L);
    while (lua_next(L, idx) != 0) {
        lua_pop(L, 1);
        const bool text = lua_type(L, -1) == LUA_TSTRING;
        std::string_view name;
        if (text) {
            std::size_t length = 0;
            const char* raw = lua_tolstring(L, -1, &length);
            name = std::string_view(raw, length);
        } else {
            name = luaL_typename(L, -1);
        }
        if (text && std::ranges::contains(names, name)) {
            continue;
        }
        std::string known;
        for (const std::string_view each : names) {
            known += known.empty() ? "" : ", ";
            known += each;
        }
        const std::string label = text ? std::format("{:?}", name) : std::string(name);
        const std::string message =
            std::format("{}: unknown option {}; it takes {}", function, label, known);
        lua_pushlstring(L, message.data(), message.size());
        lua_error(L);
    }
}

double duration(double seconds) {
    return seconds > 0 ? std::min(seconds, kLongest) : 0.0;
}

double within_limit(double deadline, double seconds) {
    seconds = duration(seconds);
    return deadline <= 0 ? seconds : std::clamp(deadline - now(), 0.0, seconds);
}

const char* stop_error(int sig) {
    return sig == SIGINT ? "interrupted" : "terminated";
}

int stop_signal(std::string_view error) noexcept {
    if (error == "interrupted") {
        return SIGINT;
    }
    return error == "terminated" ? SIGTERM : 0;
}

void raise_error(lua_State* L, const char* error) {
    lua_pushstring(L, error);
    lua_error(L);
}

void raise_if_signaled(lua_State* L) {
    if (const int sig = pending_signal(); sig != 0) {
        raise_error(L, stop_error(sig));
    }
}

std::pair<UniqueFd, UniqueFd> make_pipe(lua_State* L) {
    std::array<int, 2> ends{};
    if (pipe2(ends.data(), O_CLOEXEC) != 0) {
        luaL_error(L, "pipe: %s", error_text().c_str());
    }
    return {UniqueFd(ends[0]), UniqueFd(ends[1])};
}

void push_strings(lua_State* L, const std::vector<std::string>& strings) {
    lua_createtable(L, static_cast<int>(strings.size()), 0);
    int index = 0;
    for (const std::string& each : strings) {
        lua_pushlstring(L, each.data(), each.size());
        lua_rawseti(L, -2, ++index);
    }
}

void set_text(lua_State* L, const char* field, std::string_view text) {
    lua_pushlstring(L, text.data(), text.size());
    lua_setfield(L, -2, field);
}

void set_number(lua_State* L, const char* field, double number) {
    lua_pushnumber(L, number);
    lua_setfield(L, -2, field);
}

void set_flag(lua_State* L, const char* field, bool flag) {
    lua_pushboolean(L, flag ? 1 : 0);
    lua_setfield(L, -2, field);
}

namespace {

bool continues(char c) {
    return (static_cast<unsigned char>(c) & 0xC0U) == 0x80U;
}

constexpr std::size_t kMaxResponse = std::size_t{256} << 20;
constexpr std::size_t kMaxSpawned = 64;
constexpr char kReturned = '+';
constexpr char kRaised = '-';
constexpr std::size_t kHeaderSize = 1 + sizeof(std::uint64_t);

int on_progress(void*, curl_off_t, curl_off_t, curl_off_t, curl_off_t) noexcept {
    return pending_signal() != 0 ? 1 : 0;
}

struct SlistDeleter {
    void operator()(curl_slist* list) const noexcept { curl_slist_free_all(list); }
};

void add_header(std::unique_ptr<curl_slist, SlistDeleter>& list, const std::string& header) {
    curl_slist* grown = curl_slist_append(list.get(), header.c_str());
    if (grown == nullptr) {
        throw std::bad_alloc();
    }
    if (list.get() != grown) {
        list.reset(grown);
    }
}

constexpr std::string_view key_header(Auth auth) noexcept {
    if (auth == Auth::Bearer) {
        return "Authorization: Bearer ";
    }
    return auth == Auth::GoogleKey ? "x-goog-api-key: " : "x-api-key: ";
}

std::string frame(bool returned, std::string_view text) {
    static_assert(kHeaderSize == 1 + sizeof(std::uint64_t));
    const std::uint64_t length = text.size();
    std::string out(kHeaderSize, returned ? kReturned : kRaised);
    std::memcpy(out.data() + 1, &length, sizeof(length));
    out.append(text);
    HX_ASSERT(out.size() == kHeaderSize + text.size());
    return out;
}

bool unframe(std::string_view data, bool& returned, std::string_view& text) {
    if (data.size() < kHeaderSize || (data.front() != kReturned && data.front() != kRaised)) {
        return false;
    }
    std::uint64_t length = 0;
    std::memcpy(&length, data.data() + 1, sizeof(length));
    if (length != data.size() - kHeaderSize) {
        return false;
    }
    returned = data.front() == kReturned;
    text = data.substr(kHeaderSize);
    HX_ASSERT(text.size() == length);
    return true;
}

std::string result_text(lua_State* L, bool& returned) {
    if (returned && lua_isnoneornil(L, -1)) {
        return {};
    }
    if (lua_type(L, -1) == LUA_TSTRING) {
        std::size_t length = 0;
        const char* text = lua_tolstring(L, -1, &length);
        if (length > kMaxResponse) {
            returned = false;
            return "host.spawn: the child result exceeds 256 MiB";
        }
        return {text, length};
    }
    const bool was_returned = std::exchange(returned, false);
    return was_returned ? std::string("host.spawn: the function returned a ") +
                              luaL_typename(L, -1) + ", where a string or nothing is what goes back"
                        : std::string("(error is not a string)");
}

void reseed_rng(lua_State* L) {
    const int top = lua_gettop(L);
    if (lua_checkstack(L, 2) == 0) {
        return;
    }
    lua_rawgetfield(L, LUA_REGISTRYINDEX, "hx.randomseed");
    if (lua_isfunction(L, -1)) {
        std::int32_t seed = 0;
        if (getentropy(&seed, sizeof(seed)) != 0) {
            seed = static_cast<std::int32_t>(getpid());
        }
        lua_pushnumber(L, static_cast<double>(seed));
        if (lua_pcall(L, 1, 0, 0) != 0) {
            lua_pop(L, 1);
        }
    }
    lua_settop(L, top);
}

class TryScope {
  public:
    explicit TryScope(int& d) noexcept : depth_(d) {
        HX_ASSERT(depth_ >= 0);
        ++depth_;
    }
    TryScope(const TryScope&) = delete;
    TryScope& operator=(const TryScope&) = delete;
    ~TryScope() {
        HX_ASSERT(depth_ > 0);
        --depth_;
    }

  private:
    int& depth_;
};

class DeadlineScope {
  public:
    DeadlineScope(double& s, double limit) noexcept : slot_(s), outer_(s) {
        slot_ = limit <= 0 || (outer_ > 0 && outer_ < limit) ? outer_ : limit;
        if (slot_ > 0 && outer_ <= 0) {
            ++g_active_deadlines;
        }
        arm_limit(slot_);
    }
    DeadlineScope(const DeadlineScope&) = delete;
    DeadlineScope& operator=(const DeadlineScope&) = delete;
    ~DeadlineScope() {
        if (slot_ > 0 && outer_ <= 0) {
            HX_ASSERT(g_active_deadlines > 0);
            --g_active_deadlines;
        }
        slot_ = outer_;
        arm_limit(slot_);
    }

  private:
    double& slot_;
    double outer_;
};

int l_load(lua_State* L) {
    std::size_t length = 0;
    const char* source = luaL_checklstring(L, 1, &length);
    const char* name = luaL_optstring(L, 2, "=chunk");
    const bool has_env = !lua_isnoneornil(L, 3);
    if (has_env) {
        luaL_checktype(L, 3, LUA_TTABLE);
    }
    std::size_t bytecode_size = 0;
    lua_CompileOptions options{};
    options.optimizationLevel = 2;
    options.debugLevel = 1;
    const std::unique_ptr<char, FreeDeleter> bytecode(
        luau_compile(source, length, &options, &bytecode_size));
    if (!bytecode) {
        luaL_error(L, "out of memory compiling %s", name);
    }
    if (luau_load(L, name, bytecode.get(), bytecode_size, 0) != 0) {
        lua_pushnil(L);
        lua_insert(L, -2);
        return 2;
    }
    if (has_env) {
        lua_pushvalue(L, 3);
        lua_setfenv(L, -2);
    }
    return 1;
}

int l_input(lua_State* L) {
    raise_if_signaled(L);
    std::print(stderr, "{}", luaL_optstring(L, 1, ""));
    static_cast<void>(std::fflush(stderr));
    std::string line;
    if (!std::getline(std::cin, line)) {
        if (pending_signal() != 0) {
            std::cin.clear();
            std::clearerr(stdin);
            raise_if_signaled(L);
        }
        return 0;
    }
    lua_pushlstring(L, line.data(), line.size());
    return 1;
}

int l_clip(lua_State* L) {
    std::size_t length = 0;
    const char* raw = luaL_checklstring(L, 1, &length);
    const double limit = luaL_checknumber(L, 2);
    if (static_cast<double>(length) <= limit) {
        lua_settop(L, 1);
        return 1;
    }
    const std::size_t half = limit > 0 ? static_cast<std::size_t>(limit / 2) : 0;
    const std::string_view text(raw, length);
    const std::string_view head = cut_head(text.substr(0, half));
    const std::string_view tail = cut_tail(text.substr(length - half));
    lua_pushlstring(L, head.data(), head.size());
    lua_pushlstring(L, tail.data(), tail.size());
    return 2;
}

std::size_t mark_at_end(const char* data, std::size_t size) noexcept {
    const auto back = [&](std::size_t i) { return static_cast<unsigned char>(data[size - i]); };
    if (size >= 3 && back(3) == 0xE2 &&
        ((back(2) == 0x80 && back(1) >= 0xAA && back(1) <= 0xAE) ||
         (back(2) == 0x81 && back(1) >= 0xA6 && back(1) <= 0xA9))) {
        return 3;
    }
    if (size >= 2 && back(2) == 0xC2 && (back(1) & 0xE0U) == 0x80U) {
        return 2;
    }
    return 0;
}

constexpr bool is_plain_printable_ascii(unsigned char c) noexcept {
    return (c >= 0x20 && c < 0x7F) || c == '\t' || c == '\n';
}

int l_printable(lua_State* L) {
    std::size_t length = 0;
    const char* raw = luaL_checklstring(L, 1, &length);
    std::size_t i = 0;
    while (i < length && is_plain_printable_ascii(static_cast<unsigned char>(raw[i]))) {
        ++i;
    }
    if (i == length) {
        lua_settop(L, 1);
        return 1;
    }
    std::string kept(length, '\0');
    char* const out = kept.data();
    if (i > 0) {
        std::memcpy(out, raw, i);
    }
    std::size_t n = i;
    for (; i < length; ++i) {
        const char byte = raw[i];
        const auto c = static_cast<unsigned char>(byte);
        if (is_plain_printable_ascii(c)) {
            out[n++] = byte;
        } else if (c >= 0x80) {
            out[n++] = byte;
            n -= mark_at_end(out, n);
        }
    }
    lua_pushlstring(L, out, n);
    return 1;
}

int l_log(lua_State* L) {
    std::size_t length = 0;
    const char* text = luaL_checklstring(L, 1, &length);
    std::println(stderr, "{}", std::string_view(text, length));
    return 0;
}

int l_env(lua_State* L) {
    const char* value = std::getenv(check_cstring(L, 1));  // NOLINT(concurrency-mt-unsafe)
    if (value == nullptr) {
        return 0;
    }
    lua_pushstring(L, value);
    return 1;
}

int l_wall_time(lua_State* L) {
    timespec stamp{};
    if (clock_gettime(CLOCK_REALTIME, &stamp) != 0) {
        luaL_error(L, "clock_gettime: %s", error_text().c_str());
    }
    lua_pushnumber(L, static_cast<double>(stamp.tv_sec));
    lua_pushnumber(L, static_cast<double>(stamp.tv_nsec));
    return 2;
}

int l_cpus(lua_State* L) {
    std::vector<int> usable;
    try {
        usable = usable_cpus();
    } catch (const SandboxError& error) {
        luaL_error(L, "host.cpus: %s", error.what());
    }
    if (lua_isnoneornil(L, 1)) {
        lua_createtable(L, static_cast<int>(usable.size()), 0);
        for (std::size_t i = 0; i < usable.size(); ++i) {
            lua_pushinteger(L, usable[i]);
            lua_rawseti(L, -2, static_cast<int>(i + 1));
        }
        return 1;
    }
    luaL_checktype(L, 1, LUA_TTABLE);
    std::vector<int> cpus;
    const int count = lua_objlen(L, 1);
    for (int i = 1; i <= count; ++i) {
        lua_rawgeti(L, 1, i);
        const bool is_number = lua_type(L, -1) == LUA_TNUMBER;
        const double value = is_number ? lua_tonumber(L, -1) : -1.0;
        lua_pop(L, 1);
        const bool whole =
            is_number && value >= 0 && value < CPU_SETSIZE && value == std::floor(value);
        const int cpu = whole ? static_cast<int>(value) : -1;
        if (!std::ranges::contains(usable, cpu)) {
            luaL_error(L, "host.cpus: cpus[%d] is not a CPU this process may run on", i);
        }
        cpus.push_back(cpu);
    }
    if (cpus.empty()) {
        luaL_error(L, "host.cpus: name at least one CPU");
    }
    try {
        pin_cpus(cpus);
    } catch (const SandboxError& error) {
        luaL_error(L, "host.cpus: %s", error.what());
    }
    return 0;
}

}

std::string_view cut_head(std::string_view head) {
    if (const std::size_t line = head.rfind('\n');
        line != std::string_view::npos && 2 * (line + 1) > head.size()) {
        return head.substr(0, line + 1);
    }
    std::size_t end = head.size();
    while (end > 0 && continues(head[end - 1])) {
        --end;
    }
    if (end == 0) {
        return {};
    }
    const int width = std::countl_one(static_cast<unsigned char>(head[end - 1]));
    return std::cmp_greater(width, head.size() - end + 1) ? head.substr(0, end - 1) : head;
}

std::string_view cut_tail(std::string_view tail) {
    if (const std::size_t line = tail.find('\n');
        line != std::string_view::npos && 2 * (tail.size() - line - 1) > tail.size()) {
        return tail.substr(line + 1);
    }
    while (!tail.empty() && continues(tail.front())) {
        tail.remove_prefix(1);
    }
    return tail;
}

void Host::CurlDeleter::operator()(CURL* handle) const noexcept {
    curl_easy_cleanup(handle);
}

Host::Host(HostConfig config, const Sandbox& sandbox, bool* memory_refused)
    : config_(std::move(config)), sandboxed_(sandbox.confined()), memory_refused_(memory_refused) {
    prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
}

Host::~Host() {
    kill_descendants();
}

Host& Host::of(lua_State* L) {
    return *static_cast<Host*>(lua_callbacks(L)->userdata);
}

void Host::on_interrupt_slow(lua_State* L) {
    const Host& host = of(L);
    if (g_memory_refused) {
        g_memory_refused = false;
        if (host.memory_refused_ != nullptr && *host.memory_refused_) {
            *host.memory_refused_ = false;
            lua_gc(L, LUA_GCCOLLECT, 0);
        }
    }
    raise_if_signaled(L);
    if (host.deadline_ > 0 && take_limit_check() && now() >= host.deadline_) {
        keep_limit_check();
        raise_error(L, "timeout");
    }
}

void Host::on_interrupt(lua_State* L, int gc) {
    if (gc >= 0) {
        return;
    }
    if (g_pending_signal == 0 && !g_memory_refused &&
        (g_active_deadlines == 0 || g_limit_expired == 0)) [[likely]] {
        return;
    }
    on_interrupt_slow(L);
}

void Host::check_deadline(lua_State* L) {
    on_interrupt(L, -1);
}

namespace {

const Endpoint& find_post_endpoint(lua_State* L, const HostConfig& config, std::string_view name) {
    const auto found = std::ranges::find(config.endpoints, name, &Endpoint::name);
    if (found != config.endpoints.end()) {
        return *found;
    }
    std::string known;
    for (std::size_t i = 0; i < config.endpoints.size(); ++i) {
        if (i > 0) {
            known += i + 1 == config.endpoints.size() ? " and " : ", ";
        }
        known += config.endpoints[i].name;
    }
    luaL_error(L, "host.post: no endpoint %s; the endpoints are %s", std::string(name).c_str(),
               known.c_str());
}

std::string post_url_of(lua_State* L, const HostConfig& config, const Endpoint& endpoint) {
    std::string url = endpoint.url;
    if (endpoint.model_suffix.empty()) {
        return url;
    }
    std::string model = config.model;
    if (!lua_isnoneornil(L, 3)) {
        lua_getfield(L, 3, "model");
        if (!lua_isnil(L, -1)) {
            model = check_cstring(L, -1);
        }
        lua_pop(L, 1);
    }
    if (model.empty() || model == "." || model == ".." ||
        model.find_first_not_of(
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.@") !=
            std::string::npos) {
        luaL_error(L, "invalid model ID for %s", config.provider.c_str());
    }
    url += model + endpoint.model_suffix;
    return url;
}

std::string post_content_type_of(lua_State* L, bool is_chat) {
    std::string content_type = "application/json";
    if (lua_isnoneornil(L, 3)) {
        return content_type;
    }
    lua_getfield(L, 3, "boundary");
    if (!lua_isnil(L, -1)) {
        if (is_chat) {
            luaL_error(L, "ChatGPT requests require JSON");
        }
        const std::string_view boundary = check_cstring(L, -1);
        if (boundary.empty() || boundary.size() > 70 ||
            boundary.find_first_not_of(
                "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") !=
                std::string_view::npos) {
            luaL_error(L, "host.post: invalid multipart boundary");
        }
        content_type = std::format("multipart/form-data; boundary={}", boundary);
    }
    lua_pop(L, 1);
    return content_type;
}

std::unique_ptr<curl_slist, SlistDeleter> build_post_headers(lua_State* L, const Endpoint& endpoint,
                                                             const chatsub::Session* chat,
                                                             std::string_view body,
                                                             double& timeout_secs) {
    std::unique_ptr<curl_slist, SlistDeleter> headers;
    if (chat != nullptr) {
        const double started = now();
        try {
            auto [token, session_id] = chat->authorize(body, timeout_secs);
            add_header(headers, "Authorization: Bearer " + token);
            add_header(headers, "Accept: text/event-stream");
            if (!session_id.empty()) {
                add_header(headers, "Session-Id: " + session_id);
            }
        } catch (const std::exception& error) {
            luaL_error(L, "%s", error.what());
        }
        timeout_secs -= now() - started;
        if (timeout_secs <= 0) {
            luaL_error(L, "ChatGPT request stopped");
        }
    } else if (!endpoint.key.empty()) {
        add_header(headers, std::format("{}{}", key_header(endpoint.auth), endpoint.key));
    }
    add_header(headers, "Content-Type: " + post_content_type_of(L, chat != nullptr));
    return headers;
}

void configure_post_curl(CURL* curl, const std::string& url, std::string_view body,
                         curl_slist* headers, double timeout_secs, const std::string& ca_bundle,
                         HttpResponse& response, std::array<char, CURL_ERROR_SIZE>& error_buffer) {
    HX_ASSERT(curl != nullptr);
    HX_ASSERT(!url.empty());
    curl_easy_setopt(curl, CURLOPT_POSTFIELDS,
                     body.data());  // NOLINT(bugprone-suspicious-stringview-data-usage)
    curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(body.size()));
    curl_easy_setopt(curl, CURLOPT_URL, url.c_str());
#if LIBCURL_VERSION_NUM >= 0x075500
    curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, "http,https");
#else
    curl_easy_setopt(curl, CURLOPT_PROTOCOLS, CURLPROTO_HTTP | CURLPROTO_HTTPS);
#endif
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_TCP_KEEPALIVE, 1L);
    curl_easy_setopt(curl, CURLOPT_TCP_KEEPIDLE, 60L);
    curl_easy_setopt(curl, CURLOPT_TCP_KEEPINTVL, 30L);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, HttpResponse::receive);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &response);
    curl_easy_setopt(curl, CURLOPT_MAXFILESIZE_LARGE, static_cast<curl_off_t>(kMaxResponse));
    curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, on_progress);
    curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 30L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS,
                     std::max(1L, static_cast<long>(std::ceil(timeout_secs * 1000.0))));
    curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, error_buffer.data());
    if (!ca_bundle.empty()) {
        curl_easy_setopt(curl, CURLOPT_CAINFO, ca_bundle.c_str());
    }
}

constexpr std::size_t kMaxRetainedPostBufferBytes = std::size_t{2} << 20;
static_assert(kMaxRetainedPostBufferBytes >= HttpResponse::kInitialReserveBytes);

struct PostBufferGuard {
    std::string& slot;
    std::string& active;

    ~PostBufferGuard() {
        active.clear();
        if (active.capacity() > kMaxRetainedPostBufferBytes) {
            active.shrink_to_fit();
        }
        slot = std::move(active);
    }
};

}

int Host::l_post(lua_State* L) {
    Host& host = of(L);
    const std::string_view name = check_cstring(L, 1);
    const Endpoint& endpoint = find_post_endpoint(L, host.config_, name);
    luaL_checktype(L, 2, LUA_TSTRING);
    check_options(L, 3, "host.post", {"timeout", "model", "boundary"});
    double timeout_secs = within_limit(host.deadline_, option(L, 3, "timeout", 600));
    raise_if_signaled(L);
    if (endpoint.key.empty() && !endpoint.key_env.empty()) {
        return fail(
            L, std::format(
                   "no {}: hx was started without one, so host.post cannot reach the {} endpoint",
                   endpoint.key_env, endpoint.name));
    }
    const std::string url = post_url_of(L, host.config_, endpoint);
    if (!host.curl_) {
        host.curl_.reset(curl_easy_init());
    }
    CURL* curl = host.curl_.get();
    if (curl == nullptr) {
        return fail(L, "cannot start an HTTP request");
    }
    std::size_t length = 0;
    const char* body_ptr = lua_tolstring(L, 2, &length);
    const std::string_view body(body_ptr, length);
    const auto* chat =
        name == kSessionEndpoint && host.config_.chat ? &host.config_.chat.value() : nullptr;
    const auto headers = build_post_headers(L, endpoint, chat, body, timeout_secs);
    HttpResponse response(kMaxResponse, std::move(host.post_buffer_));
    const PostBufferGuard post_buffer_guard{host.post_buffer_, response.body};
    std::array<char, CURL_ERROR_SIZE> error_buffer{};
    configure_post_curl(curl, url, body, headers.get(), timeout_secs, host.config_.ca_bundle,
                        response, error_buffer);
    if (chat != nullptr && chat->quota->load() == chatsub::Quota::Exhausted) {
        luaL_error(L, "%s", chatsub::kUsageLimit);
    }
    const CURLcode code = curl_easy_perform(curl);
    auto& status = response.status;
    curl_off_t retry_after = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_getinfo(curl, CURLINFO_RETRY_AFTER, &retry_after);
    curl_easy_reset(curl);
    if (code != CURLE_OK) {
        raise_if_signaled(L);
        if (host.deadline_ > 0 && now() >= host.deadline_) {
            keep_limit_check();
            raise_error(L, "timeout");
        }
        if (code == CURLE_FILESIZE_EXCEEDED || (code == CURLE_WRITE_ERROR && response.too_large)) {
            return fail(L, "the response body exceeds 256 MiB");
        }
        if (chat == nullptr || response.body.empty()) {
            return fail(
                L, error_buffer.front() != '\0' ? error_buffer.data() : curl_easy_strerror(code));
        }
    }
    if (chat != nullptr) {
        try {
            chat->decode(status, response.body);
        } catch (const std::exception& error) {
            luaL_error(L, "%s", error.what());
        }
        if (code != CURLE_OK && status == 200) {
            luaL_error(L, "Interrupted ChatGPT stream");
        }
    }
    lua_pushnumber(L, static_cast<double>(status));
    lua_pushlstring(L, response.body.data(), response.body.size());
    if (retry_after <= 0) {
        return 2;
    }
    lua_pushnumber(L, static_cast<double>(retry_after));
    return 3;
}

int Host::l_sh(lua_State* L) {
    const Host& host = of(L);
    return run_sh(L, host.deadline_, host.config_.system_rules);
}

int Host::l_read(lua_State* L) {
    return read_file_lua(L, of(L).deadline_);
}

int Host::l_write(lua_State* L) {
    return write_file_lua(L, of(L).deadline_);
}

namespace {

class TempDirGuard {
  public:
    TempDirGuard() noexcept = default;
    explicit TempDirGuard(std::string path) noexcept : path_(std::move(path)) {}
    TempDirGuard(const TempDirGuard&) = delete;
    TempDirGuard& operator=(const TempDirGuard&) = delete;
    ~TempDirGuard() {
        if (!path_.empty()) {
            std::error_code ec;
            std::filesystem::remove_all(path_, ec);
        }
    }

    void release() noexcept { path_.clear(); }

  private:
    std::string path_;
};

std::expected<std::string, std::string> denial_target(const std::vector<Rule>& grants,
                                                      std::string_view path, Access access) {
    namespace fs = std::filesystem;
    std::error_code ec;
    fs::path target = fs::absolute(path, ec);
    if (!ec) {
        target = fs::weakly_canonical(target, ec);
    }
    if (ec) {
        return std::unexpected(ec.message());
    }
    if (allows_file(grants, target, access)) {
        return std::unexpected("already granted");
    }
    while (!fs::exists(target, ec)) {
        if (access == Access::Read || ec || target == target.root_path() || target.empty()) {
            return std::unexpected(ec ? ec.message() : "no such file or directory");
        }
        target = target.parent_path();
    }
    return target.native();
}

}

bool Host::file_denied(lua_State* L, std::string_view path, Access access, int error) {
    Host& host = of(L);
    if (host.watch_state_ != WatchState::Watching || host.is_child_ ||
        (error != EACCES && error != EPERM)) {
        return false;
    }
    const auto target = denial_target(host.config_.file_grants, path, access);
    if (!target) {
        return false;
    }
    host.pending_permission_ = PendingPermission{.access = access, .path = *target};
    host.watch_state_ = WatchState::Captured;
    return true;
}

int Host::l_file_permission(lua_State* L) {
    Host& host = of(L);
    const std::string_view action = check_cstring(L, 1);
    if (!host.config_.permission_channel.valid() || host.is_child_) {
        return 0;
    }
    if (action == "watch") {
        host.watch_state_ = WatchState::Watching;
        host.pending_permission_.reset();
        return 0;
    }
    if (action == "request") {
        const std::string_view path = check_cstring(L, 2);
        const std::string_view mode = check_cstring(L, 3);
        const Access access = mode == "rw" ? Access::Write : Access::Read;
        if (mode != "ro" && mode != "rw") {
            luaL_error(L, "mode must be ro or rw");
        }
        if (host.watch_state_ == WatchState::Idle) {
            lua_pushboolean(L, 0);
            lua_pushliteral(L, "permission prompts are not active");
            return 2;
        }
        if (host.watch_state_ == WatchState::Captured) {
            lua_pushboolean(L, 0);
            lua_pushliteral(L, "a permission request is already pending for this reply");
            return 2;
        }
        const auto target = denial_target(host.config_.file_grants, path, access);
        if (!target) {
            const auto& why = target.error();
            lua_pushboolean(L, 0);
            lua_pushlstring(L, why.data(), why.size());
            return 2;
        }
        host.pending_permission_ = PendingPermission{.access = access, .path = *target};
        host.watch_state_ = WatchState::Captured;
        lua_pushboolean(L, 1);
        lua_pushlstring(L, target->data(), target->size());
        return 2;
    }
    const int fd = host.config_.permission_channel.get();
    if (action == "commit") {
        lua_pushboolean(L, send(fd, "+", 1, MSG_NOSIGNAL) == 1 ? 1 : 0);
        return 1;
    }
    if (action != "ask") {
        luaL_error(L, "unknown file permission action");
    }
    host.watch_state_ = WatchState::Idle;
    const auto pending = std::exchange(host.pending_permission_, std::nullopt);
    if (!pending) {
        return 0;
    }
    std::string request;
    request.push_back(pending->access == Access::Write ? 'w' : 'r');
    request += pending->path;
    request.push_back('\0');
    request += check_cstring(L, 2);
    if (send(fd, request.data(), request.size(), MSG_NOSIGNAL) !=
        static_cast<ssize_t>(request.size())) {
        raise_if_signaled(L);
        return 0;
    }
    char reply = 0;
    const ssize_t got = recv(fd, &reply, 1, 0);
    raise_if_signaled(L);
    lua_pushboolean(L, got == 1 && reply == 'y' ? 1 : 0);
    return 1;
}

namespace {

enum class SpawnWall : std::uint8_t { Inherit, ConfinedCwd, ReadOnly, ScopedWrite };

struct SpawnOptions {
    SpawnWall wall = SpawnWall::Inherit;
    std::string cwd;
    std::vector<std::string> write_paths;
    bool inherit_grants = true;
};

bool has_git_component(const std::filesystem::path& relative) {
    for (const auto& part : relative) {
        if (part == ".git") {
            return true;
        }
    }
    return false;
}

std::vector<std::string> parse_spawn_write_paths(lua_State* L, int idx,
                                                 const std::filesystem::path& project) {
    HX_ASSERT(L != nullptr);
    HX_ASSERT(lua_istable(L, idx));
    const int abs_idx = lua_absindex(L, idx);
    const int n = lua_objlen(L, abs_idx);
    if (n < 1) {
        luaL_error(L, "host.spawn: write must be a nonempty list of paths");
    }
    int entries = 0;
    lua_pushnil(L);
    while (lua_next(L, abs_idx) != 0) {
        ++entries;
        lua_pop(L, 1);
    }
    if (entries != n) {
        luaL_error(L, "host.spawn: write must be a dense list of paths");
    }
    std::vector<std::string> paths;
    paths.reserve(static_cast<std::size_t>(n));
    for (int i = 1; i <= n; ++i) {
        lua_rawgeti(L, abs_idx, i);
        if (lua_type(L, -1) != LUA_TSTRING) {
            luaL_error(L, "host.spawn: write[%d] must be a nonempty path string", i);
        }
        const char* raw = check_cstring(L, -1);
        if (raw[0] == '\0') {
            luaL_error(L, "host.spawn: write[%d] must be a nonempty path string", i);
        }
        const std::filesystem::path req(raw);
        const std::filesystem::path candidate = req.is_absolute() ? req : project / req;
        std::error_code ec;
        const std::filesystem::path resolved = std::filesystem::canonical(candidate, ec);
        if (ec) {
            luaL_error(L, "host.spawn: write[%d] %s: %s", i, raw, ec.message().c_str());
        }
        if (!beneath(resolved, project)) {
            luaL_error(L, "host.spawn: write[%d] %s must stay inside the project", i, raw);
        }
        if (has_git_component(resolved.lexically_relative(project))) {
            luaL_error(L, "host.spawn: write[%d] %s cannot grant access to .git", i, raw);
        }
        paths.push_back(resolved.string());
        lua_pop(L, 1);
    }
    return paths;
}

std::string parse_spawn_cwd(lua_State* L, int idx, const std::filesystem::path& project) {
    HX_ASSERT(L != nullptr);
    const char* requested = check_cstring(L, idx);
    std::error_code ec;
    const auto dir = std::filesystem::canonical(requested, ec);
    if (ec || !std::filesystem::is_directory(dir, ec)) {
        luaL_error(L, "host.spawn: cwd %s is not a directory", requested);
    }
    if (beneath(dir, project) || beneath(project, dir)) {
        luaL_error(
            L, "host.spawn: cwd must be outside the project, which a child given one cannot write");
    }
    return dir.string();
}

void set_spawn_wall(lua_State* L, SpawnWall& current, SpawnWall next) {
    HX_ASSERT(L != nullptr);
    HX_ASSERT(next != SpawnWall::Inherit);
    if (current != SpawnWall::Inherit) {
        luaL_error(L, "host.spawn: cwd, read_only and write are mutually exclusive");
    }
    current = next;
}

SpawnOptions parse_spawn_options(lua_State* L, const HostConfig& config, bool sandboxed) {
    SpawnOptions opts;
    if (!lua_istable(L, 1)) {
        return opts;
    }
    check_options(L, 1, "host.spawn", {"cwd", "inherit_grants", "read_only", "write"});
    lua_getfield(L, 1, "inherit_grants");
    if (!lua_isnil(L, -1)) {
        luaL_checktype(L, -1, LUA_TBOOLEAN);
        opts.inherit_grants = lua_toboolean(L, -1) != 0;
        if (!opts.inherit_grants && !sandboxed) {
            luaL_error(L, "host.spawn: dropping grants requires the sandbox");
        }
    }
    lua_pop(L, 1);

    lua_getfield(L, 1, "read_only");
    if (!lua_isnil(L, -1)) {
        luaL_checktype(L, -1, LUA_TBOOLEAN);
        if (lua_toboolean(L, -1) != 0) {
            set_spawn_wall(L, opts.wall, SpawnWall::ReadOnly);
        }
    }
    lua_pop(L, 1);

    lua_getfield(L, 1, "cwd");
    if (!lua_isnil(L, -1)) {
        if (lua_type(L, -1) != LUA_TSTRING) {
            luaL_error(L, "host.spawn: cwd must be a directory path");
        }
        set_spawn_wall(L, opts.wall, SpawnWall::ConfinedCwd);
        opts.cwd = parse_spawn_cwd(L, -1, config.project);
    }
    lua_pop(L, 1);

    lua_getfield(L, 1, "write");
    if (!lua_isnil(L, -1)) {
        if (!lua_istable(L, -1)) {
            luaL_error(L, "host.spawn: write must be a list of paths");
        }
        set_spawn_wall(L, opts.wall, SpawnWall::ScopedWrite);
        opts.write_paths = parse_spawn_write_paths(L, -1, config.project);
    }
    lua_pop(L, 1);

    switch (opts.wall) {
        case SpawnWall::ReadOnly:
            if (!sandboxed) {
                luaL_error(L, "host.spawn: read_only requires the sandbox");
            }
            break;
        case SpawnWall::ScopedWrite:
            if (!sandboxed) {
                luaL_error(L, "host.spawn: write requires the sandbox");
            }
            break;
        case SpawnWall::Inherit:
            if (!opts.inherit_grants) {
                luaL_error(L,
                           "host.spawn: inherit_grants = false requires cwd, read_only or write");
            }
            break;
        case SpawnWall::ConfinedCwd:
            break;
    }
    lua_remove(L, 1);
    return opts;
}

std::optional<Wall> prepare_spawn_wall(lua_State* L, const HostConfig& config, bool sandboxed,
                                       const SpawnOptions& opts, const std::string& tmp) {
    if (!sandboxed || opts.wall == SpawnWall::Inherit) {
        return std::nullopt;
    }
    HX_ASSERT(!tmp.empty());
    std::vector<Rule> rules = config.confined_rules.system;
    if (opts.inherit_grants) {
        rules.append_range(config.confined_rules.grants);
    }
    rules.push_back({.path = tmp, .access = Access::Write, .required = true});
    switch (opts.wall) {
        case SpawnWall::ConfinedCwd:
            HX_ASSERT(!opts.cwd.empty());
            rules.push_back({.path = opts.cwd, .access = Access::Write, .required = true});
            break;
        case SpawnWall::ReadOnly:
            rules.push_back(
                {.path = config.project.string(), .access = Access::Read, .required = true});
            break;
        case SpawnWall::ScopedWrite:
            rules.push_back(
                {.path = config.project.string(), .access = Access::Read, .required = true});
            for (const std::string& path : opts.write_paths) {
                rules.push_back({.path = path, .access = Access::Write, .required = true});
            }
            break;
        case SpawnWall::Inherit:
            HX_ASSERT(false);
            break;
    }
    try {
        return Wall::prepare(rules);
    } catch (const SandboxError& error) {
        luaL_error(L, "host.spawn: %s", error.what());
    }
}

}

int Host::l_spawn(lua_State* L) {
    Host& host = of(L);
    const SpawnOptions opts = parse_spawn_options(L, host.config_, host.sandboxed_);
    luaL_checktype(L, 1, LUA_TFUNCTION);
    if (host.is_child_) {
        luaL_error(L, "host.spawn: a spawned child cannot spawn");
    }
    if (host.spawned_.size() >= kMaxSpawned) {
        luaL_error(L,
                   "host.spawn: %d children are running or not yet waited for, which is the most; "
                   "host.wait "
                   "takes one off the list",
                   static_cast<int>(kMaxSpawned));
    }
    raise_if_signaled(L);
    std::string tmp;
    std::optional<TempDirGuard> tmp_guard;
    if (opts.wall != SpawnWall::Inherit) {
        tmp = (std::filesystem::path(env_or("TMPDIR", "/tmp")) / "spawn-XXXXXX").string();
        if (mkdtemp(tmp.data()) == nullptr) {
            luaL_error(L, "host.spawn: cannot make the child's TMPDIR: %s", error_text().c_str());
        }
        tmp_guard.emplace(tmp);
    }
    const std::optional<Wall> wall =
        prepare_spawn_wall(L, host.config_, host.sandboxed_, opts, tmp);
    auto [reader, writer] = make_pipe(L);
    host.curl_.reset();
    static_cast<void>(std::fflush(nullptr));
    const pid_t pid = fork();
    if (pid < 0) {
        luaL_error(L, "fork: %s", error_text().c_str());
    }
    if (pid == 0) {
        if (tmp_guard) {
            tmp_guard->release();
        }
        reader.reset();
        host.run_spawned_child(L, opts.cwd, tmp, wall, writer);
    }
    if (tmp_guard) {
        tmp_guard->release();
    }
    fcntl(reader.get(), F_SETFL, O_NONBLOCK);
    const int id = ++host.spawn_count_;
    host.spawned_.push_back(
        {.id = id, .pid = pid, .result = std::move(reader), .data = {}, .ended = false});
    lua_pushinteger(L, id);
    return 1;
}

[[noreturn]] void Host::run_spawned_child(lua_State* L, const std::string& cwd,
                                          const std::string& tmp, const std::optional<Wall>& wall,
                                          const UniqueFd& writer) noexcept {
    HX_ASSERT(L != nullptr);
    HX_ASSERT(writer.valid());
    int status = 1;
    try {
        is_child_ = true;
        spawned_.clear();
        config_.permission_channel.reset();
        watch_state_ = WatchState::Idle;
        pending_permission_.reset();
        deadline_ = 0;
        ++tries_;
        if (!cwd.empty()) {
            if (chdir(cwd.c_str()) != 0) {
                throw std::runtime_error("host.spawn: cannot move the child into its cwd");
            }
            lua_getfield(L, LUA_GLOBALSINDEX, "host");
            lua_setreadonly(L, -1, 0);
            set_text(L, "cwd", cwd);
            lua_setreadonly(L, -1, 1);
            lua_pop(L, 1);
        }
        if (wall && !wall->enter()) {
            throw std::runtime_error("host.spawn: cannot enter child sandbox");
        }
        if (!tmp.empty()) {
            setenv("TMPDIR", tmp.c_str(), 1);  // NOLINT(concurrency-mt-unsafe)
        }
        renew_limit_timer();
        prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
        [[maybe_unused]] const FILE* const in = std::freopen("/dev/null", "r", stdin);
        std::cin.clear();
        reseed_rng(L);
        bool returned = lua_pcall(L, lua_gettop(L) - 1, 1, 0) == 0;
        const std::string text = result_text(L, returned);
        kill_descendants();
        static_cast<void>(std::fflush(nullptr));
        if (write_all(writer.get(), frame(returned, text)) && returned) {
            status = 0;
        }
    } catch (...) {
        status = 1;
    }
    _exit(status);
}

namespace {

void drain_spawned(UniqueFd& result, std::string& data, bool& ended) {
    if (ended) {
        return;
    }
    std::array<char, kBufferSize> buffer;
    while (!ended) {
        const ssize_t n = read(result.get(), buffer.data(), buffer.size());
        if (n > 0 && data.size() + static_cast<std::size_t>(n) <= kHeaderSize + kMaxResponse) {
            data.append(buffer.data(), static_cast<std::size_t>(n));
        } else if (n >= 0) {
            result.reset();
            ended = true;
        } else if (errno != EINTR) {
            break;
        }
    }
}

}

int Host::l_wait(lua_State* L) {
    Host& host = of(L);
    double until =
        !lua_isnoneornil(L, 1) ? now() + within_limit(host.deadline_, luaL_checknumber(L, 1)) : 0;
    if (host.deadline_ > 0) {
        until = until > 0 ? std::min(until, host.deadline_ - kDeadlineSlack)
                          : host.deadline_ - kDeadlineSlack;
    }
    const bool filter = !lua_isnoneornil(L, 2);
    if (filter) {
        luaL_checktype(L, 2, LUA_TTABLE);
    }
    std::array<pollfd, kMaxSpawned> waiters{};
    for (;;) {
        raise_if_signaled(L);
        std::size_t pending = 0;
        for (auto done = host.spawned_.begin(); done != host.spawned_.end(); ++done) {
            if (filter) {
                lua_rawgeti(L, 2, done->id);
                const bool selected = !lua_isnil(L, -1);
                lua_pop(L, 1);
                if (!selected) {
                    continue;
                }
            }
            drain_spawned(done->result, done->data, done->ended);
            if (!done->ended) {
                waiters.at(pending++) = {.fd = done->result.get(), .events = POLLIN, .revents = 0};
                continue;
            }
            const Spawned child = std::move(*done);
            host.spawned_.erase(done);
            reap_exited();
            bool returned = false;
            std::string_view text =
                "the child ended without a result: it was killed, or ran out of memory";
            static_cast<void>(unframe(child.data, returned, text));
            lua_pushinteger(L, child.id);
            lua_pushboolean(L, returned ? 1 : 0);
            lua_pushlstring(L, text.data(), text.size());
            return 3;
        }
        if (pending == 0 || (until > 0 && now() >= until)) {
            lua_pushnil(L);
            lua_pushinteger(L, static_cast<int>(pending));
            return 2;
        }
        wait_for({waiters.data(), pending}, until > 0 ? std::max(until - now(), 0.0) : -1.0);
    }
}

int Host::l_stop(lua_State* L) {
    Host& host = of(L);
    const auto child = std::ranges::find(host.spawned_, luaL_checkinteger(L, 1), &Spawned::id);
    if (child != host.spawned_.end()) {
        drain_spawned(child->result, child->data, child->ended);
    }
    const bool asked =
        child != host.spawned_.end() && !child->ended && kill(child->pid, SIGTERM) == 0;
    lua_pushboolean(L, asked ? 1 : 0);
    return 1;
}

int Host::l_sleep(lua_State* L) {
    raise_if_signaled(L);
    const double deadline = of(L).deadline_;
    const double requested = now() + duration(luaL_checknumber(L, 1));
    const double until = deadline > 0 ? std::min(deadline, requested) : requested;
    while (pending_signal() == 0) {
        const double left = until - now();
        if (left <= 0) {
            break;
        }
        wait_for({}, left);
    }
    raise_if_signaled(L);
    if (deadline > 0 && now() >= deadline) {
        keep_limit_check();
        raise_error(L, "timeout");
    }
    return 0;
}

int Host::protect(lua_State* L, int fn, double deadline) {
    luaL_checktype(L, fn, LUA_TFUNCTION);
    Host& host = of(L);
    int status = 0;
    {
        const DeadlineScope limit(host.deadline_, deadline);
        const TryScope scope(host.tries_);
        if (pending_signal() == 0) {
            if (host.deadline_ > 0 && now() >= host.deadline_) {
                keep_limit_check();
                lua_settop(L, fn - 1);
                lua_pushliteral(L, "timeout");
                status = LUA_ERRRUN;
            } else {
                status = lua_pcall(L, lua_gettop(L) - fn, LUA_MULTRET, 0);
            }
        }
    }
    if (const int sig = pending_signal(); sig != 0) {
        if (host.tries_ == 0) {
            forget_signal();
        }
        lua_settop(L, 0);
        lua_pushboolean(L, 0);
        lua_pushstring(L, stop_error(sig));
        return 2;
    }
    lua_pushboolean(L, status == 0 ? 1 : 0);
    lua_insert(L, fn);
    return lua_gettop(L) - fn + 1;
}

int Host::l_try(lua_State* L) {
    return protect(L, 1, 0);
}

int Host::l_timed(lua_State* L) {
    return protect(L, 2, now() + duration(luaL_checknumber(L, 1)));
}

namespace {

void cache_randomseed(lua_State* L) {
    const int top = lua_gettop(L);
    lua_rawgetfield(L, LUA_GLOBALSINDEX, "math");
    if (lua_istable(L, -1)) {
        lua_rawgetfield(L, -1, "randomseed");
        if (lua_isfunction(L, -1)) {
            lua_setfield(L, LUA_REGISTRYINDEX, "hx.randomseed");
        } else {
            lua_pop(L, 1);
        }
    }
    lua_pop(L, 1);
    HX_ASSERT(lua_gettop(L) == top);
}

void register_host_tables(lua_State* L, const HostConfig& config) {
    const int top = lua_gettop(L);
    push_strings(L, config.args);
    lua_setreadonly(L, -1, 1);
    lua_setfield(L, -2, "args");

    lua_createtable(L, 0, static_cast<int>(config.endpoints.size()));
    for (const Endpoint& each : config.endpoints) {
        set_flag(L, each.name.c_str(), each.key_env.empty() || !each.key.empty());
    }
    lua_setreadonly(L, -1, 1);
    lua_setfield(L, -2, "endpoints");

    for (const auto& [field, texts] : {
             std::pair{"extensions", &config.extensions},
             std::pair{"skills", &config.skills},
             std::pair{"initializers", &config.initializers},
         }) {
        lua_createtable(L, 0, static_cast<int>(texts->size()));
        for (const auto& [name, text] : *texts) {
            set_text(L, name.c_str(), text);
        }
        lua_setreadonly(L, -1, 1);
        lua_setfield(L, -2, field);
    }
    HX_ASSERT(lua_gettop(L) == top);
}

}

void Host::open(lua_State* L) {
    HX_ASSERT(L != nullptr);
    const int entry_top = lua_gettop(L);
    lua_Callbacks* callbacks = lua_callbacks(L);
    callbacks->userdata = this;
    callbacks->interrupt = on_interrupt;

    static constexpr luaL_Reg kFunctions[] = {
        {.name = "post", .func = l_post},
        {.name = "sh", .func = l_sh},
        {.name = "try", .func = l_try},
        {.name = "timed", .func = l_timed},
        {.name = "read", .func = l_read},
        {.name = "write", .func = l_write},
        {.name = "list", .func = l_list},
        {.name = "load", .func = l_load},
        {.name = "input", .func = l_input},
        {.name = "log", .func = l_log},
        {.name = "sleep", .func = l_sleep},
        {.name = "env", .func = l_env},
        {.name = "wall_time", .func = l_wall_time},
        {.name = "cpus", .func = l_cpus},
        {.name = "clip", .func = l_clip},
        {.name = "spawn", .func = l_spawn},
        {.name = "wait", .func = l_wait},
        {.name = "stop", .func = l_stop},
        {.name = "stat", .func = l_stat},
        {.name = "walk", .func = l_walk},
        {.name = "printable", .func = l_printable},
        {.name = nullptr, .func = nullptr},
    };
    luaL_register(L, "host", kFunctions);
    cache_randomseed(L);

    std::error_code ec;
    set_text(L, "cwd", std::filesystem::current_path(ec).string());
    set_flag(L, "interactive", config_.interactive);
    if (config_.permission_channel.valid()) {
        lua_pushcfunction(L, l_file_permission, "file_permission");
        lua_setfield(L, -2, "file_permission");
        if (!config_.permission_resume.empty()) {
            set_text(L, "permission_resume", config_.permission_resume);
        }
    }
    set_flag(L, "quiet", config_.quiet);
    set_flag(L, "sandboxed", sandboxed_);
    set_text(L, "default_loop", config_.default_loop);
    set_flag(L, "tty", isatty(STDOUT_FILENO) != 0);
    set_text(L, "provider", config_.provider);
    if (config_.chat) {
        set_text(L, "chat_profile", config_.chat->profile);
        set_text(L, "chat_priority", config_.chat_priority);
    }
    set_text(L, "model", config_.model);
    set_flag(L, "model_explicit", config_.model_explicit);
    set_text(L, "effort", config_.effort);
    if (!config_.copies.empty()) {
        set_text(L, "copies", config_.copies.string());
    }
    if (!config_.workflow.empty()) {
        set_text(L, "workflow", config_.workflow);
    }
    if (!config_.resume.empty()) {
        set_text(L, "resume", config_.resume);
    }
    register_host_tables(L, config_);
    lua_pop(L, 1);
    HX_ASSERT(lua_gettop(L) == entry_top);
}

}
