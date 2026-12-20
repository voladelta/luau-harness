#include "config.h"

#include <fcntl.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstddef>
#include <filesystem>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include <fmt/format.h>
#include <yyjson.h>

#include "sandbox.h"
#include "sys.h"

namespace hx {
namespace {

namespace fs = std::filesystem;

constexpr std::string_view kConfigUsage = R"(hx config: view or save default options

usage:
  hx config                          show global and local config for the current directory
  hx config -g | --global            show global config
  hx config -l | --local             show local config for the current directory
  hx config -g [options]             save options to global config
  hx config -l [options]             save options to local config for the current directory

config options:
  -g, --global      target global config ($XDG_CONFIG_HOME/hx/config.json, default ~/.config/hx/config.json)
  -l, --local       target local config for the current project (stored in config.json outside the wall)
  --unset KEY       remove a saved key (repeatable; e.g. effort, no-sandbox, model, ro, rw)
  --reset           clear all saved keys in the chosen scope
  -h, --help        show this text

saved options (same flags as hx):
  --model NAME
  --effort LEVEL
  -y, --no-sandbox / --sandbox
  -q, --quiet / --no-quiet
  --no-input / --input
  --workflow NAME / --no-workflow
  --built-in-loop / --no-built-in-loop
  --unix-sockets / --no-unix-sockets
  --ro PATH         (repeatable)
  --rw PATH         (repeatable)
  --keep-env NAME   (repeatable)
  --endpoint NAME=URL (repeatable)

examples:
  hx config -g --effort medium -y
  hx config -l --model carbon --sandbox
  hx config -g --unset no-sandbox
  hx config -l --reset
)";

struct DocDeleter {
    void operator()(yyjson_doc* doc) const noexcept { yyjson_doc_free(doc); }
};

struct MutDocDeleter {
    void operator()(yyjson_mut_doc* doc) const noexcept { yyjson_mut_doc_free(doc); }
};

using Doc = std::unique_ptr<yyjson_doc, DocDeleter>;
using MutDoc = std::unique_ptr<yyjson_mut_doc, MutDocDeleter>;
using JsonBuf = std::unique_ptr<char, FreeDeleter>;

struct ConfigFile {
    ConfigLayer global;
    std::map<std::string, ConfigLayer, std::less<>> projects;
};

std::string expect_string(const yyjson_val* value, std::string_view key, const fs::path& path) {
    if (!yyjson_is_str(value)) {
        throw UsageError(fmt::format("{}: {:?} must be a string", path.string(), key));
    }
    return {yyjson_get_str(value), yyjson_get_len(value)};
}

bool expect_bool(const yyjson_val* value, std::string_view key, const fs::path& path) {
    if (!yyjson_is_bool(value)) {
        throw UsageError(fmt::format("{}: {:?} must be a boolean", path.string(), key));
    }
    return yyjson_get_bool(value);
}

std::vector<std::string> expect_string_list(const yyjson_val* value, std::string_view key, const fs::path& path) {
    if (!yyjson_is_arr(value)) {
        throw UsageError(fmt::format("{}: {:?} must be an array of strings", path.string(), key));
    }
    std::vector<std::string> list;
    list.reserve(yyjson_arr_size(value));
    std::size_t idx = 0;
    std::size_t max = 0;
    const yyjson_val* item = nullptr;
    yyjson_arr_foreach(value, idx, max, item) {
        if (!yyjson_is_str(item)) {
            throw UsageError(fmt::format("{}: {:?} entries must be strings", path.string(), key));
        }
        list.emplace_back(yyjson_get_str(item), yyjson_get_len(item));
    }
    return list;
}

void parse_layer_field(ConfigLayer& layer, std::string_view key, const yyjson_val* value, const fs::path& path) {
    if (key == "model") {
        layer.model = expect_string(value, key, path);
    } else if (key == "effort") {
        layer.effort = expect_string(value, key, path);
    } else if (key == "no-sandbox") {
        layer.no_sandbox = expect_bool(value, key, path);
    } else if (key == "quiet") {
        layer.quiet = expect_bool(value, key, path);
    } else if (key == "no-input") {
        layer.no_input = expect_bool(value, key, path);
    } else if (key == "workflow") {
        layer.workflow = expect_string(value, key, path);
    } else if (key == "built-in-loop") {
        layer.built_in_loop = expect_bool(value, key, path);
    } else if (key == "unix-sockets") {
        layer.unix_sockets = expect_bool(value, key, path);
    } else if (key == "ro") {
        layer.read_paths = expect_string_list(value, key, path);
    } else if (key == "rw") {
        layer.write_paths = expect_string_list(value, key, path);
    } else if (key == "keep-env") {
        layer.keep_env = expect_string_list(value, key, path);
    } else if (key == "endpoint") {
        layer.endpoints = expect_string_list(value, key, path);
    } else {
        throw UsageError(fmt::format("{}: unknown config key {:?}", path.string(), key));
    }
}

ConfigLayer parse_layer(const yyjson_val* object, const fs::path& path, std::string_view context) {
    if (!yyjson_is_obj(object)) {
        throw UsageError(fmt::format("{}: {:?} must be a JSON object", path.string(), context));
    }
    ConfigLayer layer;
    std::size_t idx = 0;
    std::size_t max = 0;
    const yyjson_val* key = nullptr;
    const yyjson_val* val = nullptr;
    yyjson_obj_foreach(object, idx, max, key, val) {
        parse_layer_field(layer, std::string_view(yyjson_get_str(key), yyjson_get_len(key)), val, path);
    }
    return layer;
}

ConfigFile read_config_file(const fs::path& path, bool ignore_denied = false) {
    std::error_code ec;
    std::string text = read_file(path, ec);
    if (ec == std::errc::no_such_file_or_directory || (ignore_denied && ec == std::errc::permission_denied)) {
        return {};
    }
    if (ec) {
        throw UsageError(fmt::format("cannot read {}: {}", path.string(), ec.message()));
    }
    yyjson_read_err err{};
    const Doc doc(yyjson_read_opts(text.data(), text.size(), 0, nullptr, &err));
    if (!doc) {
        throw UsageError(
            fmt::format("{}: invalid JSON: {}", path.string(), err.msg != nullptr ? err.msg : "parse error"));
    }
    const yyjson_val* root = yyjson_doc_get_root(doc.get());
    if (!yyjson_is_obj(root)) {
        throw UsageError(fmt::format("{}: top-level value must be a JSON object", path.string()));
    }
    ConfigFile file;
    std::size_t idx = 0;
    std::size_t max = 0;
    const yyjson_val* key = nullptr;
    const yyjson_val* val = nullptr;
    yyjson_obj_foreach(root, idx, max, key, val) {
        const std::string_view name(yyjson_get_str(key), yyjson_get_len(key));
        if (name == "projects") {
            if (!yyjson_is_obj(val)) {
                throw UsageError(fmt::format("{}: \"projects\" must be a JSON object", path.string()));
            }
            std::size_t p_idx = 0;
            std::size_t p_max = 0;
            const yyjson_val* p_key = nullptr;
            const yyjson_val* p_val = nullptr;
            yyjson_obj_foreach(val, p_idx, p_max, p_key, p_val) {
                const std::string project_key(yyjson_get_str(p_key), yyjson_get_len(p_key));
                file.projects.emplace(project_key, parse_layer(p_val, path, project_key));
            }
        } else {
            parse_layer_field(file.global, name, val, path);
        }
    }
    return file;
}

void write_string_list(yyjson_mut_doc* doc, yyjson_mut_val* object, const char* key,
                       const std::optional<std::vector<std::string>>& list) {
    if (!list) {
        return;
    }
    yyjson_mut_val* arr = yyjson_mut_arr(doc);
    for (const std::string& item : *list) {
        yyjson_mut_arr_add_strncpy(doc, arr, item.data(), item.size());
    }
    yyjson_mut_obj_add_val(doc, object, key, arr);
}

void populate_layer(yyjson_mut_doc* doc, yyjson_mut_val* object, const ConfigLayer& layer) {
    if (layer.model) {
        yyjson_mut_obj_add_strncpy(doc, object, "model", layer.model->data(), layer.model->size());
    }
    if (layer.effort) {
        yyjson_mut_obj_add_strncpy(doc, object, "effort", layer.effort->data(), layer.effort->size());
    }
    if (layer.no_sandbox) {
        yyjson_mut_obj_add_bool(doc, object, "no-sandbox", *layer.no_sandbox);
    }
    if (layer.quiet) {
        yyjson_mut_obj_add_bool(doc, object, "quiet", *layer.quiet);
    }
    if (layer.no_input) {
        yyjson_mut_obj_add_bool(doc, object, "no-input", *layer.no_input);
    }
    if (layer.workflow) {
        yyjson_mut_obj_add_strncpy(doc, object, "workflow", layer.workflow->data(), layer.workflow->size());
    }
    if (layer.built_in_loop) {
        yyjson_mut_obj_add_bool(doc, object, "built-in-loop", *layer.built_in_loop);
    }
    if (layer.unix_sockets) {
        yyjson_mut_obj_add_bool(doc, object, "unix-sockets", *layer.unix_sockets);
    }
    write_string_list(doc, object, "ro", layer.read_paths);
    write_string_list(doc, object, "rw", layer.write_paths);
    write_string_list(doc, object, "keep-env", layer.keep_env);
    write_string_list(doc, object, "endpoint", layer.endpoints);
}

void write_config_file(const fs::path& path, const ConfigFile& file) {
    const MutDoc doc(yyjson_mut_doc_new(nullptr));
    yyjson_mut_val* root = yyjson_mut_obj(doc.get());
    yyjson_mut_doc_set_root(doc.get(), root);
    populate_layer(doc.get(), root, file.global);
    if (!file.projects.empty()) {
        yyjson_mut_val* projects = yyjson_mut_obj(doc.get());
        for (const auto& [project_key, layer] : file.projects) {
            if (is_empty(layer)) {
                continue;
            }
            yyjson_mut_val* entry = yyjson_mut_obj(doc.get());
            populate_layer(doc.get(), entry, layer);
            yyjson_mut_val* key_node = yyjson_mut_strncpy(doc.get(), project_key.data(), project_key.size());
            yyjson_mut_obj_add(projects, key_node, entry);
        }
        if (yyjson_mut_obj_size(projects) > 0) {
            yyjson_mut_obj_add_val(doc.get(), root, "projects", projects);
        }
    }

    std::size_t length = 0;
    yyjson_write_err err{};
    const JsonBuf raw(yyjson_mut_write_opts(doc.get(), YYJSON_WRITE_PRETTY_TWO_SPACES, nullptr, &length, &err));
    if (!raw) {
        throw UsageError(
            fmt::format("cannot serialize {}: {}", path.string(), err.msg != nullptr ? err.msg : "write error"));
    }
    std::string data(raw.get(), length);
    data.push_back('\n');

    std::error_code ec;
    fs::create_directories(path.parent_path(), ec);
    if (ec) {
        throw UsageError(fmt::format("cannot create {}: {}", path.parent_path().string(), ec.message()));
    }

    const fs::path tmp = path.parent_path() / fmt::format(".config.{}.tmp", getpid());
    {
        const UniqueFd fd(open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600));
        if (!fd.valid() || !write_all(fd.get(), data)) {
            const std::string why = error_text();
            fs::remove(tmp, ec);
            throw UsageError(fmt::format("cannot write {}: {}", path.string(), why));
        }
    }
    fs::rename(tmp, path, ec);
    if (ec) {
        const std::string why = ec.message();
        std::error_code rm_ec;
        fs::remove(tmp, rm_ec);
        throw UsageError(fmt::format("cannot replace {}: {}", path.string(), why));
    }
}

