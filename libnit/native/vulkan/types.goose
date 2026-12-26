// Core Vulkan handle aliases, constants, synchronization scopes, and string helpers.
namespace vulkan;

// Handles cross the C boundary as u64 tokens. The C shims assert 64-bit pointer/handle ABI.
type Instance = u64;
type PhysicalDevice = u64;
type Device = u64;
type Queue = u64;
type Image = u64;
type ImageView = u64;
type Buffer = u64;
type Memory = u64;
type CommandPool = u64;
type CommandBuffer = u64;
type Fence = u64;
type Semaphore = u64;
type Surface = u64;
type Swapchain = u64;
type Shader = u64;
type Sampler = u64;
type SetLayout = u64;
type PipelineLayout = u64;
type Pipeline = u64;
type QueryPool = u64;

const WAIT_FOREVER: u64 = 0xffffffffffffffff;
const SUCCESS: i32 = 0;
const NOT_READY: i32 = 1;
const TIMEOUT: i32 = 2;
const INCOMPLETE: i32 = 5;
const ERROR_INITIALIZATION_FAILED: i32 = -3;
const ERROR_DEVICE_LOST: i32 = -4;
const ERROR_EXTENSION_NOT_PRESENT: i32 = -7;
const ERROR_INCOMPATIBLE_DRIVER: i32 = -9;
const SUBOPTIMAL: i32 = 1000001003;
const OUT_OF_DATE: i32 = -1000001004;
const SURFACE_LOST: i32 = -1000000000;

const API_1_3: u32 = (1 << 22) | (3 << 12);
const API_1_4: u32 = (1 << 22) | (4 << 12);

const FORMAT_RGBA8_UNORM: i32 = 37;
const FORMAT_BGRA8_UNORM: i32 = 44;

const QUEUE_GRAPHICS: u32 = 1;
const QUEUE_COMPUTE: u32 = 2;
const QUEUE_TRANSFER: u32 = 4;

const IMAGE_TRANSFER_SRC: u32 = 1;
const IMAGE_TRANSFER_DST: u32 = 2;
const IMAGE_SAMPLED: u32 = 4;
const IMAGE_COLOR_ATTACHMENT: u32 = 0x10;

const BUFFER_SHADER_DEVICE_ADDRESS: u32 = 0x00020000;
const BUFFER_TRANSFER_SRC: u32 = 1;
const BUFFER_TRANSFER_DST: u32 = 2;

const MEMORY_DEVICE_LOCAL: u32 = 1;
const MEMORY_HOST_VISIBLE: u32 = 2;
const MEMORY_HOST_COHERENT: u32 = 4;
const MEMORY_HOST_CACHED: u32 = 8;

const LOAD_OP_LOAD: i32 = 0;
const LOAD_OP_CLEAR: i32 = 1;
const LOAD_OP_DONT_CARE: i32 = 2;

const LAYOUT_UNDEFINED: i32 = 0;
const LAYOUT_COLOR_ATTACHMENT: i32 = 2;
const LAYOUT_SHADER_READ: i32 = 5;
const LAYOUT_TRANSFER_SRC: i32 = 6;
const LAYOUT_TRANSFER_DST: i32 = 7;
const LAYOUT_PRESENT: i32 = 1000001002;

const STAGE_NONE: u64 = 0;
const STAGE_TOP_OF_PIPE: u64 = 0x1;
const STAGE_FRAGMENT: u64 = 0x80;
const STAGE_COLOR_OUTPUT: u64 = 0x400;
const STAGE_HOST: u64 = 0x4000;
const STAGE_ALL_COMMANDS: u64 = 0x10000;
const STAGE_COPY: u64 = 0x100000000;

const ACCESS_NONE: u64 = 0;
const ACCESS_COLOR_READ: u64 = 0x80;
const ACCESS_COLOR_WRITE: u64 = 0x100;
const ACCESS_TRANSFER_READ: u64 = 0x800;
const ACCESS_TRANSFER_WRITE: u64 = 0x1000;
const ACCESS_HOST_READ: u64 = 0x2000;
const ACCESS_SAMPLED_READ: u64 = 0x100000000;

const SWIZZLE_IDENTITY: i32 = 0;
const SWIZZLE_ONE: i32 = 2;

const FILTER_NEAREST: i32 = 0;
const ADDRESS_CLAMP_TO_EDGE: i32 = 2;
const TOPOLOGY_TRIANGLE_STRIP: i32 = 4;
const BLEND_ONE: i32 = 1;
const BLEND_ONE_MINUS_SRC_ALPHA: i32 = 7;

const BIND_POINT_GRAPHICS: i32 = 0;
const SHADER_STAGE_VERTEX: u32 = 1;

const COLOR_SPACE_SRGB_NONLINEAR: i32 = 0;
const VARIABLE_EXTENT: u32 = 0xffffffff;
const ALPHA_OPAQUE: u32 = 1;
const FIFO: i32 = 2;

