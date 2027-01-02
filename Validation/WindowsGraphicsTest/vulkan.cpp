#include "graphics.hpp"
#define VK_USE_PLATFORM_WIN32_KHR
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <vector>

static void check_vk(VkResult result, const char *operation) {
    if (result != VK_SUCCESS && result != VK_SUBOPTIMAL_KHR) {
        throw std::runtime_error(std::string(operation) + " (VkResult " + std::to_string(result) + ")");
    }
}

class Vulkan final : public Graphics {
    PFN_vkGetInstanceProcAddr get_instance = nullptr;
    PFN_vkGetDeviceProcAddr get_device = nullptr;
    VkInstance instance = VK_NULL_HANDLE;
    VkSurfaceKHR surface = VK_NULL_HANDLE;
    VkPhysicalDevice physical = VK_NULL_HANDLE;
    VkDevice device = VK_NULL_HANDLE;
    VkQueue queue = VK_NULL_HANDLE;
    VkSwapchainKHR swap = VK_NULL_HANDLE;
    VkCommandPool pool = VK_NULL_HANDLE;
    VkCommandBuffer commands = VK_NULL_HANDLE;
    VkSemaphore acquired = VK_NULL_HANDLE;
    std::vector<VkSemaphore> rendered; // One per image, reused only after reacquiring that image.
    bool in_flight = false;
    VkFence fence = VK_NULL_HANDLE;
    std::vector<VkImage> images;
    VkExtent2D extent{};
    bool rgba = false;

    struct Buffer {
        VkBuffer handle = VK_NULL_HANDLE;
        VkDeviceMemory memory = VK_NULL_HANDLE;
        void *mapped = nullptr;
    } upload, readback;

    template<typename Function> Function instance_fn(const char *name) const {
        auto symbol = get_instance(instance, name);
        if (!symbol) throw std::runtime_error(std::string("Vulkan function missing: ") + name);
        return reinterpret_cast<Function>(symbol);
    }

    template<typename Function> Function device_fn(const char *name) const {
        auto symbol = get_device(device, name);
        if (!symbol) throw std::runtime_error(std::string("Vulkan function missing: ") + name);
        return reinterpret_cast<Function>(symbol);
    }

#define INSTANCE(name) instance_fn<PFN_##name>(#name)
#define DEVICE(name) device_fn<PFN_##name>(#name)

    template<typename Value, typename Fetch>
    static std::vector<Value> enumerate(Fetch fetch, const char *description) {
        uint32_t count = 0;
        check_vk(fetch(&count, nullptr), description);
        std::vector<Value> result(count);
        check_vk(fetch(&count, result.data()), description);
        result.resize(count);
        return result;
    }

    uint32_t choose_device() {
        auto devices = enumerate<VkPhysicalDevice>(
            [&](uint32_t *count, VkPhysicalDevice *list) { return INSTANCE(vkEnumeratePhysicalDevices)(instance, count, list); },
            "Vulkan enumerate adapters");
        for (auto candidate : devices) {
            VkPhysicalDeviceProperties properties{};
            INSTANCE(vkGetPhysicalDeviceProperties)(candidate, &properties);
            if (properties.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU) continue;
            uint32_t count = 0;
            INSTANCE(vkGetPhysicalDeviceQueueFamilyProperties)(candidate, &count, nullptr);
            std::vector<VkQueueFamilyProperties> families(count);
            INSTANCE(vkGetPhysicalDeviceQueueFamilyProperties)(candidate, &count, families.data());
            for (uint32_t family = 0; family < count; ++family) {
                VkBool32 can_present = VK_FALSE;
                check_vk(INSTANCE(vkGetPhysicalDeviceSurfaceSupportKHR)(candidate, family, surface, &can_present),
                         "Vulkan query presentation support");
                if (can_present && (families[family].queueFlags & VK_QUEUE_GRAPHICS_BIT)) {
                    physical = candidate;
                    std::printf("VULKAN_DEVICE name=%s api=%u.%u\n", properties.deviceName,
                                VK_API_VERSION_MAJOR(properties.apiVersion), VK_API_VERSION_MINOR(properties.apiVersion));
                    return family;
                }
            }
        }
        throw std::runtime_error("No Vulkan hardware graphics and presentation queue");
    }

