// Bridge between the wire protocol events and the TraceWriter API.
//
// TraceBridge holds a TraceWriter instance and translates each WireEvent
// into the appropriate sequence of TraceWriter method calls.
//
// The Nim CTFS backend packages all trace data (events, metadata, paths)
// into a single `.ct` container file. The bridge additionally writes a
// `symbols.json` sidecar in `finish()` so that launcher scripts and
// downstream tools can access the registered function names without
// parsing the binary container. Source paths are NOT exported as a JSON
// sidecar: they already live in the container's paths stream, and the
// bridge copies the source files themselves into `files/` (see
// `copy_source_files`) so the recorded bundle is self-contained.
//
// CTFS-only.  The shell trace writer is hard-pinned to CTFS: CodeTracer
// recorders offer no output-format choice.  The previous
// `TraceEventsFileFormat` dispatch (which selected between CTFS, the
// Rust-native CBOR+Zstd writer, and JSON) was removed in the 2026-05
// convention compliance pass.  Conversion to JSON for debugging or
// golden snapshots is the job of `ct print` from
// `codetracer-trace-format-nim`.

use std::collections::BTreeSet;
use std::error::Error;
use std::path::{Path, PathBuf};

use codetracer_trace_types::{
    EventLogKind, FullValueRecord, Line, TypeKind, ValueRecord, NONE_VALUE,
};
use codetracer_trace_writer_nim::trace_writer::TraceWriter;
use codetracer_trace_writer_nim::TraceEventsFileFormat;

use crate::producers::{Delivery, ProducerId, Scheduler};
use crate::wire_protocol::{Producer, WireEvent};

/// Create the CTFS trace writer.
///
/// The shell recorders always produce a `.ct` container with the canonical
/// multi-stream CTFS layout (steps.dat, calls.dat, paths.dat, etc.).  The
/// previous `Binary` and `Json` branches were removed in the 2026-05
/// convention compliance pass: CTFS is the only output format.
fn create_writer(program: &str, args: &[String]) -> Box<dyn TraceWriter> {
    codetracer_trace_writer_nim::create_trace_writer(program, args, TraceEventsFileFormat::Ctfs)
}

/// What the bridge keeps for each producer (each shell process of the
/// recording; see `producers`): its events are read in turn with those of
/// the other producers, so none of this may be shared between them.
#[derive(Debug, Clone)]
struct ProducerContext {
    /// The file of the producer's last step, for auto-registering functions
    /// from CALL events.
    current_file: Option<String>,
    /// The line of the producer's last step, for the same.
    current_line: i64,
    /// Args staged via `ARG` wire events that have not yet been consumed
    /// by a `CALL` event of the same producer.  Drained on every `CALL` so
    /// each call frame's arg list is exactly the one the recorder emitted
    /// before it.
    pending_call_args: Vec<FullValueRecord>,
}

/// Connects wire protocol events to the TraceWriter API.
pub struct TraceBridge {
    writer: Box<dyn TraceWriter + Send>,
    output_dir: PathBuf,
    /// Orders the events of the recording's producers so that each one's
    /// frames nest, and keeps the frames each producer opened.
    scheduler: Scheduler,
    /// Per producer, indexed by `ProducerId`. A producer's context starts as
    /// a copy of its parent's (a subshell starts where its parent was).
    contexts: Vec<ProducerContext>,
    /// Whether `start()` has been called on the writer.
    started: bool,
    /// Program path from the START event.  Captured for diagnostic
    /// purposes; the recording itself now ships this through `meta.dat`
    /// inside the CTFS container.
    #[allow(dead_code)]
    program: String,
    /// All registered source file paths (in registration order).  The
    /// recording ships these through the CTFS paths stream inside the
    /// container; the bridge additionally copies the corresponding source
    /// files into `files/` in `finish()` (see `copy_source_files`) so the
    /// recorded bundle is self-contained.
    registered_paths: Vec<String>,
    /// All user function names (excluding `<toplevel>` and `<script>`), written as
    /// `symbols.json` sidecar for quick symbol search in the UI.
    registered_functions: BTreeSet<String>,
    /// Script-level positional parameters captured from CLI `--args`.
    ///
    /// Staged onto the `<script>` entry when `START` arrives. The canonical
    /// writer-owned `<toplevel>` remains argument-free, while the script
    /// frame displays `script $1 $2 ...` in the calltrace pane.
    script_args: Vec<String>,
}

