#include "provider.h"

#include <algorithm>
#include <cctype>
#include <string>
#include <string_view>
#include <utility>

#include <fmt/format.h>

#include "sys.h"

namespace hx {
namespace {

std::string google_model(const Options& options, const char* fallback) {
    constexpr std::pair<std::string_view, std::string_view> aliases[] = {
        {"carbon", "gemini-4-carbon"},
        {"argon", "gemini-4-argon"},
        {"neon", "gemini-4-neon"},
        {"helium", "gemini-4-helium"},
    };
    for (const auto& [alias, name] : aliases) {
        if (options.model == alias) {
            return std::string(name);
        }
    }
    return options.model.value_or(fallback);
}

std::string vertex_url(const std::string& project) {
    const auto location = env_or("HX_VERTEX_LOCATION", "global");
    const auto valid = [](const std::string& value) {
        return !value.empty() && std::ranges::all_of(value, [](unsigned char c) {
            return std::isalnum(c) != 0 || c == '-';
        });
    };
    if (!valid(project) || !valid(location)) {
        throw UsageError("Vertex AI requires HX_VERTEX_PROJECT and HX_VERTEX_LOCATION with letters, digits and hyphens");
    }
    const auto prefix = location == "global" ? std::string() : location + "-";
    const auto base = env_or("HX_VERTEX_BASE_URL", "https://" + prefix + "aiplatform.googleapis.com");
    return fmt::format("{}/v1/projects/{}/locations/{}/publishers/google/models/", base, project, location);
}

}  // namespace

Provider resolve_provider(const Options& options) {
    const auto project = env_or("HX_VERTEX_PROJECT");
    const auto name = env_or("HX_PROVIDER", project.empty() ? "gemini" : "vertex");
    Endpoint session;
    session.name = kSessionEndpoint;
    if (name == "deepseek") {
        session.url = env_or("HX_DEEPSEEK_URL", "https://api.deepseek.com/responses");
        session.auth = Auth::Bearer;
        session.key_env = kDeepSeekKey;
        return {name, options.model.value_or("deepseek-flash"), std::move(session)};
    }
    if (name == "gemini") {
        session.url = env_or("HX_API_URL", "https://generativelanguage.googleapis.com/v1/interactions");
        session.auth = Auth::GoogleKey;
        session.key_env = kGeminiKey;
        return {name, google_model(options, "gemini-4-helium"), std::move(session), true};
    }
    if (name == "vertex") {
        session.url = vertex_url(project);
        session.model_suffix = ":streamGenerateContent";
        session.auth = Auth::Bearer;
        session.key_env = kVertexToken;
        return {name, google_model(options, "gemini-helium"), std::move(session)};
    }
    const auto endpoint = std::ranges::find(options.endpoints, name, &Endpoint::name);
    if (endpoint == options.endpoints.end()) {
        throw UsageError(fmt::format("HX_PROVIDER={}: configure --endpoint {}=URL and .hx/ext/_provider_{}.luau",
                                     name, name, name));
    }
    if (!options.model || options.model->empty()) {
        throw UsageError(fmt::format("HX_PROVIDER={} requires --model NAME", name));
    }
    session = *endpoint;
    session.name = kSessionEndpoint;
    return {name, *options.model, std::move(session)};
}

}  // namespace hx
