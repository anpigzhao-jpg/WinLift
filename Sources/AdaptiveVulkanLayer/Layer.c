#include <vulkan/vk_layer.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

enum { MAX_STREAMS = 8, MAX_SAMPLES = 320, MIN_CAP = 30, MAX_CAP = 240, MAX_PENDING_REPORTS = 8 };
static const uint64_t second = UINT64_C(1000000000);

typedef struct Instance {
    void *key;
    VkInstance handle;
    PFN_vkGetInstanceProcAddr next;
    PFN_GetPhysicalDeviceProcAddr physical;
    PFN_vkDestroyInstance destroy;
    struct Instance *link;
} Instance;

typedef struct Stream {
    VkSwapchainKHR swapchain;
    uint64_t id, lastPresent, windowStart, lastRead, samplePeriod;
    uint64_t capExpires;
    int readingControl;
    unsigned cap, count;
    double samples[MAX_SAMPLES];
    uint64_t rawStart;
    unsigned rawCount, rawSamples[MAX_SAMPLES];
} Stream;

typedef struct Device {
    void *key;
    PFN_vkGetDeviceProcAddr next;
    PFN_vkDestroyDevice destroy;
    PFN_vkQueuePresentKHR present;
    int pacing, recordFrames;
    Stream streams[MAX_STREAMS];
    struct Device *link;
} Device;

typedef struct FrameReport {
    uint64_t streamID;
    struct timespec recordedAt;
    unsigned count, rawCount, cap;
    double samples[MAX_SAMPLES];
    unsigned rawSamples[MAX_SAMPLES];
} FrameReport;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t reportQueueOnce = PTHREAD_ONCE_INIT;
static dispatch_queue_t reportQueue;
static atomic_uint pendingReports;
static Instance *instances;
static Device *devices;
static uint64_t nextStreamID;

static void *dispatchKey(const void *handle) {
    return handle ? *(void *const *)handle : NULL;
}

static Instance *instanceFor(const void *handle) {
    void *key = dispatchKey(handle);
    for (Instance *entry = instances; entry; entry = entry->link)
        if (entry->key == key) return entry;
    return NULL;
}

static Device *deviceFor(const void *handle) {
    void *key = dispatchKey(handle);
    for (Device *entry = devices; entry; entry = entry->link)
        if (entry->key == key) return entry;
    return NULL;
}

static Stream *streamFor(Device *device, VkSwapchainKHR swapchain, uint64_t now) {
    if (!device || !swapchain) return NULL;
    Stream *available = NULL;
    for (unsigned i = 0; i < MAX_STREAMS; ++i) {
        Stream *stream = &device->streams[i];
        if (stream->swapchain == swapchain) return stream;
        if (!available && (!stream->swapchain || now - stream->lastPresent > 5 * second))
            available = stream;
    }
    if (available) {
        const char *seconds = getenv("WINLIFT_FRAME_SAMPLE_SECONDS");
        *available = (Stream){
            .swapchain = swapchain,
            .id = ++nextStreamID,
            .samplePeriod = seconds && !strcmp(seconds, "2") ? 2 * second : second
        };
    }
    return available;
}

static unsigned readCap(const char *path, uint64_t streamID, uint64_t *expiry) {
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return 0;
    struct stat status;
    FILE *file = !fstat(fd, &status) && S_ISREG(status.st_mode) ? fdopen(fd, "r") : NULL;
    if (!file) { close(fd); return 0; }
    long pid = 0;
    uint64_t id = 0, expires = 0;
    unsigned cap = 0;
    int fields = fscanf(file, "%ld %" SCNu64 " %u %" SCNu64, &pid, &id, &cap, &expires);
    fclose(file);
    if (fields != 4 || pid != (long)getpid() || id != streamID || cap < MIN_CAP || cap > MAX_CAP)
        return 0;
    uint64_t now = (uint64_t)time(NULL);
    if (expires <= now || expires - now > 10) return 0;
    *expiry = expires;
    return cap;
}

static int compareSamples(const void *a, const void *b) {
    double lhs = *(const double *)a, rhs = *(const double *)b;
    return (lhs > rhs) - (lhs < rhs);
}