impl TraceBridge {
    /// Create a new TraceBridge.
    ///
    /// This does NOT call `start()` on the writer yet -- that happens when
    /// the START event is processed, since we need the program path from it.
    pub fn new(output_dir: &Path, program: &str, args: &[String]) -> Self {
        let writer = create_writer(program, args);
        TraceBridge {
            writer,
            output_dir: output_dir.to_path_buf(),
            scheduler: Scheduler::new(),
            contexts: Vec::new(),
            started: false,
            program: program.to_string(),
            registered_paths: Vec::new(),
            registered_functions: BTreeSet::new(),
            script_args: args.to_vec(),
        }
    }

    /// Hold back at most `limit` events at once instead of
    /// [`crate::producers::MAX_HELD_EVENTS`]; to be called before the first
    /// event.
    pub fn with_held_limit(mut self, limit: usize) -> Self {
        self.scheduler = Scheduler::with_held_limit(limit);
        self
    }

    /// Process a single wire protocol event of the shell that wrote `START`
    /// (a line that names no producer).
    pub fn handle_event(&mut self, event: WireEvent) -> Result<(), Box<dyn Error>> {
        self.handle_record(None, event)
    }

    /// Process one wire protocol event of `producer`.
    ///
    /// The event may be held back until the frames of other producers above
    /// it have closed (see `producers`), and other producers' events held
    /// back may be written with it. Returns the first error of the events
    /// written; the others are written all the same.
    pub fn handle_record(
        &mut self,
        producer: Option<Producer>,
        event: WireEvent,
    ) -> Result<(), Box<dyn Error>> {
        let deliveries = self.scheduler.push(producer, event);
        self.apply(deliveries)
    }

    /// Whether the script's `EXIT` event has been written: the recording is
    /// over.
    pub fn exited(&self) -> bool {
        self.scheduler.exited()
    }

    /// Write what the scheduler delivered, in order.
    fn apply(&mut self, deliveries: Vec<Delivery>) -> Result<(), Box<dyn Error>> {
        let mut first_error = None;
        for delivery in deliveries {
            let result = match delivery {
                Delivery::ThreadStart(tid) => {
                    TraceWriter::register_thread_start(self.writer.as_mut(), tid);
                    Ok(())
                }
                Delivery::ThreadSwitch(tid) => {
                    TraceWriter::register_thread_switch(self.writer.as_mut(), tid);
                    Ok(())
                }
                Delivery::ThreadExit(tid) => {
                    TraceWriter::register_thread_exit(self.writer.as_mut(), tid);
                    Ok(())
                }
                Delivery::Event { producer, event } => self.write_event(producer, event),
                Delivery::CloseFrame {
                    producer: _,
                    status: Some(status),
                } => {
                    self.register_int_return(status);
                    Ok(())
                }
                Delivery::CloseFrame {
                    producer: _,
                    status: None,
                } => {
                    TraceWriter::register_return(self.writer.as_mut(), NONE_VALUE);
                    Ok(())
                }
                Delivery::StrayReturn {
                    producer: _,
                    status,
                } => {
                    // The recorder lost the `CALL`, and closing a frame for
                    // it would close the writer-owned `<script>` frame
                    // early, so that `EXIT` would then close `<toplevel>`
                    // with the exit code (or close another producer's
                    // frame). It is reported and dropped.
                    eprintln!(
                        "ct-shell-trace-writer: warning: RETURN status={status} with no open function call; ignored"
                    );
                    Ok(())
                }
                Delivery::Warning(message) => {
                    eprintln!("ct-shell-trace-writer: warning: {message}");
                    Ok(())
                }
                Delivery::Degraded {
                    producer: _,
                    message,
                } => {
                    // Recorded in the trace, where the reader of the thread
                    // whose calls it concerns sees it, as well as reported.
                    eprintln!("ct-shell-trace-writer: warning: {message}");
                    TraceWriter::register_special_event(
                        self.writer.as_mut(),
                        EventLogKind::TraceLogEvent,
                        "",
                        &message,
                    );
                    Ok(())
                }
            };
            if let Err(e) = result {
                first_error.get_or_insert(e);
            }
        }
        first_error.map_or(Ok(()), Err)
    }

