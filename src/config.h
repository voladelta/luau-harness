#ifndef HX_CONFIG_H_
#define HX_CONFIG_H_

#include <cstdint>
#include <filesystem>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace hx {

enum class ConfigScope : std::uint8_t { All, Global, Local };

struct ConfigLayer {
    std::optional<std::string> model;
    std::optional<std::string> effort;
    std::optional<std::string> priority;
    std::optional<bool> no_sandbox;
    std::optional<bool> quiet;
    std::optional<bool> no_input;
    std::optional<std::string> workflow;
    std::optional<bool> built_in_loop;
    std::optional<bool> unix_sockets;
    std::optional<std::vector<std::string>> read_paths;
    std::optional<std::vector<std::string>> write_paths;
    std::optional<std::vector<std::string>> keep_env;
    std::optional<std::vector<std::string>> endpoints;
};

[[nodiscard]] bool is_empty(const ConfigLayer& layer) noexcept;

struct ConfigAction {
    ConfigScope scope = ConfigScope::All;
    ConfigLayer set;
    std::vector<std::string> unset;
    bool reset = false;
    bool help = false;
};

struct ConfigStore {
    std::optional<std::filesystem::path> path;
    ConfigLayer global;
    std::optional<ConfigLayer> local;
};

[[nodiscard]] std::string_view config_usage() noexcept;
[[nodiscard]] std::optional<std::filesystem::path> config_file_path();
[[nodiscard]] ConfigStore load_config(const std::filesystem::path& project,
                                      const std::vector<std::string>& cli_write_paths = {});
[[nodiscard]] std::string canonical_config_key(std::string_view key);
int run_config(const ConfigAction& action, const std::optional<std::filesystem::path>& project);

}  // namespace hx

#endif  // HX_CONFIG_H_
