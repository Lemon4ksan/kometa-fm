namespace loon_terminal;

// The process-wide interruption record behind `interrupt_trap`, kept by the native backend (see
// backend.goose.in). Kinds: 0 none, 1 interrupt, 2 terminate, 3 hangup, 4 break. The operating-system
// modules add what each system needs to learn of an interruption and call these.
struct InterruptState {
    pending:  i32 = 0,
    reported: i32 = 0,
    depth:    i32 = 0,
}

var interrupt_state = InterruptState { .. };

fn detail_state_start() {
    interrupt_state.pending = 0;
    interrupt_state.reported = 0;
}

fn detail_state_record(kind: i32) -> bool {
    if kind < 1 || kind > 4 || interrupt_state.pending != 0 { return false; }
    interrupt_state.pending = kind;
    return true;
}

// The pending interruption once, so an event loop reports it a single time.
fn detail_state_take() -> i32 {
    if interrupt_state.pending == 0 || interrupt_state.reported != 0 { return 0; }
    interrupt_state.reported = interrupt_state.pending;
    return interrupt_state.pending;
}

fn detail_state_clear() {
    interrupt_state.pending = 0;
    interrupt_state.reported = 0;
}
