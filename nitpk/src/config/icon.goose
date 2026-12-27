// Decode a small trusted theme asset while preparing the candidate settings.
namespace config;

import os;

import native.png.png;

const ICON_SIDE: i32 = 16;
const ICON_BYTES: i64 = 1024;
const MAX_ICON_FILE: i64 = 65536;

struct Icon {
  bytes: u8[..ICON_BYTES] = [],
}

fn decode_icon(src: const u8[:], icon: Icon&) -> bool {
  guard src.len >= 33 && src.len <= MAX_ICON_FILE else { return false; }
  var pixels = default<u8[ICON_BYTES]>();
  guard png::decode(src[0], src.len as u64, pixels[0], ICON_SIDE as u32, ICON_SIDE as u32) != 0 else { return false; }

  for i in ICON_BYTES / 4 {
    let pos = i * 4;
    let alpha = pixels[pos + 3] as i32;
    for j in 3 {
      pixels[pos + j] = ((pixels[pos + j] * alpha + 127) / 255) as u8;
    }
  }

  icon.bytes.clear();
  icon.bytes.append(pixels);
  return true;
}

fn read_icon(parent: const u8[:], name: const u8[:], icon: Icon&) -> bool {
  guard name.len > 0 && name[0] != '/' else { return false; }

  var prefix = parent.len;
  while prefix > 0 && parent[prefix - 1] != '/' { prefix -= 1; }
  guard prefix + name.len < MAX_PATH else { return false; }

  var path: u8[..MAX_PATH] = [];
  path.append(parent[..prefix]);
  path.append(name);
  var src: u8[>..] = [];
  return file_exists(path) && read_file(path, 0, MAX_ICON_FILE + 1, src) >= 0 && decode_icon(src, icon);
}
