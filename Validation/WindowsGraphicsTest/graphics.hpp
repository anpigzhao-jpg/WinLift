#pragma once
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <cstdint>
#include <memory>
#include <stdexcept>
#include <string>

enum class Backend { dx9, dx10, dx11, dx12, vulkan };
const char *backend_name(Backend backend);

constexpr int header_band = 8;
constexpr uint32_t band_bgra = 0xff00ffff;

struct Image {
    const uint32_t *pixels;
    int width;
    int height;
};

struct Graphics {
    virtual ~Graphics() = default;
    virtual void frame(Image image, bool verify) = 0;
};

// The result covers a GPU clear, the uploaded catalogue, and its presentation.
std::unique_ptr<Graphics> make_graphics(Backend backend, HWND window, int width, int height);
std::unique_ptr<Graphics> make_vulkan(HWND window, int width, int height);
void verify_frame(Image image, const void *readback, size_t stride, bool rgba = false);

template<typename Function>
Function load_function(const wchar_t *module, const char *name) {
    HMODULE library = GetModuleHandleW(module);
    if (!library) library = LoadLibraryW(module);
    const auto address = library ? GetProcAddress(library, name) : nullptr;
    if (!address) throw std::runtime_error(std::string("Cannot load ") + name);
    return reinterpret_cast<Function>(address);
}
