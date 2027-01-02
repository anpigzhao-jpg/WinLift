#include "graphics.hpp"
#include <d3d9.h>
#include <d3d10_1.h>
#include <d3d11.h>
#include <d3d12.h>
#include <dxgi1_4.h>
#include <wrl/client.h>
#include <chrono>
#include <cstdio>
#include <cstring>

using Microsoft::WRL::ComPtr;

static constexpr float clear_color[] = {0.f, 1.f, 1.f, 1.f};
static constexpr DXGI_FORMAT surface_format = DXGI_FORMAT_B8G8R8A8_UNORM;

static void check(HRESULT result, const char *operation) {
    if (FAILED(result) || result == DXGI_STATUS_OCCLUDED) {
        char message[128];
        std::snprintf(message, sizeof message, "%s (0x%08lx)", operation, static_cast<unsigned long>(result));
        throw std::runtime_error(message);
    }
}

void verify_frame(Image image, const void *data, size_t stride, bool rgba) {
    const auto *bytes = static_cast<const unsigned char *>(data);
    for (int y = 0; y < image.height; ++y) {
        const auto *pixels = reinterpret_cast<const uint32_t *>(bytes + y * stride);
        for (int x = 0; x < image.width; ++x) {
            uint32_t expected = y < header_band ? band_bgra : image.pixels[y * image.width + x];
            if (rgba) expected = (expected & 0xff00ff00u) | ((expected & 0xff) << 16) | ((expected >> 16) & 0xff);
            if ((pixels[x] ^ expected) & 0x00ffffffu) {
                char message[128];
                std::snprintf(message, sizeof message, "GPU pixel (%d,%d) expected %06x, got %06x",
                              x, y, expected & 0xffffff, pixels[x] & 0xffffff);
                throw std::runtime_error(message);
            }
        }
    }
}

class Dx9 final : public Graphics {
    ComPtr<IDirect3DDevice9> device;
    ComPtr<IDirect3DSurface9> back, upload, readback;

public:
    Dx9(HWND window, int width, int height) {
        const auto create = load_function<decltype(&Direct3DCreate9)>(L"d3d9.dll", "Direct3DCreate9");
        ComPtr<IDirect3D9> factory;
        factory.Attach(create(D3D_SDK_VERSION));
        if (!factory) throw std::runtime_error("Direct3DCreate9 returned NULL");
        D3DPRESENT_PARAMETERS config{};
        config.Windowed = TRUE;
        config.hDeviceWindow = window;
        config.BackBufferWidth = width;
        config.BackBufferHeight = height;
        config.BackBufferFormat = D3DFMT_X8R8G8B8;
        config.BackBufferCount = 1;
        config.SwapEffect = D3DSWAPEFFECT_DISCARD;
        config.PresentationInterval = D3DPRESENT_INTERVAL_ONE;
        check(factory->CreateDevice(D3DADAPTER_DEFAULT, D3DDEVTYPE_HAL, window, D3DCREATE_HARDWARE_VERTEXPROCESSING,
                                    &config, device.GetAddressOf()), "DX9 hardware device");
        check(device->GetBackBuffer(0, 0, D3DBACKBUFFER_TYPE_MONO, back.GetAddressOf()), "DX9 back buffer");
        check(device->CreateOffscreenPlainSurface(width, height, config.BackBufferFormat, D3DPOOL_SYSTEMMEM,
                                                   upload.GetAddressOf(), nullptr), "DX9 upload surface");
        check(device->CreateOffscreenPlainSurface(width, height, config.BackBufferFormat, D3DPOOL_SYSTEMMEM,
                                                   readback.GetAddressOf(), nullptr), "DX9 readback surface");
    }

