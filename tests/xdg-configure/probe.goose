// RUN: just test-references

// One client connection, two independent xdg-toplevel lifetimes.
extern fn connect_shell() -> bool;
extern fn begin_toplevel() -> bool;
extern fn await_configure(serial: u32&) -> bool;
extern fn acknowledge_and_destroy(serial: u32) -> bool;
extern fn disconnect_shell();

fn fail(message: const u8[:]) {
    print(message);
    exit(1);
}

fn main() {
    if !connect_shell() { fail("Could not bind wl_compositor and xdg_wm_base"); }

    for i in 2 {
        if !begin_toplevel() { fail("Could not create an xdg-toplevel"); }

        var serial: u32 = 0;
        if !await_configure(serial) { fail("Connection closed before configure"); }
        if !acknowledge_and_destroy(serial) { fail("Round trip after destruction failed"); }
    }

    disconnect_shell();
    print("PASS: two xdg-toplevel configure/ack/destroy cycles");
}