    void create_buffer(Buffer &buffer, VkBufferUsageFlags usage) {
        VkBufferCreateInfo desc{};
        desc.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        desc.size = VkDeviceSize(extent.width) * extent.height * 4;
        desc.usage = usage;
        desc.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        check_vk(DEVICE(vkCreateBuffer)(device, &desc, nullptr, &buffer.handle), "Vulkan create transfer buffer");
        VkMemoryRequirements requirements{};
        DEVICE(vkGetBufferMemoryRequirements)(device, buffer.handle, &requirements);
        VkPhysicalDeviceMemoryProperties properties{};
        INSTANCE(vkGetPhysicalDeviceMemoryProperties)(physical, &properties);
        constexpr auto required = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        uint32_t type = 0;
        while (type < properties.memoryTypeCount) {
            if ((requirements.memoryTypeBits & (1u << type)) &&
                (properties.memoryTypes[type].propertyFlags & required) == required) break;
            ++type;
        }
        if (type == properties.memoryTypeCount) throw std::runtime_error("Vulkan has no coherent host transfer memory");
        VkMemoryAllocateInfo allocation{};
        allocation.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        allocation.allocationSize = requirements.size;
        allocation.memoryTypeIndex = type;
        check_vk(DEVICE(vkAllocateMemory)(device, &allocation, nullptr, &buffer.memory), "Vulkan allocate transfer memory");
        check_vk(DEVICE(vkBindBufferMemory)(device, buffer.handle, buffer.memory, 0), "Vulkan bind transfer memory");
        check_vk(DEVICE(vkMapMemory)(device, buffer.memory, 0, VK_WHOLE_SIZE, 0, &buffer.mapped), "Vulkan map transfer memory");
    }

