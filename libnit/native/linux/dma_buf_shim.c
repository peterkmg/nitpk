#include <linux/dma-buf.h>
#include <linux/sync_file.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <sys/sysmacros.h>

int32_t shim_dma_buf_read_fence(int32_t fd)
{
  struct dma_buf_export_sync_file arg = { .flags = DMA_BUF_SYNC_READ, .fd = -1 };
  return ioctl(fd, DMA_BUF_IOCTL_EXPORT_SYNC_FILE, &arg) == 0 ? arg.fd : -1;
}

int32_t shim_dma_buf_add_reader(int32_t fd, int32_t fence)
{
  struct dma_buf_import_sync_file arg = { .flags = DMA_BUF_SYNC_READ, .fd = fence };
  return ioctl(fd, DMA_BUF_IOCTL_IMPORT_SYNC_FILE, &arg);
}

int32_t shim_sync_file_status(int32_t fd)
{
  struct sync_file_info arg = { };
  return ioctl(fd, SYNC_IOC_FILE_INFO, &arg) == 0 ? arg.status : -1;
}

uint64_t shim_device_number(uint32_t major_id, uint32_t minor_id)
{
  return makedev(major_id, minor_id);
}