void unset_key(ConfigLayer& layer, std::string_view key) {
    if (key == "model") {
        layer.model.reset();
    } else if (key == "effort") {
        layer.effort.reset();
    } else if (key == "no-sandbox") {
        layer.no_sandbox.reset();
    } else if (key == "quiet") {
        layer.quiet.reset();
    } else if (key == "no-input") {
        layer.no_input.reset();
    } else if (key == "workflow") {
        layer.workflow.reset();
    } else if (key == "built-in-loop") {
        layer.built_in_loop.reset();
    } else if (key == "unix-sockets") {
        layer.unix_sockets.reset();
    } else if (key == "ro") {
        layer.read_paths.reset();
    } else if (key == "rw") {
        layer.write_paths.reset();
    } else if (key == "keep-env") {
        layer.keep_env.reset();
    } else if (key == "endpoint") {
        layer.endpoints.reset();
    }
}

void merge_layer(ConfigLayer& target, const ConfigLayer& update) {
    if (update.model) {
        target.model = update.model;
    }
    if (update.effort) {
        target.effort = update.effort;
    }
    if (update.no_sandbox) {
        target.no_sandbox = update.no_sandbox;
    }
    if (update.quiet) {
        target.quiet = update.quiet;
    }
    if (update.no_input) {
        target.no_input = update.no_input;
    }
    if (update.workflow) {
        target.workflow = update.workflow;
    }
    if (update.built_in_loop) {
        target.built_in_loop = update.built_in_loop;
    }
    if (update.unix_sockets) {
        target.unix_sockets = update.unix_sockets;
    }
    if (update.read_paths) {
        target.read_paths = update.read_paths;
    }
    if (update.write_paths) {
        target.write_paths = update.write_paths;
    }
    if (update.keep_env) {
        target.keep_env = update.keep_env;
    }
    if (update.endpoints) {
        target.endpoints = update.endpoints;
    }
}

