#include "vulkan_shim.h"

struct shim_vk_scope {
  uint64_t stage;
  uint64_t access;
};

static_assert(sizeof(struct shim_vk_scope) == 16);

struct shim_vk_image_barrier {
  uint64_t image;
  int32_t old_layout;
  int32_t new_layout;
  struct shim_vk_scope source;
  struct shim_vk_scope destination;
};

static_assert(sizeof(struct shim_vk_image_barrier) == 48);

struct shim_vk_color_pass {
  uint32_t width;
  uint32_t height;
  int32_t layout;
  int32_t load_op;
};

static_assert(sizeof(struct shim_vk_color_pass) == 16);

struct shim_vk_copy_rect {
  uint32_t pitch;
  int32_t x;
  int32_t y;
  uint32_t width;
  uint32_t height;
};

static_assert(sizeof(struct shim_vk_copy_rect) == 20);

static VkResult create_command_pool(
    uint64_t device, uint32_t family, VkCommandPoolCreateFlags flags, void* out)
{
  const VkCommandPoolCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
    .flags = flags,
    .queueFamilyIndex = family,
  };

  VkCommandPool pool;
  const VkResult result = vkCreateCommandPool(VK_DISPATCH(VkDevice, device), &info, nullptr, &pool);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(pool));
  }

  return result;
}

int32_t shim_vk_create_command_pool(uint64_t device, uint32_t family, void* out)
{
  return create_command_pool(device, family, 0, out);
}

int32_t shim_vk_create_resettable_pool(uint64_t device, uint32_t family, void* out)
{
  return create_command_pool(device, family, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, out);
}

int32_t shim_vk_allocate_command_buffer(uint64_t device, uint64_t pool, void* out)
{
  const VkCommandBufferAllocateInfo info = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
    .commandPool = VK_HANDLE(VkCommandPool, pool),
    .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
    .commandBufferCount = 1,
  };

  VkCommandBuffer cmd;
  const VkResult result = vkAllocateCommandBuffers(VK_DISPATCH(VkDevice, device), &info, &cmd);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(cmd));
  }

  return result;
}

int32_t shim_vk_begin_reusable(uint64_t cmd)
{
  const VkCommandBufferBeginInfo info = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
    .flags = 0,
  };

  return vkBeginCommandBuffer(VK_DISPATCH(VkCommandBuffer, cmd), &info);
}

int32_t shim_vk_begin_commands(uint64_t cmd)
{
  const VkCommandBufferBeginInfo info = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
    .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
  };

  return vkBeginCommandBuffer(VK_DISPATCH(VkCommandBuffer, cmd), &info);
}

static VkImageMemoryBarrier2 image_barrier(const struct shim_vk_image_barrier* barrier)
{
  return (VkImageMemoryBarrier2) {
    .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
    .srcStageMask = barrier->source.stage,
    .srcAccessMask = barrier->source.access,
    .dstStageMask = barrier->destination.stage,
    .dstAccessMask = barrier->destination.access,
    .oldLayout = (VkImageLayout)barrier->old_layout,
    .newLayout = (VkImageLayout)barrier->new_layout,
    .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .image = VK_HANDLE(VkImage, barrier->image),
    .subresourceRange = shim_vk_color_range,
  };
}

void shim_vk_image_barrier(uint64_t cmd, uint64_t image, int32_t old_layout, int32_t new_layout,
                           const void* src, const void* dst)
{
  struct shim_vk_image_barrier input = {
    .image = image,
    .old_layout = old_layout,
    .new_layout = new_layout,
  };
  memcpy(&input.source, src, sizeof(input.source));
  memcpy(&input.destination, dst, sizeof(input.destination));

  const VkImageMemoryBarrier2 barrier = image_barrier(&input);

  const VkDependencyInfo dependency = {
    .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
    .imageMemoryBarrierCount = 1,
    .pImageMemoryBarriers = &barrier,
  };

  vkCmdPipelineBarrier2(VK_DISPATCH(VkCommandBuffer, cmd), &dependency);
}

void shim_vk_buffer_barrier(uint64_t cmd, uint64_t buffer, const void* src, const void* dst)
{
  struct shim_vk_scope source;
  struct shim_vk_scope destination;
  memcpy(&source, src, sizeof(source));
  memcpy(&destination, dst, sizeof(destination));

  const VkBufferMemoryBarrier2 barrier = {
    .sType = VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER_2,
    .srcStageMask = source.stage,
    .srcAccessMask = source.access,
    .dstStageMask = destination.stage,
    .dstAccessMask = destination.access,
    .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .buffer = VK_HANDLE(VkBuffer, buffer),
    .size = VK_WHOLE_SIZE,
  };

  const VkDependencyInfo dependency = {
    .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
    .bufferMemoryBarrierCount = 1,
    .pBufferMemoryBarriers = &barrier,
  };

  vkCmdPipelineBarrier2(VK_DISPATCH(VkCommandBuffer, cmd), &dependency);
}

void shim_vk_begin_color_rendering(
    uint64_t cmd, uint64_t view, const void* pass_in, const void* color)
{
  struct shim_vk_color_pass pass;
  memcpy(&pass, pass_in, sizeof(pass));

  VkRenderingAttachmentInfo attachment = {
    .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
    .imageView = VK_HANDLE(VkImageView, view),
    .imageLayout = (VkImageLayout)pass.layout,
    .loadOp = (VkAttachmentLoadOp)pass.load_op,
    .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
  };

  memcpy(attachment.clearValue.color.float32, color, sizeof(attachment.clearValue.color.float32));

  const VkRenderingInfo info = {
    .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
    .renderArea.extent = { pass.width, pass.height },
    .layerCount = 1,
    .colorAttachmentCount = 1,
    .pColorAttachments = &attachment,
  };

  vkCmdBeginRendering(VK_DISPATCH(VkCommandBuffer, cmd), &info);
}

