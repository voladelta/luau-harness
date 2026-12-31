#include "vm.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <format>
#include <limits>
#include <memory>
#include <memory_resource>
#include <new>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include <yyjson.h>

#include "host_internal.h"
#include "lua.h"
#include "lualib.h"
#include "sys.h"

namespace hx {
namespace {

constexpr std::size_t kMaxDepth = YYJSON_READER_DEPTH_LIMIT;
static_assert(kMaxDepth > 0);
constexpr char kArrayMeta[] = "hx.json.array";
constexpr std::string_view kReplacement = "\xEF\xBF\xBD";
constexpr double kExactIntegerLimit = 9007199254740992.0;

// NOLINTNEXTLINE(cppcoreguidelines-avoid-non-const-global-variables)
constinit char null_tag = 0;

struct DocDeleter {
    void operator()(yyjson_doc* doc) const { yyjson_doc_free(doc); }
};

using Doc = std::unique_ptr<yyjson_doc, DocDeleter>;

bool is_null(lua_State* L, int idx) {
    return lua_islightuserdata(L, idx) && lua_touserdata(L, idx) == &null_tag;
}

void mark_array(lua_State* L) {
    luaL_getmetatable(L, kArrayMeta);
    lua_setmetatable(L, -2);
}

bool is_marked_array(lua_State* L, int idx, int meta_slot) {
    if (lua_getmetatable(L, idx) == 0) {
        return false;
    }
    const bool same = lua_rawequal(L, -1, meta_slot) != 0;
    lua_pop(L, 1);
    return same;
}

void push_scalar(lua_State* L, const yyjson_val* value) {
    switch (yyjson_get_type(value)) {
        case YYJSON_TYPE_NULL:
            lua_pushlightuserdata(L, &null_tag);
            break;
        case YYJSON_TYPE_BOOL:
            lua_pushboolean(L, yyjson_get_bool(value) ? 1 : 0);
            break;
        case YYJSON_TYPE_STR:
            lua_pushlstring(L, yyjson_get_str(value), yyjson_get_len(value));
            break;
        default:
            lua_pushnumber(L, yyjson_get_num(value));
            break;
    }
}

struct Frame {
    yyjson_val* next;
    std::size_t left;
    bool array;
    int index;
};

void decode_attach(lua_State* L, std::vector<Frame>& frames, bool keep_nulls) {
    if (frames.empty()) {
        return;
    }
    Frame& frame = frames.back();
    if (frame.array) {
        lua_rawseti(L, -2, frame.index++);
    } else if (!keep_nulls && is_null(L, -1)) {
        lua_pop(L, 1);
        lua_pushnil(L);
        lua_rawset(L, -3);
    } else {
        lua_rawset(L, -3);
    }
}

void decode_open_container(lua_State* L, const yyjson_val* value, int array_meta,
                           std::vector<Frame>& frames) {
    HX_ASSERT(value != nullptr);
    HX_ASSERT(yyjson_is_ctn(value));
    const bool array = yyjson_is_arr(value);
    const std::size_t count = array ? yyjson_arr_size(value) : yyjson_obj_size(value);
    const auto reserve = static_cast<int>(count);
    luaL_checkstack(L, 3, "json nesting");
    lua_createtable(L, array ? reserve : 0, array ? 0 : reserve);
    if (array) {
        lua_pushvalue(L, array_meta);
        lua_setmetatable(L, -2);
    }
    frames.push_back(
        {.next = unsafe_yyjson_get_first(value), .left = count, .array = array, .index = 1});
    HX_ASSERT(frames.size() <= kMaxDepth + 1);
}

int l_decode(lua_State* L) {
    const bool keep_nulls = lua_isboolean(L, 2) && lua_toboolean(L, 2) != 0;
    std::size_t length = 0;
    const char* text = luaL_checklstring(L, 1, &length);
    yyjson_read_err error{};
    const Doc doc(yyjson_read_opts(
        // NOLINTNEXTLINE(cppcoreguidelines-pro-type-const-cast)
        const_cast<char*>(text), length, YYJSON_READ_ALLOW_BOM | YYJSON_READ_ALLOW_INVALID_UNICODE,
        nullptr, &error));
    if (doc == nullptr) {
        const std::string message = std::format("{} (at byte {})", error.msg, error.pos + 1);
        lua_pushnil(L);
        lua_pushlstring(L, message.data(), message.size());
        return 2;
    }

    luaL_getmetatable(L, kArrayMeta);
    const int array_meta = lua_gettop(L);
    std::vector<Frame> frames;
    frames.reserve(16);
    const yyjson_val* value = yyjson_doc_get_root(doc.get());
    HX_ASSERT(value != nullptr);
    for (;;) {
        if (yyjson_is_ctn(value)) {
            decode_open_container(L, value, array_meta, frames);
        } else {
            push_scalar(L, value);
            decode_attach(L, frames, keep_nulls);
        }
        while (!frames.empty() && frames.back().left == 0) {
            frames.pop_back();
            decode_attach(L, frames, keep_nulls);
        }
        if (frames.empty()) {
            HX_ASSERT(lua_gettop(L) == array_meta + 1);
            return 1;
        }
        Frame& frame = frames.back();
        --frame.left;
        if (!frame.array) {
            lua_pushlstring(L, yyjson_get_str(frame.next), yyjson_get_len(frame.next));
            frame.next = unsafe_yyjson_get_next(frame.next);
        }
        value = frame.next;
        frame.next = unsafe_yyjson_get_next(value);
    }
}

std::size_t utf8_length(std::string_view s) {
    const auto byte = [&](std::size_t i) { return static_cast<unsigned char>(s[i]); };
    const unsigned char lead = byte(0);
    if (lead < 0x80) {
        return 1;
    }
    std::size_t length = 0;
    unsigned char low = 0x80;
    unsigned char high = 0xBF;
    if (lead >= 0xC2 && lead <= 0xDF) {
        length = 2;
    } else if (lead >= 0xE0 && lead <= 0xEF) {
        length = 3;
        if (lead == 0xE0) {
            low = 0xA0;
        }
        if (lead == 0xED) {
            high = 0x9F;
        }
    } else if (lead >= 0xF0 && lead <= 0xF4) {
        length = 4;
        if (lead == 0xF0) {
            low = 0x90;
        }
        if (lead == 0xF4) {
            high = 0x8F;
        }
    } else {
        return 0;
    }
    if (s.size() < length || byte(1) < low || byte(1) > high) {
        return 0;
    }
    for (std::size_t i = 2; i < length; ++i) {
        if (byte(i) < 0x80 || byte(i) > 0xBF) {
            return 0;
        }
    }
    return length;
}

constexpr std::array<bool, 256> kPlain = [] {
    std::array<bool, 256> plain{};
    for (std::size_t c = 0x20; c < 0x80; ++c) {
        plain.at(c) = c != '"' && c != '\\';
    }
    return plain;
}();

std::string_view escape(unsigned char c, std::array<char, 6>& buffer) {
    switch (c) {
        case '"':
            return "\\\"";
        case '\\':
            return "\\\\";
        case '\b':
            return "\\b";
        case '\f':
            return "\\f";
        case '\n':
            return "\\n";
        case '\r':
            return "\\r";
        case '\t':
            return "\\t";
        default: {
            constexpr std::string_view kHex = "0123456789ABCDEF";
            buffer = {'\\', 'u', '0', '0', kHex[c >> 4], kHex[c & 0xF]};
            return {buffer.data(), buffer.size()};
        }
    }
}

constexpr int kValues = 2;
constexpr int kArrayMetaSlot = 3;
constexpr int kMaxIndent = 16;
static_assert(kValues < kArrayMetaSlot);
static_assert(kMaxIndent > 0);

constexpr bool swar_all_plain(std::uint64_t w) noexcept {
    constexpr std::uint64_t kHigh = 0x8080808080808080ULL;
    constexpr std::uint64_t kOnes = 0x0101010101010101ULL;
    if ((w & kHigh) != 0) {
        return false;
    }
    if (((w + 0x6060606060606060ULL) & kHigh) != kHigh) {
        return false;
    }
    const std::uint64_t q = w ^ 0x2222222222222222ULL;
    if (((q - kOnes) & ~q & kHigh) != 0) {
        return false;
    }
    const std::uint64_t b = w ^ 0x5C5C5C5C5C5C5C5CULL;
    return ((b - kOnes) & ~b & kHigh) == 0;
}

class VmBuffer {
  public:
    explicit VmBuffer(lua_State* L) : alloc_(lua_getallocf(L, &user_)) {}
    VmBuffer(const VmBuffer&) = delete;
    VmBuffer& operator=(const VmBuffer&) = delete;
    ~VmBuffer() {
        if (data_ != nullptr) {
            alloc_(user_, data_, cap_, 0);
        }
    }

