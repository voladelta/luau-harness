#include "config.h"

#include <fcntl.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstddef>
#include <filesystem>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <print>
#include <ranges>
#include <string>
#include <string_view>
#include <system_error>
#include <tuple>
#include <utility>
#include <vector>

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
  --priority normal|fast (ChatGPT plan only)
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

template <typename T>
struct Field {
    const char* name;
    std::optional<T> ConfigLayer::* member;
};

constexpr std::tuple kConfigFields{
    Field<std::string>{"model", &ConfigLayer::model},
    Field<std::string>{"effort", &ConfigLayer::effort},
    Field<std::string>{"priority", &ConfigLayer::priority},
    Field<bool>{"no-sandbox", &ConfigLayer::no_sandbox},
    Field<bool>{"quiet", &ConfigLayer::quiet},
    Field<bool>{"no-input", &ConfigLayer::no_input},
    Field<std::string>{"workflow", &ConfigLayer::workflow},
    Field<bool>{"built-in-loop", &ConfigLayer::built_in_loop},
    Field<bool>{"unix-sockets", &ConfigLayer::unix_sockets},
    Field<std::vector<std::string>>{"ro", &ConfigLayer::read_paths},
    Field<std::vector<std::string>>{"rw", &ConfigLayer::write_paths},
    Field<std::vector<std::string>>{"keep-env", &ConfigLayer::keep_env},
    Field<std::vector<std::string>>{"endpoint", &ConfigLayer::endpoints},
};

template <typename Fn>
constexpr void for_each_field(Fn&& fn) {
    std::apply([&](const auto&... field) { (fn(field), ...); }, kConfigFields);
}

void read_field(std::optional<std::string>& dest, const yyjson_val* value, std::string_view key,
                const fs::path& path) {
    if (!yyjson_is_str(value)) {
        throw UsageError(std::format("{}: {:?} must be a string", path.string(), key));
    }
    dest.emplace(yyjson_get_str(value), yyjson_get_len(value));
}

void read_field(std::optional<bool>& dest, const yyjson_val* value, std::string_view key,
                const fs::path& path) {
    if (!yyjson_is_bool(value)) {
        throw UsageError(std::format("{}: {:?} must be a boolean", path.string(), key));
    }
    dest = yyjson_get_bool(value);
}

void read_field(std::optional<std::vector<std::string>>& dest, const yyjson_val* value,
                std::string_view key, const fs::path& path) {
    if (!yyjson_is_arr(value)) {
        throw UsageError(std::format("{}: {:?} must be an array of strings", path.string(), key));
    }
    std::vector<std::string> list;
    list.reserve(yyjson_arr_size(value));
    std::size_t idx = 0;
    std::size_t max = 0;
    const yyjson_val* item = nullptr;
    yyjson_arr_foreach(value, idx, max, item) {
        if (!yyjson_is_str(item)) {
            throw UsageError(std::format("{}: {:?} entries must be strings", path.string(), key));
        }
        list.emplace_back(yyjson_get_str(item), yyjson_get_len(item));
    }
    dest = std::move(list);
}

void parse_layer_field(ConfigLayer& layer, std::string_view key, const yyjson_val* value,
                       const fs::path& path) {
    bool matched = false;
    for_each_field([&](const auto& field) {
        if (key == field.name) {
            read_field(layer.*field.member, value, key, path);
            matched = true;
        }
    });
    if (!matched) {
        throw UsageError(std::format("{}: unknown config key {:?}", path.string(), key));
    }
}

ConfigLayer parse_layer(const yyjson_val* object, const fs::path& path, std::string_view context) {
    if (!yyjson_is_obj(object)) {
        throw UsageError(std::format("{}: {:?} must be a JSON object", path.string(), context));
    }
    ConfigLayer layer;
    std::size_t idx = 0;
    std::size_t max = 0;
    const yyjson_val* key = nullptr;
    const yyjson_val* val = nullptr;
    yyjson_obj_foreach(object, idx, max, key, val) {
        parse_layer_field(layer, std::string_view(yyjson_get_str(key), yyjson_get_len(key)), val,
                          path);
    }
    return layer;
}

