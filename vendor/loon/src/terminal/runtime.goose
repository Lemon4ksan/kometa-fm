namespace loon_terminal;

import .interrupt;
import .session;
import os;
import std;

enum LoopAction { Wait, Draw, Quit, Fail }

struct LoopTimer { id: i32, deadline: i64, interval: i64 }
struct LoopMessage { id: i32, start: i64, end: i64 }

root struct EventLoop {
    timers:    LoopTimer[>..]   = [],
    messages:  LoopMessage[>..] = [],
    payloads:  u8[>..]          = [],
    delivered: i64              = 0,
}

fn post(context: EventLoop&, id: i32, payload: const u8[:] = "") {
    if context.delivered >= 64 {
        let start = context.messages[context.delivered].start;
        let unread = context.messages.len - context.delivered;
        for i in unread {
            let message = context.messages[i + context.delivered];
            context.messages[i] = LoopMessage { message.id, message.start - start, message.end - start };
        }
        for i in context.payloads.len - start { context.payloads[i] = context.payloads[i + start]; }
        context.messages.resize(unread);
        context.payloads.resize(context.payloads.len - start);
        context.delivered = 0;
    }
    let start = context.payloads.len;
    context.payloads.append(payload);
    context.messages.push(LoopMessage { id, start, context.payloads.len });
}

fn cancel_timer(context: EventLoop&, id: i32) -> bool {
    for i in context.timers.len {
        if context.timers[i].id == id { remove_at(context.timers, i); return true; }
    }
    return false;
}

fn set_timer(context: EventLoop&, id: i32, delay_ms: i32, repeat: bool = false, now: i64 = clock_ns()) -> bool {
    if delay_ms < 0 || (repeat && delay_ms == 0) || now < 0 { return false; }
    let delay = (delay_ms as i64) * 1000000;
    if now > 9223372036854775807 - delay { return false; }
    cancel_timer(context, id);
    context.timers.push(LoopTimer { id, now + delay, if repeat { delay } else { 0 } });
    return true;
}

fn detail_due_timer(context: const EventLoop&) -> i64 {
    var earlier = -1;
    for i in context.timers.len {
        if earlier < 0 || context.timers[i].deadline < context.timers[earlier].deadline { earlier = i; }
    }
    return earlier;
}

fn pending_event(context: EventLoop&, payload: u8[>..]&, now: i64 = clock_ns()) -> Event {
    payload.clear();
    let index = detail_due_timer(context);
    if index >= 0 && context.timers[index].deadline <= now {
        let timer = context.timers[index];
        if timer.interval == 0 || now > 9223372036854775807 - timer.interval { remove_at(context.timers, index); }
        else { context.timers[index].deadline = now + timer.interval; }
        return Event.Tick { timer.id };
    }
    if context.delivered == context.messages.len { return Event.Idle; }
    let message = context.messages[context.delivered];
    payload.append(context.payloads[message.start..message.end]);
    context.delivered += 1;
    if context.delivered == context.messages.len {
        context.delivered = 0;
        context.messages.clear();
        context.payloads.clear();
    }
    return Event.Message { message.id };
}

fn run_loop<Session, Model, Update, Paint>(session: Session&, model: Model&, context: EventLoop&, resize_poll_ms: i32 = 500) -> bool {
    var decoder = EventDecoder { .. };
    var display = loon::Frame { .. };
    return run_loop(session, model, context, decoder, display, resize_poll_ms, Update, Paint);
}

// Reuse the decoder and last presented frame between loops on the same open session.
fn run_loop<Session, Model, Update, Paint>(session: Session&, model: Model&, context: EventLoop&,
    decoder: EventDecoder&, display: loon::Frame&, resize_poll_ms: i32 = 500) -> bool {
    fn idle(_model: Model&, _context: EventLoop&) -> LoopAction { return LoopAction.Wait; }
    return detail_run_loop(session, model, context, decoder, display, resize_poll_ms, Update, Paint, idle);
}

fn detail_run_loop<Session, Model, Update, Paint, Poll>(session: Session&, model: Model&, context: EventLoop&,
    decoder: EventDecoder&, display: loon::Frame&, resize_poll_ms: i32) -> bool {
    var next = loon::Frame { .. };
    var payload: u8[>..] = [];
    var redraw = true;
    var prefer_input = false;
    let interval = (max(0, resize_poll_ms) as i64) * 1000000;
    var poll_at = clock_ns() + interval;
    while true {
        if session.options.interrupts == loon::InterruptMode.Quit && session.detail_pending() != 0 { return true; }
        match Poll(model, context) {
            Wait => {},
            Draw => { redraw = true; },
            Quit => { return true; },
            Fail => { return false; },
        }
        if redraw {
            let painted = draw(session, display, next) { frame => Paint(model, frame); };
            if !painted { return false; }
            redraw = false;
        }
        var event = Event.Idle;
        if interval > 0 && clock_ns() >= poll_at
            && !decoder.pasting && decoder.consumed == decoder.bytes.len {
            if refresh_size(session) { event = Event.Resize { session.options.size }; }
            poll_at = clock_ns() + interval;
        }
        // Alternate when both the terminal and application have work ready.
        if event == Event.Idle && prefer_input { event = read_event(session, decoder, payload, 0); }
        prefer_input = false;
        if event == Event.Idle {
            event = pending_event(context, payload);
            prefer_input = event != Event.Idle;
        }
        if event == Event.Idle {
            let timer = detail_due_timer(context);
            let wait = if timer < 0 { 100 } else {
                (clamp(context.timers[timer].deadline - clock_ns(), 0, 100000000) + 999999) / 1000000
            };
            event = read_event(session, decoder, payload, wait as i32);
            if event == Event.Idle { continue; }
        }
        if event == Event.Closed || event == Event.Error { return false; }
        match Update(model, context, event, payload) {
            Wait => {},
            Draw => { redraw = true; },
            Quit => { return true; },
            Fail => { return false; },
        }
        if (match event { Resize change => true, _ => false }) { redraw = true; }
    }
    return false;
}
