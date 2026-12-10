// Ordering the events of several producers into one trace.
//
// Every subshell of a recorded script (a background job, a `$(...)`, a
// pipeline element, a `( ... )`) inherits the recorder's event descriptor
// and writes its own events to it, so the stream the writer reads holds the
// lines of several shell processes. Each line names its producer (`p=`,
// `seq=`, and `pp=` on a subshell's first line; see `wire_protocol`).
//
// The trace has one call stack, and a step belongs to the innermost call
// whose step range holds it: a call record covers one contiguous range of
// steps. Two shells that run at the same time cannot both have a frame open
// in that stack and step in turn: the steps of one would land in the frame
// the other opened last. So the `Scheduler` keeps, for every producer, the
// frames it opened, and lets a producer's events through only while its
// frames are the innermost ones. The events of a producer that has to wait
// are held back, in the order they arrived, until the frames above its own
// position have closed:
//
// * a producer with frames open runs while its frames are on top;
// * a producer with no frame open runs while no frame is open above the
//   place it runs at: the frame of the shell it was started from, taken
//   when its first event is delivered;
// * a new producer starts where the shell it was started from (`pp=`) is,
//   once that shell could run and has returned from every call it made
//   after starting it (its first line can be read after such a `CALL`;
//   `ps=` says which of the parent's lines came before the fork); its
//   parent is the shell that wrote `START` when `pp=` is missing or names
//   a shell the writer has not seen.
//
// Among the producers that may run, the event that arrived first goes
// first, so a stream with one producer, or with subshells that their parent
// waits for (`$(...)`), is written in the order it was read. Two background
// jobs that run at once are written one call after the other: each call of
// one comes whole, between the calls of the other.
//
// Each producer is a thread of the trace: the shell that wrote `START` is
// the trace's initial thread, 0, and any other producer gets `ThreadStart`
// before its first event. A thread's id is its producer's number, in the
// order the producers' first lines were read, not its pid: a recording of
// the same script then has the same thread ids every time, and a pid that
// a later shell reuses names a new thread. `ThreadSwitch` is written
// whenever the producer whose events are written changes, and `ThreadExit`
// when the recording ends (a subshell's end is not on the wire). A stream
// with one producer gets no thread events at all.
//
// When the script exits (the `EXIT` of the shell that wrote `START`), every
// event held back is written first. A producer whose frames are on top and
// that has no event left (a background job still running, or killed) blocks
// everything below it, so its frames are closed then, with no return value.
// The same is done when the stream ends without `EXIT`.
//
// A background job that stays inside a function while the rest of the
// script runs holds the script's events back until it returns or the script
// exits. They are kept in memory meanwhile, up to `MAX_HELD_EVENTS` of them,
// of all producers. One more, and the scheduler ends the calls of every
// producer in the way of the events held back, with no value, and writes
// those events in the order they arrived: the memory stays bounded and the
// trace says where it is degraded, with a `Degraded` notice (a trace log
// event) in each thread concerned. A `RETURN` that comes later for a call
// ended this way is reported and ignored.

use std::collections::{HashMap, VecDeque};

use crate::wire_protocol::{Producer, WireEvent};

/// A producer of the stream: one shell process, from its first line on.
/// Dense, in the order producers were first seen; the shell that wrote
/// `START` is 0. It is also the producer's thread id in the trace.
pub type ProducerId = usize;

/// What the scheduler hands the trace bridge, in order.
#[derive(Debug, Clone, PartialEq)]
pub enum Delivery {
    /// The thread `tid` begins: before the first event of a producer other
    /// than the first one.
    ThreadStart(u64),
    /// The events that follow are the thread `tid`'s.
    ThreadSwitch(u64),
    /// The thread `tid` is over.
    ThreadExit(u64),
    /// An event of `producer`, to be written as it is. A `CALL` opened, and
    /// a `RETURN` closes, a frame of `producer`'s; an `EXIT` closes only the
    /// script's own frame, the frames of its shell having been closed by a
    /// `CloseFrame` each.
    Event {
        producer: ProducerId,
        event: WireEvent,
    },
    /// Close the innermost frame, `producer`'s, which no `RETURN` closes:
    /// with `Some(code)` when the script exited inside it (its shell's exit
    /// status), with no value when the producer was left inside it.
    CloseFrame {
        producer: ProducerId,
        status: Option<i64>,
    },
    /// A `RETURN` of `producer` with no frame of its open: nothing to close.
    StrayReturn { producer: ProducerId, status: i64 },
    /// A line that is not written, or an inconsistency in the stream, to be
    /// reported.
    Warning(String),
    /// The trace of `producer`'s thread is degraded from here on, for the
    /// reason given: to be recorded in that thread, which is the current
    /// one, and reported.
    Degraded {
        producer: ProducerId,
        message: String,
    },
}

/// Where a producer's thread is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ThreadState {
    NotStarted,
    Running,
    Exited,
}