ConfigFile read_config_file(const fs::path& path, bool ignore_denied = false) {
    auto text = read_file(path);
    if (!text) {
        const auto ec = text.error();
        if (ec == std::errc::no_such_file_or_directory ||
            (ignore_denied && ec == std::errc::permission_denied)) {
            return {};
        }
        throw UsageError(std::format("cannot read {}: {}", path.string(), ec.message()));
    }
    yyjson_read_err err{};
    const Doc doc(yyjson_read_opts(text->data(), text->size(), 0, nullptr, &err));
    if (!doc) {
        throw UsageError(std::format("{}: invalid JSON: {}", path.string(),
                                     err.msg != nullptr ? err.msg : "parse error"));
    }
    const yyjson_val* root = yyjson_doc_get_root(doc.get());
    if (!yyjson_is_obj(root)) {
        throw UsageError(std::format("{}: top-level value must be a JSON object", path.string()));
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
                throw UsageError(
                    std::format("{}: \"projects\" must be a JSON object", path.string()));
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

void write_field(yyjson_mut_doc* doc, yyjson_mut_val* object, const char* key,
                 const std::optional<std::string>& value) {
    if (value) {
        yyjson_mut_obj_add_strncpy(doc, object, key, value->data(), value->size());
    }
}

void write_field(yyjson_mut_doc* doc, yyjson_mut_val* object, const char* key,
                 const std::optional<bool>& value) {
    if (value) {
        yyjson_mut_obj_add_bool(doc, object, key, *value);
    }
}

void write_field(yyjson_mut_doc* doc, yyjson_mut_val* object, const char* key,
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
    for_each_field(
        [&](const auto& field) { write_field(doc, object, field.name, layer.*field.member); });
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
            yyjson_mut_val* key_node =
                yyjson_mut_strncpy(doc.get(), project_key.data(), project_key.size());
            yyjson_mut_obj_add(projects, key_node, entry);
        }
        if (yyjson_mut_obj_size(projects) > 0) {
            yyjson_mut_obj_add_val(doc.get(), root, "projects", projects);
        }
    }

    std::size_t length = 0;
    yyjson_write_err err{};
    const JsonBuf raw(
        yyjson_mut_write_opts(doc.get(), YYJSON_WRITE_PRETTY_TWO_SPACES, nullptr, &length, &err));
    if (!raw) {
        throw UsageError(std::format("cannot serialize {}: {}", path.string(),
                                     err.msg != nullptr ? err.msg : "write error"));
    }
    std::string data(raw.get(), length);
    data.push_back('\n');

    std::error_code ec;
    fs::create_directories(path.parent_path(), ec);
    if (ec) {
        throw UsageError(
            std::format("cannot create {}: {}", path.parent_path().string(), ec.message()));
    }

    const fs::path tmp = path.parent_path() / std::format(".config.{}.tmp", getpid());
    {
        const UniqueFd fd(open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600));
        if (!fd.valid() || !write_all(fd.get(), data)) {
            const std::string why = error_text();
            fs::remove(tmp, ec);
            throw UsageError(std::format("cannot write {}: {}", path.string(), why));
        }
    }
    fs::rename(tmp, path, ec);
    if (ec) {
        const std::string why = ec.message();
        std::error_code rm_ec;
        fs::remove(tmp, rm_ec);
        throw UsageError(std::format("cannot replace {}: {}", path.string(), why));
    }
}

void unset_key(ConfigLayer& layer, std::string_view key) {
    for_each_field([&](const auto& field) {
        if (key == field.name) {
            (layer.*field.member).reset();
        }
    });
}

void merge_layer(ConfigLayer& target, const ConfigLayer& update) {
    for_each_field([&](const auto& field) {
        if (update.*field.member) {
            target.*field.member = update.*field.member;
        }
    });
}

void apply_action(ConfigLayer& target, const ConfigAction& action) {
    if (action.reset) {
        target = ConfigLayer{};
    }
    for (const std::string& key : action.unset) {
        unset_key(target, key);
    }
    merge_layer(target, action.set);
}

