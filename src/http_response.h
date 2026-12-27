#ifndef HX_HTTP_RESPONSE_H_
#define HX_HTTP_RESPONSE_H_

#include <cstddef>
#include <string>

namespace hx {

struct HttpResponse {
    explicit HttpResponse(std::size_t max_bytes) : limit(max_bytes) {}

    std::size_t limit;
    long status = 0;
    std::string body;
    bool too_large = false;

    static std::size_t receive(char* data, std::size_t size, std::size_t count, void* user) noexcept {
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

}  // namespace hx

#endif  // HX_HTTP_RESPONSE_H_