#[derive(Debug)]
struct Instance {
    /// `p=`; `None` for a first producer whose lines name none.
    pid: Option<u64>,
    /// The producer this one was started from; `None` for the first.
    parent: Option<ProducerId>,
    /// How many frames were open below this producer's own: set when its
    /// first event is delivered.
    base: Option<usize>,
    /// Frames this producer opened and has not closed, outermost first:
    /// the `seq=` of the `CALL` that opened each.
    frames: Vec<Option<u64>>,
    /// `ps=`: the `seq=` of the parent's last line before this producer was
    /// started, when its first line gave it.
    fork_seq: Option<u64>,
    /// Events held back, each with its arrival number and its `seq=`.
    queue: VecDeque<(u64, Option<u64>, WireEvent)>,
    /// `seq=` of its last line.
    last_seq: Option<u64>,
    thread: ThreadState,
    /// Its events were released past the held-back limit: the next one
    /// written is preceded by a `Degraded` notice.
    released: bool,
}

impl Instance {
    fn new(pid: Option<u64>, parent: Option<ProducerId>) -> Self {
        Instance {
            pid,
            parent,
            base: None,
            frames: Vec::new(),
            fork_seq: None,
            queue: VecDeque::new(),
            last_seq: None,
            thread: ThreadState::NotStarted,
            released: false,
        }
    }

    /// How a warning names the producer: by its pid.
    fn label(&self) -> String {
        self.pid
            .map_or_else(|| "without p=".to_string(), |pid| pid.to_string())
    }
}

/// Orders the events of all producers into one stream of [`Delivery`]s in
/// which every producer's frames nest. See the module comment.
#[derive(Debug)]
pub struct Scheduler {
    instances: Vec<Instance>,
    /// The current producer of each pid (a pid can be reused).
    by_pid: HashMap<u64, ProducerId>,
    /// The producers with frames open, outermost first.
    holders: Vec<ProducerId>,
    /// Frames open, of all producers.
    height: usize,
    /// The producer whose thread the trace is in.
    current: ProducerId,
    /// Arrival number of the next event.
    arrival: u64,
    /// Producers with events held back.
    waiting: Vec<ProducerId>,
    /// The first producer's `EXIT` was delivered.
    exited: bool,
    /// Events held back, of all producers.
    held: usize,
    /// How many events may be held back at once.
    held_limit: usize,
    out: Vec<Delivery>,
}

/// How many events, of all producers, may be held back at once (see the
/// module comment). Over it, the producer that holds them back has its
/// calls ended early. A held event takes about as much memory as its line.
pub const MAX_HELD_EVENTS: usize = 100_000;

/// The first producer: the shell that wrote `START`.
const MAIN: ProducerId = 0;

/// The trace thread id of producer `id` (see the module comment).
fn thread_id(id: ProducerId) -> u64 {
    id as u64
}

impl Default for Scheduler {
    fn default() -> Self {
        Scheduler::new()
    }
}

impl Scheduler {
    pub fn new() -> Self {
        Scheduler::with_held_limit(MAX_HELD_EVENTS)
    }

    /// A scheduler that holds back at most `limit` events at once instead
    /// of [`MAX_HELD_EVENTS`].
    pub fn with_held_limit(limit: usize) -> Self {
        Scheduler {
            instances: Vec::new(),
            by_pid: HashMap::new(),
            holders: Vec::new(),
            height: 0,
            current: MAIN,
            arrival: 0,
            waiting: Vec::new(),
            exited: false,
            held: 0,
            held_limit: limit,
            out: Vec::new(),
        }
    }

    /// Whether the script's `EXIT` (the first producer's) was delivered.
    pub fn exited(&self) -> bool {
        self.exited
    }

    /// The producer `id` was started from; `None` for the first producer
    /// and for an id not seen.
    pub fn parent(&self, id: ProducerId) -> Option<ProducerId> {
        self.instances.get(id).and_then(|inst| inst.parent)
    }

    /// Take one event of `producer` (`None`: a line that names none, taken
    /// as the first producer's) and return what can be written now.
    pub fn push(&mut self, producer: Option<Producer>, event: WireEvent) -> Vec<Delivery> {
        let seq = producer.map(|p| p.seq);
        let id = self.producer_for(producer);
        let main_exit = id == MAIN && matches!(event, WireEvent::Exit { .. });
        let arrival = self.arrival;
        self.arrival += 1;
        if self.waiting.is_empty() && !main_exit && self.can_run(id) {
            self.deliver(id, seq, event);
        } else {
            if self.instances[id].queue.is_empty() {
                self.waiting.push(id);
            }
            self.instances[id].queue.push_back((arrival, seq, event));
            self.held += 1;
            // The script is exiting: nothing more comes before its EXIT,
            // so everything held back is written now.
            self.pump(main_exit);
            if self.held > self.held_limit {
                self.release_held();
            }
        }
        std::mem::take(&mut self.out)
    }

    /// The stream ended: write every event held back (closing the frames
    /// of a producer that blocks the rest, with no value), and end every
    /// thread but the first. The first producer's own frames are left
    /// open, as the stream left them.
    pub fn finish(&mut self) -> Vec<Delivery> {
        self.pump(true);
        self.exit_threads();
        if !self.instances.is_empty() && self.current != MAIN {
            self.switch_to(MAIN);
        }
        std::mem::take(&mut self.out)
    }