    /// The context of `producer`, created when first used as a copy of its
    /// parent's, without the parent's staged arguments: a subshell starts
    /// at the step its parent was at.
    fn context(&mut self, producer: ProducerId) -> &mut ProducerContext {
        while self.contexts.len() <= producer {
            let id = self.contexts.len();
            // Producers are numbered in the order they appear, so a parent
            // has a lower number than its subshell and its context exists.
            let inherited = match self.scheduler.parent(id) {
                Some(parent) if parent < id => ProducerContext {
                    pending_call_args: Vec::new(),
                    ..self.contexts[parent].clone()
                },
                _ => ProducerContext {
                    current_file: None,
                    current_line: 1,
                    pending_call_args: Vec::new(),
                },
            };
            self.contexts.push(inherited);
        }
        &mut self.contexts[producer]
    }

    /// Write one event of `producer`, in its turn (see `producers`).
    fn write_event(
        &mut self,
        producer: ProducerId,
        event: WireEvent,
    ) -> Result<(), Box<dyn Error>> {
        match event {
            WireEvent::Start {
                program,
                shell: _,
                shell_version: _,
            } => {
                self.handle_start(producer, &program)?;
            }
            WireEvent::Path { file } => {
                let path = PathBuf::from(&file);
                TraceWriter::ensure_path_id(self.writer.as_mut(), &path);
                self.registered_paths.push(file);
            }
            WireEvent::Func { name, file, line } => {
                let path = PathBuf::from(&file);
                TraceWriter::ensure_function_id(self.writer.as_mut(), &name, &path, Line(line));
                if name != "<toplevel>" && name != "<script>" {
                    self.registered_functions.insert(name);
                }
            }
            WireEvent::Step { file, line } => {
                let path = PathBuf::from(&file);
                let context = self.context(producer);
                context.current_file = Some(file);
                context.current_line = line;
                TraceWriter::register_step(self.writer.as_mut(), &path, Line(line));
            }
            WireEvent::Call { name } => {
                self.handle_call(producer, &name);
            }
            WireEvent::Arg {
                name,
                value,
                type_flag,
            } => {
                self.handle_arg(producer, &name, &value, &type_flag);
            }
            WireEvent::Var {
                name,
                value,
                type_flag,
            } => {
                self.handle_var(&name, &value, &type_flag);
            }
            WireEvent::Write { content } => {
                TraceWriter::register_special_event(
                    self.writer.as_mut(),
                    EventLogKind::Write,
                    "",
                    &content,
                );
            }
            WireEvent::Error { cmd, status } => {
                let message = format!("command '{cmd}' exited with status {status}");
                TraceWriter::register_special_event(
                    self.writer.as_mut(),
                    EventLogKind::Error,
                    &cmd,
                    &message,
                );
            }
            // The scheduler passes on only a RETURN that has a frame of its
            // producer to close, with that frame innermost.
            WireEvent::Return { status } => {
                self.register_int_return(status);
            }
            // The script's EXIT: the scheduler has closed the frames of its
            // shell (`exit` inside a function leaves them open; each one
            // terminated with the exit status), so this closes `<script>`
            // with the exit code: the script's exit code is the return value
            // of its entry frame however the script ended.
            WireEvent::Exit { code } => {
                self.register_int_return(code);
            }
        }
        Ok(())
    }

