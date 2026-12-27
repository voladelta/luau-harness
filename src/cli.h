#ifndef HX_CLI_H_
#define HX_CLI_H_

#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "config.h"
#include "host.h"

namespace hx {

enum class Mode : std::uint8_t { Agent, Script, Init, Config, Help, Version };

struct Options {
    Mode mode = Mode::Agent;
    std::string script;
    std::vector<std::string> args;
    std::vector<std::string> read_paths;
    std::vector<std::string> write_paths;
    std::vector<std::string> keep_env;
    std::optional<std::string> model;
    std::string effort = "high";
    std::optional<std::string> priority;
    std::optional<std::string> resume;
    std::vector<Endpoint> endpoints;
    std::optional<std::string> workflow;
    bool built_in_loop = false;
    bool sandbox = true;
    bool unix_sockets = false;
    bool full = false;
    bool quiet = false;
    bool no_input = false;
    ConfigLayer cli_set;
    ConfigAction config;
};

[[nodiscard]] std::string_view usage() noexcept;
[[nodiscard]] Options parse_args(const std::vector<std::string_view>& argv);
void apply_config(Options& options, const ConfigStore& store, const std::filesystem::path& project);
int init_project(bool full);
[[nodiscard]] HostConfig build_host_config(const Options& options);
[[nodiscard]] std::optional<std::string> read_script(const Options& options);

}  // namespace hx

#endif  // HX_CLI_H_