    /// The producer of a line, created when first seen.
    fn producer_for(&mut self, producer: Option<Producer>) -> ProducerId {
        let Some(p) = producer else {
            if self.instances.is_empty() {
                self.instances.push(Instance::new(None, None));
            }
            return MAIN;
        };
        if let Some(&id) = self.by_pid.get(&p.pid) {
            let inst = &mut self.instances[id];
            // A first line from a pid seen before: a new shell got the pid
            // of one that ended.
            if !(p.seq == 1 && inst.last_seq.is_some()) {
                let expected = inst.last_seq.map_or(1, |last| last + 1);
                inst.last_seq = Some(p.seq);
                self.report_seq_gap(p.pid, expected, p.seq);
                return id;
            }
        }
        let known_parent = p.parent.and_then(|pp| self.by_pid.get(&pp).copied());
        let parent = if self.instances.is_empty() {
            None
        } else {
            Some(known_parent.unwrap_or(MAIN))
        };
        let id = self.instances.len();
        let mut inst = Instance::new(Some(p.pid), parent);
        inst.last_seq = Some(p.seq);
        // `ps=` counts the lines of the shell `pp=` names: of no use when
        // that shell is not known.
        inst.fork_seq = known_parent.and(p.fork_seq);
        self.report_seq_gap(p.pid, 1, p.seq);
        self.instances.push(inst);
        self.by_pid.insert(p.pid, id);
        id
    }

    /// Report a line of producer `pid` whose `seq=` is not the one due:
    /// every such gap, each with the `seq` expected and the one received.
    fn report_seq_gap(&mut self, pid: u64, expected: u64, got: u64) {
        if got != expected {
            self.out.push(Delivery::Warning(format!(
                "producer {pid}: expected seq={expected}, got seq={got}: lines of this shell were lost or reordered"
            )));
        }
    }

    /// Whether `id`'s next event may be written now (see the module
    /// comment).
    fn can_run(&self, id: ProducerId) -> bool {
        let inst = &self.instances[id];
        if !inst.frames.is_empty() {
            return self.holders.last() == Some(&id);
        }
        match (inst.base, inst.parent) {
            (Some(base), _) => self.height <= base,
            // Not started yet: it starts where its parent is, once its
            // parent could run there and has left the frames it opened
            // after starting it.
            (None, Some(parent)) => self.is_at_top(parent) && self.is_back_at_fork(id, parent),
            (None, None) => true,
        }
    }

    /// Whether `parent` has no frame open that it opened after it started
    /// the not yet started `id`: its first line can be read after such a
    /// `CALL` of its parent's, and must not be written inside that frame.
    /// Known only when `id`'s first line gave `ps=`.
    fn is_back_at_fork(&self, id: ProducerId, parent: ProducerId) -> bool {
        let Some(fork_seq) = self.instances[id].fork_seq else {
            return true;
        };
        self.instances[parent]
            .frames
            .last()
            .is_none_or(|opened| opened.is_none_or(|seq| seq <= fork_seq))
    }

    /// Whether `id`'s place is the top of the stack: its frames are the
    /// innermost, or it has none and none is open above its place.
    fn is_at_top(&self, id: ProducerId) -> bool {
        let inst = &self.instances[id];
        if !inst.frames.is_empty() {
            self.holders.last() == Some(&id)
        } else {
            inst.base.is_some_and(|base| self.height <= base)
        }
    }

    /// The waiting producer to deliver next: the one whose held-back event
    /// arrived first among those that can run. The script's `EXIT` waits
    /// for every other event held back.
    fn next_runnable(&self) -> Option<ProducerId> {
        let others_waiting = self.waiting.len() > 1;
        self.waiting
            .iter()
            .copied()
            .filter(|&id| self.can_run(id))
            .filter(|&id| {
                !(others_waiting
                    && id == MAIN
                    && matches!(
                        self.instances[id].queue.front(),
                        Some((_, _, WireEvent::Exit { .. }))
                    ))
            })
            .min_by_key(|&id| self.instances[id].queue.front().map(|(a, _, _)| *a))
    }

    /// Deliver every held-back event that can be written. With `force`,
    /// go on until none is left: when none can run, the producer whose
    /// frames are on top has no event left and blocks the rest, so its
    /// frames are closed.
    fn pump(&mut self, force: bool) {
        loop {
            if let Some(id) = self.next_runnable() {
                let (seq, event) = self.take_held(id);
                self.deliver(id, seq, event);
                continue;
            }
            if !force || self.waiting.is_empty() {
                return;
            }
            match self.holders.last().copied() {
                Some(top) => {
                    // The script exiting inside a function of its own shell
                    // ends that function with the exit status, as `EXIT`
                    // would; any other producer is left inside its frames.
                    let status = match self.instances[top].queue.front() {
                        Some((_, _, WireEvent::Exit { code })) if top == MAIN => Some(*code),
                        _ => None,
                    };
                    self.close_frames(top, status);
                }
                None => {
                    // Cannot happen (with no frame open, the oldest waiting
                    // producer can run), but never loop forever: write the
                    // oldest event held back as it is.
                    let id = self
                        .waiting
                        .iter()
                        .copied()
                        .min_by_key(|&id| self.instances[id].queue.front().map(|(a, _, _)| *a))
                        .expect("waiting is not empty");
                    let (seq, event) = self.take_held(id);
                    self.deliver(id, seq, event);
                }
            }
        }
    }

