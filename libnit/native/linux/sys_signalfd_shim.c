#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/signalfd.h>
#include <unistd.h>

int32_t shim_signalfd_create(const void* signal_numbers, uint64_t count, int32_t flags)
{
  sigset_t mask;
  if (sigemptyset(&mask) < 0) {
    return -1;
  }

  const unsigned char* numbers = signal_numbers;

  for (uint64_t i = 0; i < count; ++i) {
    int32_t number;
    memcpy(&number, numbers + i * sizeof(number), sizeof(number));

    if (sigaddset(&mask, number) < 0) {
      return -1;
    }
  }

  sigset_t previous;
  if (sigprocmask(SIG_BLOCK, &mask, &previous) < 0) {
    return -1;
  }

  const int fd = signalfd(-1, &mask, flags);
  if (fd < 0) {
    const int error = errno;
    sigprocmask(SIG_SETMASK, &previous, nullptr);
    errno = error;
  }

  return fd;
}

int32_t shim_read_signal_record(int32_t fd)
{
  struct signalfd_siginfo record;

  const ssize_t count = read(fd, &record, sizeof(record));
  if (count < 0) {
    return -1;
  }

  return count == (ssize_t)sizeof(record);
}
