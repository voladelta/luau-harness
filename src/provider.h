#ifndef HX_PROVIDER_H_
#define HX_PROVIDER_H_

#include <string>

#include "cli.h"

namespace hx {

inline constexpr const char* kDeepSeekKey = "DEEPSEEK_API_KEY";
inline constexpr const char* kFireworksKey = "FIREWORKS_API_KEY";
inline constexpr const char* kGeminiKey = "GEMINI_API_KEY";
inline constexpr const char* kVertexToken = "HX_VERTEX_TOKEN";

struct Provider {
    std::string name;
    std::string model;
    Endpoint session;
    bool key_optional = false;
};

[[nodiscard]] Provider resolve_provider(const Options& options);

}

#endif