static void appendTelemetry(const char *key, const char *line, size_t size) {
    const char *path = getenv(key);
    if (!path || !size) return;
    int fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return;
    struct stat status;
    if (!fstat(fd, &status) && S_ISREG(status.st_mode))
        (void)write(fd, line, size);
    close(fd);
}

static void createReportQueue(void) {
    // Keep the layer loaded until queued callbacks have finished or the process exits.
    Dl_info library;
    if (!dladdr((const void *)createReportQueue, &library) ||
        !dlopen(library.dli_fname, RTLD_LAZY | RTLD_NOLOAD | RTLD_NODELETE)) return;
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    reportQueue = dispatch_queue_create("com.winlift.vulkan-telemetry", attr);
}

static void applyCap(Stream *stream, unsigned cap, uint64_t expiry) {
    stream->capExpires = expiry;
    if (stream->cap == cap) return;
    stream->cap = cap;
    stream->count = 0;
    stream->windowStart = 0;
}

// A filesystem stall must not block vkQueuePresentKHR. A queued read owns
// just the unique stream ID. The device or swapchain can disappear meanwhile.
static void refreshControl(void *context) {
    const uint64_t id = (uintptr_t)context;
    const char *path = getenv("WINLIFT_FRAME_CONTROL");
    uint64_t expiry = 0;
    unsigned cap = path ? readCap(path, id, &expiry) : 0;
    pthread_mutex_lock(&lock);
    for (Device *device = devices; device; device = device->link) {
        for (unsigned i = 0; i < MAX_STREAMS; i++) {
            Stream *stream = &device->streams[i];
            if (stream->id != id) continue;
            stream->readingControl = 0;
            applyCap(stream, cap, expiry);
            pthread_mutex_unlock(&lock);
            return;
        }
    }
    pthread_mutex_unlock(&lock);
}

static void writeReport(void *context) {
    FrameReport *report = context;
    if (report->rawCount) {
        char raw[3072];
        size_t offset = (size_t)snprintf(raw, sizeof raw, "WINLIFT_RAW_V1 %ld %" PRIu64 " %lld.%03ld %u",
            (long)getpid(), report->streamID, (long long)report->recordedAt.tv_sec,
            report->recordedAt.tv_nsec / 1000000, report->rawCount);
        for (unsigned i = 0; i < report->rawCount && offset < sizeof raw; ++i)
            offset += (size_t)snprintf(raw + offset, sizeof raw - offset, " %u", report->rawSamples[i]);
        if (offset + 1 < sizeof raw) {
            raw[offset++] = '\n';
            appendTelemetry("WINLIFT_FRAME_RAW_PATH", raw, offset);
        }
    }
    if (report->count) {
        double sum = 0;
        for (unsigned i = 0; i < report->count; ++i) sum += report->samples[i];
        qsort(report->samples, report->count, sizeof(double), compareSamples);
        unsigned index = (95 * report->count + 99) / 100 - 1;
        char summary[128];
        size_t length = (size_t)snprintf(summary, sizeof summary, "\nWINLIFT_FRAME_V1 %ld %" PRIu64 " %u %u %u %u\n",
            (long)getpid(), report->streamID, report->count, (unsigned)(1000 * sum / report->count),
            (unsigned)(1000 * report->samples[index]), report->cap);
        if (getenv("WINLIFT_FRAME_LIVE_PATH")) {
            appendTelemetry("WINLIFT_FRAME_LIVE_PATH", summary, length);
        } else {
            int fd = dup(STDERR_FILENO);
            if (fd >= 0) {
                if (fcntl(fd, F_SETNOSIGPIPE, 1) == 0) (void)write(fd, summary, length);
                close(fd);
            }
        }
    }
    free(report);
    atomic_fetch_sub_explicit(&pendingReports, 1, memory_order_relaxed);
}

