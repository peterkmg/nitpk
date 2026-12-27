// Independent Vulkan producer for the DMA-BUF import and implicit synchronization tests.
#include <assert.h>
#include <linux/dma-buf.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vulkan/vulkan.h>

#define CHECK(e)                                                                                   \
  do {                                                                                             \
    int r = (e);                                                                                   \
    if (r) {                                                                                       \
      fprintf(stderr, "line %d %s: %d\n", __LINE__, #e, r);                                        \
      exit(1);                                                                                     \
    }                                                                                              \
  } while (0)
int main(int argc, char** argv)
{
  setbuf(stdout, NULL);
  assert(argc == 2 || argc == 3);
  int sock = atoi(argv[1]);
  uint64_t mod = 0;
  VkApplicationInfo ai
      = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_4 };
  VkInstanceCreateInfo ci
      = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &ai };
  VkInstance inst;
  CHECK(vkCreateInstance(&ci, NULL, &inst));
  VkPhysicalDevice gpu[8];
  uint32_t n = 8;
  CHECK(vkEnumeratePhysicalDevices(inst, &n, gpu));
  float priority = 1.0;
  VkDeviceQueueCreateInfo q
      = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
          .queueCount = 1,
          .pQueuePriorities = &priority };
  const char* extensions[] = {
    "VK_EXT_image_drm_format_modifier", "VK_KHR_external_memory_fd",
    "VK_EXT_external_memory_dma_buf", "VK_EXT_queue_family_foreign", "VK_KHR_external_fence_fd"
  };
  VkPhysicalDeviceTimelineSemaphoreFeatures timeline
      = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES,
          .timelineSemaphore = VK_TRUE };
  VkDeviceCreateInfo dc = {
    .pNext = &timeline,
    .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
    .queueCreateInfoCount = 1,
    .pQueueCreateInfos = &q,
    .enabledExtensionCount = 5,
    .ppEnabledExtensionNames = extensions
  };
  VkDevice device;
  CHECK(vkCreateDevice(gpu[0], &dc, NULL, &device));

  // Export one explicit linear ARGB8888 plane.
  VkImageDrmFormatModifierListCreateInfoEXT ml
      = { .sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT,
          .drmFormatModifierCount = 1,
          .pDrmFormatModifiers = &mod };
  VkExternalMemoryImageCreateInfo external
      = { .sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
          .pNext = &ml,
          .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT };
  VkImageCreateInfo im = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
    .pNext = &external,
    .imageType = VK_IMAGE_TYPE_2D,
    .format = VK_FORMAT_B8G8R8A8_UNORM,
    .extent = { 640, 360, 1 },
    .mipLevels = 1,
    .arrayLayers = 1,
    .samples = 1,
    .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
    .usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT
  };
  VkImage img;
  CHECK(vkCreateImage(device, &im, NULL, &img));
  VkImageSubresource sub = { .aspectMask = VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT };
  VkSubresourceLayout layout;
  vkGetImageSubresourceLayout(device, img, &sub, &layout);
  VkMemoryRequirements req;
  vkGetImageMemoryRequirements(device, img, &req);
  VkPhysicalDeviceMemoryProperties props;
  vkGetPhysicalDeviceMemoryProperties(gpu[0], &props);
  printf("stride=%ld offset=%ld size=%ld req=%ld bits=%x\n", layout.rowPitch, layout.offset,
         layout.size, req.size, req.memoryTypeBits);
  int type = -1;
  for (unsigned i = 0; i < props.memoryTypeCount; i++)
    if (req.memoryTypeBits & (1u << i)) {
      printf("memory %u flags=%x\n", i, props.memoryTypes[i].propertyFlags);
      if (props.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) type = i;
    }
  VkMemoryDedicatedAllocateInfo dedicated
      = { .sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO, .image = img };
  VkExportMemoryAllocateInfo exp
      = { .sType = VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO,
          .pNext = &dedicated,
          .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT };
  VkMemoryAllocateInfo alloc = {
    .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    .pNext = &exp,
    .allocationSize = req.size,
    .memoryTypeIndex = type
  };
  VkDeviceMemory memory;
  CHECK(vkAllocateMemory(device, &alloc, NULL, &memory));
  CHECK(vkBindImageMemory(device, img, memory, 0));
  VkMemoryGetFdInfoKHR get
      = { .sType = VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR,
          .memory = memory,
          .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT };
  int fd;
  CHECK(((PFN_vkGetMemoryFdKHR)vkGetDeviceProcAddr(device, "vkGetMemoryFdKHR"))(device, &get, &fd));
  printf("fd=%d len=%ld\n", fd, lseek(fd, 0, SEEK_END));
  assert(layout.rowPitch == 2560 && layout.offset == 0);

  // Clear to opaque red and transfer ownership to the compositor.
  VkQueue queue;
  vkGetDeviceQueue(device, 0, 0, &queue);
  VkCommandPoolCreateInfo pc = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
  VkCommandPool pool;
  CHECK(vkCreateCommandPool(device, &pc, NULL, &pool));
  VkCommandBufferAllocateInfo bc
      = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
          .commandPool = pool,
          .commandBufferCount = 1 };
  VkCommandBuffer cmd;
  CHECK(vkAllocateCommandBuffers(device, &bc, &cmd));
  VkCommandBufferBeginInfo begin = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
  CHECK(vkBeginCommandBuffer(cmd, &begin));
  VkImageMemoryBarrier barrier = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
    .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
    .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
    .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .image = img,
    .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 }
  };
  vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0,
                       NULL, 0, NULL, 1, &barrier);
  VkClearColorValue color = { .float32 = { 1.0f, 0.0f, 0.0f, 1.0f } };
  vkCmdClearColorImage(
      cmd, img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &color, 1, &barrier.subresourceRange);
  barrier.srcQueueFamilyIndex = 0;
  barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_FOREIGN_EXT;
  barrier.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
  barrier.newLayout = VK_IMAGE_LAYOUT_GENERAL;
  barrier.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
  barrier.dstAccessMask = 0;
  vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0,
                       0, NULL, 0, NULL, 1, &barrier);
  CHECK(vkEndCommandBuffer(cmd));
  VkSubmitInfo submit = {
    .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd
  };

  // Optionally keep the writer unsignaled until the independent client progresses.
  VkSemaphore gate = VK_NULL_HANDLE;
  VkFence done = VK_NULL_HANDLE;
  if (argc == 3) {
    VkSemaphoreTypeCreateInfo type_info
        = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO,
            .semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE };
    VkSemaphoreCreateInfo create
        = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &type_info };
    CHECK(vkCreateSemaphore(device, &create, NULL, &gate));
    VkExportFenceCreateInfo export
        = { .sType = VK_STRUCTURE_TYPE_EXPORT_FENCE_CREATE_INFO,
            .handleTypes = VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT };
    VkFenceCreateInfo fc = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, .pNext = &export };
    CHECK(vkCreateFence(device, &fc, NULL, &done));

    uint64_t value = 1;
    VkTimelineSemaphoreSubmitInfo point
        = { .sType = VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO,
            .waitSemaphoreValueCount = 1,
            .pWaitSemaphoreValues = &value };
    VkPipelineStageFlags stage = VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT;
    submit.pNext = &point;
    submit.waitSemaphoreCount = 1;
    submit.pWaitSemaphores = &gate;
    submit.pWaitDstStageMask = &stage;
    CHECK(vkQueueSubmit(queue, 1, &submit, done));

    int fence = -1;
    VkFenceGetFdInfoKHR get_fd
        = { .sType = VK_STRUCTURE_TYPE_FENCE_GET_FD_INFO_KHR,
            .fence = done,
            .handleType = VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT };
    PFN_vkGetFenceFdKHR get_sync
        = (PFN_vkGetFenceFdKHR)vkGetDeviceProcAddr(device, "vkGetFenceFdKHR");
    CHECK(get_sync(device, &get_fd, &fence));
    struct dma_buf_import_sync_file writer = { .flags = DMA_BUF_SYNC_WRITE, .fd = fence };
    CHECK(ioctl(fd, DMA_BUF_IOCTL_IMPORT_SYNC_FILE, &writer));
    close(fence);
  } else {
    CHECK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
    CHECK(vkQueueWaitIdle(queue));
  }

  // Keep the storage alive until the consumer closes the socket.
  struct stat st;
  assert(fstat(fd, &st) == 0);
  printf("fstat=%ld\n", st.st_size);
  union {
    struct cmsghdr align;
    char bytes[CMSG_SPACE(sizeof(int))];
  } cmsg = { };
  struct iovec iov = { .iov_base = "R", .iov_len = 1 };
  struct msghdr msg = {
    .msg_iov = &iov,
    .msg_iovlen = 1,
    .msg_control = cmsg.bytes,
    .msg_controllen = sizeof(cmsg.bytes)
  };
  struct cmsghdr* c = CMSG_FIRSTHDR(&msg);
  c->cmsg_level = SOL_SOCKET;
  c->cmsg_type = SCM_RIGHTS;
  c->cmsg_len = CMSG_LEN(sizeof(fd));
  memcpy(CMSG_DATA(c), &fd, sizeof(fd));
  assert(sendmsg(sock, &msg, 0) == 1);
  char reply;
  if (gate) {
    struct pollfd wait = { .fd = sock, .events = POLLIN };
    if (poll(&wait, 1, 5000) > 0) (void)read(sock, &reply, 1);
    // Advance past the submitted wait point to release the writer.
    VkSemaphoreSignalInfo signal
        = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SIGNAL_INFO, .semaphore = gate, .value = 2 };
    CHECK(vkSignalSemaphore(device, &signal));
    CHECK(vkQueueWaitIdle(queue));
    vkDestroySemaphore(device, gate, NULL);
    vkDestroyFence(device, done, NULL);
  }
  (void)read(sock, &reply, 1);
  close(sock);
  close(fd);
  vkDestroyCommandPool(device, pool, NULL);
  vkDestroyImage(device, img, NULL);
  vkFreeMemory(device, memory, NULL);
  vkDestroyDevice(device, NULL);
  vkDestroyInstance(inst, NULL);
}