    void reserve(std::size_t need) {
        if (need > cap_) {
            grow(need);
        }
    }

    void push_back(char c) {
        if (size_ == cap_) {
            grow(size_ + 1);
        }
        data_[size_++] = c;
    }

    void append(const char* src, std::size_t n) {
        if (n == 0) {
            return;
        }
        if (n > cap_ - size_) {
            grow(size_ + n);
        }
        std::memcpy(data_ + size_, src, n);
        size_ += n;
    }

    void append(const char* first, const char* last) {
        append(first, static_cast<std::size_t>(last - first));
    }

    void append(std::string_view sv) { append(sv.data(), sv.size()); }

    void append(std::size_t n, char c) {
        if (n == 0) {
            return;
        }
        if (n > cap_ - size_) {
            grow(size_ + n);
        }
        std::memset(data_ + size_, static_cast<unsigned char>(c), n);
        size_ += n;
    }

    [[nodiscard]] std::size_t size() const noexcept { return size_; }
    [[nodiscard]] std::string_view view() const noexcept { return {data_, size_}; }

  private:
    void grow(std::size_t need) {
        std::size_t next = cap_ == 0 ? std::size_t{4096} : cap_;
        while (next < need) {
            if (next > std::numeric_limits<std::size_t>::max() / 2) {
                next = need;
                break;
            }
            next *= 2;
        }
        void* grown = alloc_(user_, data_, cap_, next);
        if (grown == nullptr) {
            throw std::bad_alloc();
        }
        data_ = static_cast<char*>(grown);
        cap_ = next;
    }