static void publishReport(const FrameReport *report) {
    if (!report->rawCount && !report->count) return;
    if (atomic_fetch_add_explicit(&pendingReports, 1, memory_order_relaxed) < MAX_PENDING_REPORTS) {
        FrameReport *copy = malloc(sizeof *copy);
        if (copy) {
            copy->streamID = report->streamID;
            copy->count = report->count;
            copy->rawCount = report->rawCount;
            copy->cap = report->cap;
            memcpy(copy->samples, report->samples, report->count * sizeof *report->samples);
            if (report->rawCount) {
                copy->recordedAt = report->recordedAt;
                memcpy(copy->rawSamples, report->rawSamples, report->rawCount * sizeof *report->rawSamples);
            }
            pthread_once(&reportQueueOnce, createReportQueue);
            if (reportQueue) {
                dispatch_async_f(reportQueue, copy, writeReport);
                return;
            }
            free(copy);
        }
    }
    // A slow log reader must never hold up frame submission.
    atomic_fetch_sub_explicit(&pendingReports, 1, memory_order_relaxed);
}

static void recordRaw(Stream *stream, uint64_t now, uint64_t interval, FrameReport *report) {
    if (!stream->rawStart) stream->rawStart = now;
    if (interval && interval <= UINT64_C(60000000000))
        stream->rawSamples[stream->rawCount++] = (unsigned)(interval / 1000);
    if (stream->rawCount < MAX_SAMPLES && now - stream->rawStart < second) return;
    if (stream->rawCount && clock_gettime(CLOCK_REALTIME, &report->recordedAt) == 0) {
        report->rawCount = stream->rawCount;
        memcpy(report->rawSamples, stream->rawSamples, stream->rawCount * sizeof *report->rawSamples);
    }
    stream->rawStart = now;
    stream->rawCount = 0;
}

static void recordPresent(Stream *stream, uint64_t now, FrameReport *report, int recordFrames) {
    uint64_t previous = stream->lastPresent;
    stream->lastPresent = now;
    if (!stream->windowStart) stream->windowStart = now;
    uint64_t interval = now > previous ? now - previous : 0;
    if (recordFrames) recordRaw(stream, now, previous ? interval : 0, report);
    if (previous && interval >= 500000 && interval <= second && stream->count < MAX_SAMPLES)
        stream->samples[stream->count++] = (double)interval / 1000000.0;
    if (now - stream->windowStart < stream->samplePeriod && stream->count < MAX_SAMPLES) return;
    if (stream->count >= 8) {
        report->count = stream->count;
        memcpy(report->samples, stream->samples, stream->count * sizeof *report->samples);
    }
    stream->windowStart = now;
    stream->count = 0;
}

static VKAPI_ATTR VkResult VKAPI_CALL queuePresent(VkQueue queue, const VkPresentInfoKHR *info) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    pthread_mutex_lock(&lock);
    Device *device = deviceFor(queue);
    PFN_vkQueuePresentKHR next = device ? device->present : NULL;
    Stream *stream = info && info->swapchainCount == 1 ? streamFor(device, info->pSwapchains[0], now) : NULL;
    uint64_t streamID = stream ? stream->id : 0;
    const int recordFrames = device && device->recordFrames;
    if (stream && device->pacing && !stream->readingControl && now - stream->lastRead >= second / 2) {
        stream->lastRead = now;
        stream->readingControl = 1;
        dispatch_async_f(reportQueue, (void *)(uintptr_t)streamID, refreshControl);
    }
    if (stream && stream->cap && (uint64_t)time(NULL) >= stream->capExpires)
        applyCap(stream, 0, 0);
    uint64_t deadline = stream && stream->cap && stream->lastPresent
        ? stream->lastPresent + second / stream->cap : 0;
    pthread_mutex_unlock(&lock);
    if (!next) return VK_ERROR_INITIALIZATION_FAILED;

    if (deadline) now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (deadline > now && deadline - now <= second / MIN_CAP) {
        struct timespec wait = { 0, (long)(deadline - now) };
        while (nanosleep(&wait, &wait) < 0 && errno == EINTR) {}
    }
    now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    VkResult result = next(queue, info);
    if (stream && (result == VK_SUCCESS || result == VK_SUBOPTIMAL_KHR)) {
        FrameReport report;
        report.count = report.rawCount = 0;
        pthread_mutex_lock(&lock);
        if (stream->id == streamID) {
            report.streamID = streamID;
            report.cap = stream->cap;
            recordPresent(stream, now, &report, recordFrames);
        }
        pthread_mutex_unlock(&lock);
        publishReport(&report);
    }
    return result;
}

