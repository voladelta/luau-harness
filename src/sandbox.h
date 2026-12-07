#ifndef HX_SANDBOX_H_
#define HX_SANDBOX_H_

#include <cstdint>
#include <filesystem>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "sys.h"

namespace hx {

enum class Access : std::uint8_t { Read, Write, Device };

struct Rule {
    std::string path;
    Access access;
    bool required;
    bool inert = false;
};

struct JudgeWalls {
    std::vector<Rule> system;
    std::vector<Rule> user;
    std::vector<Rule> agent;
    bool unix_sockets = false;
};

class SandboxError : public std::runtime_error {
  public:
    using std::runtime_error::runtime_error;
};

class Sandbox {
  public:
    [[nodiscard]] static Sandbox confine(const std::vector<Rule>& rules, bool unix_sockets);
    [[nodiscard]] static Sandbox none() noexcept { return Sandbox(0, false); }

    static constexpr int kUnixSocketAbi = 9;

    [[nodiscard]] bool confined() const noexcept { return abi_ > 0; }
    [[nodiscard]] bool blocks_unix_sockets() const noexcept { return abi_ >= kUnixSocketAbi || filtered_; }
    [[nodiscard]] int abi() const noexcept { return abi_; }

  private:
    explicit Sandbox(int abi, bool filtered) noexcept : abi_(abi), filtered_(filtered) {}

    int abi_;
    bool filtered_;
};

class Wall {
  public:
    [[nodiscard]] static Wall prepare(const std::vector<Rule>& rules);
    [[nodiscard]] bool enter() const noexcept;

  private:
    explicit Wall(UniqueFd ruleset) noexcept : ruleset_(std::move(ruleset)) {}

    UniqueFd ruleset_;
};

class WallPolicy {
  public:
    WallPolicy(std::filesystem::path project, std::vector<std::string> read_paths, std::vector<std::string> write_paths,
               bool unix_sockets);

    void check() const;
    [[nodiscard]] std::vector<Rule> system_rules() const;
    [[nodiscard]] std::vector<Rule> agent_rules(const std::filesystem::path& tmp, const std::filesystem::path& copies,
                                                const std::filesystem::path& copies_read = {}) const;
    [[nodiscard]] Sandbox confine(const std::filesystem::path& tmp, const std::filesystem::path& copies,
                                  const std::filesystem::path& copies_read = {}) const;
    [[nodiscard]] JudgeWalls judge_walls(const std::filesystem::path& tmp) const;
    [[nodiscard]] std::vector<Rule> confined_rules() const;
    [[nodiscard]] std::string unwritable_path() const;

  private:
    [[nodiscard]] std::vector<std::filesystem::path> writable_roots() const;
    [[nodiscard]] std::vector<Rule> user_rules() const;
    [[nodiscard]] std::vector<Rule> settled_user_rules() const;
    [[nodiscard]] std::vector<Rule> agent_rules(const std::filesystem::path& tmp) const;

    std::filesystem::path project_;
    std::vector<std::string> read_paths_;
    std::vector<std::string> write_paths_;
    bool unix_sockets_;
};

[[nodiscard]] bool holds_home(const std::filesystem::path& project);
[[nodiscard]] std::optional<std::filesystem::path> resolve_trusted(const std::filesystem::path& path,
                                                                   const std::vector<std::filesystem::path>& writable);
[[nodiscard]] bool allows_file(const std::vector<Rule>& rules, const std::filesystem::path& path, Access access);
[[nodiscard]] std::vector<int> usable_cpus();
void pin_cpus(const std::vector<int>& cpus);

}  // namespace hx

#endif  // HX_SANDBOX_H_