    void* user_ = nullptr;
    lua_Alloc alloc_;
    char* data_ = nullptr;
    std::size_t size_ = 0;
    std::size_t cap_ = 0;
};

class VmResource final : public std::pmr::memory_resource {
  public:
    explicit VmResource(lua_State* L) : alloc_(lua_getallocf(L, &user_)) {}

  private:
    void* do_allocate(std::size_t bytes, std::size_t alignment) override {
        if (alignment > alignof(std::max_align_t)) {
            throw std::bad_alloc();
        }
        void* block = alloc_(user_, nullptr, 0, bytes);
        if (block == nullptr) {
            throw std::bad_alloc();
        }
        return block;
    }

    void do_deallocate(void* block, std::size_t bytes,
                       [[maybe_unused]] std::size_t alignment) override {
        alloc_(user_, block, bytes, 0);
    }

    [[nodiscard]] bool do_is_equal(const std::pmr::memory_resource& other) const noexcept override {
        return this == &other;
    }

    void* user_ = nullptr;
    lua_Alloc alloc_;
};

class Encoder {
  public:
    Encoder(lua_State* L, std::size_t indent) : L_(L), indent_(indent) {
        HX_ASSERT(L != nullptr);
        HX_ASSERT(indent <= static_cast<std::size_t>(kMaxIndent));
        members_.reserve(16);
        frames_.reserve(16);
    }

    void encode(int root_idx) {
        const int entry_top = lua_gettop(L_);
        if (!emit_value_or_open(root_idx, false)) {
            HX_ASSERT(lua_gettop(L_) == entry_top);
            return;
        }
        while (!frames_.empty()) {
            EncodeFrame& frame = frames_.back();
            if (frame.cursor == frame.end) {
                close_frame();
                continue;
            }
            if (frame.cursor > frame.base) {
                out_.push_back(',');
            }
            newline(frames_.size());
            if (frame.is_array) {
                const auto index = static_cast<int>(frame.cursor++);
                lua_rawgeti(L_, frame.table_slot, index);
            } else {
                HX_ASSERT(members_.size() == frame.end);
                const Member member = members_[frame.cursor++];
                string(member.key);
                out_.append(indent_ > 0 ? ": " : ":");
                lua_rawgeti(L_, kValues, member.slot);
            }
            const int child_slot = lua_gettop(L_);
            if (!emit_value_or_open(child_slot, true)) {
                lua_pop(L_, 1);
            }
        }
        HX_ASSERT(members_.empty());
        HX_ASSERT(lua_gettop(L_) == entry_top);
    }

