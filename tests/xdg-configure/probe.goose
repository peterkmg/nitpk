// RUN: just test-references

// One client connection, two independent xdg-toplevel lifetimes.
extern fn connect_shell() -> bool;
extern fn begin_toplevel() -> bool;
extern fn await_configure(serial: u32&) -> bool;
extern fn acknowledge_and_destroy(serial: u32) -> bool;
extern fn compositor_advertised_version() -> u32;
extern fn shell_advertised_version() -> u32;
extern fn disconnect_shell();

fn fail(message: const u8[:]) {
    print(message);
    exit(1);
}

fn main() {
    guard connect_shell() else { fail("Could not bind wl_compositor and xdg_wm_base"); }

    for i in 2 {
        guard begin_toplevel() else { fail("Could not create an xdg-toplevel"); }

        var serial: u32 = 0;
        guard await_configure(serial) else { fail("Connection closed before configure"); }
        guard acknowledge_and_destroy(serial) else { fail("Round trip after destruction failed"); }
    }

    let comp_v = compositor_advertised_version();
    let shell_v = shell_advertised_version();
    disconnect_shell();
    print(
        "PASS: two xdg-toplevel configure/ack/destroy cycles (wl_compositor advertised v",
        comp_v,
        " bound v1, xdg_wm_base advertised v",
        shell_v,
        " bound v1)",
    );
}
