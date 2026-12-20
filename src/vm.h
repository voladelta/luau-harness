#ifndef HX_VM_H_
#define HX_VM_H_

#include <string>
#include <string_view>

#include "host.h"
#include "sandbox.h"

namespace hx {

inline constexpr const char* kProjectLoop = ".hx/loop.luau";

void open_json(lua_State* L);

int run_module(HostConfig config, const Sandbox& sandbox, std::string_view source, const std::string& name);

int run_loop(HostConfig config, const Sandbox& sandbox, bool built_in);

}  // namespace hx

#endif  // HX_VM_H_
