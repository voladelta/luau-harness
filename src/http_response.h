#ifndef HX_HTTP_RESPONSE_H_
#define HX_HTTP_RESPONSE_H_

#include <algorithm>
#include <cstddef>
#include <string>
#include <utility>

namespace hx {

struct HttpResponse {
    static constexpr std::size_t kInitialReserveBytes = std::size_t{64} << 10;

    explicit HttpResponse(std::size_t max_bytes, std::string initial_body = {})
        : limit(max_bytes), body(std::move(initial_body)) {
        body.clear();
        const std::size_t reserve_bytes = std::min(max_bytes, kInitialReserveBytes);
        if (body.capacity() < reserve_bytes) {
            body.reserve(reserve_bytes);
        }
    }

    std::size_t limit;
    long status = 0;
    std::string body;
    bool too_large = false;

    static std::size_t receive(char* data, std::size_t size, std::size_t count,
                               void* user) noexcept {
        auto& response = *static_cast<HttpResponse*>(user);
        if (size != 0 && count > (response.limit - response.body.size()) / size) {
            response.too_large = true;
            return 0;
        }
        const std::size_t bytes = size * count;
        try {
            response.body.append(data, bytes);
        } catch (...) {
            return 0;
        }
        return bytes;
    }
};

}

#endif