    /// Remove the oldest event held back of `id`, which is waiting, with
    /// its `seq=`.
    fn take_held(&mut self, id: ProducerId) -> (Option<u64>, WireEvent) {
        let (_, seq, event) = self.instances[id]
            .queue
            .pop_front()
            .expect("a waiting producer has an event");
        self.held -= 1;
        if self.instances[id].queue.is_empty() {
            self.waiting.retain(|&w| w != id);
        }
        (seq, event)
    }

    /// More events are held back than the limit allows: write all of them,
    /// in the order they arrived, ending the calls of every producer whose
    /// frames are in their way, with no value. Each thread concerned gets a
    /// `Degraded` notice: a producer whose calls end here, before they end;
    /// a producer whose events were held back, before the next one written.
    fn release_held(&mut self) {
        let limit = self.held_limit;
        for &id in &self.waiting {
            self.instances[id].released = true;
        }
        loop {
            self.pump(false);
            if self.waiting.is_empty() {
                return;
            }
            let Some(top) = self.holders.last().copied() else {
                // Nothing is in the way: `pump(true)` writes what is left.
                self.pump(true);
                return;
            };
            self.switch_to(top);
            self.out.push(Delivery::Degraded {
                producer: top,
                message: format!(
                    "producer {}: more than {limit} events of other shells were held back until this shell's calls return; its calls are ended here, with no value, and a RETURN of them that comes later is ignored",
                    self.instances[top].label()
                ),
            });
            self.close_frames(top, None);
        }
    }

    /// Write one event of `id`, which can run; `seq` is its `seq=`.
    fn deliver(&mut self, id: ProducerId, seq: Option<u64>, event: WireEvent) {
        // Take the place to run at: a new producer starts here, and one
        // whose place was closed under it (its parent returned) moves down.
        let height = self.height;
        let inst = &mut self.instances[id];
        if inst.frames.is_empty() && inst.base.is_none_or(|base| base > height) {
            inst.base = Some(height);
        }
        match event {
            WireEvent::Start { .. } | WireEvent::Exit { .. } if id != MAIN => {
                self.out.push(Delivery::Warning(format!(
                    "producer {}: {} from a subshell; ignored",
                    self.instances[id].label(),
                    if matches!(event, WireEvent::Start { .. }) {
                        "START"
                    } else {
                        "EXIT"
                    }
                )));
                return;
            }
            _ => {}
        }
        self.switch_to(id);
        if std::mem::take(&mut self.instances[id].released) {
            self.out.push(Delivery::Degraded {
                producer: id,
                message: format!(
                    "producer {}: more than {} events were held back until the calls of another shell returned; that shell's calls were ended early so that these could be written",
                    self.instances[id].label(),
                    self.held_limit
                ),
            });
        }
        match event {
            WireEvent::Call { .. } => {
                let inst = &mut self.instances[id];
                if inst.frames.is_empty() {
                    self.holders.push(id);
                }
                inst.frames.push(seq);
                self.height += 1;
                self.out.push(Delivery::Event {
                    producer: id,
                    event,
                });
            }
            WireEvent::Return { status } => {
                if self.instances[id].frames.is_empty() {
                    self.out.push(Delivery::StrayReturn {
                        producer: id,
                        status,
                    });
                    return;
                }
                self.pop_frame(id);
                self.out.push(Delivery::Event {
                    producer: id,
                    event,
                });
            }
            WireEvent::Exit { code } => {
                // The script exits: the other threads are over, and the
                // frames of its own shell end with its exit status.
                self.exit_threads();
                self.close_frames(MAIN, Some(code));
                self.exited = true;
                self.out.push(Delivery::Event {
                    producer: id,
                    event,
                });
            }
            _ => self.out.push(Delivery::Event {
                producer: id,
                event,
            }),
        }
    }

    /// Account for the innermost frame of `id` closing.
    fn pop_frame(&mut self, id: ProducerId) {
        let inst = &mut self.instances[id];
        inst.frames.pop();
        self.height -= 1;
        if inst.frames.is_empty() {
            debug_assert_eq!(self.holders.last(), Some(&id));
            self.holders.pop();
        }
    }

    /// Close every frame of `id`, whose frames are on top.
    fn close_frames(&mut self, id: ProducerId, status: Option<i64>) {
        if self.instances[id].frames.is_empty() {
            return;
        }
        self.switch_to(id);
        while !self.instances[id].frames.is_empty() {
            self.pop_frame(id);
            self.out.push(Delivery::CloseFrame {
                producer: id,
                status,
            });
        }
    }