void print_layer(const ConfigLayer& layer) {
    if (is_empty(layer)) {
        fmt::print("  (none)\n");
        return;
    }
    if (layer.model) {
        fmt::print("  model = {}\n", *layer.model);
    }
    if (layer.effort) {
        fmt::print("  effort = {}\n", *layer.effort);
    }
    if (layer.no_sandbox) {
        fmt::print("  no-sandbox = {}\n", *layer.no_sandbox);
    }
    if (layer.quiet) {
        fmt::print("  quiet = {}\n", *layer.quiet);
    }
    if (layer.no_input) {
        fmt::print("  no-input = {}\n", *layer.no_input);
    }
    if (layer.workflow) {
        fmt::print("  workflow = {}\n", *layer.workflow);
    }
    if (layer.built_in_loop) {
        fmt::print("  built-in-loop = {}\n", *layer.built_in_loop);
    }
    if (layer.unix_sockets) {
        fmt::print("  unix-sockets = {}\n", *layer.unix_sockets);
    }
    if (layer.read_paths) {
        for (const std::string& p : *layer.read_paths) {
            fmt::print("  ro = {}\n", p);
        }
    }
    if (layer.write_paths) {
        for (const std::string& p : *layer.write_paths) {
            fmt::print("  rw = {}\n", p);
        }
    }
    if (layer.keep_env) {
        for (const std::string& name : *layer.keep_env) {
            fmt::print("  keep-env = {}\n", name);
        }
    }
    if (layer.endpoints) {
        for (const std::string& ep : *layer.endpoints) {
            fmt::print("  endpoint = {}\n", ep);
        }
    }
}

}  // namespace