    void frame(Image image, bool verify) override {
        D3DLOCKED_RECT mapped{};
        check(upload->LockRect(&mapped, nullptr, 0), "DX9 map upload");
        for (int y = header_band; y < image.height; ++y) {
            std::memcpy(static_cast<char *>(mapped.pBits) + y * mapped.Pitch,
                        image.pixels + y * image.width, image.width * 4);
        }
        check(upload->UnlockRect(), "DX9 unmap upload");
        check(device->ColorFill(back.Get(), nullptr, band_bgra), "DX9 GPU clear");
        RECT region{0, header_band, image.width, image.height};
        POINT point{0, header_band};
        check(device->UpdateSurface(upload.Get(), &region, back.Get(), &point), "DX9 upload");
        if (verify) {
            check(device->GetRenderTargetData(back.Get(), readback.Get()), "DX9 readback");
            check(readback->LockRect(&mapped, nullptr, D3DLOCK_READONLY), "DX9 map readback");
            try { verify_frame(image, mapped.pBits, mapped.Pitch); }
            catch (...) { readback->UnlockRect(); throw; }
            readback->UnlockRect();
        }
        check(device->Present(nullptr, nullptr, nullptr, nullptr), "DX9 Present");
    }
};

static DXGI_SWAP_CHAIN_DESC legacy_swap(HWND window, int width, int height) {
    DXGI_SWAP_CHAIN_DESC desc{};
    desc.BufferDesc.Width = width;
    desc.BufferDesc.Height = height;
    desc.BufferDesc.Format = surface_format;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 1;
    desc.OutputWindow = window;
    desc.Windowed = TRUE;
    desc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
    return desc;
}

class Dx10 final : public Graphics {
    ComPtr<ID3D10Device1> device;
    ComPtr<IDXGISwapChain> swap;
    ComPtr<ID3D10Texture2D> back, readback;
    ComPtr<ID3D10RenderTargetView> target;

public:
    Dx10(HWND window, int width, int height) {
        const auto create = load_function<decltype(&D3D10CreateDeviceAndSwapChain1)>(L"d3d10_1.dll", "D3D10CreateDeviceAndSwapChain1");
        auto desc = legacy_swap(window, width, height);
        check(create(nullptr, D3D10_DRIVER_TYPE_HARDWARE, nullptr, D3D10_CREATE_DEVICE_BGRA_SUPPORT,
                     D3D10_FEATURE_LEVEL_10_0, D3D10_1_SDK_VERSION, &desc,
                     swap.GetAddressOf(), device.GetAddressOf()), "DX10 hardware device (feature level 10.0)");
        check(swap->GetBuffer(0, IID_PPV_ARGS(back.GetAddressOf())), "DX10 back buffer");
        check(device->CreateRenderTargetView(back.Get(), nullptr, target.GetAddressOf()), "DX10 render target");
        D3D10_TEXTURE2D_DESC staging{};
        back->GetDesc(&staging);
        staging.Usage = D3D10_USAGE_STAGING;
        staging.BindFlags = staging.MiscFlags = 0;
        staging.CPUAccessFlags = D3D10_CPU_ACCESS_READ;
        check(device->CreateTexture2D(&staging, nullptr, readback.GetAddressOf()), "DX10 readback texture");
    }

    void frame(Image image, bool verify) override {
        device->ClearRenderTargetView(target.Get(), clear_color);
        D3D10_BOX area{0, header_band, 0, UINT(image.width), UINT(image.height), 1};
        device->UpdateSubresource(back.Get(), 0, &area, image.pixels + header_band * image.width, image.width * 4, 0);
        if (verify) {
            device->CopyResource(readback.Get(), back.Get());
            D3D10_MAPPED_TEXTURE2D mapped{};
            check(readback->Map(0, D3D10_MAP_READ, 0, &mapped), "DX10 map readback");
            try { verify_frame(image, mapped.pData, mapped.RowPitch); }
            catch (...) { readback->Unmap(0); throw; }
            readback->Unmap(0);
        }
        check(swap->Present(verify ? 1 : 0, 0), "DX10 Present");
    }
};

