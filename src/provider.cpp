#include "provider.h"

#include <algorithm>
#include <cctype>
#include <format>
#include <string>
#include <string_view>
#include <utility>

#include "chatsub.h"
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

std::string fireworks_model(const std::string& name) {
    if (name.find('/') != std::string::npos) {
        return name;
    }
    return "accounts/fireworks/routers/" + name;
}

std::string vertex_url(const std::string& project) {
    const auto location = env_or("HX_VERTEX_LOCATION", "global");
    const auto valid = [](const std::string& value) {
        return !value.empty() && std::ranges::all_of(value, [](unsigned char c) {
            return std::isalnum(c) != 0 || c == '-';
        });
    };
    if (!valid(project) || !valid(location)) {
        throw UsageError(
            "Vertex AI requires HX_VERTEX_PROJECT and HX_VERTEX_LOCATION with letters, digits and "
            "hyphens");
    }
    const auto prefix = location == "global" ? std::string() : location + "-";
    const auto base =
        env_or("HX_VERTEX_BASE_URL", "https://" + prefix + "aiplatform.googleapis.com");
    return std::format("{}/v1/projects/{}/locations/{}/publishers/google/models/", base, project,
                       location);
}

}

Provider resolve_provider(const Options& options) {
    const auto project = env_or("HX_VERTEX_PROJECT");
    Provider provider;
    provider.name = env_or("HX_PROVIDER", project.empty() ? "gemini" : "vertex");
    auto& session = provider.session;
    if (provider.name == "chatsub") {
        provider.model = options.model.value_or("");
        provider.key_optional = true;
        session.url = chatsub::kResponsesUrl;
        session.auth = Auth::Bearer;
    } else if (provider.name == "deepseek") {
        provider.model = options.model.value_or("deepseek-flash");
        session.url = env_or("HX_DEEPSEEK_URL", "https://api.deepseek.com/responses");
        session.auth = Auth::Bearer;
        session.key_env = kDeepSeekKey;
    } else if (provider.name == "fireworks") {
        if (!options.model || options.model->empty()) {
            throw UsageError("HX_PROVIDER=fireworks requires --model NAME");
        }
        provider.model = fireworks_model(*options.model);
        session.url = env_or("HX_FIREWORKS_URL", "https://api.fireworks.ai/inference/v1/responses");
        session.auth = Auth::Bearer;
        session.key_env = kFireworksKey;
    } else if (provider.name == "gemini") {
        provider.model = google_model(options, "gemini-4-helium");
        provider.key_optional = true;
        session.url =
            env_or("HX_API_URL", "https://generativelanguage.googleapis.com/v1/interactions");
        session.auth = Auth::GoogleKey;
        session.key_env = kGeminiKey;
    } else if (provider.name == "vertex") {
        provider.model = google_model(options, "gemini-helium");
        session.url = vertex_url(project);
        session.model_suffix = ":streamGenerateContent";
        session.auth = Auth::Bearer;
        session.key_env = kVertexToken;
    } else {
        const auto endpoint = std::ranges::find(options.endpoints, provider.name, &Endpoint::name);
        if (endpoint == options.endpoints.end()) {
            throw UsageError(std::format(
                "HX_PROVIDER={0}: configure --endpoint {0}=URL and .hx/ext/_provider_{0}.luau",
                provider.name));
        }
        if (!options.model || options.model->empty()) {
            throw UsageError(std::format("HX_PROVIDER={} requires --model NAME", provider.name));
        }
        provider.model = *options.model;
        session = *endpoint;
    }
    session.name = kSessionEndpoint;
    return provider;
}

}