bool is_empty(const ConfigLayer& layer) noexcept {
    return !layer.model && !layer.effort && !layer.no_sandbox && !layer.quiet && !layer.no_input && !layer.workflow &&
           !layer.built_in_loop && !layer.unix_sockets && !layer.read_paths && !layer.write_paths && !layer.keep_env &&
           !layer.endpoints;
}

std::string_view config_usage() noexcept {
    return kConfigUsage;
}

std::optional<fs::path> config_file_path() {
    std::string dir = env_or("XDG_CONFIG_HOME");
    if (!dir.starts_with('/')) {
        const std::string home = env_or("HOME");
        if (!home.starts_with('/')) {
            return std::nullopt;
        }
        dir = home + "/.config";
    }
    return fs::path(dir) / "hx" / "config.json";
}

ConfigStore load_config(const fs::path& project, const std::vector<std::string>& cli_write_paths) {
    ConfigStore store;
    store.path = config_file_path();
    if (!store.path) {
        return store;
    }
    std::vector<fs::path> writable{project};
    for (const std::string& path : cli_write_paths) {
        std::error_code ec;
        if (fs::path whole = fs::canonical(path, ec); !ec) {
            writable.push_back(std::move(whole));
        }
    }
    const std::optional<fs::path> trusted = resolve_trusted(*store.path, writable);
    if (!trusted || std::ranges::any_of(writable, [&](const fs::path& root) { return beneath(*trusted, root); })) {
        store.path.reset();
        return store;
    }
    ConfigFile file = read_config_file(*trusted, true);
    store.global = std::move(file.global);
    if (const auto found = file.projects.find(project.string()); found != file.projects.end()) {
        store.local = std::move(found->second);
    }
    return store;
}

