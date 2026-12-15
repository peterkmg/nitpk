// Process and thread naming via prctl.
namespace linux;

extern fn set_thread_name(name: const u8&) -> i32 = "shim_set_thread_name";
