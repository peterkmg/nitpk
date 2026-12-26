// Raw socket constants, SCM_RIGHTS result layout, and C ABI bindings.
namespace linux;

const AF_UNIX: i32 = 1;
const SOCK_STREAM: i32 = 1;
const SOCK_SEQPACKET: i32 = 5;
const SOCK_CLOEXEC: i32 = 0x80000;
const SOCK_NONBLOCK: i32 = 0x800;
const SHUT_WR: i32 = 1;
const SHUT_RDWR: i32 = 2;
const MSG_DONTWAIT: i32 = 0x40;
const MSG_NOSIGNAL: i32 = 0x4000;
const MSG_CMSG_CLOEXEC: i32 = 0x40000000;
const MAX_CMSG_FDS: i64 = 32;

struct ReceivedRights {
  cap: u64 = 0,
  count: i32 = 0,
  truncated: u32 = 0,
}

extern fn socket(domain: i32, kind: i32, protocol: i32) -> i32;

extern fn socketpair(domain: i32, kind: i32, protocol: i32, out: i32&) -> i32;

extern fn bind(fd: i32, addr: const UnixAddress&, len: u32) -> i32;

extern fn connect(fd: i32, addr: const UnixAddress&, len: u32) -> i32;

extern fn listen(fd: i32, backlog: i32) -> i32;

extern fn accept4(fd: i32, addr: u64, len: u64, flags: i32) -> i32;

extern fn shutdown(fd: i32, how: i32) -> i32;

extern fn recv(fd: i32, dst: u8&, len: u64, flags: i32) -> i64;

extern fn send(fd: i32, src: const u8&, len: u64, flags: i32) -> i64;

extern fn recv_rights(
  fd: i32,
  buf: u8&,
  len: u64,
  fds: i32&,
  rights: ReceivedRights&,
  flags: i32,
) -> i64 = "shim_recv_rights";

extern fn send_rights(
  fd: i32,
  buf: const u8&,
  len: u64,
  fds: const i32&,
  count: i64,
  flags: i32,
) -> i64 = "shim_send_rights";

extern fn peer_uid(fd: i32) -> i64 = "shim_peer_uid";

extern fn socket_send_buffer(fd: i32, bytes: i32) -> i32 = "shim_socket_send_buffer";
