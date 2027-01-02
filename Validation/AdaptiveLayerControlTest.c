// Standalone macOS regression test. Exercise a delayed control read without a GPU.
#include "../Sources/AdaptiveVulkanLayer/Layer.c"
#include <assert.h>

static unsigned presents;
static VKAPI_ATTR VkResult VKAPI_CALL present(VkQueue queue, const VkPresentInfoKHR *info) {
    assert(queue && info);
    ++presents;
    return VK_SUCCESS;
}

static void drain(void *unused) { (void)unused; }

int main(void) {
    char path[] = "/tmp/WinLift-test-control-XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    assert(setenv("WINLIFT_FRAME_CONTROL", path, 1) == 0);
    reportQueue = dispatch_queue_create("app.winlift.control-test", DISPATCH_QUEUE_SERIAL);
    assert(reportQueue);
    Device device = { .key = &device, .present = present, .pacing = 1 };
    devices = &device;
    VkQueue queue = (VkQueue)&device.key;
    VkSwapchainKHR swapchain = (VkSwapchainKHR)(uintptr_t)1;
    VkPresentInfoKHR info = { .swapchainCount = 1, .pSwapchains = &swapchain };
    Stream *stream = &device.streams[0];

    // A suspended worker cannot answer a read. Both frames must still reach the driver.
    dispatch_suspend(reportQueue);
    assert(queuePresent(queue, &info) == VK_SUCCESS);
    assert(queuePresent(queue, &info) == VK_SUCCESS);
    assert(presents == 2 && stream->readingControl && stream->cap == 0);
    assert(dprintf(fd, "%ld %" PRIu64 " 90 %ld\n", (long)getpid(), stream->id, (long)time(NULL) + 6) > 0);
    close(fd);
    dispatch_resume(reportQueue);
    dispatch_sync_f(reportQueue, NULL, drain);
    assert(stream->cap == 90 && !stream->readingControl);

    // A stalled refresh must not prolong an expired cap or affect a replacement stream.
    dispatch_suspend(reportQueue);
    stream->lastRead = 0;
    stream->capExpires = (uint64_t)time(NULL) - 1;
    assert(queuePresent(queue, &info) == VK_SUCCESS);
    assert(stream->cap == 0 && stream->readingControl);
    *stream = (Stream){ .id = ++nextStreamID, .cap = 120 };
    dispatch_resume(reportQueue);
    dispatch_sync_f(reportQueue, NULL, drain);
    assert(stream->cap == 120);

    // No callback may retain a destroyed device.
    dispatch_suspend(reportQueue);
    *stream = (Stream){0};
    assert(queuePresent(queue, &info) == VK_SUCCESS && stream->readingControl);
    devices = NULL;
    dispatch_resume(reportQueue);
    dispatch_sync_f(reportQueue, NULL, drain);
    dispatch_release(reportQueue);
    unlink(path);
    puts("PASS: nonblocking submission, cap refresh and expiry, stream reuse and device teardown");
}