static VKAPI_ATTR VkResult VKAPI_CALL createInstance(const VkInstanceCreateInfo *info,
    const VkAllocationCallbacks *allocator, VkInstance *instance) {
    const VkBaseInStructure *node = info->pNext;
    while (node && !(node->sType == VK_STRUCTURE_TYPE_LOADER_INSTANCE_CREATE_INFO &&
                    ((VkLayerInstanceCreateInfo *)node)->function == VK_LAYER_LINK_INFO)) node = node->pNext;
    if (!node) return VK_ERROR_INITIALIZATION_FAILED;
    VkLayerInstanceCreateInfo *chain = (VkLayerInstanceCreateInfo *)node;
    VkLayerInstanceLink *link = chain->u.pLayerInfo;
    PFN_vkGetInstanceProcAddr next = link->pfnNextGetInstanceProcAddr;
    PFN_vkCreateInstance create = (PFN_vkCreateInstance)next(NULL, "vkCreateInstance");
    if (!create) return VK_ERROR_INITIALIZATION_FAILED;
    Instance *entry = calloc(1, sizeof *entry);
    if (!entry) return VK_ERROR_OUT_OF_HOST_MEMORY;
    chain->u.pLayerInfo = link->pNext;
    VkResult result = create(info, allocator, instance);
    if (result != VK_SUCCESS) { free(entry); return result; }
    entry->key = dispatchKey(*instance);
    entry->handle = *instance;
    entry->next = next;
    entry->physical = link->pfnNextGetPhysicalDeviceProcAddr;
    entry->destroy = (PFN_vkDestroyInstance)next(*instance, "vkDestroyInstance");
    pthread_mutex_lock(&lock);
    entry->link = instances;
    instances = entry;
    pthread_mutex_unlock(&lock);
    return result;
}

static VKAPI_ATTR void VKAPI_CALL destroyInstance(VkInstance instance, const VkAllocationCallbacks *allocator) {
    if (!instance) return;
    pthread_mutex_lock(&lock);
    Instance **entry = &instances;
    while (*entry && (*entry)->key != dispatchKey(instance)) entry = &(*entry)->link;
    Instance *removed = *entry;
    if (removed) *entry = removed->link;
    pthread_mutex_unlock(&lock);
    if (removed) {
        removed->destroy(instance, allocator);
        free(removed);
    }
}

static VKAPI_ATTR VkResult VKAPI_CALL createDevice(VkPhysicalDevice physical,
    const VkDeviceCreateInfo *info, const VkAllocationCallbacks *allocator, VkDevice *device) {
    const VkBaseInStructure *node = info->pNext;
    while (node && !(node->sType == VK_STRUCTURE_TYPE_LOADER_DEVICE_CREATE_INFO &&
                    ((VkLayerDeviceCreateInfo *)node)->function == VK_LAYER_LINK_INFO)) node = node->pNext;
    if (!node) return VK_ERROR_INITIALIZATION_FAILED;
    VkLayerDeviceCreateInfo *chain = (VkLayerDeviceCreateInfo *)node;
    VkLayerDeviceLink *link = chain->u.pLayerInfo;
    pthread_mutex_lock(&lock);
    Instance *parent = instanceFor(physical);
    VkInstance instance = parent ? parent->handle : VK_NULL_HANDLE;
    pthread_mutex_unlock(&lock);
    if (!instance) return VK_ERROR_INITIALIZATION_FAILED;
    PFN_vkCreateDevice create = (PFN_vkCreateDevice)link->pfnNextGetInstanceProcAddr(instance, "vkCreateDevice");
    if (!create) return VK_ERROR_INITIALIZATION_FAILED;
    Device *entry = calloc(1, sizeof *entry);
    if (!entry) return VK_ERROR_OUT_OF_HOST_MEMORY;
    chain->u.pLayerInfo = link->pNext;
    VkResult result = create(physical, info, allocator, device);
    if (result != VK_SUCCESS) { free(entry); return result; }
    entry->key = dispatchKey(*device);
    entry->next = link->pfnNextGetDeviceProcAddr;
    entry->destroy = (PFN_vkDestroyDevice)entry->next(*device, "vkDestroyDevice");
    entry->present = (PFN_vkQueuePresentKHR)entry->next(*device, "vkQueuePresentKHR");
    // WinLift sets these options once per process before starting Wine.
    pthread_once(&reportQueueOnce, createReportQueue);
    entry->pacing = reportQueue && getenv("WINLIFT_FRAME_CONTROL");
    entry->recordFrames = getenv("WINLIFT_FRAME_RAW_PATH") != NULL;
    pthread_mutex_lock(&lock);
    entry->link = devices;
    devices = entry;
    pthread_mutex_unlock(&lock);
    return result;
}