    /// Initialize the trace writer files and call start().
    fn handle_start(&mut self, producer: ProducerId, program: &str) -> Result<(), Box<dyn Error>> {
        // CTFS-only: the events stream is always written into a `.ct`
        // container.  The Nim writer derives the actual on-disk filename
        // from the program basename, so the path we pass here is mostly
        // used as a placeholder.
        let events_path = self.output_dir.join("trace.ct");

        TraceWriter::begin_writing_trace_events(self.writer.as_mut(), &events_path)?;

        let program_path = PathBuf::from(program);
        TraceWriter::start(self.writer.as_mut(), &program_path, Line(1));
        self.program = program.to_string();
        let context = self.context(producer);
        context.current_file = Some(program.to_string());
        context.current_line = 1;
        self.started = true;

        // The writer owns the canonical argument-free <toplevel> root.
        // Script argv belongs to a separate entry frame, just as a language's
        // main function follows that root. Opening <toplevel> again produces
        // two roots and violates trace-events.md's start() contract.
        // The matching script-frame close happens on the final EXIT event.
        //
        // Note: clone here is necessary because `handle_arg` borrows
        // `self` mutably and we cannot iterate `self.script_args` while
        // also calling `&mut self` methods.
        let script_args: Vec<String> = self.script_args.clone();
        for (idx, arg_value) in script_args.iter().enumerate() {
            // Use bash/zsh-style positional-parameter names ($1 .. $N).
            // The wire-protocol type flag is always "s" since shell
            // positional parameters are always strings at the OS level.
            let name = format!("${}", idx + 1);
            self.handle_arg(producer, &name, arg_value, "s");
        }
        // Register the script entry call.  This drains the args we
        // just staged and pairs with the `register_return` emitted from
        // the EXIT handler.
        self.handle_call(producer, "<script>");
        Ok(())
    }

    /// Handle a CALL event: look up or auto-register the function, then register the call.
    ///
    /// Any `ARG` events that arrived since the previous `CALL` are drained
    /// from `pending_call_args` and passed to `register_call(fid, args)` so
    /// the call frame in the trace records its positional parameters
    /// (matching the canonical CTFS call-arg staging pattern from Ruby 1.21
    /// onwards).
    fn handle_call(&mut self, producer: ProducerId, name: &str) {
        // Use the producer's current step's file/line as fallback for
        // auto-registration.
        let context = self.context(producer);
        let file = context
            .current_file
            .clone()
            .unwrap_or_else(|| "<unknown>".to_string());
        let path = PathBuf::from(&file);
        let line = Line(context.current_line);

        let function_id = TraceWriter::ensure_function_id(self.writer.as_mut(), name, &path, line);
        if name != "<toplevel>" && name != "<script>" {
            self.registered_functions.insert(name.to_string());
        }
        // Drain any args staged by ARG events received since the previous CALL.
        // Even if the recorder never emits ARG (e.g. an old launcher), this is
        // a no-op: the pending list stays empty and we register an empty arg
        // vector, preserving pre-fix behaviour.
        let args = std::mem::take(&mut self.context(producer).pending_call_args);
        TraceWriter::register_call(self.writer.as_mut(), function_id, args);
    }

    /// Close the innermost frame with the shell status `status` as an `Int`.
    fn register_int_return(&mut self, status: i64) {
        let type_id = TraceWriter::ensure_type_id(self.writer.as_mut(), TypeKind::Int, "Int");
        TraceWriter::register_return(
            self.writer.as_mut(),
            ValueRecord::Int { i: status, type_id },
        );
    }

