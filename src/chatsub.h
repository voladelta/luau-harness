#ifndef HX_CHATSUB_H_
#define HX_CHATSUB_H_

#include <atomic>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "sandbox.h"
#include "sys.h"

namespace hx::chatsub {

inline constexpr auto kResponsesUrl = "https://api.openai.com/v1/responses";
inline constexpr auto kUsageLimit = "ChatGPT plan usage limit reached. See https://chatgpt.com/settings/usage";

struct Model {
    std::string slug;
    std::string display_name;
    std::optional<std::vector<std::string>> efforts;
    std::optional<bool> fast;
};

enum class Quota { Available, Exhausted };
using SharedQuota = std::atomic<Quota>;

struct UnmapQuota {
    void operator()(SharedQuota* quota) const noexcept;
};

struct Authorization {
    std::string token;
    std::string session_id;
};

struct Session {
    std::string profile;
    std::vector<Model> models;
    UniqueFd channel;
    std::unique_ptr<SharedQuota, UnmapQuota> quota;

    [[nodiscard]] Authorization authorize(std::string_view body, double timeout) const;
    void decode(long& status, std::string& body) const;
};

int command(std::string_view action, const std::string& profile);
[[nodiscard]] Session start(std::string& model, const std::vector<Rule>& rules);

}  // namespace hx::chatsub

#endif  // HX_CHATSUB_H_
