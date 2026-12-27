// Dedicated-session atomic KMS probe. The device must be explicitly selected.

import drm from "../../native/drm";
import kms from "../../src/backend/kms";
import linux from "../../native";
import seat from "../../native/seat";

import os;
import std;

import .sequence;

fn wait_for(handle: u64, event: u8&, expected: u8) -> bool {
  let end = clock_ns() + 15_000_000_000;
  while event == 0 && clock_ns() < end {
    guard seat::dispatch(handle, 500) >= 0 else { return false; }
  }

  return event == expected;
}

fn session(path: const u8[:], connector: u32) -> bool {
  var event: u8 = 0;
  let handle = seat::open(event);
  guard handle != 0 else { return false; }
  defer seat::close(handle);

  guard wait_for(handle, event, seat::ENABLED) else { return false; }
  event = 0;
  var fd: i32 = -1;
  let id = seat::open_device(handle, path[0], fd);
  guard id >= 0 else { return false; }

  let ok = exercise(fd, handle, event, connector, true)
    && exercise(fd, handle, event, connector, false);
  let closed = seat::close_device(handle, id);
  let local = linux::close(fd);
  return ok && closed == 0 && local == 0;
}

fn resume(handle: u64, event: u8&, fd: i32) -> bool {
  event = 0;
  guard seat::disable(handle) == 0 else { return false; }
  print("Seat disabled");
  guard wait_for(handle, event, seat::ENABLED) else { return false; }
  event = 0;
  guard drm::is_master(fd) == 1 else { return false; }
  print("Seat resumed with DRM master");
  return true;
}

fn main() {
  let argv = args();
  if argv.len != 5 || argv[1] != "--card" || argv[2].len == 0 || argv[3] != "--connector" {
    print("Usage: kms --card /dev/dri/cardN --connector ID (dedicated session only)");
    exit(2);
  }

  let connector, valid = parse_uint(argv[4], 10);
  guard valid && connector > 0 && connector <= 0xFFFFFFFF else {
    print("Invalid connector ID");
    exit(2);
  }

  var path: u8[>..] = [];
  path.append(argv[2]);
  path.push(0);
  guard session(path, connector as u32) else {
    print("KMS probe failed");
    exit(1);
  }
  print("KMS probe passed");
}