    [[nodiscard]] std::string_view text() const noexcept { return out_.view(); }

  private:
    bool emit_value_or_open(int idx, bool pop_on_finish) {
        switch (lua_type(L_, idx)) {
            case LUA_TNIL:
                out_.append("null");
                return false;
            case LUA_TBOOLEAN:
                out_.append(lua_toboolean(L_, idx) != 0 ? "true" : "false");
                return false;
            case LUA_TNUMBER:
                number(lua_tonumber(L_, idx));
                return false;
            case LUA_TSTRING: {
                std::size_t length = 0;
                const char* text = lua_tolstring(L_, idx, &length);
                string({text, length});
                return false;
            }
            case LUA_TTABLE:
                open_table_frame(idx, pop_on_finish);
                return true;
            case LUA_TLIGHTUSERDATA:
                if (is_null(L_, idx)) {
                    out_.append("null");
                    return false;
                }
                [[fallthrough]];
            default:
                luaL_error(L_, "json.encode: cannot encode a %s", luaL_typename(L_, idx));
        }
    }

    void number(double n) {
        if (!std::isfinite(n)) {
            luaL_error(L_, "json.encode: cannot encode nan or inf");
        }
        yyjson_val number{};
        if (std::floor(n) == n && std::fabs(n) < kExactIntegerLimit) {
            yyjson_set_sint(&number, static_cast<std::int64_t>(n));
        } else {
            yyjson_set_real(&number, n);
        }
        std::array<char, 40> digits{};
        char* end = yyjson_write_number(&number, digits.data());
        out_.append(digits.data(), end);
    }

    void string(std::string_view s) {
        out_.reserve(out_.size() + s.size() + 2);
        out_.push_back('"');
        std::array<char, 6> buffer{};
        const char* run = s.data();
        const char* p = run;
        const char* const end = p + s.size();
        while (true) {
            while (end - p >= 8) {
                std::uint64_t word = 0;
                std::memcpy(&word, p, sizeof(word));
                if (!swar_all_plain(word)) {
                    break;
                }
                p += 8;
            }
            while (p != end && kPlain[static_cast<unsigned char>(*p)]) {
                ++p;
            }
            if (p == end) {
                break;
            }
            const auto c = static_cast<unsigned char>(*p);
            if (c >= 0x80) {
                const std::size_t length = utf8_length({p, static_cast<std::size_t>(end - p)});
                if (length > 0) {
                    p += length;
                    continue;
                }
                out_.append(run, p);
                out_.append(kReplacement);
            } else {
                out_.append(run, p);
                out_.append(escape(c, buffer));
            }
            run = ++p;
        }
        out_.append(run, end);
        out_.push_back('"');
    }

    void open_table_frame(int idx, bool pop_on_finish) {
        if (frames_.size() >= kMaxDepth) {
            luaL_error(L_, "json.encode: nesting too deep (a table that contains itself?)");
        }
        luaL_checkstack(L_, 4, "json nesting");

        const auto length = static_cast<std::size_t>(lua_objlen(L_, idx));
        const std::size_t base = members_.size();
        std::size_t count = 0;
        std::size_t indices = 0;
        lua_pushnil(L_);
        while (lua_next(L_, idx) != 0) {
            ++count;
            if (lua_type(L_, -2) == LUA_TSTRING) {
                std::size_t key_length = 0;
                const char* key = lua_tolstring(L_, -2, &key_length);
                const auto slot = static_cast<int>(members_.size()) + 1;
                members_.push_back({.key = {key, key_length}, .slot = slot});
                lua_rawseti(L_, kValues, slot);
                continue;
            }
            if (lua_type(L_, -2) == LUA_TNUMBER) {
                const double key = lua_tonumber(L_, -2);
                if (key >= 1 && key <= static_cast<double>(length) && std::floor(key) == key) {
                    ++indices;
                }
            }
            lua_pop(L_, 1);
        }

        const bool array = indices == count && count == length;
        if (is_marked_array(L_, idx, kArrayMetaSlot) || (length > 0 && array)) {
            if (!array) {
                luaL_error(L_, "json.encode: a json.array may only have the keys 1..n");
            }
            HX_ASSERT(members_.size() == base);
            out_.push_back('[');
            frames_.push_back({
                .table_slot = idx,
                .base = 1,
                .cursor = 1,
                .end = length + 1,
                .is_array = true,
                .pop_on_finish = pop_on_finish,
            });
            return;
        }

        if (members_.size() - base != count) {
            luaL_error(
                L_,
                "json.encode: a table is neither an array (keys 1..n) nor an object (string keys)");
        }
        std::ranges::sort(std::span(members_).subspan(base), {}, &Member::key);
        out_.push_back('{');
        frames_.push_back({
            .table_slot = idx,
            .base = base,
            .cursor = base,
            .end = members_.size(),
            .is_array = false,
            .pop_on_finish = pop_on_finish,
        });
    }