    /// Handle an ARG event: stage one positional parameter for the next
    /// `CALL`.  Type-flag handling mirrors `handle_var` so the same wire-
    /// protocol type vocabulary applies (`i`/`s`/`a`/`A`/`F`).
    fn handle_arg(&mut self, producer: ProducerId, name: &str, value: &str, type_flag: &str) {
        let value_record = self.value_record_for_flag(value, type_flag);
        let full = TraceWriter::arg(self.writer.as_mut(), name, value_record);
        self.context(producer).pending_call_args.push(full);
    }

    /// Build a `ValueRecord` from a wire-protocol typed value.  Shared
    /// helper so `handle_var` and `handle_arg` agree on the type vocabulary.
    fn value_record_for_flag(&mut self, value: &str, type_flag: &str) -> ValueRecord {
        let (kind, lang_type) = match type_flag {
            "i" => (TypeKind::Int, "Int"),
            "s" => (TypeKind::String, "String"),
            "a" => (TypeKind::Seq, "Array"),
            "A" => (TypeKind::Struct, "AssocArray"),
            "F" => (TypeKind::Float, "Float"),
            _ => (TypeKind::String, "String"),
        };

        let type_id = TraceWriter::ensure_type_id(self.writer.as_mut(), kind, lang_type);

        match type_flag {
            "i" => {
                // Defensive parse: an unparseable integer falls back to 0
                // rather than dropping the arg or panicking.
                let i = value.parse::<i64>().unwrap_or(0);
                ValueRecord::Int { i, type_id }
            }
            "F" => {
                let f = value.parse::<f64>().unwrap_or(0.0);
                ValueRecord::Float { f, type_id }
            }
            // For "s", "a", "A", and default: store as String.  Arrays and
            // assoc arrays are surfaced as their bash/zsh `declare -p` text
            // representation; richer structural decoding is a follow-up.
            _ => ValueRecord::String {
                text: value.to_string(),
                type_id,
            },
        }
    }

    /// Handle a VAR event: map the type flag to TypeKind and create the ValueRecord.
    fn handle_var(&mut self, name: &str, value: &str, type_flag: &str) {
        let value_record = self.value_record_for_flag(value, type_flag);
        TraceWriter::register_variable_with_full_value(self.writer.as_mut(), name, value_record);
    }

    /// Finalize trace files. Call this after EXIT or on EOF.
    ///
    /// This finishes the events stream, writes branded `meta.dat` via
    /// `write_meta_dat`, and then closes the writer.  For the Nim CTFS
    /// backend, `close()` is the step that actually flushes the `.ct`
    /// container file to disk.
    ///
    /// After the writer is closed, a `symbols.json` sidecar is written to the
    /// output directory so that launcher scripts and downstream tools can
    /// access the registered function names without parsing the binary `.ct`
    /// container.  The legacy `trace_metadata.json` / `trace_paths.json`
    /// sidecars were retired with the v3 CTFS rollout — that information now
    /// lives in `meta.dat` / the paths stream inside the container.
    ///
    /// Finally, the source files referenced by the trace are copied into
    /// `files/` (see `copy_source_files`) so the recorded bundle is
    /// self-contained.  This is done only after `close()` has flushed the
    /// container, so a failure copying sources cannot corrupt the trace.
    ///
    /// # Errors
    ///
    /// Returns an error when no trace was written: the writer was never
    /// started because the event stream carried no `START` event. A run that
    /// ends that way has not "completed, trace written"
    /// (`Recorder-CLI-Conventions.md` §6 "Exit Codes"), so it must not report
    /// success; only the writer can tell, since a caller that tests for
    /// `<script>.ct` cannot tell a fresh container from one a previous run
    /// left behind. (A `START` that fails to create the container is reported
    /// by `handle_event`, and the caller is expected to stop there.)
    /// Also returns an error, prefixed `failed to finalize trace:`, when
    /// finalizing the container or writing the bundle's sidecar and source
    /// copies fails.
    pub fn finish(&mut self) -> Result<(), Box<dyn Error>> {
        // Events held back for other producers' frames to close are written
        // now (see `producers`). An error writing them is reported, but the
        // trace is still finalized.
        let deliveries = self.scheduler.finish();
        if let Err(e) = self.apply(deliveries) {
            eprintln!("ct-shell-trace-writer: warning: {e}");
        }
        if !self.started {
            return Err("no trace was written: the event stream carried no START event".into());
        }
        fn finalize(e: impl std::fmt::Display) -> Box<dyn Error> {
            format!("failed to finalize trace: {e}").into()
        }
        TraceWriter::finish_writing_trace_events(self.writer.as_mut()).map_err(finalize)?;
        self.writer
            .write_meta_dat("codetracer-shell-recorders")
            .map_err(finalize)?;
        TraceWriter::close(self.writer.as_mut()).map_err(finalize)?;

        self.write_sidecar_files().map_err(finalize)?;
        self.copy_source_files().map_err(finalize)?;
        Ok(())
    }

