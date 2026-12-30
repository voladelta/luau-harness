#ifndef HX_HOST_H_
#define HX_HOST_H_

#include <cstdint>
#include <filesystem>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "chatsub.h"
#include "sandbox.h"
#include "sys.h"

struct lua_State;
using CURL = void;

namespace hx {

enum class Auth : std::uint8_t { ApiKey, Bearer, GoogleKey };

struct Endpoint {
    std::string name;
    std::string url;
    Auth auth = Auth::ApiKey;
    std::string key;
    std::string key_env;
    std::string model_suffix;
};

inline constexpr std::string_view kSessionEndpoint = "session";

struct HostConfig {
    std::vector<Endpoint> endpoints;
    std::string provider;
    std::optional<chatsub::Session> chat;
    std::string model;
    std::string effort;
    std::string chat_priority;
    std::string ca_bundle;
    std::vector<std::string> args;
    bool interactive = false;
    bool quiet = false;
    std::string default_loop;
    std::vector<std::pair<std::string, std::string>> extensions;
    std::vector<std::pair<std::string, std::string>> skills;
    std::vector<std::pair<std::string, std::string>> initializers;
    std::vector<Rule> system_rules;
    ConfinedRules confined_rules;
    std::filesystem::path project;
    std::filesystem::path copies;
    bool model_explicit = false;
    std::string workflow;
    std::string resume;
    UniqueFd permission_channel;
    std::vector<Rule> file_grants;
    std::string permission_resume;
};

class Host {
  public:
    Host(HostConfig config, const Sandbox& sandbox, bool* memory_refused = nullptr);
    Host(const Host&) = delete;
    Host& operator=(const Host&) = delete;
    ~Host();

    void open(lua_State* L);
    static void check_deadline(lua_State* L);
    static bool file_denied(lua_State* L, std::string_view path, Access access, int error);

  private:
    struct CurlDeleter {
        void operator()(CURL* handle) const noexcept;
    };
    struct Spawned {
        int id = 0;
        pid_t pid = 0;
        UniqueFd result;
        std::string data;
        bool ended = false;
    };

    static Host& of(lua_State* L);
    static void on_interrupt(lua_State* L, int gc);
    [[gnu::noinline]] static void on_interrupt_slow(lua_State* L);
    static int protect(lua_State* L, int fn, double deadline);
    static int l_post(lua_State* L);
    static int l_sh(lua_State* L);
    static int l_read(lua_State* L);
    static int l_write(lua_State* L);
    static int l_file_permission(lua_State* L);
    static int l_spawn(lua_State* L);
    [[noreturn]] void run_spawned_child(lua_State* L, const std::string& cwd,
                                        const std::string& tmp, const std::optional<Wall>& wall,
                                        const UniqueFd& writer) noexcept;
    static int l_wait(lua_State* L);
    static int l_stop(lua_State* L);
    static int l_sleep(lua_State* L);
    static int l_try(lua_State* L);
    static int l_timed(lua_State* L);

    struct PendingPermission {
        Access access = Access::Read;
        std::string path;
    };
    enum class WatchState : std::uint8_t { Idle, Watching, Captured };

    HostConfig config_;
    bool sandboxed_;
    bool* memory_refused_;
    double deadline_ = 0;
    int tries_ = 0;
    std::unique_ptr<CURL, CurlDeleter> curl_;
    std::string post_buffer_;
    std::vector<Spawned> spawned_;
    int spawn_count_ = 0;
    bool is_child_ = false;
    WatchState watch_state_ = WatchState::Idle;
    std::optional<PendingPermission> pending_permission_;
};

void install_signal_handlers();
int stop_signal(std::string_view error) noexcept;

}

#endif
