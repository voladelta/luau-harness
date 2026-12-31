#ifndef HX_HOST_INTERNAL_H_
#define HX_HOST_INTERNAL_H_

#include <poll.h>
#include <sys/types.h>

#include <csignal>
#include <initializer_list>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "host.h"
#include "lua.h"
#include "sandbox.h"
#include "sys.h"

#if LUA_USE_LONGJMP
#error "hx needs Luau built to raise errors as C++ exceptions, not with longjmp"
#endif

namespace hx {

inline constexpr double kReapSeconds = 1.0;
inline constexpr double kLongest = 1e9;
inline constexpr double kDeadlineSlack = 2.0;

// NOLINTBEGIN(cppcoreguidelines-avoid-non-const-global-variables)
inline volatile std::sig_atomic_t g_pending_signal = 0;
inline volatile std::sig_atomic_t g_limit_expired = 1;
inline int g_active_deadlines = 0;
inline bool g_memory_refused = false;
// NOLINTEND(cppcoreguidelines-avoid-non-const-global-variables)

int fail(lua_State* L, std::string_view message);
int fail_errno(lua_State* L, std::string_view path);
const char* check_cstring(lua_State* L, int idx);
double option(lua_State* L, int idx, const char* name, double fallback);
void check_options(lua_State* L, int idx, const char* function,
                   std::initializer_list<std::string_view> names);
double duration(double seconds);
double within_limit(double deadline, double seconds);
const char* stop_error(int sig);
[[noreturn]] void raise_error(lua_State* L, const char* error);
void raise_if_signaled(lua_State* L);
std::pair<UniqueFd, UniqueFd> make_pipe(lua_State* L);
void push_strings(lua_State* L, const std::vector<std::string>& strings);
void set_text(lua_State* L, const char* field, std::string_view text);
void set_number(lua_State* L, const char* field, double number);
void set_flag(lua_State* L, const char* field, bool flag);
std::string_view cut_head(std::string_view head);
std::string_view cut_tail(std::string_view tail);

int read_file_lua(lua_State* L, double deadline);
int write_file_lua(lua_State* L, double deadline);
int l_list(lua_State* L);
int l_stat(lua_State* L);
int l_walk(lua_State* L);
int run_sh(lua_State* L, double deadline, const std::vector<Rule>& system_rules);

double now() noexcept;
int pending_signal() noexcept;
void forget_signal() noexcept;
void arm_limit(double deadline) noexcept;
bool take_limit_check() noexcept;
void keep_limit_check() noexcept;
void renew_limit_timer() noexcept;
void wait_for(std::span<pollfd> fds, double seconds) noexcept;
void kill_descendants(std::span<const pid_t> spared = {}) noexcept;
void reap_exited() noexcept;

}

#endif