    /// Copy every recorded source file into the trace bundle's `files/`
    /// directory so the recording is self-contained.
    ///
    /// The source paths already live in the CTFS paths stream inside the
    /// `.ct` container (interned via `ensure_path_id` on each `Path` wire
    /// event and mirrored into `self.registered_paths`).  This method reads
    /// them straight from memory — there is deliberately no `paths.json` /
    /// `trace_paths.json` sidecar; the launcher no longer participates in
    /// source-file copying.
    ///
    /// `files/` reproduces each recorded source path below it, which is
    /// where the CodeTracer readers look a recorded path up: an absolute
    /// path `/a/b/c.sh` is copied to `files/a/b/c.sh` (the leading `/` is
    /// stripped and the remaining path is reproduced under `files/`).  A
    /// Windows path `C:/a/b/c.sh` loses its drive the same way and also
    /// lands at `files/a/b/c.sh`; see [`files_relative_path`] for the
    /// complete mapping.
    ///
    /// Paths that do not resolve to an existing regular file on disk are
    /// skipped: synthetic paths (`<toplevel>`, `<unknown>`), character
    /// devices under `/dev/*`, and files deleted between recording and
    /// finalization are all non-copyable and simply left out of `files/`.
    /// Duplicate paths (the same file registered more than once) copy the
    /// file at most once because the destination is idempotent.
    fn copy_source_files(&self) -> Result<(), Box<dyn Error>> {
        let files_dir = self.output_dir.join("files");

        for src in &self.registered_paths {
            let src_path = Path::new(src);

            // Only copy real, existing regular files.  `metadata()` follows
            // symlinks, so a symlink to a regular file is copied as its
            // target's contents (matching `cp` semantics).  Anything that is
            // not a regular file — directories, devices, sockets, or a path
            // that does not exist — is skipped.
            match std::fs::metadata(src_path) {
                Ok(meta) if meta.is_file() => {}
                _ => continue,
            }

            // A path with no place inside `files/` (one that climbs above
            // its root, or is not a plain file path at all) is left out,
            // like a path that names no file.
            let Some(relative) = files_relative_path(src) else {
                continue;
            };
            let dest = files_dir.join(relative);

            // `dest` keeps any `..` of the recorded path, so this creates
            // every directory the path passes through.  A POSIX reader that
            // joins the recorded path onto `files/` needs them: the kernel
            // resolves `files/a/b/../c.sh` only when `files/a/b` exists.
            if let Some(parent) = dest.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::copy(src_path, &dest)?;
        }

        Ok(())
    }

