namespace loon_terminal;

import .events;

extern fn backend_trap() -> i32 = "loon_interrupt_trap";
extern fn backend_release() = "loon_interrupt_release";
extern fn backend_pending() -> i32 = "loon_interrupt_pending";
extern fn backend_take() -> i32 = "loon_interrupt_take";
extern fn backend_clear() = "loon_interrupt_clear";
extern fn backend_request(kind: i32) = "loon_interrupt_request";

fn native_trap() -> i32 { return backend_trap(); }
fn native_release() { backend_release(); }
fn native_pending() -> i32 { return backend_pending(); }
fn native_take() -> i32 { return backend_take(); }
fn native_clear() { backend_clear(); }
fn native_request(kind: i32) { backend_request(kind); }

fn kind_of(value: i32) -> Interruption {
    return match value { 1 => Interruption.Interrupt, 2 => Interruption.Terminate, 3 => Interruption.Hangup,
                         4 => Interruption.Break, _ => Interruption.None };
}

fn interrupt_trap() -> bool { return native_trap() == 1; }
fn interrupt_release() { native_release(); }
fn interruption() -> Interruption { return kind_of(native_pending()); }
fn interrupted() -> bool { return native_pending() != 0; }
fn interrupt_clear() { native_clear(); }

fn interrupt_request(kind: Interruption) {
    native_request(match kind { Interrupt => 1, Terminate => 2, Hangup => 3, Break => 4, None => 0 });
}

fn detail_enter(mode: loon::InterruptMode) -> bool { return mode != loon::InterruptMode.Off && native_trap() == 1; }
fn detail_leave(trapped: bool) { if trapped { native_release(); } }