std::string canonical_config_key(std::string_view key) {
    if (key == "-y") {
        return "no-sandbox";
    }
    if (key == "-q") {
        return "quiet";
    }
    if (key.starts_with("--")) {
        key.remove_prefix(2);
    }
    if (key == "sandbox") {
        return "no-sandbox";
    }
    if (key == "input") {
        return "no-input";
    }
    for (const std::string_view valid : {
             "model",
             "effort",
             "no-sandbox",
             "quiet",
             "no-input",
             "workflow",
             "built-in-loop",
             "unix-sockets",
             "ro",
             "rw",
             "keep-env",
             "endpoint",
         }) {
        if (key == valid) {
            return std::string(valid);
        }
    }
    throw UsageError(
        fmt::format("--unset {}: unknown config key (valid keys: model, effort, no-sandbox, quiet, no-input, workflow, "
                    "built-in-loop, unix-sockets, ro, rw, keep-env, endpoint)",
                    key));
}

int run_config(const ConfigAction& action, const std::optional<fs::path>& project) {
    if (action.help) {
        fmt::print("{}", kConfigUsage);
        return 0;
    }

    const std::optional<fs::path> path = config_file_path();
    const bool mutating = !is_empty(action.set) || !action.unset.empty() || action.reset;
    if (mutating && !path) {
        throw UsageError("cannot find config directory: set HOME or XDG_CONFIG_HOME");
    }
    if (mutating && project && (action.scope == ConfigScope::Local || (*project != "/" && !holds_home(*project)))) {
        const std::vector<fs::path> writable{*project};
        const std::optional<fs::path> trusted = resolve_trusted(*path, writable);
        if (!trusted || beneath(*trusted, *project)) {
            throw UsageError("refusing to write config inside the project directory: the model could rewrite it");
        }
    }

    ConfigFile file = path ? read_config_file(*path) : ConfigFile{};
    if (!mutating) {
        const std::string path_label = path ? path->string() : "none";
        if (action.scope == ConfigScope::Global || action.scope == ConfigScope::All) {
            fmt::print("global ({}):\n", path_label);
            print_layer(file.global);
        }
        if (action.scope == ConfigScope::Local || action.scope == ConfigScope::All) {
            const std::string proj = project ? project->string() : "";
            fmt::print("local ({}):\n", proj);
            const auto found = file.projects.find(proj);
            if (found != file.projects.end()) {
                print_layer(found->second);
            } else {
                print_layer(ConfigLayer{});
            }
        }
        return 0;
    }

    if (action.scope == ConfigScope::Global) {
        if (action.reset) {
            file.global = ConfigLayer{};
        }
        for (const std::string& key : action.unset) {
            unset_key(file.global, key);
        }
        merge_layer(file.global, action.set);
        write_config_file(*path, file);
        fmt::print("saved global config ({}):\n", path->string());
        print_layer(file.global);
        return 0;
    }

    if (!project) {
        throw UsageError("cannot resolve the current directory for local config");
    }
    const std::string proj = project->string();
    ConfigLayer& local = file.projects[proj];
    if (action.reset) {
        local = ConfigLayer{};
    }
    for (const std::string& key : action.unset) {
        unset_key(local, key);
    }
    merge_layer(local, action.set);
    const ConfigLayer saved = local;
    if (is_empty(local)) {
        file.projects.erase(proj);
    }
    write_config_file(*path, file);
    fmt::print("saved local config for {} ({}):\n", proj, path->string());
    print_layer(saved);
    return 0;
}

}  // namespace hx