    /// Write the `symbols.json` sidecar alongside the `.ct` container.
    ///
    /// This duplicates information already inside the binary container, but
    /// in a human-readable form that shell scripts and simple tools can
    /// consume without a CTFS reader.
    fn write_sidecar_files(&self) -> Result<(), Box<dyn Error>> {
        // symbols.json — array of function names for quick symbol lookup
        let symbols_json: String = format!(
            "[{}]",
            self.registered_functions
                .iter()
                .map(|n| serde_json_escape(n))
                .collect::<Vec<_>>()
                .join(",")
        );
        std::fs::write(self.output_dir.join("symbols.json"), symbols_json)?;

        Ok(())
    }
}

/// Map a recorded source path to the path of its copy relative to the trace
/// bundle's `files/` directory, or `None` when it has no place there.
///
/// The mapping is the one the trace readers apply when they look a recorded
/// path up in `files/`: the root, and on Windows the drive, is dropped and
/// the remaining components are kept.
///
/// - `/a/b/c.sh` -> `a/b/c.sh`
/// - `C:/a/b/c.sh` and `C:\a\b\c.sh` -> `a/b/c.sh`
/// - `//server/share/c.sh` (a UNC path) -> `server/share/c.sh`
/// - a relative path stays relative: `lib/c.sh` -> `lib/c.sh`
///
/// Empty and `.` components are dropped.  A `..` component is kept, so the
/// copy lands where the file system resolves it inside `files/`, the place
/// a reader that joins the recorded path onto `files/` opens:
/// `/a/b/../c.sh` -> `a/b/../c.sh`, which is `files/a/c.sh`.  A path whose
/// `..` would climb above the root of `files/` has no place there, since
/// copying it would write outside `files/`, and neither has a path that
/// ends in `..` or names nothing below the root (`/`, `/a/..`).
///
/// A backslash separates components only in a Windows path, one that starts
/// with a drive (`C:`) or a backslash: in a POSIX path it is an ordinary
/// file-name character.  A Windows path whose component holds a character
/// Windows forbids in file names (`C:relative`, `\\?\C:\x`) is not a plain
/// file path and is refused.
/// <https://learn.microsoft.com/en-us/windows/win32/fileio/naming-a-file>
///
/// This is pure string manipulation, independent of the host, so the
/// Windows mapping is the same, and tested, everywhere.
pub fn files_relative_path(src: &str) -> Option<PathBuf> {
    let bytes = src.as_bytes();
    let has_drive = bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':';
    let windows = has_drive || src.starts_with('\\');

    let rest = if has_drive {
        // `C:` must be followed by a separator: `C:x` is relative to the
        // drive's current directory, which a recording does not capture.
        let rest = &src[2..];
        if !rest.starts_with(['/', '\\']) {
            return None;
        }
        rest
    } else {
        src
    };

    let is_separator = |c: char| c == '/' || (windows && c == '\\');
    let mut components: Vec<&str> = Vec::new();
    // How many directories below the root of `files/` the components
    // reached so far; a `..` at depth 0 would leave `files/`.
    let mut depth = 0usize;
    for component in rest.split(is_separator) {
        match component {
            "" | "." => {}
            ".." => {
                depth = depth.checked_sub(1)?;
                components.push(component);
            }
            _ if windows && component.contains([':', '*', '?', '"', '<', '>', '|']) => {
                return None;
            }
            _ => {
                depth += 1;
                components.push(component);
            }
        }
    }

    match components.last() {
        None | Some(&"..") => None,
        Some(_) => Some(components.iter().collect()),
    }
}

/// Escape a string for embedding in JSON output.
///
/// Produces a quoted JSON string with backslash, double-quote, and control
/// character escaping per RFC 8259 section 7.
fn serde_json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

#[cfg(test)]
mod tests {
    use super::files_relative_path;
    use std::path::PathBuf;

    fn mapped(src: &str) -> Option<PathBuf> {
        files_relative_path(src)
    }

    fn path(components: &[&str]) -> Option<PathBuf> {
        Some(components.iter().collect())
    }

