#define _POSIX_C_SOURCE 200809L
#define _FILE_OFFSET_BITS 64
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>

struct shim_file_status {
  uint64_t inode;
  uint64_t device;
  int64_t size;
  uint32_t uid;
  uint32_t mode;
};

static_assert(offsetof(struct shim_file_status, device) == 8, "FileStatus device offset");
static_assert(offsetof(struct shim_file_status, size) == 16, "FileStatus size offset");
static_assert(offsetof(struct shim_file_status, uid) == 24, "FileStatus uid offset");
static_assert(offsetof(struct shim_file_status, mode) == 28, "FileStatus mode offset");
static_assert(sizeof(struct shim_file_status) == 32, "FileStatus size");

static void write_file_status(void* out, const struct stat* status)
{
  const struct shim_file_status record = {
    .inode = status->st_ino,
    .device = status->st_dev,
    .size = status->st_size,
    .uid = status->st_uid,
    .mode = status->st_mode,
  };

  memcpy(out, &record, sizeof(record));
}

int32_t shim_fstat(int32_t fd, void* out)
{
  struct stat status;

  const int result = fstat(fd, &status);
  if (result == 0) {
    write_file_status(out, &status);
  }

  return result;
}

int32_t shim_fstatat(int32_t fd, const uint8_t* path, int32_t flags, void* out)
{
  struct stat status;

  const int result = fstatat(fd, (const char*)path, &status, flags);
  if (result == 0) {
    write_file_status(out, &status);
  }

  return result;
}
