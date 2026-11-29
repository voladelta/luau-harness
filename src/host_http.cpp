#include <curl/curl.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <new>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include <fmt/format.h>

#include "host.h"
#include "host_internal.h"
#include "lua.h"
#include "lualib.h"

namespace hx {
namespace {

constexpr std::size_t kMaxResponse = std::size_t{256} << 20;

struct ResponseBuffer {
    std::string body;
    bool too_large = false;
};

// NOLINTNEXTLINE(misc-const-correctness)
std::size_t on_body(char* data, std::size_t size, std::size_t count, void* user) noexcept {
    auto* out = static_cast<ResponseBuffer*>(user);
    const std::size_t room = kMaxResponse - out->body.size();
    if (size != 0 && count > room / size) {
        out->too_large = true;
        return 0;
    }
    const std::size_t bytes = size * count;
    if (bytes > room) {
        out->too_large = true;
        return 0;
    }
    try {
        out->body.append(data, bytes);
    } catch (...) {
        return 0;
    }
    return bytes;
}

int on_progress(void* /*user*/, curl_off_t /*dltotal*/, curl_off_t /*dlnow*/, curl_off_t /*ultotal*/,
                curl_off_t /*ulnow*/) noexcept {
    return pending_signal() != 0 ? 1 : 0;
}

class Headers {
  public:
    Headers() = default;
    Headers(const Headers&) = delete;
    Headers& operator=(const Headers&) = delete;
    ~Headers() { curl_slist_free_all(list_); }

    void add(const std::string& header) {
        curl_slist* grown = curl_slist_append(list_, header.c_str());
        if (grown == nullptr) {
            throw std::bad_alloc();
        }
        list_ = grown;
    }

    [[nodiscard]] curl_slist* get() const noexcept { return list_; }

  private:
    curl_slist* list_ = nullptr;
};

constexpr std::string_view key_header(Auth auth) noexcept {
    switch (auth) {
        case Auth::Bearer:
            return "Authorization: Bearer ";
        case Auth::GoogleKey:
            return "x-goog-api-key: ";
        case Auth::ApiKey:
            break;
    }
    return "x-api-key: ";
}

int send(lua_State* L, CURL* curl, const Endpoint& endpoint, double timeout, double deadline,
         const std::string& ca_bundle) {
    Headers headers;
    if (!endpoint.key.empty()) {
        headers.add(fmt::format("{}{}", key_header(endpoint.auth), endpoint.key));
    }
    headers.add("Content-Type: application/json");
    ResponseBuffer response;
    std::array<char, CURL_ERROR_SIZE> error_buffer{};
    curl_easy_setopt(curl, CURLOPT_URL, endpoint.url.c_str());
#if LIBCURL_VERSION_NUM >= 0x075500
    curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, "http,https");
#else
    curl_easy_setopt(curl, CURLOPT_PROTOCOLS, CURLPROTO_HTTP | CURLPROTO_HTTPS);
#endif
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers.get());
    curl_easy_setopt(curl, CURLOPT_TCP_KEEPALIVE, 1L);
    curl_easy_setopt(curl, CURLOPT_TCP_KEEPIDLE, 60L);
    curl_easy_setopt(curl, CURLOPT_TCP_KEEPINTVL, 30L);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, on_body);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &response);
    curl_easy_setopt(curl, CURLOPT_MAXFILESIZE_LARGE, static_cast<curl_off_t>(kMaxResponse));
    curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, on_progress);
    curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 30L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, std::max(1L, static_cast<long>(std::ceil(timeout * 1000.0))));
    curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, error_buffer.data());
    if (!ca_bundle.empty()) {
        curl_easy_setopt(curl, CURLOPT_CAINFO, ca_bundle.c_str());
    }

    const CURLcode code = curl_easy_perform(curl);
    long status = 0;
    curl_off_t retry_after = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_getinfo(curl, CURLINFO_RETRY_AFTER, &retry_after);
    curl_easy_reset(curl);
    if (code != CURLE_OK) {
        raise_if_signaled(L);
        if (deadline > 0 && now() >= deadline) {
            keep_limit_check();
            raise_error(L, "timeout");
        }
        if (code == CURLE_FILESIZE_EXCEEDED || (code == CURLE_WRITE_ERROR && response.too_large)) {
            return fail(L, "the response body exceeds 256 MiB");
        }
        return fail(L, error_buffer.front() != '\0' ? error_buffer.data() : curl_easy_strerror(code));
    }
    lua_pushnumber(L, static_cast<double>(status));
    lua_pushlstring(L, response.body.data(), response.body.size());
    if (retry_after <= 0) {
        return 2;
    }
    lua_pushnumber(L, static_cast<double>(retry_after));
    return 3;
}

void set_body(CURL* curl, std::string_view body) {
    curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body.data());  // NOLINT(bugprone-suspicious-stringview-data-usage)
    curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(body.size()));
}

[[noreturn]] void no_such_endpoint(lua_State* L, std::string_view name, const std::vector<Endpoint>& endpoints) {
    std::string known;
    for (std::size_t i = 0; i < endpoints.size(); ++i) {
        if (i > 0) {
            known += i + 1 == endpoints.size() ? " and " : ", ";
        }
        known += endpoints[i].name;
    }
    luaL_error(L, "host.post: no endpoint %s; the endpoints are %s", std::string(name).c_str(), known.c_str());
}

}  // namespace

HttpClient::HttpClient(std::vector<Endpoint> endpoints, std::string ca_bundle)
    : endpoints_(std::move(endpoints)), ca_bundle_(std::move(ca_bundle)) {}

HttpClient::~HttpClient() = default;

const Endpoint* HttpClient::endpoint(std::string_view name) const {
    const auto found = std::ranges::find(endpoints_, name, &Endpoint::name);
    return found == endpoints_.end() ? nullptr : &*found;
}

void HttpClient::CurlDeleter::operator()(CURL* handle) const noexcept {
    curl_easy_cleanup(handle);
}

CURL* HttpClient::curl() {
    if (!curl_) {
        curl_.reset(curl_easy_init());
    } else {
        curl_easy_reset(curl_.get());
    }
    return curl_.get();
}

int HttpClient::post(lua_State* L, double deadline) {
    const std::string_view name = check_cstring(L, 1);
    const Endpoint* target = endpoint(name);
    if (target == nullptr) {
        no_such_endpoint(L, name, endpoints_);
    }
    luaL_checktype(L, 2, LUA_TSTRING);
    const double timeout = within_limit(deadline, option(L, 3, "timeout", 600));
    raise_if_signaled(L);
    if (target->key.empty() && !target->key_env.empty()) {
        return fail(L, fmt::format("no {}: hx was started without one, so host.post cannot reach the {} endpoint",
                                   target->key_env, target->name));
    }
    CURL* handle = curl();
    if (handle == nullptr) {
        return fail(L, "cannot start an HTTP request");
    }
    std::size_t length = 0;
    const char* body = lua_tolstring(L, 2, &length);
    set_body(handle, {body, length});
    return send(L, handle, *target, timeout, deadline, ca_bundle_);
}

}  // namespace hx