const EXT_KHR_SURFACE = "VK_KHR_surface";
const EXT_KHR_WAYLAND_SURFACE = "VK_KHR_wayland_surface";
const EXT_KHR_GET_SURFACE_CAPABILITIES_2 = "VK_KHR_get_surface_capabilities2";
const EXT_KHR_SURFACE_MAINTENANCE_1 = "VK_KHR_surface_maintenance1";
const EXT_KHR_SWAPCHAIN = "VK_KHR_swapchain";
const EXT_KHR_SWAPCHAIN_MAINTENANCE_1 = "VK_KHR_swapchain_maintenance1";
const EXT_KHR_CALIBRATED_TIMESTAMPS = "VK_KHR_calibrated_timestamps";
const EXT_EXT_CALIBRATED_TIMESTAMPS = "VK_EXT_calibrated_timestamps";
const EXT_KHR_EXTERNAL_SEMAPHORE_FD = "VK_KHR_external_semaphore_fd";

// Synchronization2 stage and access masks passed together to the barrier shims.
struct Scope {
  stage: u64,
  access: u64,
}

const UNUSED = Scope { STAGE_NONE, ACCESS_NONE };

const COLOR_WRITE = Scope { STAGE_COLOR_OUTPUT, ACCESS_COLOR_WRITE };

const COLOR_BLEND = Scope { STAGE_COLOR_OUTPUT, ACCESS_COLOR_READ | ACCESS_COLOR_WRITE };

const COPY_READ = Scope { STAGE_COPY, ACCESS_TRANSFER_READ };

const COPY_WRITE = Scope { STAGE_COPY, ACCESS_TRANSFER_WRITE };

const HOST_READ = Scope { STAGE_HOST, ACCESS_HOST_READ };

const SAMPLE_READ = Scope { STAGE_FRAGMENT, ACCESS_SAMPLED_READ };

// Packs a Vulkan API version word from variant, major, minor, and patch components.
//
// **Parameters**
//
// - `variant`: API variant bits (0 for standard Vulkan).
// - `major`: Major API version.
// - `minor`: Minor API version.
// - `patch`: Patch API version.
//
// **Returns**
//
// Packed 32-bit Vulkan API version word.
fn make_api_version(variant: u32, major: u32, minor: u32, patch: u32) -> u32 {
  ((variant & 0x7) << 29) | ((major & 0x7f) << 22) | ((minor & 0x3ff) << 12) | (patch & 0xfff)
}

// Extracts the API variant field from a packed Vulkan version word.
//
// **Parameters**
//
// - `version`: Packed Vulkan API version.
//
// **Returns**
//
// 3-bit API variant (0 for standard Vulkan).
fn api_variant(version: u32) -> u32 {
  version >> 29
}

// Extracts the major version field from a packed Vulkan version word.
//
// **Parameters**
//
// - `version`: Packed Vulkan API version.
//
// **Returns**
//
// 7-bit major API version.
fn api_major(version: u32) -> u32 {
  (version >> 22) & 0x7f
}

// Extracts the minor version field from a packed Vulkan version word.
//
// **Parameters**
//
// - `version`: Packed Vulkan API version.
//
// **Returns**
//
// 10-bit minor API version.
fn api_minor(version: u32) -> u32 {
  (version >> 12) & 0x3ff
}

// Extracts the patch version field from a packed Vulkan version word.
//
// **Parameters**
//
// - `version`: Packed Vulkan API version.
//
// **Returns**
//
// 12-bit patch API version.
fn api_patch(version: u32) -> u32 {
  version & 0xfff
}

// Checks for Vulkan 1.4 or later in the standard API variant.
//
// **Parameters**
//
// - `version`: Packed Vulkan API version.
//
// **Returns**
//
// `true` for a supported Vulkan 1.4+ standard-variant version, `false` otherwise.
fn supports_1_4(version: u32) -> bool {
  api_variant(version) == 0 && version >= API_1_4
}

// Borrows the text in a fixed-size Vulkan property.
//
// **Parameters**
//
// - `bytes` — Property bytes, possibly NUL-padded.
//
// **Returns**
//
// Slice up to the first NUL, or the whole input if none occurs.
fn property_text(bytes: const u8[:]) -> const u8[:] {
  for byte, i in bytes {
    if byte == 0 { return bytes[..i]; }
  }

  return bytes;
}

// Appends a NUL-terminated Vulkan extension name to a packed extension list buffer.
//
// **Parameters**
//
// - `buf` — Buffer collecting consecutive NUL-terminated extension names.
// - `name` — Extension name without trailing NUL.
fn append_extension(buf: u8[>..]&, name: const u8[:]) {
  buf.append(name);
  buf.push(0);
}
