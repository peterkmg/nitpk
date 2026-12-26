#include "vulkan_shim.h"

struct shim_vk_color_config {
  int32_t format;
  int32_t topology;
  int32_t src;
  int32_t dst;
};

static_assert(sizeof(struct shim_vk_color_config) == 16);

int32_t shim_vk_create_shader(uint64_t device, const uint8_t* code, uint64_t code_bytes,
                              void* scratch, uint64_t scratch_bytes, void* out)
{
  if (code_bytes == 0 || code_bytes > SIZE_MAX || code_bytes % sizeof(uint32_t) != 0) {
    return VK_ERROR_INITIALIZATION_FAILED;
  }

  const uint64_t needed = code_bytes + alignof(uint32_t) - 1;
  if (scratch_bytes < needed) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  uint32_t* words = shim_vk_align_ptr(scratch, alignof(uint32_t));
  memcpy(words, code, (size_t)code_bytes);

  const VkShaderModuleCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
    .codeSize = (size_t)code_bytes,
    .pCode = words,
  };

  VkShaderModule shader;
  const VkResult status
      = vkCreateShaderModule(VK_DISPATCH(VkDevice, device), &info, nullptr, &shader);

  if (status == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(shader));
  }

  return status;
}

int32_t shim_vk_create_sampler(uint64_t device, int32_t filter, int32_t address, void* out)
{
  const VkSamplerCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
    .magFilter = (VkFilter)filter,
    .minFilter = (VkFilter)filter,
    .addressModeU = (VkSamplerAddressMode)address,
    .addressModeV = (VkSamplerAddressMode)address,
    .addressModeW = (VkSamplerAddressMode)address,
  };

  VkSampler sampler;
  const VkResult status = vkCreateSampler(VK_DISPATCH(VkDevice, device), &info, nullptr, &sampler);

  if (status == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(sampler));
  }

  return status;
}

int32_t shim_vk_create_sampler_layout(uint64_t device, void* out)
{
  const VkDescriptorSetLayoutBinding binding = {
    .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    .descriptorCount = 1,
    .stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT,
  };

  const VkDescriptorSetLayoutCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
    .flags = VK_DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT,
    .bindingCount = 1,
    .pBindings = &binding,
  };

  VkDescriptorSetLayout layout;
  const VkResult status
      = vkCreateDescriptorSetLayout(VK_DISPATCH(VkDevice, device), &info, nullptr, &layout);

  if (status == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(layout));
  }

  return status;
}

int32_t shim_vk_create_pipeline_layout(
    uint64_t device, uint64_t bindings, uint32_t vertex_bytes, void* out, bool effect)
{
  const VkDescriptorSetLayout set = VK_HANDLE(VkDescriptorSetLayout, bindings);
  const VkPushConstantRange ranges[] = {
    { VK_SHADER_STAGE_VERTEX_BIT, 0, vertex_bytes },
    { VK_SHADER_STAGE_FRAGMENT_BIT, 40, sizeof(VkDeviceAddress) },
  };

  const VkPipelineLayoutCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
    .setLayoutCount = 1,
    .pSetLayouts = &set,
    .pushConstantRangeCount = effect ? 2 : 1,
    .pPushConstantRanges = ranges,
  };

  VkPipelineLayout layout;
  const VkResult status
      = vkCreatePipelineLayout(VK_DISPATCH(VkDevice, device), &info, nullptr, &layout);

  if (status == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(layout));
  }

  return status;
}

int32_t shim_vk_create_color_pipeline(uint64_t device, uint64_t layout, uint64_t vertex,
                                      uint64_t fragment, const void* config, void* out)
{
  struct shim_vk_color_config state;
  memcpy(&state, config, sizeof(state));

  const VkFormat color = (VkFormat)state.format;

  const VkPipelineRenderingCreateInfo rendering = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
    .colorAttachmentCount = 1,
    .pColorAttachmentFormats = &color,
  };

  const VkPipelineShaderStageCreateInfo stages[] = {
    {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
      .stage = VK_SHADER_STAGE_VERTEX_BIT,
      .module = VK_HANDLE(VkShaderModule, vertex),
      .pName = "main",
    },
    {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
      .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
      .module = VK_HANDLE(VkShaderModule, fragment),
      .pName = "main",
    },
  };

  const VkPipelineVertexInputStateCreateInfo input = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
  };

  const VkPipelineInputAssemblyStateCreateInfo assembly = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
    .topology = (VkPrimitiveTopology)state.topology,
  };

  const VkPipelineViewportStateCreateInfo viewport = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
    .viewportCount = 1,
    .scissorCount = 1,
  };

  const VkPipelineRasterizationStateCreateInfo raster = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
    .lineWidth = 1.0f,
  };

  const VkPipelineMultisampleStateCreateInfo sampling = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
    .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT,
  };

  const VkPipelineColorBlendAttachmentState attachment = {
    .blendEnable = VK_TRUE,
    .srcColorBlendFactor = (VkBlendFactor)state.src,
    .dstColorBlendFactor = (VkBlendFactor)state.dst,
    .srcAlphaBlendFactor = (VkBlendFactor)state.src,
    .dstAlphaBlendFactor = (VkBlendFactor)state.dst,
    .colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT | VK_COLOR_COMPONENT_B_BIT
        | VK_COLOR_COMPONENT_A_BIT,
  };

  const VkPipelineColorBlendStateCreateInfo blend = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
    .attachmentCount = 1,
    .pAttachments = &attachment,
  };

  const VkDynamicState states[] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };

  const VkPipelineDynamicStateCreateInfo dynamic = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
    .dynamicStateCount = 2,
    .pDynamicStates = states,
  };

  const VkGraphicsPipelineCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
    .pNext = &rendering,
    .stageCount = 2,
    .pStages = stages,
    .pVertexInputState = &input,
    .pInputAssemblyState = &assembly,
    .pViewportState = &viewport,
    .pRasterizationState = &raster,
    .pMultisampleState = &sampling,
    .pColorBlendState = &blend,
    .pDynamicState = &dynamic,
    .layout = VK_HANDLE(VkPipelineLayout, layout),
  };

  VkPipeline pipeline;
  const VkResult status = vkCreateGraphicsPipelines(
      VK_DISPATCH(VkDevice, device), VK_NULL_HANDLE, 1, &info, nullptr, &pipeline);

  if (status == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(pipeline));
  }

  return status;
}
