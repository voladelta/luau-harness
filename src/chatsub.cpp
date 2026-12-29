#include "chatsub.h"

#include <arpa/inet.h>
#include <curl/curl.h>
#include <openssl/evp.h>
#include <openssl/param_build.h>
#include <openssl/rand.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <yyjson.h>

#include <algorithm>
#include <charconv>
#include <chrono>
#include <cstring>
#include <format>
#include <map>
#include <print>
#include <ranges>
#include <sstream>

#include "http_response.h"

namespace hx::chatsub {
namespace {
namespace fs = std::filesystem;
using Fields = std::map<std::string, std::string>;
using Clock = std::chrono::steady_clock;
constexpr auto issuer = "https://auth.openai.com";
constexpr auto resource = "https://api.openai.com/v1";
constexpr auto token_url = "https://auth.openai.com/api/accounts/oauth/token";
constexpr auto scopes =
    "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct";
constexpr auto dynamic = "dynamic_agent_client";
constexpr auto models_url = "https://api.openai.com/v1/models";
constexpr auto quota_code = "subscription_sharing_usage_limit_exceeded";
constexpr auto login = "Sign in again with hx chatsub login PROFILE";
constexpr std::string_view identifier_chars =
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";

bool valid_identifier(std::string_view id) {
    return !id.empty() && id.size() <= 64 && id.find_first_not_of(identifier_chars) == id.npos;
}

void require(bool ok, const char* message = "Invalid ChatGPT authorization response") {
    if (!ok) {
        throw std::runtime_error(message);
    }
}

using Doc = std::unique_ptr<yyjson_doc, decltype(&yyjson_doc_free)>;
Doc parse(std::string_view data) {
    Doc d(yyjson_read(data.data(), data.size(), 0), yyjson_doc_free);
    require(bool(d), "Malformed ChatGPT JSON");
    return d;
}

yyjson_val* get(yyjson_val* v, const char* name) {
    return yyjson_obj_get(v, name);
}

std::string field(yyjson_val* v, const char* name) {
    auto x = get(v, name);
    return yyjson_is_str(x) ? std::string(yyjson_get_str(x), yyjson_get_len(x)) : "";
}

std::string base64url(const unsigned char* bytes, int n) {
    std::string s(static_cast<size_t>(4 * ((n + 2) / 3)), ' ');
    EVP_EncodeBlock(reinterpret_cast<unsigned char*>(s.data()), bytes, n);
    while (s.ends_with('=')) {
        s.pop_back();
    }
    std::ranges::replace(s, '+', '-');
    std::ranges::replace(s, '/', '_');
    return s;
}

std::string random_id() {
    unsigned char bytes[32];
    require(RAND_bytes(bytes, 32) == 1);
    return base64url(bytes, 32);
}

std::string decode_base64url(std::string s) {
    require(!s.empty() && s.size() % 4 != 1 &&
            s.find_first_not_of(
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_") == s.npos);
    std::ranges::replace(s, '-', '+');
    std::ranges::replace(s, '_', '/');
    size_t n = s.size() * 6 / 8;
    while (s.size() % 4) {
        s += '=';
    }
    std::string bytes(s.size(), ' ');
    require(EVP_DecodeBlock(reinterpret_cast<unsigned char*>(bytes.data()),
                            reinterpret_cast<const unsigned char*>(s.data()),
                            static_cast<int>(s.size())) >= 0);
    bytes.resize(n);
    return bytes;
}

std::string escape(const std::string& value) {
    std::unique_ptr<char, decltype(&curl_free)> s(
        curl_easy_escape(nullptr, value.c_str(), static_cast<int>(value.size())), curl_free);
    require(bool(s));
    return s.get();
}

std::string form(const Fields& fields) {
    std::string s;
    for (auto& [key, value] : fields) {
        if (!s.empty()) {
            s += '&';
        }
        s += escape(key) + "=" + escape(value);
    }
    return s;
}

std::string unescape(std::string value) {
    std::ranges::replace(value, '+', ' ');
    int n = 0;
    std::unique_ptr<char, decltype(&curl_free)> s(curl_easy_unescape(nullptr, value.c_str(), 0, &n),
                                                  curl_free);
    require(bool(s) && n == static_cast<int>(std::string_view(s.get()).size()));
    return s.get();
}

Fields split(std::string_view s) {
    Fields fields;
    for (auto pair : std::views::split(s, '&')) {
        std::string_view p(pair);
        auto eq = p.find('=');
        require(eq != p.npos && fields
                                    .emplace(unescape(std::string(p.substr(0, eq))),
                                             unescape(std::string(p.substr(eq + 1))))
                                    .second);
    }
    return fields;
}

HttpResponse http(const std::string& url, const Fields& post = {}, const std::string& bearer = {}) {
    HttpResponse r(4 * 1024 * 1024);
    std::unique_ptr<CURL, decltype(&curl_easy_cleanup)> h(curl_easy_init(), curl_easy_cleanup);
    require(bool(h));
    auto c = h.get();
    curl_easy_setopt(c, CURLOPT_URL, url.c_str());
    curl_easy_setopt(c, CURLOPT_TIMEOUT, 20L);
    curl_easy_setopt(c, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(c, CURLOPT_WRITEFUNCTION, HttpResponse::receive);
    curl_easy_setopt(c, CURLOPT_WRITEDATA, &r);
    auto body = form(post);
    if (!post.empty()) {
        curl_easy_setopt(c, CURLOPT_POSTFIELDS, body.c_str());
    }
    if (!bearer.empty()) {
        require(url == models_url && post.empty());
        curl_easy_setopt(c, CURLOPT_HTTPAUTH, CURLAUTH_BEARER);
        curl_easy_setopt(c, CURLOPT_XOAUTH2_BEARER, bearer.c_str());
    }
    auto ca = env_or("SSL_CERT_FILE", env_or("CURL_CA_BUNDLE"));
    if (!ca.empty()) {
        curl_easy_setopt(c, CURLOPT_CAINFO, ca.c_str());
    }
    require(curl_easy_perform(c) == CURLE_OK, "ChatGPT connection failed");
    curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &r.status);
    return r;
}

Doc fetch(const std::string& url) {
    auto r = http(url);
    require(r.status == 200, "ChatGPT discovery failed");
    return parse(r.body);
}

std::string discover(const char* name) {
    auto d = fetch("https://auth.openai.com/.well-known/openid-configuration");
    auto v = yyjson_doc_get_root(d.get());
    auto url = field(v, name);
    require(field(v, "issuer") == issuer && url.starts_with(std::string(issuer) + "/"));
    return url;
}

template <auto Free, class T>
auto owned(T* p) {
    require(p != nullptr);
    return std::unique_ptr<T, decltype(Free)>(p, Free);
}

auto jwk_number(const std::string& s) {
    auto bytes = decode_base64url(s);
    return owned<BN_free>(BN_bin2bn(reinterpret_cast<const unsigned char*>(bytes.data()),
                                    static_cast<int>(bytes.size()), nullptr));
}

void verify(const std::string& jwt, std::optional<std::string_view> nonce, Fields& profile) {
    auto a = jwt.find('.'), b = jwt.rfind('.');
    require(a < b);
    auto header = parse(decode_base64url(jwt.substr(0, a)));
    auto h = yyjson_doc_get_root(header.get());
    auto kid = field(h, "kid");
    require(!kid.empty() && field(h, "alg") == "RS256");
    auto jwks = fetch(discover("jwks_uri"));
    auto keys = get(yyjson_doc_get_root(jwks.get()), "keys");
    yyjson_val* key = nullptr;
    for (size_t i = 0; i < yyjson_arr_size(keys); ++i) {
        auto k = yyjson_arr_get(keys, i);
        if (field(k, "kid") == kid && field(k, "kty") == "RSA" &&
            (!get(k, "use") || field(k, "use") == "sig") &&
            (!get(k, "alg") || field(k, "alg") == "RS256")) {
            key = k;
        }
    }
    require(key != nullptr);
    auto n = jwk_number(field(key, "n")), e = jwk_number(field(key, "e"));
    auto builder = owned<OSSL_PARAM_BLD_free>(OSSL_PARAM_BLD_new());
    require(OSSL_PARAM_BLD_push_BN(builder.get(), "n", n.get()) &&
            OSSL_PARAM_BLD_push_BN(builder.get(), "e", e.get()));
    auto params = owned<OSSL_PARAM_free>(OSSL_PARAM_BLD_to_param(builder.get()));
    auto ctx = owned<EVP_PKEY_CTX_free>(EVP_PKEY_CTX_new_from_name(nullptr, "RSA", nullptr));
    EVP_PKEY* raw = nullptr;
    require(EVP_PKEY_fromdata_init(ctx.get()) == 1 &&
            EVP_PKEY_fromdata(ctx.get(), &raw, EVP_PKEY_PUBLIC_KEY, params.get()) == 1);
    auto pub = owned<EVP_PKEY_free>(raw);
    auto md = owned<EVP_MD_CTX_free>(EVP_MD_CTX_new());
    auto sig = decode_base64url(jwt.substr(b + 1));
    require(EVP_DigestVerifyInit(md.get(), nullptr, EVP_sha256(), nullptr, pub.get()) == 1 &&
                EVP_DigestVerify(md.get(), reinterpret_cast<const unsigned char*>(sig.data()),
                                 sig.size(), reinterpret_cast<const unsigned char*>(jwt.data()),
                                 b) == 1,
            "Invalid ChatGPT ID token signature");
    auto payload = parse(decode_base64url(jwt.substr(a + 1, b - a - 1)));
    auto v = yyjson_doc_get_root(payload.get());
    auto sub = field(v, "sub");
    const auto& client = profile.at("client_id");
    auto audience = get(v, "aud");
    if (yyjson_arr_size(audience) == 1) {
        audience = yyjson_arr_get(audience, 0);
    }
    require(yyjson_is_str(audience) &&
                std::string_view(yyjson_get_str(audience), yyjson_get_len(audience)) == client,
            "Invalid ChatGPT ID token audience");
    require(!get(v, "azp") || field(v, "azp") == client, "Wrong ChatGPT authorized party");
    require(field(v, "iss") == issuer, "Invalid ChatGPT ID token issuer");
    require(!sub.empty(), "Missing ChatGPT ID token subject");
    require(yyjson_get_sint(get(v, "exp")) > time(nullptr),
            "ChatGPT ID token expired or missing expiry");
    require(!nonce || field(v, "nonce") == *nonce, "Invalid ChatGPT ID token nonce");
    require(!profile.contains("sub") || profile.at("sub") == sub, "Different ChatGPT account");
    profile["sub"] = sub;
    if (get(v, "email")) {
        profile["email"] = field(v, "email");
    }
}

fs::path directory() {
    auto home = env_or("HOME");
    require(home.starts_with('/'), "ChatGPT needs an absolute HOME");
    return fs::canonical(home) / ".hx-chatsub";
}

enum class ProfileState { Unregistered, SignedOut, SignedIn };

ProfileState profile_state(const Fields& profile) {
    if (profile.empty()) {
        return ProfileState::Unregistered;
    }
    require(profile.contains("sub") && profile.contains("client_id") &&
                !profile.at("sub").empty() && !profile.at("client_id").empty() &&
                profile.at("client_id") != dynamic,
            "Invalid ChatGPT registration");
    if (!profile.contains("refresh_token")) {
        return ProfileState::SignedOut;
    }
    require(!profile.at("refresh_token").empty() && profile.contains("access_token") &&
                profile.contains("expires"),
            "Incomplete ChatGPT credentials");
    return ProfileState::SignedIn;
}

enum class Grant { AuthorizationCode, RefreshToken };

struct Store {
    UniqueFd dir;
    std::string file;

    explicit Store(const std::string& profile) : file("account-" + profile) {
        require(valid_identifier(profile),
                "Select a ChatGPT profile with HX_CHATSUB_PROFILE (letters, digits, - or _)");
        auto path = directory();
        require(!beneath(path, fs::current_path()),
                "ChatGPT credentials must be outside the project");
        require(mkdir(path.c_str(), 0700) == 0 || errno == EEXIST);
        dir = UniqueFd(open(path.c_str(), O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
        check(dir.get(), true);
    }

    static void check(int fd, bool folder = false) {
        struct stat st{};
        require(fstat(fd, &st) == 0 && st.st_uid == geteuid() && (st.st_mode & 0077) == 0 &&
                    (folder || (S_ISREG(st.st_mode) && st.st_nlink == 1)),
                "Unsafe ChatGPT credential permissions");
    }

    [[nodiscard]] UniqueFd acquire(const std::string& name) const {
        UniqueFd lock(openat(dir.get(), (name + ".lock").c_str(),
                             O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600));
        check(lock.get());
        auto end = Clock::now() + std::chrono::seconds(30);
        while (flock(lock.get(), LOCK_EX | LOCK_NB) != 0) {
            require(errno == EWOULDBLOCK && Clock::now() < end, "ChatGPT profile busy");
            nap(50);
        }
        return lock;
    }

    Fields read(const std::string& name) const {
        UniqueFd fd(
            openat(dir.get(), name.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK));
        if (!fd.valid() && errno == ENOENT) {
            return {};
        }
        check(fd.get());
        std::string s;
        require(read_all(fd.get(), s, 1024 * 1024) == ReadAll::Done && !s.empty());
        return split(s);
    }

    void save(const std::string& name, const Fields& data) const {
        auto s = form(data), tmp = random_id();
        UniqueFd fd(openat(dir.get(), tmp.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600));
        require(fd.valid(), "Cannot create ChatGPT credential file");
        if (!write_all(fd.get(), s) || fsync(fd.get()) != 0 ||
            renameat(dir.get(), tmp.c_str(), dir.get(), name.c_str()) != 0) {
            unlinkat(dir.get(), tmp.c_str(), 0);
            throw std::runtime_error("Cannot save ChatGPT credentials");
        }
        require(fsync(dir.get()) == 0);
    }

    std::string host() const {
        const auto lock = acquire("host");
        auto id = read("host")["id"];
        if (id.empty()) {
            std::string hex;
            unsigned char bytes[16];
            require(RAND_bytes(bytes, 16) == 1);
            bytes[6] = (bytes[6] & 15) | 64;
            bytes[8] = (bytes[8] & 63) | 128;
            for (auto byte : bytes) {
                hex += std::format("{:02x}", byte);
            }
            id = "urn:uuid:" + hex.substr(0, 8) + "-" + hex.substr(8, 4) + "-" + hex.substr(12, 4) +
                 "-" + hex.substr(16, 4) + "-" + hex.substr(20);
            save("host", {{"id", id}});
        }
        return id;
    }

    void clear(Fields p) const {
        for (auto k : {"access_token", "refresh_token", "expires", "scope"}) {
            p.erase(k);
        }
        save(file, p);
    }

    void exchange(Fields& p, Grant kind, Fields grant,
                  std::optional<std::string_view> nonce = {}) const {
        const bool refresh = kind == Grant::RefreshToken;
        require(refresh ? !nonce : nonce && !nonce->empty());
        grant["grant_type"] = refresh ? "refresh_token" : "authorization_code";
        grant["client_id"] = p.at("client_id");
        grant["resource"] = resource;
        auto r = http(token_url, grant);
        require(r.status < 500, "ChatGPT token service unavailable");
        auto d = parse(r.body);
        auto v = yyjson_doc_get_root(d.get());
        if (r.status != 200) {
            auto code = field(v, "error");
            if (code.empty()) {
                code = field(get(v, "error"), "code");
            }
            constexpr std::string_view invalid[] = {
                "invalid_grant",         "invalid_refresh_token",     "token_expired",
                "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused"};
            if (refresh && std::ranges::contains(invalid, code)) {
                clear(p);
            }
            throw std::runtime_error(login);
        }
        if (!refresh || get(v, "id_token")) {
            verify(field(v, "id_token"), nonce, p);
        }
        if (!refresh || get(v, "scope")) {
            p["scope"] = field(v, "scope");
        }
        std::istringstream required(scopes);
        std::string scope;
        while (required >> scope) {
            require((" " + p["scope"] + " ").contains(" " + scope + " "),
                    "Missing ChatGPT plan permission");
        }
        auto seconds = yyjson_get_sint(get(v, "expires_in"));
        auto access = field(v, "access_token");
        if (get(v, "refresh_token") || !refresh) {
            p["refresh_token"] = field(v, "refresh_token");
        }
        require(!p["refresh_token"].empty() && !access.empty() && access.size() < 65536 &&
                access.find_first_of("\r\n\0", 0, 3) == access.npos && seconds > 0 &&
                seconds < 31536000 &&
                (field(v, "token_type") == "Bearer" || field(v, "token_type") == "bearer"));
        p["access_token"] = access;
        p["expires"] = std::to_string(time(nullptr) + seconds);
        save(file, p);
    }

    Fields current() const {
        const auto lock = acquire(file);
        auto p = read(file);
        require(profile_state(p) == ProfileState::SignedIn, login);
        const auto& expiry = p.at("expires");
        time_t expires = 0;
        auto [end, error] = std::from_chars(expiry.data(), expiry.data() + expiry.size(), expires);
        require(error == std::errc{} && end == expiry.data() + expiry.size(),
                "Invalid ChatGPT token expiry");
        if (expires <= time(nullptr) + 60) {
            exchange(p, Grant::RefreshToken, {{"refresh_token", p.at("refresh_token")}});
        }
        return p;
    }
};

void sign_in(const Store& store) {
    auto host = store.host();
    const auto lock = store.acquire(store.file);
    auto p = store.read(store.file);
    const bool initial = profile_state(p) == ProfileState::Unregistered;
    auto state = random_id(), nonce = random_id(), verifier = random_id();
    unsigned char hash[32];
    require(EVP_Digest(verifier.data(), verifier.size(), hash, nullptr, EVP_sha256(), nullptr) ==
            1);
    UniqueFd listener(socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t len = sizeof(addr);
    require(bind(listener.get(), reinterpret_cast<sockaddr*>(&addr), len) == 0 &&
                listen(listener.get(), 4) == 0 &&
                getsockname(listener.get(), reinterpret_cast<sockaddr*>(&addr), &len) == 0,
            "Cannot start ChatGPT callback");
    auto redirect = std::format("http://127.0.0.1:{}/auth/callback", ntohs(addr.sin_port));
    Fields params = {{"response_type", "code"},
                     {"client_id", initial ? dynamic : p.at("client_id")},
                     {"redirect_uri", redirect},
                     {"scope", scopes},
                     {"resource", resource},
                     {"ext_agent_host_id", host},
                     {"state", state},
                     {"nonce", nonce},
                     {"code_challenge_method", "S256"},
                     {"code_challenge", base64url(hash, 32)}};
    if (initial) {
        params["agent_name_hint"] = "hx";
    }
    std::println(
        stderr,
        "Continue with ChatGPT in your browser\nhttps://auth.openai.com/api/accounts/authorize?{}",
        form(params));
    pollfd event{listener.get(), POLLIN, 0};
    require(poll(&event, 1, 180000) > 0, "ChatGPT sign-in timed out");
    UniqueFd client(accept4(listener.get(), nullptr, nullptr, SOCK_CLOEXEC));
    std::string line;
    auto end = Clock::now() + std::chrono::seconds(5);
    while (!line.contains("\r\n\r\n")) {
        event.fd = client.get();
        char buf[4096];
        require(line.size() < 32768 && Clock::now() < end && poll(&event, 1, 5000) > 0);
        auto n = read(client.get(), buf, sizeof(buf));
        require(n > 0);
        line.append(buf, static_cast<size_t>(n));
    }
    constexpr std::string_view prefix = "GET /auth/callback?";
    require(line.starts_with(prefix));
    auto space = line.find(' ', prefix.size());
    require(space < line.find("\r\n"));
    auto query = split(std::string_view(line).substr(prefix.size(), space - prefix.size()));
    constexpr std::string_view message =
        "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nContent-Type: text/plain\r\nConnection: "
        "close\r\n\r\nReturn to "
        "hx to check sign-in.";
    send(client.get(), message.data(), message.size(), MSG_NOSIGNAL);
    client.reset();
    require(query["state"] == state, "Invalid ChatGPT callback state");
    require(!query.contains("error"), "ChatGPT permission denied");
    require(!query["code"].empty());
    if (initial) {
        p["client_id"] = query["client_id"];
    }
    require(!p["client_id"].empty() && p["client_id"] != dynamic && p["client_id"].size() <= 512 &&
                p["client_id"].find_first_not_of(identifier_chars) == std::string::npos &&
                (!query.contains("client_id") || query["client_id"] == p["client_id"]),
            "Wrong ChatGPT client");
    store.exchange(
        p, Grant::AuthorizationCode,
        {{"code", query["code"]}, {"code_verifier", verifier}, {"redirect_uri", redirect}}, nonce);
}

bool revoke(const Fields& p) {
    for (int i = 0; i < 3; ++i) {
        if (i) {
            nap(250 * i);
        }
        try {
            auto r = http(discover("revocation_endpoint"), {{"token", p.at("refresh_token")},
                                                            {"token_type_hint", "refresh_token"},
                                                            {"client_id", p.at("client_id")}});
            if (r.status < 500) {
                return r.status == 200;
            }
        } catch (const std::runtime_error&) {
        }
    }
    return false;
}

void sign_out(const Store& store, bool forget) {
    const auto lock = store.acquire(store.file);
    auto p = store.read(store.file);
    const auto state = profile_state(p);
    if (state == ProfileState::Unregistered) {
        return;
    }
    const bool revoked = state != ProfileState::SignedIn || revoke(p);
    if (forget) {
        require(
            unlinkat(store.dir.get(), store.file.c_str(), 0) == 0 && fsync(store.dir.get()) == 0,
            "Cannot remove ChatGPT registration");
    } else if (state == ProfileState::SignedIn) {
        store.clear(std::move(p));
    }
    require(
        revoked,
        forget ? "Forgot locally. Remote revocation unconfirmed. Disconnect hx in ChatGPT Settings."
               : "Signed out locally. Remote revocation unconfirmed. Disconnect hx in ChatGPT "
                 "Settings.");
}

std::optional<bool> supports_fast(yyjson_val* tiers) {
    if (!yyjson_is_arr(tiers)) {
        return std::nullopt;
    }
    auto iter = yyjson_arr_iter_with(tiers);
    while (auto tier = yyjson_arr_iter_next(&iter)) {
        auto id = yyjson_is_str(tier) ? yyjson_get_str(tier) : field(tier, "id");
        if (id == "priority" || id == "fast") {
            return true;
        }
    }
    return false;
}

std::vector<Model> discover_models(const Fields& account) {
    auto response = http(models_url, {}, account.at("access_token"));
    if (response.status != 200) {
        require(!response.body.contains(quota_code), kUsageLimit);
        throw std::runtime_error(
            std::format("ChatGPT model discovery failed (HTTP {})", response.status));
    }
    auto catalog = parse(response.body);
    auto items = get(yyjson_doc_get_root(catalog.get()), "models");
    std::vector<Model> models;
    for (size_t i = 0; i < yyjson_arr_size(items); ++i) {
        auto item = yyjson_arr_get(items, i);
        auto slug = field(item, "slug");
        if (field(item, "visibility") != "list" || slug.empty()) {
            continue;
        }
        auto& model = models.emplace_back(std::move(slug), field(item, "display_name"),
                                          std::nullopt, supports_fast(get(item, "service_tiers")));
        if (auto levels = get(item, "supported_reasoning_levels")) {
            auto& efforts = model.efforts.emplace();
            for (size_t j = 0; j < yyjson_arr_size(levels); ++j) {
                auto level = yyjson_arr_get(levels, j);
                efforts.push_back(yyjson_is_str(level) ? yyjson_get_str(level)
                                                       : field(level, "effort"));
            }
        }
    }
    require(!models.empty(), "No models available for this ChatGPT profile");
    return models;
}

void validate_model(const std::vector<Model>& models, std::string_view slug,
                    std::string_view effort = {}) {
    auto model = std::ranges::find(models, slug, &Model::slug);
    require(model != models.end(),
            "Model unavailable for this ChatGPT profile. Run hx chatsub models PROFILE");
    require(effort.empty() || !model->efforts || std::ranges::contains(*model->efforts, effort),
            "Unsupported ChatGPT reasoning effort");
}

struct Channel {
    UniqueFd local, remote;
    Channel() {
        int fds[2];
        require(socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, fds) == 0);
        local = UniqueFd(fds[0]);
        remote = UniqueFd(fds[1]);
    }
};

struct Envelope {
    alignas(cmsghdr) char control[CMSG_SPACE(sizeof(int))]{};
    char byte = 0;
    iovec io{&byte, 1};
    msghdr msg{};
    Envelope() {
        msg.msg_iov = &io;
        msg.msg_iovlen = 1;
        msg.msg_control = control;
        msg.msg_controllen = sizeof(control);
    }
    void pass(int socket, int fd) {
        auto c = CMSG_FIRSTHDR(&msg);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(fd));
        memcpy(CMSG_DATA(c), &fd, sizeof(fd));
        require(sendmsg(socket, &msg, MSG_NOSIGNAL | MSG_DONTWAIT) == 1,
                "ChatGPT session unavailable");
    }
    UniqueFd next(int socket) {
        if (recvmsg(socket, &msg, MSG_CMSG_CLOEXEC) != 1) {
            return {};
        }
        auto c = CMSG_FIRSTHDR(&msg);
        if (!c || c->cmsg_type != SCM_RIGHTS || c->cmsg_level != SOL_SOCKET ||
            c->cmsg_len != CMSG_LEN(sizeof(int))) {
            return {};
        }
        int fd = -1;
        memcpy(&fd, CMSG_DATA(c), sizeof(fd));
        return UniqueFd(fd);
    }
};

void serve(int socket, const Store& store, const Fields& account) {
    for (;;) {
        auto peer = Envelope().next(socket);
        if (!peer.valid()) {
            return;
        }
        try {
            auto p = store.current();
            require(p.at("client_id") == account.at("client_id") &&
                    p.at("sub") == account.at("sub"));
            auto& token = p.at("access_token");
            send(peer.get(), token.data(), token.size(), MSG_NOSIGNAL);
        } catch (const std::exception&) {
            continue;
        }
    }
}

enum class StreamPhase { Receiving, Completed };

struct Event {
    std::string_view name;
    std::string data;
};

std::optional<Event> next_event(std::string_view& stream) {
    Event event;
    constexpr size_t max_event = 16 * 1024 * 1024;
    while (!stream.empty()) {
        const auto end = stream.find('\n');
        require(end != stream.npos, "Truncated ChatGPT stream");
        auto line = stream.substr(0, end);
        stream.remove_prefix(end + 1);
        if (line.ends_with('\r')) {
            line.remove_suffix(1);
        }
        if (line.empty()) {
            if (!event.data.empty()) {
                event.data.pop_back();
                return event;
            }
            require(event.name.empty(), "Missing ChatGPT event data");
            continue;
        }
        if (line.starts_with(':')) {
            continue;
        }
        const auto sep = line.find(':');
        require(sep != line.npos, "Malformed ChatGPT stream");
        auto key = line.substr(0, sep), value = line.substr(sep + 1);
        if (value.starts_with(' ')) {
            value.remove_prefix(1);
        }
        if (key == "event") {
            require(event.name.empty() && !value.empty(), "Invalid ChatGPT event name");
            event.name = value;
        } else if (key == "data") {
            require(event.data.size() + value.size() < max_event, "ChatGPT event too large");
            event.data.append(value).push_back('\n');
        } else {
            require(key == "id" || key == "retry", "Malformed ChatGPT stream");
        }
    }
    require(event.data.empty() && event.name.empty(), "Truncated ChatGPT stream");
    return std::nullopt;
}

std::string error_code(yyjson_val* v) {
    auto err = get(v, "error");
    return field(yyjson_is_obj(err) ? err : v, "code");
}

void failure(SharedQuota& quota, long& status, std::string& body, const std::string& code) {
    if (code == quota_code) {
        quota.store(Quota::Exhausted);
        status = 403;
        body = kUsageLimit;
        return;
    }
    if (code == "rate_limit_exceeded" && status == 200) {
        status = 429;
    } else if (code == "subscription_sharing_usage_unavailable" ||
               code == "subscription_sharing_user_unavailable") {
        status = 503;
    } else if (code.starts_with("subscription_sharing_") || code.starts_with("chatpass_")) {
        status = 403;
    } else if (status == 200) {
        status = 400;
    }
    body = code.empty() ? "ChatGPT request failed" : code;
    if (status == 401) {
        body += ". Sign in again with hx chatsub login PROFILE";
    }
}
}

int command(std::string_view action, const std::string& profile) {
    require(prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) == 0);
    Store store(profile);
    if (action == "login") {
        sign_in(store);
    } else if (action == "logout") {
        sign_out(store, false);
    } else if (action == "forget") {
        sign_out(store, true);
        std::println("ChatGPT {} registration forgotten locally", profile);
        return 0;
    } else if (action == "models") {
        for (const auto& model : discover_models(store.current())) {
            const auto fast = !model.fast ? "unknown" : *model.fast ? "yes" : "no";
            std::println("{}\t{}\tfast={}", model.slug, model.display_name, fast);
        }
        return 0;
    } else if (action != "status") {
        throw UsageError("hx chatsub login|status|logout|forget|models PROFILE");
    }
    auto p = store.read(store.file);
    const auto state = profile_state(p);
    std::println("ChatGPT {} {} {} https://chatgpt.com/settings/usage", profile, p["email"],
                 state == ProfileState::SignedIn ? "signed in" : "signed out");
    return 0;
}

void UnmapQuota::operator()(SharedQuota* quota) const noexcept {
    munmap(quota, sizeof(SharedQuota));
}

Session start(std::string& model, const std::vector<Rule>& rules) {
    auto path = directory();
    for (auto& rule : rules) {
        std::error_code ec;
        auto resolved = fs::canonical(rule.path, ec);
        require(ec || (!beneath(path, resolved) && !beneath(resolved, path)),
                "Sandbox grants expose ChatGPT credentials");
    }
    require(prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) == 0);
    auto name = env_or("HX_CHATSUB_PROFILE");
    Store store(name);
    auto p = store.current();
    Session session;
    session.profile = name + "/" + p.at("client_id");
    session.models = discover_models(p);
    if (model.empty()) {
        model = session.models.front().slug;
    }
    validate_model(session.models, model);
    static_assert(SharedQuota::is_always_lock_free);
    auto mem = mmap(nullptr, sizeof(SharedQuota), PROT_READ | PROT_WRITE,
                    MAP_ANONYMOUS | MAP_SHARED, -1, 0);
    require(mem != MAP_FAILED, "Cannot share ChatGPT quota state");
    session.quota.reset(new (mem) SharedQuota(Quota::Available));
    Channel channel;
    auto pid = fork();
    require(pid >= 0);
    if (!pid) {
        channel.local.reset();
        if (dup2(store.dir.get(), 3) < 0) {
            _exit(1);
        }
        if (store.dir.get() != 3) {
            store.dir = UniqueFd(3);
        }
        if (dup2(channel.remote.get(), 4) < 0 || close_range(5, ~0U, 0) != 0) {
            _exit(1);
        }
        serve(4, store, p);
        _exit(0);
    }
    session.channel = std::move(channel.local);
    std::println(stderr, "Using ChatGPT plan · {} {} · {} · output limits apply after generation",
                 name, p["email"], model);
    return session;
}

Authorization Session::authorize(std::string_view body, double timeout) const {
    require(quota->load() == Quota::Available, kUsageLimit);
    auto d = parse(body);
    auto v = yyjson_doc_get_root(d.get());
    require(yyjson_is_false(get(v, "store")) && yyjson_is_true(get(v, "stream")) &&
                yyjson_is_arr(get(v, "input")),
            "Invalid stateless ChatGPT request");
    constexpr std::string_view allowed[] = {
        "model",     "input",   "instructions",     "tools",       "store", "stream",
        "reasoning", "include", "prompt_cache_key", "service_tier"};
    if (get(v, "service_tier")) {
        auto tier = field(v, "service_tier");
        require(tier == "priority" || tier == "default", "Invalid ChatGPT service tier");
    }
    auto session_id = field(v, "prompt_cache_key");
    if (get(v, "prompt_cache_key")) {
        require(valid_identifier(session_id), "Invalid ChatGPT prompt cache key");
    }
    auto iter = yyjson_obj_iter_with(v);
    while (auto key = yyjson_obj_iter_next(&iter)) {
        std::string_view name(yyjson_get_str(key), yyjson_get_len(key));
        require(std::ranges::contains(allowed, name), "Unsupported ChatGPT request field");
    }
    auto model = field(v, "model"), effort = field(get(v, "reasoning"), "effort");
    validate_model(models, model, effort);
    Channel reply;
    Envelope().pass(channel.get(), reply.remote.get());
    reply.remote.reset();
    pollfd event{reply.local.get(), POLLIN, 0};
    require(poll(&event, 1, static_cast<int>(std::min(60.0, timeout) * 1000)) > 0,
            "ChatGPT renewal timed out");
    char buf[65536];
    auto n = recv(reply.local.get(), buf, sizeof(buf), 0);
    require(n > 0, login);
    return {std::string(buf, static_cast<size_t>(n)), std::move(session_id)};
}

void Session::decode(long& status, std::string& body) const {
    if (status != 200) {
        Doc d(yyjson_read(body.data(), body.size(), 0), yyjson_doc_free);
        failure(*quota, status, body, d ? error_code(yyjson_doc_get_root(d.get())) : "");
        return;
    }
    std::string_view stream(body);
    StreamPhase phase = StreamPhase::Receiving;
    std::string completed;
    while (auto event = next_event(stream)) {
        if (event->data == "[DONE]") {
            require(event->name.empty() && phase == StreamPhase::Completed &&
                        stream.find_first_not_of("\r\n") == stream.npos,
                    "Unexpected end of ChatGPT stream");
            break;
        }
        auto doc = parse(event->data);
        auto root = yyjson_doc_get_root(doc.get());
        auto type = field(root, "type");
        require(!type.empty() && (event->name.empty() || event->name == type),
                "Malformed ChatGPT event");
        auto response = get(root, "response");
        if (type == "response.failed" || type == "error" || type == "response.incomplete") {
            auto code = error_code(response ? response : root);
            failure(*quota, status, body, code.empty() ? type : code);
            return;
        }
        require(phase == StreamPhase::Receiving && type.starts_with("response."),
                "Unexpected ChatGPT event");
        if (type == "response.completed") {
            require(
                field(response, "status") == "completed" && yyjson_is_arr(get(response, "output")),
                "Invalid response.completed");
            completed = std::move(event->data);
            phase = StreamPhase::Completed;
        }
    }
    require(phase == StreamPhase::Completed, "Truncated ChatGPT stream");
    body = std::move(completed);
}

}
