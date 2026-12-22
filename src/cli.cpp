#include "cli.h"

#include <unistd.h>

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include <fmt/format.h>

#include "embedded.h"
#include "provider.h"
#include "sandbox.h"
#include "sys.h"
#include "vm.h"

namespace hx {
namespace {

namespace fs = std::filesystem;

constexpr std::string_view kUsage = R"(hx: a coding agent for the project in the current directory, confined by Landlock

usage:
  hx [options] [TASK...]              run the agent on TASK; with no task, read it from stdin, or
                                      start a prompt when stdin is a terminal. With a task, stdin
                                      is not read: it is left for the model's code
  hx [options] --run FILE [ARGS...]   run a Luau script with the host primitives (FILE - reads stdin);
                                      every word after FILE goes to the script, even one starting with -
  hx --init [--full]                  write .hx/loop.luau, a loop that starts from the built-in one;
                                      with --full, a copy of the whole built-in loop
  hx config [-g|-l] [options]         view or save default options globally (-g/--global) or for this
                                      project (-l/--local); run 'hx config --help' for details

examples:
  hx "add a --json flag to the export command and test it"
  hx config -g --effort medium -y
  { echo review this change; git diff; } | hx
  hx --ro ~/.rustup --ro ~/.cargo --rw ~/.cargo/registry "fix the failing test"
  hx -q "summarise the README" > summary.txt

options:
  --model NAME      model to ask: carbon, argon, neon, helium or a full name (default
                    gemini-4-helium)
  --effort LEVEL    the model's thinking level: low, medium, high (default) or xhigh. DeepSeek
                    also accepts minimal, max and ultra
  --workflow NAME   activate a skill as the lead workflow (--no-workflow clears a saved selection)
  --endpoint NAME=URL
                    one more endpoint for host.post(NAME, body), for an extension of yours: its key is
                    read from NAME_API_KEY (my-api has MY_API_API_KEY) and sent as a Bearer token, to
                    that URL only
  --resume LOG      go on from a saved conversation: LOG is a file in .hx/log, or `last` for the newest
  --ro PATH        also allow reading PATH (a toolchain in your home directory, for example)
  --rw PATH         also allow writing PATH
  --keep-env NAME   keep a variable that looks like a secret (its name ends in KEY, TOKEN, SECRET,
                    PASSWORD, PASSWD, CREDENTIALS, _PAT or _PWD) in the environment of commands
  --unix-sockets    before Landlock ABI 9, let commands create unix sockets; they can then connect to
                    any socket by path, the D-Bus session bus and ssh-agent included
  -y, --no-sandbox  run without Landlock (the model can then touch anything you can); --sandbox turns it
                    back on to override saved config
  --built-in-loop   run the loop built into hx and leave .hx/loop.luau unread; without this, a
                    .hx/loop.luau that does not load stops hx
  -q, --quiet       leave out progress lines on stderr; the answer and errors still show
  --no-input        never prompt; with no task and stdin a terminal, fail instead
  -h, --help        show this text
  --version         show the version

  Boolean flags saved in config can be overridden per run with --sandbox, --no-quiet, --input, --no-workflow,
  --no-built-in-loop and --no-unix-sockets.

