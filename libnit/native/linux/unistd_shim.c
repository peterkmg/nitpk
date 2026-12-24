#define _GNU_SOURCE // Required for Linux pipe2(2) on glibc.
#define _FILE_OFFSET_BITS 64
#include <stdint.h>
#include <unistd.h>

int32_t shim_access(const uint8_t* path, int32_t mode)
{
  return access((const char*)path, mode);
}

int32_t shim_unlink(const uint8_t* path)
{
  return unlink((const char*)path);
}

int32_t shim_pipe2(int32_t* out, int32_t flags)
{
  return pipe2(out, flags);
}

int64_t shim_read(int32_t fd, uint8_t* out, uint64_t len)
{
  return (int64_t)read(fd, out, (size_t)len);
}

int64_t shim_write(int32_t fd, const uint8_t* input, uint64_t count)
{
  return (int64_t)write(fd, input, (size_t)count);
}

int64_t shim_pread(int32_t fd, uint8_t* out, uint64_t len, int64_t offset)
{
  return (int64_t)pread(fd, out, (size_t)len, (off_t)offset);
}

int64_t shim_pwrite(int32_t fd, const uint8_t* input, uint64_t count, int64_t offset)
{
  return (int64_t)pwrite(fd, input, (size_t)count, (off_t)offset);
}