    void image_barrier(VkImage image, VkImageLayout old_layout, VkImageLayout new_layout,
                       VkAccessFlags old_access, VkAccessFlags new_access,
                       VkPipelineStageFlags old_stage, VkPipelineStageFlags new_stage) {
        VkImageMemoryBarrier barrier{};
        barrier.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
        barrier.srcAccessMask = old_access;
        barrier.dstAccessMask = new_access;
        barrier.oldLayout = old_layout;
        barrier.newLayout = new_layout;
        barrier.srcQueueFamilyIndex = barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        barrier.image = image;
        barrier.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        DEVICE(vkCmdPipelineBarrier)(commands, old_stage, new_stage, 0, 0, nullptr, 0, nullptr, 1, &barrier);
    }

public:
    void open(HWND window, int width, int height) {
        get_instance = load_function<PFN_vkGetInstanceProcAddr>(L"vulkan-1.dll", "vkGetInstanceProcAddr");
        const char *extensions[] = {VK_KHR_SURFACE_EXTENSION_NAME, VK_KHR_WIN32_SURFACE_EXTENSION_NAME};
        VkApplicationInfo app{};
        app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
        app.pApplicationName = "WinLift Graphics and Fonts Test";
        app.apiVersion = VK_API_VERSION_1_0;
        VkInstanceCreateInfo initial{};
        initial.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
        initial.pApplicationInfo = &app;
        initial.enabledExtensionCount = 2;
        initial.ppEnabledExtensionNames = extensions;
        check_vk(INSTANCE(vkCreateInstance)(&initial, nullptr, &instance), "Vulkan instance");
        VkWin32SurfaceCreateInfoKHR win32{};
        win32.sType = VK_STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR;
        win32.hinstance = GetModuleHandleW(nullptr);
        win32.hwnd = window;
        check_vk(INSTANCE(vkCreateWin32SurfaceKHR)(instance, &win32, nullptr, &surface), "Vulkan Win32 surface");
        const uint32_t family = choose_device();

        const float priority = 1.0f;
        VkDeviceQueueCreateInfo queue_info{};
        queue_info.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
        queue_info.queueFamilyIndex = family;
        queue_info.queueCount = 1;
        queue_info.pQueuePriorities = &priority;
        const char *swap_extension = VK_KHR_SWAPCHAIN_EXTENSION_NAME;
        VkDeviceCreateInfo device_info{};
        device_info.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
        device_info.queueCreateInfoCount = 1;
        device_info.pQueueCreateInfos = &queue_info;
        device_info.enabledExtensionCount = 1;
        device_info.ppEnabledExtensionNames = &swap_extension;
        check_vk(INSTANCE(vkCreateDevice)(physical, &device_info, nullptr, &device), "Vulkan hardware device");
        get_device = INSTANCE(vkGetDeviceProcAddr);
        DEVICE(vkGetDeviceQueue)(device, family, 0, &queue);

        const auto formats = enumerate<VkSurfaceFormatKHR>(
            [&](uint32_t *count, VkSurfaceFormatKHR *list) {
                return INSTANCE(vkGetPhysicalDeviceSurfaceFormatsKHR)(physical, surface, count, list);
            }, "Vulkan surface formats");
        VkSurfaceFormatKHR format{};
        for (auto preferred : {VK_FORMAT_B8G8R8A8_UNORM, VK_FORMAT_R8G8B8A8_UNORM,
                               VK_FORMAT_B8G8R8A8_SRGB, VK_FORMAT_R8G8B8A8_SRGB}) {
            auto match = std::find_if(formats.begin(), formats.end(),
                                      [&](const VkSurfaceFormatKHR &value) { return value.format == preferred; });
            if (match != formats.end()) { format = *match; break; }
        }
        if (format.format == VK_FORMAT_UNDEFINED) throw std::runtime_error("Vulkan surface has no supported 32-bit color format");
        rgba = format.format == VK_FORMAT_R8G8B8A8_UNORM || format.format == VK_FORMAT_R8G8B8A8_SRGB;

        VkSurfaceCapabilitiesKHR caps{};
        check_vk(INSTANCE(vkGetPhysicalDeviceSurfaceCapabilitiesKHR)(physical, surface, &caps), "Vulkan surface capabilities");
        extent = {uint32_t(width), uint32_t(height)};
        if (caps.currentExtent.width != UINT32_MAX &&
            (caps.currentExtent.width != extent.width || caps.currentExtent.height != extent.height)) {
            throw std::runtime_error("Vulkan reported a different surface size");
        }
        constexpr VkImageUsageFlags use = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
        if ((caps.supportedUsageFlags & use) != use) throw std::runtime_error("Vulkan swap chain does not support both transfer directions");
        VkSwapchainCreateInfoKHR swap_info{};
        swap_info.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR;
        swap_info.surface = surface;
        swap_info.minImageCount = std::max(2u, caps.minImageCount);
        if (caps.maxImageCount) swap_info.minImageCount = std::min(swap_info.minImageCount, caps.maxImageCount);
        swap_info.imageFormat = format.format;
        swap_info.imageColorSpace = format.colorSpace;
        swap_info.imageExtent = extent;
        swap_info.imageArrayLayers = 1;
        swap_info.imageUsage = use;
        swap_info.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
        swap_info.preTransform = caps.currentTransform;
        for (auto alpha : {VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR, VK_COMPOSITE_ALPHA_INHERIT_BIT_KHR,
                           VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR, VK_COMPOSITE_ALPHA_POST_MULTIPLIED_BIT_KHR}) {
            if (caps.supportedCompositeAlpha & alpha) { swap_info.compositeAlpha = alpha; break; }
        }
        swap_info.presentMode = VK_PRESENT_MODE_FIFO_KHR;
        swap_info.clipped = VK_TRUE;
        check_vk(DEVICE(vkCreateSwapchainKHR)(device, &swap_info, nullptr, &swap), "Vulkan swap chain");
        images = enumerate<VkImage>(
            [&](uint32_t *count, VkImage *list) { return DEVICE(vkGetSwapchainImagesKHR)(device, swap, count, list); },
            "Vulkan swap-chain images");
        create_buffer(upload, VK_BUFFER_USAGE_TRANSFER_SRC_BIT);
        create_buffer(readback, VK_BUFFER_USAGE_TRANSFER_DST_BIT);

        VkCommandPoolCreateInfo pool_info{};
        pool_info.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
        pool_info.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
        pool_info.queueFamilyIndex = family;
        check_vk(DEVICE(vkCreateCommandPool)(device, &pool_info, nullptr, &pool), "Vulkan command pool");
        VkCommandBufferAllocateInfo allocate{};
        allocate.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
        allocate.commandPool = pool;
        allocate.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        allocate.commandBufferCount = 1;
        check_vk(DEVICE(vkAllocateCommandBuffers)(device, &allocate, &commands), "Vulkan command buffer");
        VkSemaphoreCreateInfo signal{};
        signal.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO;
        check_vk(DEVICE(vkCreateSemaphore)(device, &signal, nullptr, &acquired), "Vulkan acquire semaphore");
        rendered.resize(images.size());
        for (auto &ready : rendered)
            check_vk(DEVICE(vkCreateSemaphore)(device, &signal, nullptr, &ready), "Vulkan render semaphore");
        VkFenceCreateInfo fence_info{};
        fence_info.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
        check_vk(DEVICE(vkCreateFence)(device, &fence_info, nullptr, &fence), "Vulkan readback fence");
    }

