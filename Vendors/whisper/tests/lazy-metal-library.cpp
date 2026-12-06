#include "ggml.h"
#include "ggml-backend.h"
#include "ggml-metal.h"

#include <array>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <future>

int main() {
    static std::atomic<unsigned> compilations{0};
    ggml_log_set([](ggml_log_level, const char *message, void *) {
        if (std::strstr(message, "ggml_metal_library_init: using embedded metal library")) {
            ++compilations;
        }
    }, nullptr);

    const auto device = ggml_backend_dev_by_name("Metal");
    if (!device || compilations != 0) {
        std::fputs("Enumeration must find Metal without compiling its library.\n", stderr);
        return 1;
    }

    std::promise<void> start;
    const auto gate = start.get_future().share();
    std::array<std::promise<void>, 2> ready;
    std::array<std::future<ggml_backend_t>, 2> backends;
    for (std::size_t i = 0; i < backends.size(); ++i) {
        backends[i] = std::async(std::launch::async, [&, i] {
            ready[i].set_value();
            gate.wait();
            return ggml_backend_dev_init(device, nullptr);
        });
    }
    for (auto &thread : ready) {
        thread.get_future().wait();
    }
    start.set_value();
    bool bothMetal = true;
    for (auto &result : backends) {
        auto *backend = result.get();
        bothMetal = bothMetal && backend && ggml_backend_is_metal(backend);
        if (backend) {
            ggml_backend_free(backend);
        }
    }
    if (!bothMetal || compilations != 1) {
        std::fputs("Both Metal backends must share one compiled library.\n", stderr);
        return 2;
    }
    std::puts("Device enumeration compiled zero libraries. Two Metal backends compiled one.");
    return 0;
}
