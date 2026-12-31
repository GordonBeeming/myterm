//! Closes off what was running when the host last stopped. Nothing is sent or run again.

use crate::conversation::events::{
    lost_work, Delivery, Event, EventBody, ItemStatus, PromptOutcome, State, StateKind, TurnStatus,
    WaitingFor,
};
use crate::conversation::protocol::Failure;
use crate::conversation::store::{Record, Store};
use crate::conversation::util;

const STOPPED: &str = "The conversation server stopped while this was running.";

pub fn run(store: &mut Store) -> Result<(), Failure> {
    for record in store.records()? {
        store.atomically(|| close(store, record, STOPPED, false))?;
    }
    Ok(())
}

/// What closing a conversation off wrote, for whoever is watching it.
pub struct Closed {
    pub record: Record,
    pub events: Vec<(u64, Event)>,
}

/// Closes off one conversation whose agent has gone, saying why with `reason`. `failed` says it was
/// cut short even if the log never heard that anything had begun.
pub fn close(
    store: &Store,
    mut record: Record,
    reason: &str,
    failed: bool,
) -> Result<Closed, Failure> {
    let mut events = Vec::new();
    let mut append = |conversation: &str, body: EventBody| -> Result<(), Failure> {
        let event = Event::new(body)
            .map_err(|_| Failure::internal("A conversation event could not be encoded."))?;
        let seq = store.append(conversation, &event)?;
        events.push((seq, event));
        Ok(())
    };
    let id = record.summary.id.clone();
    // A message caught mid-send may or may not have reached the agent. One still queued never
    // left, but sending it now would start work nobody is watching for.
    for (from, to) in [
        (Delivery::Sending, Delivery::Uncertain),
        (Delivery::Steering, Delivery::Uncertain),
        (Delivery::Queued, Delivery::Undelivered),
    ] {
        for message in store.messages(&id, from)? {
            store.set_delivery(&id, &message.message, to)?;
            append(
                &id,
                EventBody::MessageDelivery {
                    message: message.message,
                    delivery: to,
                },
            )?;
        }
    }
    let state = &record.summary.state;
    let (mut turns, mut items, mut prompts) = (Vec::new(), Vec::new(), Vec::new());
    for (kind, open) in store.open_work(&id)? {
        match kind.as_str() {
            "turn" => turns.push(open),
            "item" => items.push(open),
            _ => prompts.push(open),
        }
    }
    // What the log says is open counts, whatever the saved summary last managed to say. A
    // question on its own does not: the agent was not waiting for it.
    let interrupted = failed
        || !turns.is_empty()
        || !items.is_empty()
        || state.kind == StateKind::Working
        || !state.background.is_empty()
        || (state.kind == StateKind::Waiting && state.waiting_for != Some(WaitingFor::Message));
    for prompt in prompts {
        append(
            &id,
            EventBody::PromptResolved {
                prompt,
                outcome: PromptOutcome::Cleared,
                by: None,
                choices: None,
                label: None,
            },
        )?;
    }
    if !interrupted {
        return Ok(Closed { record, events });
    }
    let reason = format!("{reason}{}", lost_work(&state.background));
    for item in items {
        append(
            &id,
            EventBody::ItemCompleted {
                item,
                status: ItemStatus::Error,
                headline: "Stopped".into(),
                duration_ms: 0,
                text: None,
                truncated: None,
            },
        )?;
    }
    for turn in turns {
        append(
            &id,
            EventBody::TurnCompleted {
                turn,
                status: TurnStatus::Failed,
                duration_ms: 0,
                tool_calls: 0,
            },
        )?;
    }
    append(
        &id,
        EventBody::Error {
            message: reason,
            code: None,
        },
    )?;
    record.summary.state = State::waiting(WaitingFor::Message, None);
    record.summary.updated_at = util::now_iso();
    append(
        &id,
        EventBody::StateChanged {
            state: record.summary.state.clone(),
        },
    )?;
    store.save(&record)?;
    Ok(Closed { record, events })
}