class Dx11 final : public Graphics {
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    ComPtr<IDXGISwapChain> swap;
    ComPtr<ID3D11Texture2D> back, readback;
    ComPtr<ID3D11RenderTargetView> target;

public:
    Dx11(HWND window, int width, int height) {
        const auto create = load_function<decltype(&D3D11CreateDeviceAndSwapChain)>(L"d3d11.dll", "D3D11CreateDeviceAndSwapChain");
        auto desc = legacy_swap(window, width, height);
        constexpr D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
        check(create(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT, &level, 1,
                     D3D11_SDK_VERSION, &desc, swap.GetAddressOf(), device.GetAddressOf(), nullptr,
                     context.GetAddressOf()), "DX11 hardware device (feature level 11.0)");
        check(swap->GetBuffer(0, IID_PPV_ARGS(back.GetAddressOf())), "DX11 back buffer");
        check(device->CreateRenderTargetView(back.Get(), nullptr, target.GetAddressOf()), "DX11 render target");
        D3D11_TEXTURE2D_DESC staging{};
        back->GetDesc(&staging);
        staging.Usage = D3D11_USAGE_STAGING;
        staging.BindFlags = staging.MiscFlags = 0;
        staging.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        check(device->CreateTexture2D(&staging, nullptr, readback.GetAddressOf()), "DX11 readback texture");
    }

    void frame(Image image, bool verify) override {
        context->ClearRenderTargetView(target.Get(), clear_color);
        D3D11_BOX area{0, header_band, 0, UINT(image.width), UINT(image.height), 1};
        context->UpdateSubresource(back.Get(), 0, &area, image.pixels + header_band * image.width, image.width * 4, 0);
        if (verify) {
            context->CopyResource(readback.Get(), back.Get());
            D3D11_MAPPED_SUBRESOURCE mapped{};
            check(context->Map(readback.Get(), 0, D3D11_MAP_READ, 0, &mapped), "DX11 map readback");
            try { verify_frame(image, mapped.pData, mapped.RowPitch); }
            catch (...) { context->Unmap(readback.Get(), 0); throw; }
            context->Unmap(readback.Get(), 0);
        }
        check(swap->Present(verify ? 1 : 0, 0), "DX11 Present");
    }
};

class Dx12 final : public Graphics {
    const bool profile = GetEnvironmentVariableW(L"WINLIFT_TEST_DX12_TIMINGS", nullptr, 0) > 0;
    ComPtr<ID3D12Device> device;
    ComPtr<ID3D12CommandQueue> queue;
    ComPtr<IDXGISwapChain3> swap;
    ComPtr<ID3D12CommandAllocator> allocator;
    ComPtr<ID3D12GraphicsCommandList> commands;
    ComPtr<ID3D12DescriptorHeap> views;
    ComPtr<ID3D12Resource> upload, readback, back[2];
    ComPtr<ID3D12Fence> fence;
    HANDLE finished = nullptr;
    UINT64 serial = 0, buffer_size = 0;
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprint{};

    void barrier(ID3D12Resource *resource, D3D12_RESOURCE_STATES from, D3D12_RESOURCE_STATES to) {
        D3D12_RESOURCE_BARRIER operation{};
        operation.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
        operation.Transition = {resource, D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, from, to};
        commands->ResourceBarrier(1, &operation);
    }

    D3D12_CPU_DESCRIPTOR_HANDLE view(UINT index) {
        auto handle = views->GetCPUDescriptorHandleForHeapStart();
        handle.ptr += index * device->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
        return handle;
    }

    void create_buffer(D3D12_HEAP_TYPE type, D3D12_RESOURCE_STATES state, ComPtr<ID3D12Resource> &buffer) {
        D3D12_HEAP_PROPERTIES heap{};
        heap.Type = type;
        heap.CreationNodeMask = heap.VisibleNodeMask = 1;
        D3D12_RESOURCE_DESC desc{};
        desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
        desc.Width = buffer_size;
        desc.Height = desc.DepthOrArraySize = desc.MipLevels = desc.SampleDesc.Count = 1;
        desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
        check(device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &desc, state, nullptr,
                                               IID_PPV_ARGS(buffer.GetAddressOf())), "DX12 transfer buffer");
    }