template <typename T>
void print_field(const char* name, const std::optional<T>& value) {
    if (value) {
        std::println("  {} = {}", name, *value);
    }
}

void print_field(const char* name, const std::optional<std::vector<std::string>>& list) {
    if (!list) {
        return;
    }
    for (const std::string& item : *list) {
        std::println("  {} = {}", name, item);
    }
}

void print_layer(const ConfigLayer& layer) {
    if (is_empty(layer)) {
        std::println("  (none)");
        return;
    }
    for_each_field([&](const auto& field) { print_field(field.name, layer.*field.member); });
}

}

bool is_empty(const ConfigLayer& layer) noexcept {
    return std::apply([&](const auto&... field) { return (!(layer.*field.member) && ...); },
                      kConfigFields);
}

std::string_view config_usage() noexcept {
    return kConfigUsage;
}

std::optional<fs::path> config_file_path() {
    if (const std::optional<fs::path> dir = xdg_dir("XDG_CONFIG_HOME", ".config")) {
        return *dir / "hx" / "config.json";
    }
    return std::nullopt;
}

ConfigStore load_config(const fs::path& project, const std::vector<std::string>& cli_write_paths) {
    ConfigStore store;
    store.path = config_file_path();
    if (!store.path) {
        return store;
    }
    const std::vector<fs::path> writable = writable_roots(project, cli_write_paths);
    const std::optional<fs::path> trusted = resolve_trusted(*store.path, writable);
    if (!trusted || std::ranges::any_of(
                        writable, [&](const fs::path& root) { return beneath(*trusted, root); })) {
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
    bool valid = false;
    std::string known;
    for_each_field([&](const auto& field) {
        if (key == field.name) {
            valid = true;
        }
        if (!known.empty()) {
            known += ", ";
        }
        known += field.name;
    });
    if (valid) {
        return std::string(key);
    }
    throw UsageError(std::format("--unset {}: unknown config key (valid keys: {})", key, known));
}

int run_config(const ConfigAction& action, const std::optional<fs::path>& project) {
    if (action.help) {
        std::print("{}", kConfigUsage);
        return 0;
    }

    const std::optional<fs::path> path = config_file_path();
    const bool mutating = !is_empty(action.set) || !action.unset.empty() || action.reset;
    if (mutating && !path) {
        throw UsageError("cannot find config directory: set HOME or XDG_CONFIG_HOME");
    }
    if (mutating && project &&
        (action.scope == ConfigScope::Local || (*project != "/" && !holds_home(*project)))) {
        const std::vector<fs::path> writable{*project};
        const std::optional<fs::path> trusted = resolve_trusted(*path, writable);
        if (!trusted || beneath(*trusted, *project)) {
            throw UsageError(
                "refusing to write config inside the project directory: the model could rewrite "
                "it");
        }
    }

    ConfigFile file = path ? read_config_file(*path) : ConfigFile{};
    if (!mutating) {
        const std::string path_label = path ? path->string() : "none";
        if (action.scope == ConfigScope::Global || action.scope == ConfigScope::All) {
            std::println("global ({}):", path_label);
            print_layer(file.global);
        }
        if (action.scope == ConfigScope::Local || action.scope == ConfigScope::All) {
            const std::string proj = project ? project->string() : "";
            std::println("local ({}):", proj);
            const auto found = file.projects.find(proj);
            print_layer(found != file.projects.end() ? found->second : ConfigLayer{});
        }
        return 0;
    }

    if (action.scope == ConfigScope::Global) {
        apply_action(file.global, action);
        write_config_file(*path, file);
        std::println("saved global config ({}):", path->string());
        print_layer(file.global);
        return 0;
    }

    if (!project) {
        throw UsageError("cannot resolve the current directory for local config");
    }
    const std::string proj = project->string();
    ConfigLayer& local = file.projects[proj];
    apply_action(local, action);
    const ConfigLayer saved = local;
    if (is_empty(local)) {
        file.projects.erase(proj);
    }
    write_config_file(*path, file);
    std::println("saved local config for {} ({}):", proj, path->string());
    print_layer(saved);
    return 0;
}

}
