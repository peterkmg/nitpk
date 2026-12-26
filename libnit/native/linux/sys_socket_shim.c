#define _GNU_SOURCE
#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

/* Linux SCM_MAX_FD, documented in unix(7). */
constexpr int max_rights = 253;

struct shim_received_rights {
  uint64_t cap;
  int32_t count;
  uint32_t truncated;
};

// clang-format off
static_assert(sizeof(int) == sizeof(int32_t), "SCM_RIGHTS descriptor width");
static_assert(sizeof(struct shim_received_rights) == 16, "ReceivedRights size");
static_assert(offsetof(struct shim_received_rights, count) == 8, "ReceivedRights count offset");
static_assert(offsetof(struct shim_received_rights, truncated) == 12, "ReceivedRights truncated offset");
// clang-format on

int64_t shim_recv_rights(
    int32_t fd, uint8_t* buf, uint64_t len, void* out_fds, void* out_rights, int32_t flags)
{
  struct shim_received_rights in_rights;
  memcpy(&in_rights, out_rights, sizeof(in_rights));

  alignas(struct cmsghdr) unsigned char control[CMSG_SPACE(max_rights * sizeof(int))];

  const size_t control_slots
      = in_rights.cap < (uint64_t)max_rights ? (size_t)in_rights.cap : max_rights;

  struct iovec iov = { .iov_base = buf, .iov_len = len };

  struct msghdr msg = {
    .msg_iov = &iov,
    .msg_iovlen = 1,
    .msg_control = control,
    .msg_controllen = control_slots > 0 ? CMSG_SPACE(control_slots * sizeof(int)) : 0,
  };

  const ssize_t received = recvmsg(fd, &msg, flags);
  if (received < 0) {
    return -1;
  }

  struct shim_received_rights rights = {
    .cap = in_rights.cap,
    .truncated = (msg.msg_flags & MSG_CTRUNC) != 0,
  };

  unsigned char* out = out_fds;

  for (struct cmsghdr* header = CMSG_FIRSTHDR(&msg); header; header = CMSG_NXTHDR(&msg, header)) {
    const size_t remaining = msg.msg_controllen - ((unsigned char*)header - control);

    if (header->cmsg_len < CMSG_LEN(0) || header->cmsg_len > remaining) {
      rights.truncated = true;
      break;
    }

    if (header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS) {
      continue;
    }

    const unsigned char* data = CMSG_DATA(header);
    const size_t size = header->cmsg_len - CMSG_LEN(0);

    for (size_t offset = 0; offset + sizeof(int) <= size; offset += sizeof(int)) {
      int descriptor;

      memcpy(&descriptor, data + offset, sizeof(descriptor));

      if ((size_t)rights.count == control_slots) {
        close(descriptor);
        rights.truncated = true;
      } else {
        memcpy(out + (size_t)rights.count * sizeof(descriptor), &descriptor, sizeof(descriptor));
        ++rights.count;
      }
    }
  }

  memcpy(out_rights, &rights, sizeof(rights));

  return received;
}

int64_t shim_send_rights(
    int32_t fd, const uint8_t* buf, uint64_t len, const void* fds, int64_t count, int32_t flags)
{
  if (count <= 0 || count > max_rights) {
    errno = EINVAL;
    return -1;
  }

  const size_t size = (size_t)count * sizeof(int);
  alignas(struct cmsghdr) unsigned char control[CMSG_SPACE(max_rights * sizeof(int))];

  memset(control, 0, CMSG_SPACE(size));

  struct iovec iov = { .iov_base = (void*)buf, .iov_len = len };

  struct msghdr msg = {
    .msg_iov = &iov,
    .msg_iovlen = 1,
    .msg_control = control,
    .msg_controllen = CMSG_SPACE(size),
  };

  struct cmsghdr* header = CMSG_FIRSTHDR(&msg);
  header->cmsg_level = SOL_SOCKET;
  header->cmsg_type = SCM_RIGHTS;
  header->cmsg_len = CMSG_LEN(size);

  memcpy(CMSG_DATA(header), fds, size);

  return sendmsg(fd, &msg, flags);
}

int64_t shim_peer_uid(int32_t fd)
{
  struct ucred peer;
  socklen_t len = sizeof(peer);

  if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &len) != 0 || len != sizeof(peer)) {
    return -1;
  }

  return peer.uid;
}

int32_t shim_socket_send_buffer(int32_t fd, int32_t bytes)
{
  if (setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bytes, sizeof(bytes)) != 0) {
    return -1;
  }

  int actual;
  socklen_t size = sizeof(actual);
  if (getsockopt(fd, SOL_SOCKET, SO_SNDBUF, &actual, &size) != 0 || size != sizeof(actual)) {
    return -1;
  }

  return actual;
}