public:
    void open(HWND window, int width, int height) {
        const auto create_device = load_function<decltype(&D3D12CreateDevice)>(L"d3d12.dll", "D3D12CreateDevice");
        const auto create_factory = load_function<decltype(&CreateDXGIFactory2)>(L"dxgi.dll", "CreateDXGIFactory2");
        ComPtr<IDXGIFactory4> factory;
        check(create_factory(0, IID_PPV_ARGS(factory.GetAddressOf())), "DX12 DXGI factory");
        ComPtr<IDXGIAdapter1> adapter;
        check(factory->EnumAdapters1(0, adapter.GetAddressOf()), "DX12 graphics adapter");
        DXGI_ADAPTER_DESC1 adapter_desc{};
        check(adapter->GetDesc1(&adapter_desc), "DX12 adapter description");
        if (adapter_desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) throw std::runtime_error("DX12 selected a software adapter");
        check(create_device(adapter.Get(), D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(device.GetAddressOf())), "DX12 hardware device");
        D3D12_COMMAND_QUEUE_DESC queue_desc{};
        queue_desc.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
        check(device->CreateCommandQueue(&queue_desc, IID_PPV_ARGS(queue.GetAddressOf())), "DX12 graphics queue");
        DXGI_SWAP_CHAIN_DESC1 desc{};
        desc.Width = width;
        desc.Height = height;
        desc.Format = surface_format;
        desc.SampleDesc.Count = 1;
        desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.BufferCount = 2;
        desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        ComPtr<IDXGISwapChain1> chain;
        check(factory->CreateSwapChainForHwnd(queue.Get(), window, &desc, nullptr, nullptr, chain.GetAddressOf()), "DX12 swap chain");
        check(chain.As(&swap), "DX12 swap chain interface");
        D3D12_DESCRIPTOR_HEAP_DESC heap{};
        heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        heap.NumDescriptors = 2;
        check(device->CreateDescriptorHeap(&heap, IID_PPV_ARGS(views.GetAddressOf())), "DX12 render target heap");
        for (UINT i = 0; i < 2; ++i) {
            check(swap->GetBuffer(i, IID_PPV_ARGS(back[i].GetAddressOf())), "DX12 back buffer");
            device->CreateRenderTargetView(back[i].Get(), nullptr, view(i));
        }
        auto surface = back[0]->GetDesc();
        device->GetCopyableFootprints(&surface, 0, 1, 0, &footprint, nullptr, nullptr, &buffer_size);
        create_buffer(D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ, upload);
        create_buffer(D3D12_HEAP_TYPE_READBACK, D3D12_RESOURCE_STATE_COPY_DEST, readback);
        check(device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT,
                                              IID_PPV_ARGS(allocator.GetAddressOf())), "DX12 command allocator");
        check(device->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator.Get(), nullptr,
                                         IID_PPV_ARGS(commands.GetAddressOf())), "DX12 command list");
        check(commands->Close(), "DX12 close initial list");
        check(device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(fence.GetAddressOf())), "DX12 fence");
        finished = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!finished) throw std::runtime_error("DX12 fence event");
    }

    void wait_for_upload() {
        if (!serial || fence->GetCompletedValue() >= serial) return;
        check(fence->SetEventOnCompletion(serial, finished), "DX12 fence wait");
        if (WaitForSingleObject(finished, 8000) != WAIT_OBJECT_0) throw std::runtime_error("DX12 GPU timed out");
    }

    ~Dx12() override {
        if (finished) {
            try { wait_for_upload(); } catch (...) {}
            CloseHandle(finished);
        }
    }

    void frame(Image image, bool verify) override {
        using Clock = std::chrono::steady_clock;
        const auto timestamp = [this] { return profile ? Clock::now() : Clock::time_point{}; };
        const auto start = timestamp();
        wait_for_upload(); // The previous submission owns the allocator and upload buffer.
        const auto ready = timestamp();
        const UINT index = swap->GetCurrentBackBufferIndex();
        auto *texture = back[index].Get();
        void *mapped = nullptr;
        const D3D12_RANGE no_read{};
        check(upload->Map(0, &no_read, &mapped), "DX12 map upload");
        for (int y = header_band; y < image.height; ++y) {
            std::memcpy(static_cast<char *>(mapped) + y * footprint.Footprint.RowPitch,
                        image.pixels + y * image.width, image.width * 4);
        }
        upload->Unmap(0, nullptr);
        check(allocator->Reset(), "DX12 reset allocator");
        check(commands->Reset(allocator.Get(), nullptr), "DX12 reset list");
        barrier(texture, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_RENDER_TARGET);
        commands->ClearRenderTargetView(view(index), clear_color, 0, nullptr);
        barrier(texture, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_DEST);
        D3D12_TEXTURE_COPY_LOCATION surface{};
        surface.pResource = texture;
        surface.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
        D3D12_TEXTURE_COPY_LOCATION buffer{};
        buffer.pResource = upload.Get();
        buffer.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
        buffer.PlacedFootprint = footprint;
        const D3D12_BOX region{0, header_band, 0, UINT(image.width), UINT(image.height), 1};
        commands->CopyTextureRegion(&surface, 0, header_band, 0, &buffer, &region);
        if (verify) {
            barrier(texture, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_COPY_SOURCE);
            buffer.pResource = readback.Get();
            commands->CopyTextureRegion(&buffer, 0, 0, 0, &surface, nullptr);
            barrier(texture, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_PRESENT);
        } else {
            barrier(texture, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_PRESENT);
        }
        check(commands->Close(), "DX12 close commands");
        ID3D12CommandList *lists[] = {commands.Get()};
        queue->ExecuteCommandLists(1, lists);
        check(queue->Signal(fence.Get(), ++serial), "DX12 signal fence");
        const auto submitted = timestamp();
        if (verify) {
            wait_for_upload();
            check(readback->Map(0, nullptr, &mapped), "DX12 map readback");
            try { verify_frame(image, mapped, footprint.Footprint.RowPitch); }
            catch (...) { readback->Unmap(0, &no_read); throw; }
            readback->Unmap(0, &no_read);
        }
        const auto checked = timestamp();
        check(swap->Present(verify ? 1 : 0, 0), "DX12 Present");
        if (profile) {
            const auto ms = [](auto interval) { return std::chrono::duration<double, std::milli>(interval).count(); };
            std::printf("DX12_TIMING wait_ms=%.3f submit_ms=%.3f verify_ms=%.3f present_ms=%.3f\n",
                        ms(ready - start), ms(submitted - ready), ms(checked - submitted), ms(timestamp() - checked));
        }
    }
};

const char *backend_name(Backend backend) {
    switch (backend) {
        case Backend::dx9: return "dx9";
        case Backend::dx10: return "dx10";
        case Backend::dx11: return "dx11";
        case Backend::dx12: return "dx12";
        case Backend::vulkan: return "vulkan";
    }
    return "unknown";
}

std::unique_ptr<Graphics> make_graphics(Backend backend, HWND window, int width, int height) {
    switch (backend) {
        case Backend::dx9: return std::make_unique<Dx9>(window, width, height);
        case Backend::dx10: return std::make_unique<Dx10>(window, width, height);
        case Backend::dx11: return std::make_unique<Dx11>(window, width, height);
        case Backend::dx12: {
            auto graphics = std::make_unique<Dx12>();
            graphics->open(window, width, height);
            return graphics;
        }
        case Backend::vulkan: return make_vulkan(window, width, height);
    }
    throw std::runtime_error("Unknown graphics API");
}