void shim_vk_clear_color_rect(
    uint64_t cmd, int32_t x, int32_t y, uint32_t width, uint32_t height, const void* color)
{
  VkClearAttachment attachment = { .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT };
  memcpy(attachment.clearValue.color.float32, color, sizeof(attachment.clearValue.color.float32));

  const VkClearRect rect = { .rect = { { x, y }, { width, height } }, .layerCount = 1 };
  vkCmdClearAttachments(VK_DISPATCH(VkCommandBuffer, cmd), 1, &attachment, 1, &rect);
}

void shim_vk_copy_image_to_buffer(
    uint64_t cmd, uint64_t image, int32_t layout, uint64_t buffer, uint32_t width, uint32_t height)
{
  const VkBufferImageCopy copy = {
    .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
    .imageExtent = { width, height, 1 },
  };

  vkCmdCopyImageToBuffer(
      VK_DISPATCH(VkCommandBuffer, cmd), VK_HANDLE(VkImage, image), (VkImageLayout)layout,
      VK_HANDLE(VkBuffer, buffer), 1, &copy);
}

void shim_vk_copy_buffer_to_image(
    uint64_t cmd, uint64_t buffer, uint64_t image, int32_t layout, uint32_t width, uint32_t height)
{
  const VkBufferImageCopy copy = {
    .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
    .imageExtent = { width, height, 1 },
  };

  vkCmdCopyBufferToImage(
      VK_DISPATCH(VkCommandBuffer, cmd), VK_HANDLE(VkBuffer, buffer), VK_HANDLE(VkImage, image),
      (VkImageLayout)layout, 1, &copy);
}

void shim_vk_copy_buffer_rect(
    uint64_t cmd, uint64_t buffer, uint64_t image, int32_t layout, const void* packed)
{
  struct shim_vk_copy_rect region;
  memcpy(&region, packed, sizeof(region));

  const VkBufferImageCopy copy = {
    .bufferOffset = ((uint64_t)region.y * region.pitch + (uint32_t)region.x) * 4,
    .bufferRowLength = region.pitch,
    .imageOffset = { region.x, region.y, 0 },
    .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
    .imageExtent = { region.width, region.height, 1 },
  };

  vkCmdCopyBufferToImage(
      VK_DISPATCH(VkCommandBuffer, cmd), VK_HANDLE(VkBuffer, buffer), VK_HANDLE(VkImage, image),
      (VkImageLayout)layout, 1, &copy);
}

void shim_vk_copy_color_image(
    uint64_t cmd, uint64_t src, uint64_t dst, uint32_t width, uint32_t height)
{
  const VkImageCopy copy = {
    .srcSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
    .dstSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
    .extent = { width, height, 1 },
  };

  vkCmdCopyImage(
      VK_DISPATCH(VkCommandBuffer, cmd), VK_HANDLE(VkImage, src),
      VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_HANDLE(VkImage, dst),
      VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &copy);
}

void shim_vk_set_viewport(uint64_t cmd, uint32_t width, uint32_t height)
{
  const VkViewport viewport = { .width = (float)width, .height = (float)height, .maxDepth = 1.0f };
  vkCmdSetViewport(VK_DISPATCH(VkCommandBuffer, cmd), 0, 1, &viewport);
}

void shim_vk_set_scissor(uint64_t cmd, int32_t x, int32_t y, uint32_t width, uint32_t height)
{
  const VkRect2D rect = { { x, y }, { width, height } };
  vkCmdSetScissor(VK_DISPATCH(VkCommandBuffer, cmd), 0, 1, &rect);
}

void shim_vk_push_effect(uint64_t cmd, uint64_t layout, uint64_t address)
{
  vkCmdPushConstants(VK_DISPATCH(VkCommandBuffer, cmd), VK_HANDLE(VkPipelineLayout, layout),
                     VK_SHADER_STAGE_FRAGMENT_BIT, 40, sizeof(address), &address);
}

void shim_vk_push_sampler(uint64_t cmd, uint64_t layout, uint64_t sampler, uint64_t view)
{
  const VkDescriptorImageInfo image = {
    .sampler = VK_HANDLE(VkSampler, sampler),
    .imageView = VK_HANDLE(VkImageView, view),
    .imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
  };

  const VkWriteDescriptorSet write = {
    .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
    .descriptorCount = 1,
    .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    .pImageInfo = &image,
  };

  vkCmdPushDescriptorSet(
      VK_DISPATCH(VkCommandBuffer, cmd), VK_PIPELINE_BIND_POINT_GRAPHICS,
      VK_HANDLE(VkPipelineLayout, layout), 0, 1, &write);
}

void shim_vk_image_barriers2(uint64_t cmd, const void* first_in, const void* second_in)
{
  struct shim_vk_image_barrier inputs[2];
  memcpy(&inputs[0], first_in, sizeof(inputs[0]));
  memcpy(&inputs[1], second_in, sizeof(inputs[1]));

  const VkImageMemoryBarrier2 barriers[2] = {
    image_barrier(&inputs[0]),
    image_barrier(&inputs[1]),
  };

  const VkDependencyInfo dependency = {
    .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
    .imageMemoryBarrierCount = 2,
    .pImageMemoryBarriers = barriers,
  };

  vkCmdPipelineBarrier2(VK_DISPATCH(VkCommandBuffer, cmd), &dependency);
}
