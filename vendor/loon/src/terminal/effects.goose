namespace loon_terminal;

import .runtime;

enum EffectCompletion<T> { Pending, Ready { value: T } }
enum AppEvent<T> { Terminal { event: Event }, Effect { value: T } }

// Poll returns at most one completed effect and must return immediately when
// there is none. Update receives its typed result alongside terminal events.
fn run_effects<Result, Session, Model, Poll, Update, Paint>(
    session: Session&, model: Model&, context: EventLoop&, resize_poll_ms: i32 = 500) -> bool {
    var decoder = EventDecoder { .. };
    var display = loon::Frame { .. };
    return run_effects<Result>(session, model, context, decoder, display, resize_poll_ms, Poll, Update, Paint);
}

fn run_effects<Result, Session, Model, Poll, Update, Paint>(
    session: Session&, model: Model&, context: EventLoop&, decoder: EventDecoder&, display: loon::Frame&,
    resize_poll_ms: i32 = 500) -> bool {
    fn effect(model: Model&, context: EventLoop&) -> LoopAction {
        return match Poll() {
            Pending => LoopAction.Wait,
            Ready completion => Update(model, context, AppEvent<Result>.Effect { completion.value }, ""),
        };
    }
    fn terminal(model: Model&, context: EventLoop&, event: Event, text: const u8[:]) -> LoopAction {
        return Update(model, context, AppEvent<Result>.Terminal { event }, text);
    }
    return detail_run_loop(session, model, context, decoder, display, resize_poll_ms, terminal, Paint, effect);
}