    /// Make `id`'s thread the current one, starting it first if it has not
    /// started.
    fn switch_to(&mut self, id: ProducerId) {
        if id == self.current {
            return;
        }
        let tid = thread_id(id);
        if id != MAIN && self.instances[id].thread == ThreadState::NotStarted {
            self.instances[id].thread = ThreadState::Running;
            self.out.push(Delivery::ThreadStart(tid));
        }
        self.current = id;
        self.out.push(Delivery::ThreadSwitch(tid));
    }

    /// End every thread but the first.
    fn exit_threads(&mut self) {
        for (id, inst) in self.instances.iter_mut().enumerate().skip(1) {
            if inst.thread == ThreadState::Running {
                inst.thread = ThreadState::Exited;
                self.out.push(Delivery::ThreadExit(thread_id(id)));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A producer field set: pid, seq, and `pp=` (and `ps=`) when given.
    fn p(pid: u64, seq: u64) -> Option<Producer> {
        Some(Producer {
            pid,
            seq,
            parent: None,
            fork_seq: None,
        })
    }

    fn pp(pid: u64, seq: u64, parent: u64) -> Option<Producer> {
        Some(Producer {
            pid,
            seq,
            parent: Some(parent),
            fork_seq: None,
        })
    }

    fn forked(pid: u64, seq: u64, parent: u64, fork_seq: u64) -> Option<Producer> {
        Some(Producer {
            pid,
            seq,
            parent: Some(parent),
            fork_seq: Some(fork_seq),
        })
    }

    fn start() -> WireEvent {
        WireEvent::Start {
            program: "/s.sh".to_string(),
            shell: "bash".to_string(),
            shell_version: None,
        }
    }

    fn step(line: i64) -> WireEvent {
        WireEvent::Step {
            file: "/s.sh".to_string(),
            line,
        }
    }

    fn call(name: &str) -> WireEvent {
        WireEvent::Call {
            name: name.to_string(),
        }
    }

    fn var(name: &str) -> WireEvent {
        WireEvent::Var {
            name: name.to_string(),
            value: "1".to_string(),
            type_flag: "i".to_string(),
        }
    }

    fn ret(status: i64) -> WireEvent {
        WireEvent::Return { status }
    }

    fn exit(code: i64) -> WireEvent {
        WireEvent::Exit { code }
    }

    /// A delivery in a form that is short to compare.
    fn show(delivery: &Delivery) -> String {
        match delivery {
            Delivery::ThreadStart(tid) => format!("thread-start {tid}"),
            Delivery::ThreadSwitch(tid) => format!("switch {tid}"),
            Delivery::ThreadExit(tid) => format!("thread-exit {tid}"),
            Delivery::Event { producer, event } => {
                let what = match event {
                    WireEvent::Start { .. } => "START".to_string(),
                    WireEvent::Step { line, .. } => format!("STEP {line}"),
                    WireEvent::Call { name } => format!("CALL {name}"),
                    WireEvent::Var { name, .. } => format!("VAR {name}"),
                    WireEvent::Return { status } => format!("RETURN {status}"),
                    WireEvent::Exit { code } => format!("EXIT {code}"),
                    other => format!("{other:?}"),
                };
                format!("{producer}: {what}")
            }
            Delivery::CloseFrame { producer, status } => format!("{producer}: close {status:?}"),
            Delivery::StrayReturn { producer, status } => {
                format!("{producer}: stray RETURN {status}")
            }
            Delivery::Warning(message) => format!("warning: {message}"),
            Delivery::Degraded { producer, .. } => format!("{producer}: degraded"),
        }
    }

    /// Feed `records` and then end the stream; return every delivery.
    fn run(records: Vec<(Option<Producer>, WireEvent)>) -> Vec<String> {
        let mut scheduler = Scheduler::new();
        let mut out = Vec::new();
        for (producer, event) in records {
            out.extend(scheduler.push(producer, event).iter().map(show));
        }
        out.extend(scheduler.finish().iter().map(show));
        out
    }

    #[test]
    fn one_producer_is_written_as_read_with_no_thread_events() {
        let out = run(vec![
            (p(10, 1), start()),
            (p(10, 2), step(1)),
            (p(10, 3), call("f")),
            (p(10, 4), var("a")),
            (p(10, 5), ret(0)),
            (p(10, 6), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "0: STEP 1",
                "0: CALL f",
                "0: VAR a",
                "0: RETURN 0",
                "0: EXIT 0"
            ]
        );
    }

    #[test]
    fn lines_that_name_no_producer_are_the_first_producers() {
        let mut scheduler = Scheduler::new();
        let out: Vec<String> = [start(), call("f"), ret(3), exit(0)]
            .into_iter()
            .flat_map(|event| scheduler.push(None, event))
            .map(|d| show(&d))
            .collect();
        assert_eq!(out, ["0: START", "0: CALL f", "0: RETURN 3", "0: EXIT 0"]);
        assert!(scheduler.exited());
    }

    /// `f & g & wait` as the recorders write it: `g` calls while `f` sleeps
    /// inside its call, and `f`'s local arrives after a step of `g`'s.
    #[test]
    fn concurrent_background_jobs_are_written_one_call_after_the_other() {
        let out = run(vec![
            (p(10, 1), start()),
            (p(10, 2), step(3)),
            (pp(20, 1, 10), call("f")),
            (p(20, 2), step(1)),
            (pp(30, 1, 10), call("g")),
            (p(30, 2), step(2)),
            (p(20, 3), var("a")),
            (p(10, 3), step(3)),
            (p(30, 3), var("b")),
            (p(30, 4), ret(0)),
            (p(20, 4), ret(0)),
            (p(10, 4), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "0: STEP 3",
                "thread-start 1",
                "switch 1",
                "1: CALL f",
                "1: STEP 1",
                "1: VAR a",
                "1: RETURN 0",
                // `g`'s call arrived before the script's step.
                "thread-start 2",
                "switch 2",
                "2: CALL g",
                "2: STEP 2",
                "2: VAR b",
                "2: RETURN 0",
                "switch 0",
                "0: STEP 3",
                "thread-exit 1",
                "thread-exit 2",
                "0: EXIT 0",
            ]
        );
    }

    /// `h() { x=$(f); }; h`: the subshell's call nests in `h`, in the order
    /// the lines were read.
    #[test]
    fn a_command_substitution_nests_in_the_frame_it_runs_in() {
        let out = run(vec![
            (p(10, 1), start()),
            (p(10, 2), call("h")),
            (p(10, 3), step(1)),
            (pp(20, 1, 10), call("f")),
            (p(20, 2), step(2)),
            (p(20, 3), ret(0)),
            (p(10, 4), step(3)),
            (p(10, 5), ret(0)),
            (p(10, 6), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "0: CALL h",
                "0: STEP 1",
                "thread-start 1",
                "switch 1",
                "1: CALL f",
                "1: STEP 2",
                "1: RETURN 0",
                "switch 0",
                "0: STEP 3",
                "0: RETURN 0",
                "thread-exit 1",
                "0: EXIT 0",
            ]
        );
    }

    /// A subshell started inside `h` that has not called anything yet when
    /// `h` calls `k`: its steps belong in `h`, so they wait for `k` to
    /// return.
    #[test]
    fn a_subshell_waits_for_frames_its_parent_opened_after_it_started() {
        let out = run(vec![
            (p(10, 1), start()),
            (p(10, 2), call("h")),
            (pp(20, 1, 10), step(5)),
            (p(10, 3), call("k")),
            (p(20, 2), step(6)),
            (p(10, 4), ret(0)),
            (p(10, 5), ret(0)),
            (p(10, 6), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "0: CALL h",
                "thread-start 1",
                "switch 1",
                "1: STEP 5",
                "switch 0",
                "0: CALL k",
                "0: RETURN 0",
                "switch 1",
                "1: STEP 6",
                "switch 0",
                "0: RETURN 0",
                "thread-exit 1",
                "0: EXIT 0",
            ]
        );
    }

    /// A background job still inside its function when the script exits
    /// holds the script's events back until EXIT, which closes its frame
    /// with no value and then writes them.
    #[test]
    fn a_job_left_inside_a_function_is_closed_when_the_script_exits() {
        let out = run(vec![
            (p(10, 1), start()),
            (pp(20, 1, 10), call("server")),
            (p(20, 2), step(1)),
            (p(10, 2), step(4)),
            (p(10, 3), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "thread-start 1",
                "switch 1",
                "1: CALL server",
                "1: STEP 1",
                "1: close None",
                "switch 0",
                "0: STEP 4",
                "thread-exit 1",
                "0: EXIT 0",
            ]
        );
    }

    /// `die() { exit 4; }; die`: the script exits inside its own function,
    /// which ends with the exit status.
    #[test]
    fn exit_inside_a_function_closes_its_frames_with_the_exit_status() {
        let out = run(vec![
            (p(10, 1), start()),
            (p(10, 2), call("outer")),
            (p(10, 3), call("die")),
            (p(10, 4), exit(4)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "0: CALL outer",
                "0: CALL die",
                "0: close Some(4)",
                "0: close Some(4)",
                "0: EXIT 4"
            ]
        );
    }

    /// The same while a subshell that the script did not wait for is held
    /// back below the function: the function still ends with the exit
    /// status, and the subshell's steps come before EXIT.
    #[test]
    fn exit_inside_a_function_with_a_subshell_held_back() {
        let out = run(vec![
            (p(10, 1), start()),
            (pp(20, 1, 10), step(7)),
            (p(10, 2), call("die")),
            (p(20, 2), step(8)),
            (p(10, 3), exit(4)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "thread-start 1",
                "switch 1",
                "1: STEP 7",
                "switch 0",
                "0: CALL die",
                "0: close Some(4)",
                "switch 1",
                "1: STEP 8",
                "switch 0",
                "thread-exit 1",
                "0: EXIT 4",
            ]
        );
    }

    #[test]
    fn a_return_with_no_frame_of_its_producer_open_is_reported() {
        let out = run(vec![
            (p(10, 1), start()),
            (p(10, 2), call("f")),
            // A subshell's RETURN cannot close the frame of the script's.
            (pp(20, 1, 10), ret(1)),
            (p(10, 3), ret(0)),
            (p(10, 4), ret(5)),
            (p(10, 5), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "0: CALL f",
                "thread-start 1",
                "switch 1",
                "1: stray RETURN 1",
                "switch 0",
                "0: RETURN 0",
                "0: stray RETURN 5",
                "thread-exit 1",
                "0: EXIT 0",
            ]
        );
    }

    #[test]
    fn start_and_exit_of_a_subshell_are_not_written() {
        let mut scheduler = Scheduler::new();
        scheduler.push(p(10, 1), start());
        let out: Vec<String> = scheduler
            .push(pp(20, 1, 10), exit(3))
            .iter()
            .map(show)
            .collect();
        assert_eq!(out, ["warning: producer 20: EXIT from a subshell; ignored"]);
        assert!(!scheduler.exited());
        let out: Vec<String> = scheduler.push(p(20, 2), start()).iter().map(show).collect();
        assert_eq!(
            out,
            ["warning: producer 20: START from a subshell; ignored"]
        );
    }

    #[test]
    fn each_gap_in_a_producers_seq_is_reported() {
        let out = run(vec![
            (p(10, 1), start()),
            (p(10, 3), step(1)),
            (p(10, 4), step(2)),
            (p(10, 7), step(3)),
            (pp(11, 2, 10), step(4)),
            (p(10, 8), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "warning: producer 10: expected seq=2, got seq=3: lines of this shell were lost or reordered",
                "0: STEP 1",
                "0: STEP 2",
                "warning: producer 10: expected seq=5, got seq=7: lines of this shell were lost or reordered",
                "0: STEP 3",
                "warning: producer 11: expected seq=1, got seq=2: lines of this shell were lost or reordered",
                "thread-start 1",
                "switch 1",
                "1: STEP 4",
                "switch 0",
                "thread-exit 1",
                "0: EXIT 0",
            ]
        );
    }

    /// `m() { f & h; }`, where the job's first line is read after `m`'s
    /// `CALL h`: the job was started in `m`, before `h`, so its call is
    /// written in `m` once `h` has returned, not inside `h`.
    #[test]
    fn a_subshell_read_after_its_parent_opened_a_frame_starts_where_it_was_forked() {
        let out = run(vec![
            (p(10, 1), start()),
            (p(10, 2), call("m")),
            (p(10, 3), step(1)),
            (p(10, 4), call("h")),
            (forked(11, 1, 10, 3), call("f")),
            (p(11, 2), step(5)),
            (p(10, 5), step(2)),
            (p(10, 6), ret(0)),
            (p(11, 3), ret(0)),
            (p(10, 7), ret(0)),
            (p(10, 8), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "0: CALL m",
                "0: STEP 1",
                "0: CALL h",
                "0: STEP 2",
                "0: RETURN 0",
                "thread-start 1",
                "switch 1",
                "1: CALL f",
                "1: STEP 5",
                "1: RETURN 0",
                "switch 0",
                "0: RETURN 0",
                "thread-exit 1",
                "0: EXIT 0",
            ]
        );
    }

    /// A subshell whose parent's line before the fork is still held back
    /// starts after that line, not before it.
    #[test]
    fn a_subshell_starts_after_its_parents_line_before_the_fork() {
        let out = run(vec![
            (p(10, 1), start()),
            (pp(11, 1, 10), call("job")),
            (p(10, 2), call("m")),
            (forked(12, 1, 10, 2), call("f")),
            (p(11, 2), ret(0)),
            (p(12, 2), ret(0)),
            (p(10, 3), ret(0)),
            (p(10, 4), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "thread-start 1",
                "switch 1",
                "1: CALL job",
                "1: RETURN 0",
                "switch 0",
                "0: CALL m",
                "thread-start 2",
                "switch 2",
                "2: CALL f",
                "2: RETURN 0",
                "switch 0",
                "0: RETURN 0",
                "thread-exit 1",
                "thread-exit 2",
                "0: EXIT 0",
            ]
        );
    }

    /// A pid that a new shell got after the old one ended: its `seq=1` line
    /// starts a new producer, and a new thread.
    #[test]
    fn a_reused_pid_is_a_new_producer() {
        let out = run(vec![
            (p(10, 1), start()),
            (pp(20, 1, 10), call("f")),
            (p(20, 2), ret(0)),
            (pp(20, 1, 10), call("g")),
            (p(20, 2), ret(0)),
            (p(10, 2), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "thread-start 1",
                "switch 1",
                "1: CALL f",
                "1: RETURN 0",
                "thread-start 2",
                "switch 2",
                "2: CALL g",
                "2: RETURN 0",
                "switch 0",
                "thread-exit 1",
                "thread-exit 2",
                "0: EXIT 0",
            ]
        );
    }

    /// A first line whose `pp=` names no producer seen: the subshell is
    /// taken as started from the script's shell.
    #[test]
    fn an_unknown_parent_is_the_first_producer() {
        let mut scheduler = Scheduler::new();
        scheduler.push(p(10, 1), start());
        scheduler.push(pp(20, 1, 99), step(1));
        assert_eq!(scheduler.parent(1), Some(MAIN));
        assert_eq!(scheduler.parent(MAIN), None);
    }

    /// The stream ends without EXIT while a job holds the script's events
    /// back: they are written, the job's frame is closed with no value, its
    /// thread ends, and the script's own frame is left open.
    #[test]
    fn the_end_of_the_stream_writes_what_was_held_back() {
        let out = run(vec![
            (p(10, 1), start()),
            (p(10, 2), call("main_fn")),
            (pp(20, 1, 10), call("f")),
            (p(10, 3), step(2)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "0: CALL main_fn",
                "thread-start 1",
                "switch 1",
                "1: CALL f",
                "1: close None",
                "switch 0",
                "0: STEP 2",
                "thread-exit 1",
            ]
        );
    }

    /// The frames of a subshell started from another subshell nest in its
    /// parent's, not in those of a third shell that runs meanwhile.
    #[test]
    fn a_nested_subshell_starts_where_its_parent_is() {
        let out = run(vec![
            (p(10, 1), start()),
            (pp(20, 1, 10), call("f")),
            (pp(30, 1, 10), call("g")),
            (pp(40, 1, 30), call("inner")),
            (p(40, 2), ret(0)),
            (p(30, 2), ret(0)),
            (p(20, 2), ret(0)),
            (p(10, 2), exit(0)),
        ]);
        assert_eq!(
            out,
            [
                "0: START",
                "thread-start 1",
                "switch 1",
                "1: CALL f",
                "1: RETURN 0",
                "thread-start 2",
                "switch 2",
                "2: CALL g",
                "thread-start 3",
                "switch 3",
                "3: CALL inner",
                "3: RETURN 0",
                "switch 2",
                "2: RETURN 0",
                "switch 0",
                "thread-exit 1",
                "thread-exit 2",
                "thread-exit 3",
                "0: EXIT 0",
            ]
        );
    }

    /// A background job stays inside a function while the script runs on:
    /// once more than the limit of the script's events are held back, the
    /// job's call is ended there and the script's events are written in the
    /// order they arrived, each thread marked as degraded.
    #[test]
    fn events_held_back_past_the_limit_are_released() {
        let mut scheduler = Scheduler::with_held_limit(4);
        let mut out = Vec::new();
        let mut push = |producer, event| {
            let deliveries: Vec<String> =
                scheduler.push(producer, event).iter().map(show).collect();
            out.extend(deliveries.clone());
            deliveries
        };
        push(p(10, 1), start());
        push(pp(11, 1, 10), call("spin"));
        push(p(11, 2), step(2));
        for (seq, line) in (2..).zip(10..14) {
            assert!(
                push(p(10, seq), step(line)).is_empty(),
                "event {seq} is within the limit and stays held back"
            );
        }
        // The fifth event held back is one too many: all five go out.
        push(p(10, 6), step(14));
        push(p(11, 3), ret(0));
        push(p(10, 7), exit(0));
        out.extend(scheduler.finish().iter().map(show));
        assert_eq!(
            out,
            [
                "0: START",
                "thread-start 1",
                "switch 1",
                "1: CALL spin",
                "1: STEP 2",
                "1: degraded",
                "1: close None",
                "switch 0",
                "0: degraded",
                "0: STEP 10",
                "0: STEP 11",
                "0: STEP 12",
                "0: STEP 13",
                "0: STEP 14",
                "switch 1",
                "1: stray RETURN 0",
                "switch 0",
                "thread-exit 1",
                "0: EXIT 0",
            ]
        );
    }

    /// Releasing goes on through every producer that blocks the events held
    /// back, and the limit counts the events of all producers.
    #[test]
    fn a_release_ends_the_calls_of_every_producer_in_the_way() {
        let out = {
            let mut scheduler = Scheduler::with_held_limit(2);
            let mut out = Vec::new();
            for (producer, event) in [
                (p(10, 1), start()),
                (pp(11, 1, 10), call("outer")),
                (pp(12, 1, 11), call("inner")),
                (p(11, 2), step(5)),
                (p(10, 2), step(1)),
                (p(10, 3), step(2)),
            ] {
                out.extend(scheduler.push(producer, event).iter().map(show));
            }
            out
        };
        assert_eq!(
            out,
            [
                "0: START",
                "thread-start 1",
                "switch 1",
                "1: CALL outer",
                "thread-start 2",
                "switch 2",
                "2: CALL inner",
                "2: degraded",
                "2: close None",
                "switch 1",
                "1: degraded",
                "1: STEP 5",
                "1: degraded",
                "1: close None",
                "switch 0",
                "0: degraded",
                "0: STEP 1",
                "0: STEP 2",
            ]
        );
    }
}
