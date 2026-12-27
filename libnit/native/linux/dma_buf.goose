// Linux DMA-BUF reservation fences and device identity.
namespace linux;

extern fn dma_buf_read_fence(fd: i32) -> i32 = "shim_dma_buf_read_fence";

extern fn dma_buf_add_reader(fd: i32, fence: i32) -> i32 = "shim_dma_buf_add_reader";

extern fn sync_file_status(fd: i32) -> i32 = "shim_sync_file_status";

extern fn device_number(major_id: u32, minor_id: u32) -> u64 = "shim_device_number";
