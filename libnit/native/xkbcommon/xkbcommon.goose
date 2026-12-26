// Opaque libxkbcommon handles stay on the dispatch thread.
namespace xkb;

const TEXT_V1: u32 = 1;
const MODS_EFFECTIVE: u32 = 8;
const ESCAPE: u32 = 0xff1b;
const TAB: u32 = 0xff09;
const LOGO = "Mod4\0";
const ALT = "Mod1\0";
const CTRL = "Control\0";
const SHIFT = "Shift\0";

struct Modifiers {
  depressed: u32 = 0,
  latched: u32 = 0,
  locked: u32 = 0,
  group: u32 = 0,
}

extern fn context_new(flags: u32) -> u64 = "xkb_context_new";

extern fn context_unref(context: u64) = "xkb_context_unref";

extern fn keymap_new_from_buffer(
  context: u64,
  data: const u8&,
  len: u64,
  format: u32,
  flags: u32
) -> u64 = "xkb_keymap_new_from_buffer";

extern fn keymap_unref(keymap: u64) = "xkb_keymap_unref";

extern fn state_new(keymap: u64) -> u64 = "xkb_state_new";

extern fn state_unref(state: u64) = "xkb_state_unref";

extern fn update_mask(state: u64, mods: const Modifiers&) -> u32 = "shim_xkb_update_mask";

extern fn mod_active(state: u64, name: const u8&, components: u32) -> i32 = "xkb_state_mod_name_is_active";

extern fn key_sym(state: u64, key: u32) -> u32 = "xkb_state_key_get_one_sym";

const CASE_INSENSITIVE: u32 = 1;

extern fn keysym_from_name(name: const u8&, flags: u32) -> u32 = "xkb_keysym_from_name";

extern fn keysym_to_lower(sym: u32) -> u32 = "xkb_keysym_to_lower";
