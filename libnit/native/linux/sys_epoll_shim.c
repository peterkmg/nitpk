#include <stdint.h>
#include <string.h>
#include <sys/epoll.h>

constexpr uint64_t max_epoll_batch = 64;

int32_t shim_epoll_ctl(int32_t epfd, int32_t op, int32_t fd, uint32_t events, uint64_t tag)
{
  struct epoll_event event = { .events = events, .data.u64 = tag };

  return epoll_ctl(epfd, op, fd, &event);
}

int32_t shim_epoll_wait(int32_t epfd, void* out, uint64_t cap, int32_t timeout_ms)
{
  struct epoll_event events[max_epoll_batch];

  if (cap > max_epoll_batch) {
    cap = max_epoll_batch;
  }

  const int count = epoll_wait(epfd, events, (int)cap, timeout_ms);

  /* each output record is a native-endian uint64_t tag followed by a uint32_t mask. */
  unsigned char* record = out;

  for (int i = 0; i < count; ++i) {
    const uint64_t tag = events[i].data.u64;
    const uint32_t mask = events[i].events;

    memcpy(record, &tag, sizeof(tag));
    memcpy(record + sizeof(tag), &mask, sizeof(mask));

    record += sizeof(tag) + sizeof(mask);
  }

  return count;
}