    void close_frame() {
        HX_ASSERT(!frames_.empty());
        const EncodeFrame frame = frames_.back();
        frames_.pop_back();
        if (frame.end > frame.base) {
            newline(frames_.size());
        }
        if (!frame.is_array) {
            HX_ASSERT(members_.size() == frame.end);
            members_.resize(frame.base);
            out_.push_back('}');
        } else {
            out_.push_back(']');
        }
        if (frame.pop_on_finish) {
            HX_ASSERT(lua_gettop(L_) == frame.table_slot);
            lua_pop(L_, 1);
        }
    }

    void newline(std::size_t depth) {
        if (indent_ > 0) {
            out_.push_back('\n');
            out_.append(depth * indent_, ' ');
        }
    }

    struct Member {
        std::string_view key;
        int slot = 0;
    };

    struct EncodeFrame {
        int table_slot = 0;
        std::size_t base = 0;
        std::size_t cursor = 0;
        std::size_t end = 0;
        bool is_array = false;
        bool pop_on_finish = false;
    };

    lua_State* L_;
    std::size_t indent_;
    VmBuffer out_{L_};
    VmResource memory_{L_};
    std::pmr::vector<Member> members_{&memory_};
    std::pmr::vector<EncodeFrame> frames_{&memory_};
};

double indent_option(lua_State* L, int idx) {
    if (lua_isnoneornil(L, idx)) {
        return 0;
    }
    luaL_checktype(L, idx, LUA_TTABLE);
    check_options(L, idx, "json.encode", {"indent"});
    lua_getfield(L, idx, "indent");
    const double value = lua_isnil(L, -1) ? 0 : luaL_checknumber(L, -1);
    lua_pop(L, 1);
    return value;
}

int l_encode(lua_State* L) {
    luaL_checkany(L, 1);
    const double indent = indent_option(L, 2);
    if (indent < 0 || indent > kMaxIndent || std::floor(indent) != indent) {
        luaL_error(L, "json.encode: indent is a whole number of spaces from 0 to %d", kMaxIndent);
    }
    lua_settop(L, 1);
    lua_newtable(L);
    luaL_getmetatable(L, kArrayMeta);
    try {
        Encoder encoder(L, static_cast<std::size_t>(indent));
        encoder.encode(1);
        const auto text = encoder.text();
        lua_pushlstring(L, text.data(), text.size());
    } catch (const std::bad_alloc&) {
        luaL_error(L, "json.encode: not enough memory");
    }
    return 1;
}

int l_array(lua_State* L) {
    if (lua_isnoneornil(L, 1)) {
        lua_settop(L, 0);
        lua_newtable(L);
    } else {
        luaL_checktype(L, 1, LUA_TTABLE);
        lua_settop(L, 1);
    }
    mark_array(L);
    return 1;
}

}

void open_json(lua_State* L) {
    luaL_newmetatable(L, kArrayMeta);
    lua_pop(L, 1);

    static constexpr luaL_Reg kFunctions[] = {
        {.name = "encode", .func = l_encode},
        {.name = "decode", .func = l_decode},
        {.name = "array", .func = l_array},
        {.name = nullptr, .func = nullptr},
    };
    luaL_register(L, "json", kFunctions);
    lua_pushlightuserdata(L, &null_tag);
    lua_setfield(L, -2, "null");
    lua_pop(L, 1);
}

}