static VKAPI_ATTR void VKAPI_CALL destroyDevice(VkDevice device, const VkAllocationCallbacks *allocator) {
    if (!device) return;
    pthread_mutex_lock(&lock);
    Device **entry = &devices;
    while (*entry && (*entry)->key != dispatchKey(device)) entry = &(*entry)->link;
    Device *removed = *entry;
    if (removed) *entry = removed->link;
    pthread_mutex_unlock(&lock);
    if (removed) {
        removed->destroy(device, allocator);
        free(removed);
    }
}

static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL deviceProc(VkDevice device, const char *name) {
    if (!strcmp(name, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)deviceProc;
    if (!strcmp(name, "vkDestroyDevice")) return (PFN_vkVoidFunction)destroyDevice;
    pthread_mutex_lock(&lock);
    Device *entry = deviceFor(device);
    PFN_vkGetDeviceProcAddr next = entry ? entry->next : NULL;
    PFN_vkQueuePresentKHR present = entry ? entry->present : NULL;
    pthread_mutex_unlock(&lock);
    if (!strcmp(name, "vkQueuePresentKHR")) return present ? (PFN_vkVoidFunction)queuePresent : NULL;
    return next ? next(device, name) : NULL;
}

static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL instanceProc(VkInstance instance, const char *name) {
    if (!strcmp(name, "vkGetInstanceProcAddr")) return (PFN_vkVoidFunction)instanceProc;
    if (!strcmp(name, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)deviceProc;
    if (!strcmp(name, "vkCreateInstance")) return (PFN_vkVoidFunction)createInstance;
    if (!strcmp(name, "vkDestroyInstance")) return (PFN_vkVoidFunction)destroyInstance;
    if (!strcmp(name, "vkCreateDevice")) return (PFN_vkVoidFunction)createDevice;
    if (!strcmp(name, "vkDestroyDevice")) return (PFN_vkVoidFunction)destroyDevice;
    if (!strcmp(name, "vkQueuePresentKHR")) return (PFN_vkVoidFunction)queuePresent;
    pthread_mutex_lock(&lock);
    Instance *entry = instanceFor(instance);
    PFN_vkGetInstanceProcAddr next = entry ? entry->next : NULL;
    pthread_mutex_unlock(&lock);
    return next ? next(instance, name) : NULL;
}

static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL physicalProc(VkInstance instance, const char *name) {
    pthread_mutex_lock(&lock);
    Instance *entry = instanceFor(instance);
    PFN_GetPhysicalDeviceProcAddr next = entry ? entry->physical : NULL;
    pthread_mutex_unlock(&lock);
    return next ? next(instance, name) : NULL;
}

__attribute__((visibility("default"))) VKAPI_ATTR VkResult VKAPI_CALL
vkNegotiateLoaderLayerInterfaceVersion(VkNegotiateLayerInterface *version) {
    if (!version || version->sType != LAYER_NEGOTIATE_INTERFACE_STRUCT || version->loaderLayerInterfaceVersion < 2)
        return VK_ERROR_INITIALIZATION_FAILED;
    version->loaderLayerInterfaceVersion = 2;
    version->pfnGetInstanceProcAddr = instanceProc;
    version->pfnGetDeviceProcAddr = deviceProc;
    version->pfnGetPhysicalDeviceProcAddr = physicalProc;
    return VK_SUCCESS;
}
