#define _GNU_SOURCE
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

uint64_t shim_mmap_anon(uint64_t len)
{
  if (len == 0) {
    return 0;
  }

  void* ptr = mmap(NULL, (size_t)len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (ptr == MAP_FAILED) {
    return 0;
  }

  return (uint64_t)(uintptr_t)ptr;
}

int32_t shim_munmap_anon(uint64_t addr, uint64_t len)
{
  if (addr == 0 || len == 0) {
    return 0;
  }

  return munmap((void*)(uintptr_t)addr, (size_t)len);
}

int64_t shim_pread_mapped(int32_t fd, uint64_t addr, uint64_t dst_off, uint64_t len,
                          int64_t file_off)
{
  unsigned char* dst = (unsigned char*)(uintptr_t)addr + dst_off;
  return (int64_t)pread(fd, dst, (size_t)len, (off_t)file_off);
}

void shim_write_mapped(uint64_t addr, uint64_t dst_off, const uint8_t* src, uint64_t len)
{
  if (len == 0) {
    return;
  }

  memcpy((unsigned char*)(uintptr_t)addr + dst_off, src, (size_t)len);
}

void shim_read_mapped(uint64_t addr, uint64_t src_off, uint8_t* dst, uint64_t len)
{
  if (len == 0) {
    return;
  }

  memcpy(dst, (const unsigned char*)(uintptr_t)addr + src_off, (size_t)len);
}