    ~Vulkan() override {
        if (device && get_device) {
            DEVICE(vkDeviceWaitIdle)(device);
            if (fence) DEVICE(vkDestroyFence)(device, fence, nullptr);
            for (auto ready : rendered) if (ready) DEVICE(vkDestroySemaphore)(device, ready, nullptr);
            if (acquired) DEVICE(vkDestroySemaphore)(device, acquired, nullptr);
            if (pool) DEVICE(vkDestroyCommandPool)(device, pool, nullptr);
            for (const auto &buffer : {upload, readback}) {
                if (buffer.mapped) DEVICE(vkUnmapMemory)(device, buffer.memory);
                if (buffer.handle) DEVICE(vkDestroyBuffer)(device, buffer.handle, nullptr);
                if (buffer.memory) DEVICE(vkFreeMemory)(device, buffer.memory, nullptr);
            }
            if (swap) DEVICE(vkDestroySwapchainKHR)(device, swap, nullptr);
            DEVICE(vkDestroyDevice)(device, nullptr);
        }
        if (surface) INSTANCE(vkDestroySurfaceKHR)(instance, surface, nullptr);
        if (instance) INSTANCE(vkDestroyInstance)(instance, nullptr);
    }

    void frame(Image image, bool verify) override {
        constexpr uint64_t timeout = 8000000000ull;
        if (in_flight) {
            check_vk(DEVICE(vkWaitForFences)(device, 1, &fence, VK_TRUE, timeout), "Vulkan reuse upload buffer");
            in_flight = false;
        }
        auto *destination = static_cast<uint32_t *>(upload.mapped);
        size_t rows = size_t(image.width) * image.height;
        const size_t start = size_t(header_band) * image.width;
        if (!rgba) {
            std::memcpy(destination + start, image.pixels + start, (rows - start) * sizeof(uint32_t));
        } else for (size_t i = start; i < rows; ++i) {
            const auto pixel = image.pixels[i];
            destination[i] = (pixel & 0xff00ff00u) | ((pixel & 0xff) << 16) | ((pixel >> 16) & 0xff);
        }
        uint32_t index = 0;
        check_vk(DEVICE(vkAcquireNextImageKHR)(device, swap, timeout, acquired, VK_NULL_HANDLE, &index), "Vulkan acquire image");
        auto target = images.at(index);
        check_vk(DEVICE(vkResetFences)(device, 1, &fence), "Vulkan reset fence");
        check_vk(DEVICE(vkResetCommandBuffer)(commands, 0), "Vulkan reset commands");
        VkCommandBufferBeginInfo begin{};
        begin.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        begin.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        check_vk(DEVICE(vkBeginCommandBuffer)(commands, &begin), "Vulkan begin commands");
        const auto dst = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        const auto src = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
        const VkPipelineStageFlags transfer = VK_PIPELINE_STAGE_TRANSFER_BIT;
        image_barrier(target, VK_IMAGE_LAYOUT_UNDEFINED, dst, 0, VK_ACCESS_TRANSFER_WRITE_BIT,
                      VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, transfer);
        const VkClearColorValue cyan{{0.f, 1.f, 1.f, 1.f}};
        const VkImageSubresourceRange range{VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        DEVICE(vkCmdClearColorImage)(commands, target, dst, &cyan, 1, &range);
        image_barrier(target, dst, dst, VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_TRANSFER_WRITE_BIT, transfer, transfer);
        VkBufferImageCopy region{};
        region.bufferOffset = VkDeviceSize(header_band) * extent.width * 4;
        region.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
        region.imageOffset.y = header_band;
        region.imageExtent = {extent.width, extent.height - header_band, 1};
        DEVICE(vkCmdCopyBufferToImage)(commands, upload.handle, target, dst, 1, &region);
        if (verify) {
            image_barrier(target, dst, src, VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT, transfer, transfer);
            region.bufferOffset = 0;
            region.imageOffset.y = 0;
            region.imageExtent.height = extent.height;
            DEVICE(vkCmdCopyImageToBuffer)(commands, target, src, readback.handle, 1, &region);
            VkMemoryBarrier host{};
            host.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER;
            host.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
            host.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
            DEVICE(vkCmdPipelineBarrier)(commands, transfer, VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &host, 0, nullptr, 0, nullptr);
            image_barrier(target, src, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR, VK_ACCESS_TRANSFER_READ_BIT, 0,
                          transfer, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT);
        } else {
            image_barrier(target, dst, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR, VK_ACCESS_TRANSFER_WRITE_BIT, 0,
                          transfer, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT);
        }
        check_vk(DEVICE(vkEndCommandBuffer)(commands), "Vulkan end commands");

        VkSubmitInfo submit{};
        submit.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        submit.waitSemaphoreCount = 1;
        submit.pWaitSemaphores = &acquired;
        submit.pWaitDstStageMask = &transfer;
        submit.commandBufferCount = 1;
        submit.pCommandBuffers = &commands;
        submit.signalSemaphoreCount = 1;
        submit.pSignalSemaphores = &rendered[index];
        check_vk(DEVICE(vkQueueSubmit)(queue, 1, &submit, fence), "Vulkan submit");
        in_flight = true;
        if (verify) {
            check_vk(DEVICE(vkWaitForFences)(device, 1, &fence, VK_TRUE, timeout), "Vulkan wait for readback");
            in_flight = false;
            verify_frame(image, readback.mapped, image.width * 4, rgba);
        }
        VkPresentInfoKHR present{};
        present.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
        present.waitSemaphoreCount = 1;
        present.pWaitSemaphores = &rendered[index];
        present.swapchainCount = 1;
        present.pSwapchains = &swap;
        present.pImageIndices = &index;
        check_vk(DEVICE(vkQueuePresentKHR)(queue, &present), "Vulkan Present");
        if (verify) check_vk(DEVICE(vkQueueWaitIdle)(queue), "Vulkan complete frame");
    }
};

std::unique_ptr<Graphics> make_vulkan(HWND window, int width, int height) {
    auto graphics = std::make_unique<Vulkan>();
    graphics->open(window, width, height);
    return graphics;
}
