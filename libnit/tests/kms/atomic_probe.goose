// Dedicated-session atomic KMS probe. The device must be explicitly selected.

import drm from "../../native/drm";
import kms from "../../src/backend/kms";
import linux from "../../native";
import seat from "../../native/seat";

import os;
import std;

import .sequence;

fn wait_for(handle: u64, expected: u8) -> bool {
  let end = clock_ns() + 15_000_000_000;
  while clock_ns() < end {
    let event = seat::take_event();
    if event != 0 { return event == expected; }

    guard seat::dispatch(handle, 500) >= 0 else { return false; }
  }

  return false;
}

fn run_device(handle: u64, path: const u8[:], connector: u32, switch_vt: bool) -> bool {
  var fd: i32 = -1;
  let id = seat::open_device(handle, path[0], fd);
  guard id >= 0 else { return false; }

  let ok = exercise(fd, handle, connector, switch_vt);
  let closed = seat::close_device(handle, id);
  let local = linux::close(fd);
  return ok && closed == 0 && local == 0;
}

fn session(path: const u8[:], connector: u32) -> bool {
  let handle = seat::open();
  guard handle != 0 else { return false; }

  let ok = wait_for(handle, seat::ENABLED)
    && run_device(handle, path, connector, true)
    && run_device(handle, path, connector, false);
  let closed = seat::close(handle);
  return ok && closed == 0;
}

fn resume(handle: u64, fd: i32) -> bool {
  guard seat::disable(handle) == 0 else { return false; }
  print("Seat disabled");
  guard wait_for(handle, seat::ENABLED) else { return false; }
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