  Options go before the task: every word from the first one that is not an option on is the task.
  A value can follow its option as the next word or after =, as in --ro=PATH.

environment:
  HX_PROVIDER       gemini, vertex, deepseek, or a custom --endpoint name with .hx/ext/_provider_NAME.luau
  DEEPSEEK_API_KEY  bearer key for DeepSeek Responses and ds_search, ds_fetch, ds_ocr and ds_vision
  HX_DEEPSEEK_URL   trusted DeepSeek endpoint override (default https://api.deepseek.com/responses)
  HX_DEEPSEEK_SEARCH_URL, HX_DEEPSEEK_FETCH_URL, HX_DEEPSEEK_OCR_URL
                    trusted overrides for DeepSeek tool endpoints (vision uses HX_DEEPSEEK_URL)
  GEMINI_API_KEY    API key for Gemini's Interactions API
                    (https://generativelanguage.googleapis.com/v1/interactions)
  HX_VERTEX_PROJECT Google Cloud project ID to use Vertex AI instead (default model gemini-helium)
  HX_VERTEX_LOCATION
                    Vertex AI location (default global)
  HX_VERTEX_TOKEN   bearer token from gcloud auth print-access-token
  HX_EXA_URL        Exa's search endpoint, which the built-in web and exa extensions search through
                    with EXA_API_KEY (default https://api.exa.ai/search)
  HX_EXA_CONTENTS_URL
                    Exa's contents endpoint, which the built-in web extension reads pages through
                    with EXA_API_KEY (default https://api.exa.ai/contents)

output:
  The model's words go to stdout; progress, warnings and errors go to stderr.

exit status:
  0 done, 1 the run failed, 2 bad usage or hx cannot start here, 130 interrupted, 143 terminated

docs: https://github.com/voladelta/luau-harness
)";

struct Service {
    const char* name;
    const char* url;
    const char* url_env;
    const char* key_env;
    Auth auth;
    bool requires_key = false;
};

constexpr Service kServices[] = {
    {
        .name = "exa",
        .url = "https://api.exa.ai/search",
        .url_env = "HX_EXA_URL",
        .key_env = "EXA_API_KEY",
        .auth = Auth::ApiKey,
    },
    {
        .name = "contents",
        .url = "https://api.exa.ai/contents",
        .url_env = "HX_EXA_CONTENTS_URL",
        .key_env = "EXA_API_KEY",
        .auth = Auth::ApiKey,
    },
    {
        .name = "ds_search",
        .url = "https://api.deepseek.com/v1/tools/search",
        .url_env = "HX_DEEPSEEK_SEARCH_URL",
        .key_env = kDeepSeekKey,
        .auth = Auth::Bearer,
        .requires_key = true,
    },
    {
        .name = "ds_fetch",
        .url = "https://api.deepseek.com/v1/tools/fetch",
        .url_env = "HX_DEEPSEEK_FETCH_URL",
        .key_env = kDeepSeekKey,
        .auth = Auth::Bearer,
        .requires_key = true,
    },
    {
        .name = "ds_ocr",
        .url = "https://api.deepseek.com/v1/tools/ocr",
        .url_env = "HX_DEEPSEEK_OCR_URL",
        .key_env = kDeepSeekKey,
        .auth = Auth::Bearer,
        .requires_key = true,
    },
    {
        .name = "ds_vision",
        .url = "https://api.deepseek.com/responses",
        .url_env = "HX_DEEPSEEK_URL",
        .key_env = kDeepSeekKey,
        .auth = Auth::Bearer,
        .requires_key = true,
    },
};

constexpr std::string_view kEfforts[] = {"low", "medium", "high", "xhigh"};

constexpr std::string_view kOptionNames[] = {
    "--model",
    "--effort",
    "--ro",
    "--rw",
    "--keep-env",
    "--unix-sockets",
    "--no-sandbox",
    "--sandbox",
    "--quiet",
    "--no-quiet",
    "--no-input",
    "--input",
    "--init",
    "--full",
    "--run",
    "--help",
    "--version",
    "--workflow",
    "--no-workflow",
    "--built-in-loop",
    "--no-built-in-loop",
    "--no-unix-sockets",
    "--resume",
    "--endpoint",
};

constexpr std::string_view kConfigOptionNames[] = {
    "--global",
    "--local",
    "--unset",
    "--reset",
    "--help",
    "--model",
    "--effort",
    "--ro",
    "--rw",
    "--keep-env",
    "--unix-sockets",
    "--no-unix-sockets",
    "--no-sandbox",
    "--sandbox",
    "--quiet",
    "--no-quiet",
    "--no-input",
    "--input",
    "--workflow",
    "--no-workflow",
    "--built-in-loop",
    "--no-built-in-loop",
    "--endpoint",
};

std::size_t distance(std::string_view a, std::string_view b) {
    std::vector<std::size_t> row(b.size() + 1);
    for (std::size_t j = 0; j <= b.size(); ++j) {
        row[j] = j;
    }
    for (std::size_t i = 1; i <= a.size(); ++i) {
        std::size_t diagonal = row[0];
        row[0] = i;
        for (std::size_t j = 1; j <= b.size(); ++j) {
            const std::size_t above = row[j];
            row[j] = std::min({row[j] + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1)});
            diagonal = above;
        }
    }
    return row[b.size()];
}

UsageError unknown_option_from(std::string_view arg, std::span<const std::string_view> names,
                               std::string_view help_hint) {
    std::string_view best;
    std::size_t best_distance = 3;
    for (const std::string_view name : names) {
        if (const std::size_t d = distance(arg, name); d < best_distance) {
            best = name;
            best_distance = d;
        }
    }
    std::string message = fmt::format("unknown option {}", arg);
    if (!best.empty()) {
        message += fmt::format("; did you mean {}?", best);
    }
    message += help_hint;
    return UsageError{message};
}

UsageError unknown_option(std::string_view arg) {
    return unknown_option_from(
        arg, kOptionNames, "\nRun 'hx --help' for the options. To give a task that starts with -, put -- before it.");
}

UsageError unknown_config_option(std::string_view arg) {
    return unknown_option_from(arg, kConfigOptionNames, "\nRun 'hx config --help' for the config options.");
}

class OptionWord {
  public:
    OptionWord(const std::vector<std::string_view>& argv, std::size_t& at) : argv_(argv), at_(at), name_(argv[at]) {
        if (const std::size_t equals = name_.find('='); name_.starts_with("--") && equals != std::string_view::npos) {
            inline_value_ = name_.substr(equals + 1);
            name_ = name_.substr(0, equals);
        }
    }
    OptionWord(const OptionWord&) = delete;
    OptionWord& operator=(const OptionWord&) = delete;
    ~OptionWord() = default;

    [[nodiscard]] std::string_view name() const noexcept { return name_; }

    std::string value(std::string_view metavar) {
        if (inline_value_ ? inline_value_->empty() : at_ + 1 >= argv_.size()) {
            throw UsageError(fmt::format("{} needs a value: {} {}", name_, name_, metavar));
        }
        return std::string(inline_value_ ? *inline_value_ : argv_[++at_]);
    }

    void flag() const {
        if (inline_value_) {
            throw UsageError(fmt::format("{} takes no value", name_));
        }
    }

  private:
    const std::vector<std::string_view>& argv_;
    std::size_t& at_;
    std::string_view name_;
    std::optional<std::string_view> inline_value_;
};

bool is_built_in_endpoint(std::string_view name) {
    return name == kSessionEndpoint || std::ranges::find(kServices, name, &Service::name) != std::end(kServices);
}

Endpoint named_endpoint(std::string_view pair, const std::vector<Endpoint>& taken) {
    const std::size_t equals = pair.find('=');
    const std::string_view name = pair.substr(0, equals);
    const std::string_view url = equals == std::string_view::npos ? std::string_view() : pair.substr(equals + 1);
    const bool well_named = equals != std::string_view::npos && !name.empty() && name.size() <= 40 &&
                            std::islower(static_cast<unsigned char>(name[0])) != 0 &&
                            std::ranges::all_of(name, [](unsigned char c) {
                                return std::islower(c) != 0 || std::isdigit(c) != 0 || c == '_' || c == '-';
                            });
    if (!well_named) {
        throw UsageError(
            fmt::format("--endpoint {}: it takes NAME=URL, and a name is up to 40 lower-case letters, digits, _ and -, "
                        "starting with a letter",
                        pair));
    }
    if (!url.starts_with("https://") && !url.starts_with("http://")) {
        throw UsageError(fmt::format("--endpoint {}: the URL starts with https:// or http://", pair));
    }
    if (is_built_in_endpoint(name) || std::ranges::find(taken, name, &Endpoint::name) != taken.end()) {
        throw UsageError(fmt::format("--endpoint {}: there is an endpoint named {} already", pair, name));
    }
    std::string key_env(name);
    std::ranges::transform(key_env, key_env.begin(),
                           [](unsigned char c) { return c == '-' ? '_' : static_cast<char>(std::toupper(c)); });
    return {
        .name = std::string(name),
        .url = std::string(url),
        .auth = Auth::Bearer,
        .key = "",
        .key_env = key_env + "_API_KEY",
    };
}

void check_combinations(const Options& options) {
    if (options.resume && options.mode != Mode::Agent) {
        throw UsageError("--resume goes on with the agent's conversation: it goes with neither --run nor --init");
    }
    if (options.full && options.mode != Mode::Init) {
        throw UsageError("--full goes with --init");
    }
    if (options.mode == Mode::Init && !options.args.empty()) {
        throw UsageError("--init takes no task");
    }
    if (options.workflow && !options.workflow->empty() && options.mode != Mode::Agent) {
        throw UsageError("--workflow leads the agent on a task: it goes with neither --run nor --init");
    }
    if (options.built_in_loop && options.mode != Mode::Agent) {
        throw UsageError("--built-in-loop picks the agent's loop: it goes with neither --run nor --init");
    }
}

bool looks_secret(std::string name) {
    std::transform(name.begin(), name.end(), name.begin(),
                   [](unsigned char c) { return static_cast<char>(std::toupper(c)); });
    for (const std::string_view mark : {"KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIALS"}) {
        if (name.ends_with(mark)) {
            return true;
        }
    }
    return name.ends_with("_PAT") || name.ends_with("_PWD");
}

using Secrets = std::map<std::string, std::string, std::less<>>;

Secrets take_secrets(const std::vector<std::string>& key_envs, const std::vector<std::string>& keep) {
    Secrets secrets;
    std::vector<std::pair<std::string, char*>> doomed;
    // NOLINTNEXTLINE(cppcoreguidelines-pro-bounds-pointer-arithmetic)
    for (char* const* entry = environ; *entry != nullptr; ++entry) {
        const std::string_view text(*entry);
        const std::size_t equals = text.find('=');
        if (equals == std::string_view::npos) {
            continue;
        }
        const std::string name(text.substr(0, equals));
        const bool is_key = std::ranges::find(key_envs, name) != key_envs.end();
        if (is_key) {
            secrets[name] = text.substr(equals + 1);
        }
        const bool kept = std::ranges::find(keep, name) != keep.end();
        if (is_key || (looks_secret(name) && !kept)) {
            doomed.emplace_back(name, *entry);
        }
    }
    for (const auto& [name, entry] : doomed) {
        unsetenv(name.c_str());  // NOLINT(concurrency-mt-unsafe)
        explicit_bzero(entry, std::strlen(entry));
    }
    return secrets;
}

void check_effort(std::string_view effort, std::string_view provider = {}) {
    if (std::ranges::find(kEfforts, effort) != std::end(kEfforts)) {
        return;
    }
    if (provider.empty() || provider == "deepseek") {
        if (effort == "minimal" || effort == "max" || effort == "ultra") {
            return;
        }
        throw UsageError(fmt::format("--effort {}: the efforts are low, medium, high and xhigh, plus minimal, max "
                                     "and ultra for DeepSeek", effort));
    }
    throw UsageError(fmt::format("--effort {}: the efforts are low, medium, high and xhigh for {}", effort, provider));
}

std::vector<std::string> key_envs(const std::vector<Endpoint>& added) {
    std::vector<std::string> names{kGeminiKey, kVertexToken, kDeepSeekKey};
    for (const Endpoint& endpoint : added) {
        names.emplace_back(endpoint.key_env);
    }
    for (const Service& service : kServices) {
        names.emplace_back(service.key_env);
    }
    return names;
}

std::vector<Endpoint> resolve_endpoints(const Options& options, const Secrets& secrets, const Provider& provider) {
    const auto key = [&](std::string_view name) {
        const auto found = secrets.find(name);
        return found != secrets.end() ? found->second : std::string();
    };
    Endpoint session = provider.session;
    session.key = key(session.key_env);
    if (provider.key_optional) {
        session.key_env.clear();
    } else if (options.mode == Mode::Agent && session.key.empty()) {
        throw UsageError(fmt::format("the selected provider needs {}", session.key_env));
    }
    std::vector<Endpoint> list;
    list.push_back(std::move(session));
    for (const Service& service : kServices) {
        if (service.requires_key && key(service.key_env).empty()) {
            continue;
        }
        list.push_back({
            .name = service.name,
            .url = env_or(service.url_env, service.url),
            .auth = service.auth,
            .key = key(service.key_env),
            .key_env = service.key_env,
        });
    }
    for (Endpoint endpoint : options.endpoints) {
        endpoint.key = key(endpoint.key_env);
        list.push_back(std::move(endpoint));
    }
    return list;
}

std::string ca_bundle() {
    for (const char* name : {"SSL_CERT_FILE", "CURL_CA_BUNDLE"}) {
        if (std::string path = env_or(name, ""); !path.empty() && access(path.c_str(), R_OK) == 0) {
            return path;
        }
    }
    return {};
}

std::string canonical_grant(std::string_view flag, std::string_view path) {
    std::error_code ec;
    const fs::path resolved = fs::canonical(path, ec);
    if (ec) {
        throw UsageError(fmt::format("{} {}: {}", flag, path, ec.message()));
    }
    return resolved.string();
}

std::vector<std::string> trusted_saved_grants(std::string_view flag, const std::vector<std::string>& paths,
                                              const std::vector<fs::path>& writable) {
    std::vector<std::string> resolved;
    resolved.reserve(paths.size());
    for (const std::string& path : paths) {
        const std::optional<fs::path> trusted = path.starts_with('/') ? resolve_trusted(path, writable) : std::nullopt;
        if (!trusted) {
            throw UsageError(fmt::format(
                "saved {} {:?} must be an absolute path that does not traverse a writable directory", flag, path));
        }
        resolved.push_back(trusted->string());
    }
    return resolved;
}

Options parse_config_args(const std::vector<std::string_view>& argv) {
    Options options;
    options.mode = Mode::Config;
    ConfigAction& action = options.config;
    std::vector<Endpoint> seen_endpoints;
    for (std::size_t i = 1; i < argv.size(); ++i) {
        const std::string_view word = argv[i];
        if (word.size() < 2 || !word.starts_with('-')) {
            throw UsageError(fmt::format("hx config takes options, not {:?}", word));
        }
        OptionWord option(argv, i);
        const std::string_view arg = option.name();
        if (arg == "-h" || arg == "--help") {
            action.help = true;
            return options;
        }
        if (arg == "-g" || arg == "--global") {
            option.flag();
            if (action.scope == ConfigScope::Local) {
                throw UsageError("choose either -g/--global or -l/--local, not both");
            }
            action.scope = ConfigScope::Global;
        } else if (arg == "-l" || arg == "--local") {
            option.flag();
            if (action.scope == ConfigScope::Global) {
                throw UsageError("choose either -g/--global or -l/--local, not both");
            }
            action.scope = ConfigScope::Local;
        } else if (arg == "--reset") {
            option.flag();
            action.reset = true;
        } else if (arg == "--unset") {
            action.unset.push_back(canonical_config_key(option.value("KEY")));
        } else if (arg == "--model") {
            action.set.model = option.value("NAME");
        } else if (arg == "--effort") {
            std::string level = option.value("LEVEL");
            check_effort(level);
            action.set.effort = std::move(level);
        } else if (arg == "-y" || arg == "--no-sandbox") {
            option.flag();
            action.set.no_sandbox = true;
        } else if (arg == "--sandbox") {
            option.flag();
            action.set.no_sandbox = false;
        } else if (arg == "-q" || arg == "--quiet") {
            option.flag();
            action.set.quiet = true;
        } else if (arg == "--no-quiet") {
            option.flag();
            action.set.quiet = false;
        } else if (arg == "--no-input") {
            option.flag();
            action.set.no_input = true;
        } else if (arg == "--input") {
            option.flag();
            action.set.no_input = false;
        } else if (arg == "--workflow") {
            action.set.workflow = option.value("NAME");
        } else if (arg == "--no-workflow") {
            option.flag();
            action.set.workflow = "";
        } else if (arg == "--built-in-loop") {
            option.flag();
            action.set.built_in_loop = true;
        } else if (arg == "--no-built-in-loop") {
            option.flag();
            action.set.built_in_loop = false;
        } else if (arg == "--unix-sockets") {
            option.flag();
            action.set.unix_sockets = true;
        } else if (arg == "--no-unix-sockets") {
            option.flag();
            action.set.unix_sockets = false;
        } else if (arg == "--ro") {
            if (!action.set.read_paths) {
                action.set.read_paths.emplace();
            }
            action.set.read_paths->push_back(canonical_grant("--ro", option.value("PATH")));
        } else if (arg == "--rw") {
            if (!action.set.write_paths) {
                action.set.write_paths.emplace();
            }
            action.set.write_paths->push_back(canonical_grant("--rw", option.value("PATH")));
        } else if (arg == "--keep-env") {
            if (!action.set.keep_env) {
                action.set.keep_env.emplace();
            }
            action.set.keep_env->push_back(option.value("NAME"));
        } else if (arg == "--endpoint") {
            std::string pair = option.value("NAME=URL");
            seen_endpoints.push_back(named_endpoint(pair, seen_endpoints));
            if (!action.set.endpoints) {
                action.set.endpoints.emplace();
            }
            action.set.endpoints->push_back(std::move(pair));
        } else if (arg == "--run" || arg == "--init" || arg == "--full" || arg == "--resume" || arg == "--version") {
            throw UsageError(fmt::format("{} cannot be saved in config", arg));
        } else {
            throw unknown_config_option(arg);
        }
    }
    const bool mutating = !is_empty(action.set) || !action.unset.empty() || action.reset;
    if (mutating && action.scope == ConfigScope::All) {
        throw UsageError("hx config needs -g/--global or -l/--local to change settings");
    }
    return options;
}

void merge_unique(std::vector<std::string>& dest, const std::vector<std::string>& src) {
    for (const std::string& item : src) {
        if (std::ranges::find(dest, item) == dest.end()) {
            dest.push_back(item);
        }
    }
}

void merge_endpoints(std::vector<Endpoint>& dest, const std::vector<Endpoint>& src) {
    for (const Endpoint& endpoint : src) {
        if (const auto found = std::ranges::find(dest, endpoint.name, &Endpoint::name); found != dest.end()) {
            *found = endpoint;
        } else {
            dest.push_back(endpoint);
        }
    }
}

void merge_endpoint_pairs(std::vector<Endpoint>& dest, const std::vector<std::string>& pairs) {
    std::vector<Endpoint> layer;
    layer.reserve(pairs.size());
    for (const std::string& pair : pairs) {
        layer.push_back(named_endpoint(pair, layer));
    }
    merge_endpoints(dest, layer);
}

}  // namespace

std::string_view usage() noexcept {
    return kUsage;
}

Options parse_args(const std::vector<std::string_view>& argv) {
    if (!argv.empty() && argv[0] == "config") {
        return parse_config_args(argv);
    }
    Options options;
    std::size_t i = 0;
    for (; i < argv.size(); ++i) {
        const std::string_view word = argv[i];
        if (word == "--") {
            ++i;
            break;
        }
        if (word.size() < 2 || !word.starts_with('-')) {
            break;
        }
        OptionWord option(argv, i);
        const std::string_view arg = option.name();
        if (arg == "--ro") {
            options.read_paths.push_back(option.value("PATH"));
        } else if (arg == "--rw") {
            options.write_paths.push_back(option.value("PATH"));
        } else if (arg == "--keep-env") {
            options.keep_env.push_back(option.value("NAME"));
        } else if (arg == "--model") {
            options.model = option.value("NAME");
            options.cli_set.model = options.model;
        } else if (arg == "--effort") {
            options.effort = option.value("LEVEL");
            options.cli_set.effort = options.effort;
        } else if (arg == "--endpoint") {
            options.endpoints.push_back(named_endpoint(option.value("NAME=URL"), options.endpoints));
        } else if (arg == "--resume") {
            options.resume = option.value("LOG");
        } else if (arg == "--workflow") {
            options.workflow = option.value("NAME");
            options.cli_set.workflow = options.workflow;
        } else if (arg == "--no-workflow") {
            option.flag();
            options.workflow = "";
            options.cli_set.workflow = "";
        } else if (arg == "--built-in-loop") {
            option.flag();
            options.built_in_loop = true;
            options.cli_set.built_in_loop = true;
        } else if (arg == "--no-built-in-loop") {
            option.flag();
            options.built_in_loop = false;
            options.cli_set.built_in_loop = false;
        } else if (arg == "--unix-sockets") {
            option.flag();
            options.unix_sockets = true;
            options.cli_set.unix_sockets = true;
        } else if (arg == "--no-unix-sockets") {
            option.flag();
            options.unix_sockets = false;
            options.cli_set.unix_sockets = false;
        } else if (arg == "-y" || arg == "--no-sandbox") {
            option.flag();
            options.sandbox = false;
            options.cli_set.no_sandbox = true;
        } else if (arg == "--sandbox") {
            option.flag();
            options.sandbox = true;
            options.cli_set.no_sandbox = false;
        } else if (arg == "-q" || arg == "--quiet") {
            option.flag();
            options.quiet = true;
            options.cli_set.quiet = true;
        } else if (arg == "--no-quiet") {
            option.flag();
            options.quiet = false;
            options.cli_set.quiet = false;
        } else if (arg == "--no-input") {
            option.flag();
            options.no_input = true;
            options.cli_set.no_input = true;
        } else if (arg == "--input") {
            option.flag();
            options.no_input = false;
            options.cli_set.no_input = false;
        } else if (arg == "-h" || arg == "--help") {
            options.mode = Mode::Help;
            return options;
        } else if (arg == "--version") {
            options.mode = Mode::Version;
            return options;
        } else if (arg == "--init") {
            option.flag();
            if (options.mode == Mode::Script) {
                throw UsageError("--run and --init do not go together");
            }
            options.mode = Mode::Init;
        } else if (arg == "--full") {
            option.flag();
            options.full = true;
        } else if (arg == "--run") {
            if (options.mode == Mode::Init) {
                throw UsageError("--run and --init do not go together");
            }
            options.mode = Mode::Script;
            options.script = option.value("FILE");
            ++i;
            break;
        } else {
            throw unknown_option(arg);
        }
    }
    options.args.assign(argv.begin() + static_cast<std::ptrdiff_t>(i), argv.end());
    check_combinations(options);
    return options;
}

void apply_config(Options& options, const ConfigStore& store, const fs::path& project) {
    if (options.mode != Mode::Agent && options.mode != Mode::Script) {
        return;
    }

    const auto pick_string = [&](const std::optional<std::string>& cli, const std::optional<std::string>& local,
                                 const std::optional<std::string>& global) -> std::optional<std::string> {
        if (cli) {
            return cli;
        }
        if (local) {
            return local;
        }
        return global;
    };
    const auto pick_bool = [&](const std::optional<bool>& cli, const std::optional<bool>& local,
                               const std::optional<bool>& global, bool fallback) -> bool {
        if (cli) {
            return *cli;
        }
        if (local) {
            return *local;
        }
        if (global) {
            return *global;
        }
        return fallback;
    };

    const ConfigLayer empty_layer;
    const ConfigLayer& local = store.local ? *store.local : empty_layer;
    const ConfigLayer& global = store.global;

    if (const std::optional<std::string> model = pick_string(options.cli_set.model, local.model, global.model)) {
        options.model = *model;
    }
    if (const std::optional<std::string> effort = pick_string(options.cli_set.effort, local.effort, global.effort)) {
        options.effort = *effort;
    }
    options.sandbox = !pick_bool(options.cli_set.no_sandbox, local.no_sandbox, global.no_sandbox, false);
    options.quiet = pick_bool(options.cli_set.quiet, local.quiet, global.quiet, false);
    options.no_input = pick_bool(options.cli_set.no_input, local.no_input, global.no_input, false);
    options.unix_sockets = pick_bool(options.cli_set.unix_sockets, local.unix_sockets, global.unix_sockets, false);
    if (options.mode == Mode::Agent) {
        options.workflow = pick_string(options.cli_set.workflow, local.workflow, global.workflow);
        options.built_in_loop =
            pick_bool(options.cli_set.built_in_loop, local.built_in_loop, global.built_in_loop, false);
    }

    const auto merge_list = [&](const std::optional<std::vector<std::string>>& global_list,
                                const std::optional<std::vector<std::string>>& local_list,
                                std::vector<std::string>& cli_list) {
        std::vector<std::string> merged;
        if (global_list) {
            merge_unique(merged, *global_list);
        }
        if (local_list) {
            merge_unique(merged, *local_list);
        }
        merge_unique(merged, cli_list);
        cli_list = std::move(merged);
    };

    std::vector<fs::path> writable{project};
    for (const std::string& path : options.write_paths) {
        std::error_code ec;
        if (fs::path whole = fs::canonical(path, ec); !ec) {
            writable.push_back(std::move(whole));
        }
    }
    std::optional<std::vector<std::string>> global_rw;
    if (global.write_paths) {
        global_rw = trusted_saved_grants("--rw", *global.write_paths, writable);
        for (const std::string& path : *global_rw) {
            writable.emplace_back(path);
        }
    }
    std::optional<std::vector<std::string>> local_rw;
    if (local.write_paths) {
        local_rw = trusted_saved_grants("--rw", *local.write_paths, writable);
        for (const std::string& path : *local_rw) {
            writable.emplace_back(path);
        }
    }
    merge_list(global_rw, local_rw, options.write_paths);

    std::optional<std::vector<std::string>> global_ro;
    if (global.read_paths) {
        global_ro = trusted_saved_grants("--ro", *global.read_paths, writable);
    }
    std::optional<std::vector<std::string>> local_ro;
    if (local.read_paths) {
        local_ro = trusted_saved_grants("--ro", *local.read_paths, writable);
    }
    merge_list(global_ro, local_ro, options.read_paths);
    merge_list(global.keep_env, local.keep_env, options.keep_env);

    std::vector<Endpoint> merged_endpoints;
    if (global.endpoints) {
        merge_endpoint_pairs(merged_endpoints, *global.endpoints);
    }
    if (local.endpoints) {
        merge_endpoint_pairs(merged_endpoints, *local.endpoints);
    }
    merge_endpoints(merged_endpoints, options.endpoints);
    options.endpoints = std::move(merged_endpoints);

    check_combinations(options);
}

int init_project(bool full) {
    if (fs::exists(kProjectLoop)) {
        throw UsageError(fmt::format("{} already exists; it is yours, so it stays", kProjectLoop));
    }
    std::error_code ec;
    fs::create_directories(".hx/ext", ec);
    if (ec) {
        throw UsageError(fmt::format(".hx/ext: {}", ec.message()));
    }
    std::ofstream out(kProjectLoop, std::ios::binary);
    out << (full ? kDefaultLoop : kLoopOverlay);
    out.close();
    if (!out) {
        throw UsageError(fmt::format("cannot write {}", kProjectLoop));
    }
    if (full) {
        fmt::print("wrote {}: a copy of the whole built-in loop, which is this project's harness now\n", kProjectLoop);
    } else {
        fmt::print("wrote {}: it starts from the built-in loop; change there what this project needs\n", kProjectLoop);
    }
    return 0;
}

HostConfig build_host_config(const Options& options) {
    const bool stdin_tty = isatty(STDIN_FILENO) != 0;
    if (options.no_input && options.mode == Mode::Agent && options.args.empty() && stdin_tty) {
        throw UsageError("no task, and --no-input forbids the prompt: give the task as arguments or on stdin");
    }

    HostConfig config;
    auto provider = resolve_provider(options);
    check_effort(options.effort, provider.name);
    const auto secrets = take_secrets(key_envs(options.endpoints), options.keep_env);
    config.endpoints = resolve_endpoints(options, secrets, provider);
    config.provider = std::move(provider.name);
    config.model = std::move(provider.model);
    config.model_explicit = options.model.has_value();
    config.effort = options.effort;
    config.args = options.args;
    config.interactive = options.mode == Mode::Agent && options.args.empty() && stdin_tty && !options.no_input;
    config.quiet = options.quiet;
    config.default_loop = kDefaultLoop;
    for (const auto& [name, source] : kExtensions) {
        const auto service = std::ranges::find(kServices, name, &Service::name);
        if (service != std::end(kServices) && service->requires_key &&
            std::ranges::find(config.endpoints, name, &Endpoint::name) == config.endpoints.end()) {
            continue;
        }
        config.extensions.emplace_back(name, source);
    }
    for (const auto& [name, text] : kSkills) {
        config.skills.emplace_back(name, text);
    }
    config.ca_bundle = ca_bundle();
    config.workflow = options.workflow.value_or("");
    for (const auto& [name, source] : kInitializers) {
        config.initializers.emplace_back(name, source);
    }
    config.resume = options.resume.value_or("");
    return config;
}

std::optional<std::string> read_script(const Options& options) {
    if (options.mode != Mode::Script) {
        return std::nullopt;
    }
    if (options.script == "-") {
        if (isatty(STDIN_FILENO) != 0) {
            throw UsageError("--run - reads the script from stdin, which is a terminal; pipe the script in");
        }
        return std::string(std::istreambuf_iterator<char>(std::cin), std::istreambuf_iterator<char>());
    }
    std::error_code ec;
    std::string script = read_file(options.script, ec);
    if (ec) {
        throw UsageError(fmt::format("cannot read {}: {}", options.script, ec.message()));
    }
    return script;
}

}  // namespace hx
