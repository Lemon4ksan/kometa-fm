namespace loon_terminal;

import .native;
import .session;

fn options() -> loon::TerminalOptions { return loon_native::options(); }

fn run<Use: fn(loon_native::Session&) -> bool>(options: loon::TerminalOptions = loon_native::options()) -> bool {
    return run<loon_native::Session>(options, Use);
}

// Run a program with this process's terminal and wait for it, without a session. See `run_process` to run
// one from inside a session, `loon_native::run_attached` for the details.
fn run_attached(executable: const u8[:], args: const u8[:][:] = [], recover: bool = false) -> i32 {
    return loon_native::run_attached(executable, args, recover);
}