    #[test]
    fn posix_absolute_path_drops_the_root() {
        assert_eq!(mapped("/a/b/c.sh"), path(&["a", "b", "c.sh"]));
        assert_eq!(mapped("//a//b/./c.sh"), path(&["a", "b", "c.sh"]));
    }

    #[test]
    fn posix_backslash_is_a_file_name_character() {
        assert_eq!(mapped("/a/b\\c.sh"), path(&["a", "b\\c.sh"]));
        assert_eq!(mapped("/a/x:y.sh"), path(&["a", "x:y.sh"]));
    }

    #[test]
    fn relative_path_stays_relative() {
        assert_eq!(mapped("lib/c.sh"), path(&["lib", "c.sh"]));
        assert_eq!(mapped("./c.sh"), path(&["c.sh"]));
    }

    #[test]
    fn windows_drive_path_drops_the_drive() {
        assert_eq!(mapped("C:/a/b/c.sh"), path(&["a", "b", "c.sh"]));
        assert_eq!(mapped("c:/a/c.sh"), path(&["a", "c.sh"]));
        assert_eq!(mapped("C:\\a\\b\\c.sh"), path(&["a", "b", "c.sh"]));
        assert_eq!(mapped("D:\\a/b\\c.sh"), path(&["a", "b", "c.sh"]));
    }

    #[test]
    fn windows_long_form_from_cygpath_maps_like_the_readers() {
        // `cygpath -m -l` of an MSYS `/tmp/...` path on a CI runner.
        assert_eq!(
            mapped("C:/Windows/ServiceProfiles/NetworkService/AppData/Local/Temp/x/f.sh"),
            path(&[
                "Windows",
                "ServiceProfiles",
                "NetworkService",
                "AppData",
                "Local",
                "Temp",
                "x",
                "f.sh"
            ])
        );
    }

    #[test]
    fn unc_path_keeps_server_and_share() {
        assert_eq!(
            mapped("//server/share/a/c.sh"),
            path(&["server", "share", "a", "c.sh"])
        );
        assert_eq!(
            mapped("\\\\server\\share\\a\\c.sh"),
            path(&["server", "share", "a", "c.sh"])
        );
    }

    #[test]
    fn dot_dot_resolves_inside_files_and_is_refused_above_it() {
        assert_eq!(mapped("/a/b/../c.sh"), path(&["a", "b", "..", "c.sh"]));
        assert_eq!(
            mapped("C:\\a\\b\\..\\c.sh"),
            path(&["a", "b", "..", "c.sh"])
        );
        assert_eq!(
            mapped("/a/b/../../c.sh"),
            path(&["a", "b", "..", "..", "c.sh"])
        );
        assert_eq!(mapped("/../c.sh"), None);
        assert_eq!(mapped("/a/../../c.sh"), None);
        assert_eq!(mapped("C:/../c.sh"), None);
        assert_eq!(mapped("../c.sh"), None);
    }

    #[test]
    fn path_with_nothing_to_copy_is_refused() {
        assert_eq!(mapped(""), None);
        assert_eq!(mapped("/"), None);
        assert_eq!(mapped("C:/"), None);
        assert_eq!(mapped("/a/.."), None);
        assert_eq!(mapped("/a/b/.."), None);
    }

    #[test]
    fn windows_path_that_is_not_a_plain_file_path_is_refused() {
        // Relative to the drive's current directory.
        assert_eq!(mapped("C:a/c.sh"), None);
        // Verbatim and device namespaces.
        assert_eq!(mapped("\\\\?\\C:\\a\\c.sh"), None);
        // An alternate data stream.
        assert_eq!(mapped("C:/a/c.sh:stream"), None);
    }

    #[test]
    fn synthetic_names_map_to_plain_relative_paths() {
        // `copy_source_files` skips these because no such file exists; the
        // mapping itself does not have to know them.
        assert_eq!(mapped("<unknown>"), path(&["<unknown>"]));
    }
}
