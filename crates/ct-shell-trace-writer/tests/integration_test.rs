use std::fs;

use codetracer_trace_types::ValueRecord;
use codetracer_trace_writer_nim::{decode_cbor_value_record, NimTraceReaderHandle};

use ct_shell_trace_writer::trace_bridge::TraceBridge;
use ct_shell_trace_writer::wire_protocol::parse_line;

mod common;

fn bytes_from_json_array(value: &serde_json::Value) -> Vec<u8> {
    value
        .as_array()
        .unwrap_or_else(|| panic!("expected byte array JSON, got {value:#}"))
        .iter()
        .map(|byte| {
            byte.as_u64()
                .unwrap_or_else(|| panic!("expected byte value, got {byte:#}")) as u8
        })
        .collect()
}

fn decode_value_record(value: &serde_json::Value) -> ValueRecord {
    let bytes = bytes_from_json_array(value);
    cbor4ii::serde::from_slice(&bytes)
        .unwrap_or_else(|e| panic!("failed to decode ValueRecord from {bytes:?}: {e}"))
}

fn value_as_string(value: &ValueRecord) -> Option<&str> {
    match value {
        ValueRecord::String { text, .. } => Some(text),
        _ => None,
    }
}

fn value_as_i64(value: &ValueRecord) -> Option<i64> {
    match value {
        ValueRecord::Int { i, .. } => Some(*i),
        _ => None,
    }
}

fn assert_call_args(
    reader: &NimTraceReaderHandle,
    calls: &[serde_json::Value],
    expected: &[(&str, ExpectedArgValue<'_>)],
) {
    let found = calls.iter().any(|call| {
        let Some(args) = call["args"].as_array() else {
            return false;
        };
        if args.len() != expected.len() {
            return false;
        }

        args.iter()
            .zip(expected.iter())
            .all(|(arg, (name, value))| {
                let Some(varname_id) = arg["varname_id"].as_u64() else {
                    return false;
                };
                let Ok(actual_name) = reader.varname(varname_id) else {
                    return false;
                };
                if actual_name != *name {
                    return false;
                }

                let actual_value = decode_value_record(&arg["value"]);
                match value {
                    ExpectedArgValue::String(expected) => {
                        value_as_string(&actual_value) == Some(*expected)
                    }
                    ExpectedArgValue::Int(expected) => {
                        value_as_i64(&actual_value) == Some(*expected)
                    }
                }
            })
    });

    assert!(
        found,
        "expected a call with args {expected:?}; calls={calls:#?}"
    );
}

#[derive(Debug)]
enum ExpectedArgValue<'a> {
    String(&'a str),
    Int(i64),
}

/// Feed a complete event stream through the wire protocol parser and trace
/// bridge, then verify that trace files are created and non-empty.
///
/// This test exercises the full pipeline: wire protocol parsing -> TraceBridge
/// -> NimTraceWriter -> trace files on disk.
///
/// The Nim trace writer backend always produces a binary `.ct` container file
/// (CTFS format). Whatever the program is called, the bridge leaves it at
/// `<out-dir>/trace.ct`, the name the recorder CLI conventions give it: the
/// Nim writer names the file it streams after the program
/// (`test_script.ct` for `/tmp/test_script.sh`), so the bridge has it write
/// into a staging directory and moves it to `trace.ct` when it is complete.
/// Nothing else is left behind: the output directory then holds only
/// `trace.ct`, `symbols.json` and `files/`, which is empty here
/// (`/tmp/test_script.sh` is not a file, so nothing is copied to it).
#[test]
fn test_full_event_stream_to_trace() {
    let input = r#"START program=/tmp/test_script.sh shell=bash shell_version=5.2.0
PATH file=/tmp/test_script.sh
FUNC name=greet file=/tmp/test_script.sh line=3
STEP file=/tmp/test_script.sh line=1
VAR name=greeting value="hello world" type=s
STEP file=/tmp/test_script.sh line=2
VAR name=count value=42 type=i
WRITE content="hello world"
STEP file=/tmp/test_script.sh line=3
CALL name=greet
STEP file=/tmp/test_script.sh line=4
VAR name=x value=3.14 type=F
ERROR cmd="false" status=1
RETURN status=0
STEP file=/tmp/test_script.sh line=5
EXIT code=0"#;

    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let output_dir = tmp_dir.path();

    // CTFS-only — the Nim backend always produces .ct files.  The
    // `--format` dispatch was removed from TraceBridge in the 2026-05
    // convention compliance pass: CTFS is the only output format.
    let mut bridge = TraceBridge::new(output_dir, "/tmp/test_script.sh", &[]);

    for line_str in input.lines() {
        let line_str = line_str.trim();
        if line_str.is_empty() {
            continue;
        }

        let event =
            parse_line(line_str).unwrap_or_else(|e| panic!("failed to parse '{line_str}': {e}"));
        bridge
            .handle_event(event)
            .unwrap_or_else(|e| panic!("failed to handle event from '{line_str}': {e}"));
    }

    // Finalize trace files
    bridge.finish().expect("finish() should succeed");

    let ct_path = output_dir.join("trace.ct");
    assert_eq!(
        entry_names(output_dir),
        ["files", "symbols.json", "trace.ct"],
        "the output directory must hold trace.ct, files/ and symbols.json, and nothing else"
    );
    assert!(
        entry_names(&output_dir.join("files")).is_empty(),
        "files/ must be there, and empty when no recorded source is a file"
    );

    let ct_size = fs::metadata(&ct_path).unwrap().len();
    // Sanity check: the file should be reasonably sized (at least a few KB for
    // the events, metadata, and paths streams in the container).
    assert!(
        ct_size >= 1024,
        "trace.ct should be at least 1KB (contains multiple streams), got {} bytes",
        ct_size
    );
    assert_eq!(read_program(&ct_path), "/tmp/test_script.sh");
}

/// The names of the entries of `dir`, hidden ones included, sorted.
fn entry_names(dir: &std::path::Path) -> Vec<String> {
    let mut names: Vec<String> = fs::read_dir(dir)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", dir.display()))
        .map(|e| {
            e.expect("directory entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    names.sort();
    names
}

/// The program the `meta.dat` of the container at `ct_path` names.
fn read_program(ct_path: &std::path::Path) -> String {
    NimTraceReaderHandle::open(&ct_path.to_string_lossy())
        .unwrap_or_else(|e| panic!("failed to open Nim CTFS reader for {ct_path:?}: {e}"))
        .program()
}

/// Whether `bytes` start with the CTFS magic.
fn is_ctfs_container(bytes: &[u8]) -> bool {
    bytes.starts_with(common::CTFS_MAGIC)
}

/// Verify that ARG events stage call arguments, drain onto the next CALL
/// event, and survive a read-side CTFS round-trip.  This pins both the
/// script-level `<script>` argv path and a shell-function call argv path.
#[test]
fn test_arg_events_stage_call_args() {
    let input = r#"START program=/tmp/argy.sh shell=bash shell_version=5.2.0
PATH file=/tmp/argy.sh
FUNC name=greet file=/tmp/argy.sh line=3
STEP file=/tmp/argy.sh line=3
ARG name=$1 value="hello world" type=s
ARG name=$2 value=42 type=i
CALL name=greet
STEP file=/tmp/argy.sh line=4
RETURN status=0
EXIT code=0"#;

    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let output_dir = tmp_dir.path();

    // Pass script-level argv through `args` to confirm the script
    // entry call receives them, while the writer-owned root remains empty.
    let mut bridge = TraceBridge::new(
        output_dir,
        "/tmp/argy.sh",
        &["one".to_string(), "two".to_string()],
    );

    for line_str in input.lines() {
        let line_str = line_str.trim();
        if line_str.is_empty() {
            continue;
        }
        let event =
            parse_line(line_str).unwrap_or_else(|e| panic!("failed to parse '{line_str}': {e}"));
        bridge
            .handle_event(event)
            .unwrap_or_else(|e| panic!("failed to handle event from '{line_str}': {e}"));
    }
    bridge.finish().expect("finish() should succeed");

    let ct_path = output_dir.join("trace.ct");
    assert!(
        ct_path.exists(),
        "trace.ct should exist; files: {:?}",
        fs::read_dir(output_dir)
            .map(|rd| rd
                .filter_map(|e| e.ok().map(|e| e.file_name()))
                .collect::<Vec<_>>())
            .unwrap_or_default()
    );

    let reader = NimTraceReaderHandle::open(&ct_path.to_string_lossy())
        .unwrap_or_else(|e| panic!("failed to open Nim CTFS reader for {ct_path:?}: {e}"));
    let calls: Vec<serde_json::Value> = (0..reader.call_count())
        .map(|key| {
            let json = reader.call_json(key).expect("read call JSON");
            serde_json::from_str(&json).unwrap_or_else(|e| panic!("invalid call JSON: {e}: {json}"))
        })
        .collect();

    assert_eq!(
        calls.len(),
        3,
        "expected root, script and greet: {calls:#?}"
    );
    assert_eq!(calls[0]["function_id"], 0);
    assert_eq!(calls[0]["args"], serde_json::json!([]));
    assert_call_args(
        &reader,
        &calls[1..2],
        &[
            ("$1", ExpectedArgValue::String("one")),
            ("$2", ExpectedArgValue::String("two")),
        ],
    );
    assert_call_args(
        &reader,
        &calls[2..3],
        &[
            ("$1", ExpectedArgValue::String("hello world")),
            ("$2", ExpectedArgValue::Int(42)),
        ],
    );
}

/// Feed `input` through a `TraceBridge` for `program` and return every call
/// in the resulting trace as (function name, decoded return value).
fn record_calls(program: &str, input: &str) -> Vec<(String, ValueRecord)> {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let output_dir = tmp_dir.path();
    let mut bridge = TraceBridge::new(output_dir, program, &[]);
    for line_str in input.lines().map(str::trim).filter(|l| !l.is_empty()) {
        let event =
            parse_line(line_str).unwrap_or_else(|e| panic!("failed to parse '{line_str}': {e}"));
        bridge
            .handle_event(event)
            .unwrap_or_else(|e| panic!("failed to handle event from '{line_str}': {e}"));
    }
    bridge.finish().expect("finish() should succeed");

    let ct_path = output_dir.join("trace.ct");
    let reader = NimTraceReaderHandle::open(&ct_path.to_string_lossy())
        .unwrap_or_else(|e| panic!("failed to open Nim CTFS reader for {ct_path:?}: {e}"));
    (0..reader.call_count())
        .map(|key| {
            let json = reader.call_json(key).expect("read call JSON");
            let call: serde_json::Value = serde_json::from_str(&json)
                .unwrap_or_else(|e| panic!("invalid call JSON: {e}: {json}"));
            let function_id = call["function_id"].as_u64().expect("function_id");
            let name = reader.function(function_id).expect("function name");
            // `decode_cbor_value_record` rather than `decode_value_record`:
            // a frame finalisation closed without a value carries a byte
            // that is not a CBOR item, and must surface as a wrong value in
            // the assertion message rather than as a decode panic.
            let bytes = bytes_from_json_array(&call["return_value"]);
            (name, decode_cbor_value_record(&bytes))
        })
        .collect()
}

fn assert_returns_int(calls: &[(String, ValueRecord)], function: &str, expected: i64) {
    let found: Vec<&ValueRecord> = calls
        .iter()
        .filter(|(name, _)| name == function)
        .map(|(_, value)| value)
        .collect();
    assert_eq!(found.len(), 1, "expected one {function} call: {calls:?}");
    match found[0] {
        ValueRecord::Int { i, .. } if *i == expected => {}
        other => panic!("{function} should return Int {expected}, got {other:?}; calls: {calls:?}"),
    }
}

/// A script that calls `exit` inside nested functions ends with two user
/// frames open: no `RETURN` reaches them. The `EXIT` event must close each
/// open frame with the exit status, and then `<script>` with the exit code,
/// instead of closing only the innermost frame and leaving `<script>` for
/// finalisation to close without a value.
#[test]
fn test_exit_closes_frames_left_open_by_exit_inside_functions() {
    let calls = record_calls(
        "/tmp/nested_exit.sh",
        r#"START program=/tmp/nested_exit.sh shell=bash shell_version=5.2.0
PATH file=/tmp/nested_exit.sh
FUNC name=outer file=/tmp/nested_exit.sh line=2
FUNC name=inner file=/tmp/nested_exit.sh line=5
STEP file=/tmp/nested_exit.sh line=8
CALL name=outer
STEP file=/tmp/nested_exit.sh line=3
CALL name=inner
STEP file=/tmp/nested_exit.sh line=6
EXIT code=4"#,
    );
    assert_returns_int(&calls, "inner", 4);
    assert_returns_int(&calls, "outer", 4);
    assert_returns_int(&calls, "<script>", 4);
}

/// A `RETURN` with no user frame open (the recorder lost the matching
/// `CALL`) must not close the writer-owned `<script>` frame, or `EXIT` would
/// then close `<toplevel>` with the exit code and leave `<script>` without it.
#[test]
fn test_unmatched_return_does_not_close_the_script_frame() {
    let calls = record_calls(
        "/tmp/stray_return.sh",
        r#"START program=/tmp/stray_return.sh shell=bash shell_version=5.2.0
PATH file=/tmp/stray_return.sh
STEP file=/tmp/stray_return.sh line=1
RETURN status=7
STEP file=/tmp/stray_return.sh line=2
EXIT code=3"#,
    );
    assert_returns_int(&calls, "<script>", 3);
}

// ---------------------------------------------------------------------------
// CLI convention compliance: CTFS is the only output format.
//
// CTFS is the recorder's sole on-disk output; the previous `--format`
// dispatch was removed in 2026-05.  The binary must now reject every
// `--format`/`-f` invocation with a non-zero exit so a stale launcher
// or external caller surfaces immediately rather than silently writing
// the wrong format.
// ---------------------------------------------------------------------------

/// The writer cargo built for this test run. Not a lookup in `target/`:
/// with `CARGO_TARGET_DIR` set, `target/debug` holds whatever build was
/// left there, not the one under test (codetracer-pm issue
/// `2026-11-15-shell-recorder-tests-run-a-leftover-release-writer-instead-of-the-one-they-just-built`).
fn locate_trace_writer_binary() -> std::path::PathBuf {
    std::path::PathBuf::from(env!("CARGO_BIN_EXE_ct-shell-trace-writer"))
}

#[test]
fn test_cli_rejects_format_flag() {
    let bin = locate_trace_writer_binary();
    for flag in ["--format", "-f"] {
        let output = std::process::Command::new(&bin)
            .args([flag, "json", "--out-dir", "/tmp"])
            .output()
            .unwrap_or_else(|e| panic!("failed to execute {bin:?}: {e}"));
        assert!(
            !output.status.success(),
            "ct-shell-trace-writer must reject `{flag} json` (exit non-zero); \
             got status {:?}, stderr={}",
            output.status,
            String::from_utf8_lossy(&output.stderr)
        );
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            stderr.contains("--format"),
            "rejection message should mention --format; stderr={stderr}"
        );
    }
}

#[test]
fn test_cli_help_omits_format_and_mentions_ct_print() {
    let bin = locate_trace_writer_binary();
    let output = std::process::Command::new(&bin)
        .arg("--help")
        .output()
        .unwrap_or_else(|e| panic!("failed to execute {bin:?}: {e}"));
    assert!(output.status.success(), "--help should exit zero");
    // ct-shell-trace-writer prints `--help` to stderr (it's intended for
    // the recorder operators, not piped consumers).  Concatenate both
    // streams so we don't depend on which one carries the text.
    let combined = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        !combined.contains("--format"),
        "--help must NOT mention --format; got: {combined}"
    );
    assert!(
        combined.contains("--out-dir"),
        "--help missing --out-dir; got: {combined}"
    );
    assert!(
        combined.contains("--version"),
        "--help missing --version; got: {combined}"
    );
    assert!(
        combined.contains("ct print"),
        "--help missing 'ct print'; got: {combined}"
    );
}

#[test]
fn test_cli_version_prints_canonical_line() {
    let bin = locate_trace_writer_binary();
    let output = std::process::Command::new(&bin)
        .arg("--version")
        .output()
        .unwrap_or_else(|e| panic!("failed to execute {bin:?}: {e}"));
    assert!(output.status.success(), "--version should exit zero");
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        stdout.starts_with("ct-shell-trace-writer "),
        "--version line should start with the binary name; got: {stdout}"
    );
}

// ---------------------------------------------------------------------------
// Script arguments that look like writer options.
//
// The launchers pass the recorded script's own arguments to the writer after
// `--args`, which ends the writer's options: everything after it belongs to
// the script (spec `CLI/recorders/shell.md`, "Options", `--`). A script
// argument of `-h`, `--help`, `-V` or `--version` must therefore be recorded
// as the script's `$1`, not answered with the writer's usage or version, and
// the writer must still write the trace (`Recorder-CLI-Conventions.md` §6:
// exit 0 means "recording completed, trace written").
// ---------------------------------------------------------------------------

/// The writer's own help and version flags, in both spellings.
const HELP_AND_VERSION_FLAGS: [&str; 4] = ["-h", "--help", "-V", "--version"];

/// Run the writer binary with `args`, feeding `stdin` to it, and return its
/// captured output.
fn run_writer(args: &[&str], stdin: &str) -> std::process::Output {
    run_writer_in(None, args, stdin)
}

/// `run_writer`, in the working directory `cwd` when one is given.
fn run_writer_in(
    cwd: Option<&std::path::Path>,
    args: &[&str],
    stdin: &str,
) -> std::process::Output {
    run_writer_with(cwd, args.iter().map(std::ffi::OsStr::new), stdin)
}

/// `run_writer_in`, with arguments that need not be UTF-8.
fn run_writer_with<I, S>(
    cwd: Option<&std::path::Path>,
    args: I,
    stdin: &str,
) -> std::process::Output
where
    I: IntoIterator<Item = S>,
    S: AsRef<std::ffi::OsStr>,
{
    use std::io::Write;
    use std::process::{Command, Stdio};

    let bin = locate_trace_writer_binary();
    let mut command = Command::new(&bin);
    if let Some(cwd) = cwd {
        command.current_dir(cwd);
    }
    let mut child = command
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap_or_else(|e| panic!("failed to execute {bin:?}: {e}"));
    // A writer that exits without reading its input (the defect this guards
    // against) closes the pipe early; a broken pipe here is that outcome,
    // which the assertions on the output report, not a harness failure.
    let _ = child
        .stdin
        .take()
        .expect("piped stdin")
        .write_all(stdin.as_bytes());
    child
        .wait_with_output()
        .unwrap_or_else(|e| panic!("failed to wait for {bin:?}: {e}"))
}

#[test]
fn test_cli_script_argument_that_is_a_help_or_version_flag_is_recorded() {
    for flag in HELP_AND_VERSION_FLAGS {
        let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
        let out_dir = tmp_dir.path().to_str().expect("utf-8 temp dir");
        let events = "START program=/tmp/args.sh shell=bash shell_version=5.2.0\n\
                      PATH file=/tmp/args.sh\n\
                      STEP file=/tmp/args.sh line=1\n\
                      EXIT code=0\n";
        let output = run_writer(
            &[
                "--out-dir",
                out_dir,
                "--program",
                "/tmp/args.sh",
                "--args",
                flag,
            ],
            events,
        );
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);

        assert!(
            output.status.success(),
            "`--args {flag}`: the writer must exit 0; status {:?}, stderr={stderr}",
            output.status
        );
        assert!(
            stdout.is_empty(),
            "`--args {flag}`: the writer must not print its version (or anything) \
             to stdout; stdout={stdout}"
        );
        assert!(
            !stderr.contains("Usage:"),
            "`--args {flag}`: the writer must not print its usage; stderr={stderr}"
        );

        let ct_path = tmp_dir.path().join("trace.ct");
        assert!(
            ct_path.is_file(),
            "`--args {flag}`: trace.ct must be written; files: {:?}; stderr={stderr}",
            fs::read_dir(tmp_dir.path())
                .map(|rd| rd
                    .filter_map(|e| e.ok().map(|e| e.file_name()))
                    .collect::<Vec<_>>())
                .unwrap_or_default()
        );

        // The flag is the script's `$1`, carried by the `<script>` entry call
        // (the second call, after the writer-owned argument-free root).
        let reader = NimTraceReaderHandle::open(&ct_path.to_string_lossy())
            .unwrap_or_else(|e| panic!("failed to open Nim CTFS reader for {ct_path:?}: {e}"));
        let calls: Vec<serde_json::Value> = (0..reader.call_count())
            .map(|key| {
                let json = reader.call_json(key).expect("read call JSON");
                serde_json::from_str(&json)
                    .unwrap_or_else(|e| panic!("invalid call JSON: {e}: {json}"))
            })
            .collect();
        assert_eq!(calls.len(), 2, "expected root and script: {calls:#?}");
        let script_fn = calls[1]["function_id"].as_u64().expect("function_id");
        assert_eq!(
            reader.function(script_fn).expect("function name"),
            "<script>"
        );
        assert_call_args(
            &reader,
            &calls[1..2],
            &[("$1", ExpectedArgValue::String(flag))],
        );
    }
}

/// The short spellings of the writer's own options still work when given as
/// options (before `--args`), alongside the long ones covered above.
#[test]
fn test_cli_short_help_and_version_options_still_work() {
    let version = run_writer(&["-V"], "");
    assert!(version.status.success(), "-V should exit zero");
    let stdout = String::from_utf8_lossy(&version.stdout);
    assert_eq!(
        stdout,
        format!("ct-shell-trace-writer {}\n", env!("CARGO_PKG_VERSION")),
        "-V should print exactly the version line"
    );

    let help = run_writer(&["-h"], "");
    assert!(help.status.success(), "-h should exit zero");
    let stderr = String::from_utf8_lossy(&help.stderr);
    assert!(
        stderr.contains("Usage:"),
        "-h should print usage; stderr={stderr}"
    );
}

/// `--help` / `--version` given among the writer's options, before `--args`,
/// is answered even when other options precede it and script arguments
/// follow; no trace is written.
#[test]
fn test_cli_help_and_version_options_before_args_are_answered() {
    for flag in HELP_AND_VERSION_FLAGS {
        let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
        let out_dir = tmp_dir.path().join("out");
        let out_dir_str = out_dir.to_str().expect("utf-8 temp dir");
        let output = run_writer(
            &[
                "--out-dir",
                out_dir_str,
                "--program",
                "/tmp/args.sh",
                flag,
                "--args",
                "plain",
            ],
            "",
        );
        assert!(
            output.status.success(),
            "`{flag}` before --args should exit zero; status {:?}",
            output.status
        );
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);
        if flag == "-V" || flag == "--version" {
            assert!(
                stdout.starts_with("ct-shell-trace-writer "),
                "`{flag}` should print the version; stdout={stdout}"
            );
        } else {
            assert!(
                stderr.contains("Usage:"),
                "`{flag}` should print usage; stderr={stderr}"
            );
        }
        assert!(
            !out_dir.exists(),
            "`{flag}`: help/version must not create the output directory"
        );
    }
}

// ---------------------------------------------------------------------------
// A run that writes no trace must not exit 0.
//
// `Recorder-CLI-Conventions.md` §6 "Exit Codes": 0 means "recording
// completed, trace written", 1 "recording failed (recorder error)"; and
// `CLI/ct/record.md` "Corner Cases" names a recorder that produced no trace
// but exited 0 as the silent-incompleteness pattern. Only the writer knows
// whether it wrote the trace (a caller that tests for `trace.ct`
// afterwards cannot tell a fresh container from one a previous run left), so
// the writer's own exit status must say so. These run the real binary on
// real filesystem conditions; nothing is mocked.
// ---------------------------------------------------------------------------

/// A well-formed event stream for `/tmp/args.sh`, from START to EXIT.
const ARGS_SCRIPT_EVENTS: &str = "START program=/tmp/args.sh shell=bash shell_version=5.2.0\n\
                                  PATH file=/tmp/args.sh\n\
                                  STEP file=/tmp/args.sh line=1\n\
                                  EXIT code=0\n";

/// The container cannot be created because `<out-dir>/trace.ct` is already a
/// directory: the writer must fail, naming the container it could not create,
/// rather than warn and exit 0, and leave nothing of its own behind.
#[test]
fn test_cli_exits_nonzero_when_the_trace_container_cannot_be_created() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let ct_path = tmp_dir.path().join("trace.ct");
    fs::create_dir(&ct_path).expect("create the blocking trace.ct directory");
    let out_dir = tmp_dir.path().to_str().expect("utf-8 temp dir");

    let output = run_writer(
        &["--out-dir", out_dir, "--program", "/tmp/args.sh"],
        ARGS_SCRIPT_EVENTS,
    );
    let stderr = String::from_utf8_lossy(&output.stderr);

    assert_eq!(
        output.status.code(),
        Some(1),
        "a writer that could not create {ct_path:?} must exit 1; stderr={stderr}"
    );
    assert!(
        stderr.contains("ct-shell-trace-writer: error:")
            && stderr.contains(&format!(
                "cannot create the trace container {}: a directory of that name is in the way",
                ct_path.display()
            )),
        "stderr must report, as an error, the container that could not be created; \
         stderr={stderr}"
    );
    assert!(
        ct_path.is_dir(),
        "the blocking directory must be left as it was"
    );
    assert_eq!(
        entry_names(tmp_dir.path()),
        ["trace.ct"],
        "a failed recording must write nothing: no symbols.json, no staging directory"
    );
}

/// An empty event stream carries no START, so no trace is written: the writer
/// must fail and say why.
#[test]
fn test_cli_exits_nonzero_on_an_empty_event_stream() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let out_dir = tmp_dir.path().to_str().expect("utf-8 temp dir");

    let output = run_writer(&["--out-dir", out_dir, "--program", "/tmp/args.sh"], "");
    let stderr = String::from_utf8_lossy(&output.stderr);

    assert_eq!(
        output.status.code(),
        Some(1),
        "a writer that received no START must exit 1; stderr={stderr}"
    );
    assert!(
        stderr.contains("ct-shell-trace-writer: error:")
            && stderr.contains("no trace was written")
            && stderr.contains("START"),
        "stderr must say no trace was written because no START arrived; stderr={stderr}"
    );
    assert!(
        entry_names(tmp_dir.path()).is_empty(),
        "no container, and no staging directory, may appear for a stream without START"
    );
}

/// A `trace.ct` left by a previous run is not this run's trace. With a
/// stream that has events but no START, the writer writes nothing and must
/// fail even though a regular `trace.ct` is present, and must leave that old
/// file untouched.
#[test]
fn test_cli_exits_nonzero_without_start_even_over_a_stale_trace() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let ct_path = tmp_dir.path().join("trace.ct");
    fs::write(&ct_path, b"stale trace from a previous run").expect("write stale trace.ct");
    let out_dir = tmp_dir.path().to_str().expect("utf-8 temp dir");

    let events_without_start = "PATH file=/tmp/args.sh\n\
                                STEP file=/tmp/args.sh line=1\n\
                                EXIT code=0\n";
    for (label, events) in [("empty stream", ""), ("no START", events_without_start)] {
        let output = run_writer(&["--out-dir", out_dir, "--program", "/tmp/args.sh"], events);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert_eq!(
            output.status.code(),
            Some(1),
            "{label}: a stale trace.ct must not make a run without START succeed; \
             stderr={stderr}"
        );
        assert!(
            stderr.contains("no trace was written"),
            "{label}: stderr must say no trace was written; stderr={stderr}"
        );
        assert_eq!(
            fs::read(&ct_path).expect("read trace.ct"),
            b"stale trace from a previous run",
            "{label}: the old file must be left as it was"
        );
        assert_eq!(
            entry_names(tmp_dir.path()),
            ["trace.ct"],
            "{label}: a failed recording must write nothing beside the old trace.ct"
        );
    }
}

// ---------------------------------------------------------------------------
// The container is `<out-dir>/trace.ct`.
//
// The CodeTracer recorder CLI conventions ("Output Directory Structure") give
// a recording's output directory `trace.ct`, `files/` and optional sidecars.
// The Nim writer names the file it streams after the program, so the writer
// streams it into a staging directory inside the output directory and moves
// it to `trace.ct` once the rest of the bundle is written.
// ---------------------------------------------------------------------------

/// Whatever the program is called (an extension, none, several dots, a
/// leading dot, or `trace` itself), the container is `trace.ct`, it names
/// the program in `meta.dat`, and no staging directory or `<program>.ct` is
/// left beside it.
#[test]
fn test_cli_writes_trace_ct_whatever_the_program_is_called() {
    for program in [
        "/tmp/args.sh",
        "/tmp/noext",
        "/tmp/a.b.c.sh",
        "/tmp/.hidden",
        "/tmp/trace.sh",
        "/tmp/trace.ct",
    ] {
        let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
        let out_dir = tmp_dir.path().to_str().expect("utf-8 temp dir");
        let events = format!(
            "START program={program} shell=bash shell_version=5.2.0\n\
             PATH file={program}\n\
             STEP file={program} line=1\n\
             EXIT code=0\n"
        );
        let output = run_writer(&["--out-dir", out_dir, "--program", program], &events);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            output.status.success(),
            "{program}: the writer must exit 0; status {:?}, stderr={stderr}",
            output.status
        );
        assert_eq!(
            entry_names(tmp_dir.path()),
            ["files", "symbols.json", "trace.ct"],
            "{program}: the output directory must hold trace.ct, files/ and symbols.json only"
        );
        let ct_path = tmp_dir.path().join("trace.ct");
        assert!(
            is_ctfs_container(&fs::read(&ct_path).expect("read trace.ct")),
            "{program}: trace.ct must be a CTFS container"
        );
        assert_eq!(
            read_program(&ct_path),
            program,
            "{program}: meta.dat program"
        );
    }
}

/// A `trace.ct` a previous run left is replaced by this run's container, and
/// a file named after the script (`args.ct`, the name the Nim writer streams
/// to) is not touched: the container is streamed into a staging directory of
/// its own, not into the output directory.
#[test]
fn test_cli_replaces_an_old_trace_ct_and_leaves_a_script_named_file_alone() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let ct_path = tmp_dir.path().join("trace.ct");
    let script_named = tmp_dir.path().join("args.ct");
    fs::write(&ct_path, b"stale trace from a previous run").expect("write stale trace.ct");
    fs::write(&script_named, b"a file of the user's").expect("write args.ct");
    let out_dir = tmp_dir.path().to_str().expect("utf-8 temp dir");

    let output = run_writer(
        &["--out-dir", out_dir, "--program", "/tmp/args.sh"],
        ARGS_SCRIPT_EVENTS,
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "the writer must exit 0; status {:?}, stderr={stderr}",
        output.status
    );
    assert!(
        is_ctfs_container(&fs::read(&ct_path).expect("read trace.ct")),
        "trace.ct must now be this run's CTFS container"
    );
    assert_eq!(read_program(&ct_path), "/tmp/args.sh");
    assert_eq!(
        fs::read(&script_named).expect("read args.ct"),
        b"a file of the user's",
        "args.ct must be left as it was"
    );
    assert_eq!(
        entry_names(tmp_dir.path()),
        ["args.ct", "files", "symbols.json", "trace.ct"],
        "no staging directory may be left behind"
    );
}

/// When finishing the bundle fails after the container was written (here the
/// `symbols.json` sidecar cannot be written, because a directory of that name
/// is in the way), the writer exits 1, no `trace.ct` appears, and the staging
/// directory with the container in it is removed.
#[test]
fn test_cli_failed_finish_leaves_no_trace_and_no_staging_directory() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    fs::create_dir(tmp_dir.path().join("symbols.json")).expect("create the blocking directory");
    let out_dir = tmp_dir.path().to_str().expect("utf-8 temp dir");

    let output = run_writer(
        &["--out-dir", out_dir, "--program", "/tmp/args.sh"],
        ARGS_SCRIPT_EVENTS,
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(
        output.status.code(),
        Some(1),
        "the writer must exit 1; stderr={stderr}"
    );
    assert!(
        stderr.contains("ct-shell-trace-writer: error: failed to finalize trace:"),
        "stderr must say finishing the trace failed; stderr={stderr}"
    );
    assert_eq!(
        entry_names(tmp_dir.path()),
        ["symbols.json"],
        "no trace.ct and no staging directory may be left behind"
    );
}

/// An output directory the writer cannot write to stops the recording at
/// START, naming `trace.ct`, before any event is written. Permissions do not
/// bind the superuser, so the case is skipped, by name, when the directory
/// stays writable.
#[cfg(unix)]
#[test]
fn test_cli_exits_nonzero_when_the_output_directory_cannot_be_written() {
    use std::os::unix::fs::PermissionsExt;
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let out = tmp_dir.path().join("out");
    fs::create_dir(&out).expect("create the output directory");
    fs::set_permissions(&out, fs::Permissions::from_mode(0o555)).expect("make it read-only");
    let probe = out.join("probe");
    if fs::write(&probe, b"").is_ok() {
        let _ = fs::remove_file(&probe);
        eprintln!("skipped: read-only permissions do not bind this user");
        return;
    }
    let output = run_writer(
        &[
            "--out-dir",
            out.to_str().expect("utf-8 temp dir"),
            "--program",
            "/tmp/args.sh",
        ],
        ARGS_SCRIPT_EVENTS,
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    fs::set_permissions(&out, fs::Permissions::from_mode(0o755)).expect("make it writable");
    assert_eq!(
        output.status.code(),
        Some(1),
        "the writer must exit 1; stderr={stderr}"
    );
    assert!(
        stderr.contains(&format!(
            "cannot create the trace container {}: cannot create a staging directory in {}",
            out.join("trace.ct").display(),
            out.display()
        )),
        "stderr must name the container and the directory it could not write; stderr={stderr}"
    );
    assert!(
        entry_names(&out).is_empty(),
        "nothing may be written into the output directory"
    );
}

/// `--workdir` names the working directory `meta.dat` records; without it,
/// the writer records its own working directory.
#[test]
fn test_cli_records_the_working_directory() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let out_dir = tmp_dir.path().join("out");
    let out_dir_str = out_dir.to_str().expect("utf-8 temp dir");
    let read_workdir = |label: &str, output: std::process::Output| -> String {
        assert!(
            output.status.success(),
            "{label}: the writer must exit 0; stderr={}",
            String::from_utf8_lossy(&output.stderr)
        );
        NimTraceReaderHandle::open(&out_dir.join("trace.ct").to_string_lossy())
            .unwrap_or_else(|e| panic!("{label}: failed to open trace.ct: {e}"))
            .workdir()
    };

    let named = "/home/someone/a project";
    let output = run_writer(
        &[
            "--out-dir",
            out_dir_str,
            "--program",
            "/tmp/args.sh",
            "--workdir",
            named,
        ],
        ARGS_SCRIPT_EVENTS,
    );
    assert_eq!(read_workdir("--workdir", output), named);

    let cwd = tmp_dir.path().join("cwd");
    fs::create_dir(&cwd).expect("create the working directory");
    let output = run_writer_in(
        Some(&cwd),
        &["--out-dir", out_dir_str, "--program", "/tmp/args.sh"],
        ARGS_SCRIPT_EVENTS,
    );
    let recorded = read_workdir("no --workdir", output);
    if cfg!(unix) {
        let expected = fs::canonicalize(&cwd).expect("canonicalize the working directory");
        assert_eq!(
            recorded,
            expected.to_string_lossy(),
            "without --workdir, the writer's own working directory"
        );
    } else {
        // Windows may report the working directory with short (8.3) names,
        // which `canonicalize` does not give, so only its name is compared.
        assert!(
            recorded.ends_with("cwd"),
            "without --workdir, the writer's own working directory; got {recorded}"
        );
    }
}

/// A staging directory an earlier run left (a writer that was killed cannot
/// remove its own) is removed by the next run in the same output directory,
/// whose bundle then holds only its own entries. Only directories of the
/// staging name are removed: a file of such a name, and a symbolic link to a
/// directory, are left as they were, and the link is not followed.
#[test]
fn test_cli_removes_staging_directories_an_earlier_run_left() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let out = tmp_dir.path().join("out");
    let leftover = out.join(".trace.ct.Ab12Cd");
    fs::create_dir_all(&leftover).expect("create the leftover staging directory");
    fs::write(leftover.join("args.ct"), b"a partial container").expect("write it");
    fs::create_dir(out.join(".trace.ct.Ef34Gh")).expect("create an empty one");
    fs::write(out.join(".trace.ct.note"), b"not a directory").expect("write the file");
    #[cfg(unix)]
    {
        let elsewhere = tmp_dir.path().join("elsewhere");
        fs::create_dir(&elsewhere).expect("create the link's target");
        fs::write(elsewhere.join("keep"), b"kept").expect("write into it");
        std::os::unix::fs::symlink(&elsewhere, out.join(".trace.ct.link"))
            .expect("create the link");
    }
    let expected: &[&str] = if cfg!(unix) {
        &[
            ".trace.ct.link",
            ".trace.ct.note",
            "files",
            "symbols.json",
            "trace.ct",
        ]
    } else {
        &[".trace.ct.note", "files", "symbols.json", "trace.ct"]
    };

    let output = run_writer(
        &[
            "--out-dir",
            out.to_str().expect("utf-8 temp dir"),
            "--program",
            "/tmp/args.sh",
        ],
        ARGS_SCRIPT_EVENTS,
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "the writer must exit 0; status {:?}, stderr={stderr}",
        output.status
    );
    assert_eq!(
        entry_names(&out),
        expected,
        "the leftover staging directories must be gone, and nothing else"
    );
    for removed in [".trace.ct.Ab12Cd", ".trace.ct.Ef34Gh"] {
        assert!(
            stderr.contains(&format!(
                "warning: removed the staging directory {} ",
                out.join(removed).display()
            )),
            "stderr must report the removal of {removed}; stderr={stderr}"
        );
    }
    assert_eq!(
        stderr.matches("staging directory").count(),
        2,
        "only the two directories removed are reported; stderr={stderr}"
    );
    assert_eq!(
        fs::read(out.join(".trace.ct.note")).expect("read the file"),
        b"not a directory"
    );
    #[cfg(unix)]
    assert_eq!(
        fs::read(tmp_dir.path().join("elsewhere").join("keep")).expect("read through the link"),
        b"kept",
        "the link's target must be left as it was"
    );
}

/// A writer killed while it records leaves its staging directory, with the
/// partial container, and no `trace.ct`; the next run in the same output
/// directory removes that directory and writes a complete bundle.
#[test]
fn test_cli_a_killed_writer_leaves_a_staging_directory_the_next_run_removes() {
    use std::io::Write;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let out = tmp_dir.path().join("out");
    let out_str = out.to_str().expect("utf-8 temp dir");
    let staging_dirs = || -> Vec<String> {
        fs::read_dir(&out)
            .map(|rd| {
                rd.filter_map(|e| e.ok())
                    .map(|e| e.file_name().to_string_lossy().into_owned())
                    .filter(|name| name.starts_with(".trace.ct."))
                    .collect()
            })
            .unwrap_or_default()
    };

    let bin = locate_trace_writer_binary();
    let mut child = Command::new(&bin)
        .args(["--out-dir", out_str, "--program", "/tmp/args.sh"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap_or_else(|e| panic!("failed to execute {bin:?}: {e}"));
    let mut stdin = child.stdin.take().expect("piped stdin");
    stdin
        .write_all(
            b"START program=/tmp/args.sh shell=bash shell_version=5.2.0\n\
              PATH file=/tmp/args.sh\n\
              STEP file=/tmp/args.sh line=1\n",
        )
        .expect("write the start of the stream");
    stdin.flush().expect("flush the stream");
    // The stream is left open, so the writer is mid-recording when it is
    // killed: wait until its staging directory is there.
    let deadline = Instant::now() + Duration::from_secs(30);
    while staging_dirs().is_empty() {
        assert!(
            Instant::now() < deadline,
            "the writer created no staging directory in {out:?} after START"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
    child.kill().expect("kill the writer");
    child.wait().expect("reap the writer");
    drop(stdin);

    assert_eq!(
        staging_dirs().len(),
        1,
        "a killed writer leaves its staging directory: {:?}",
        entry_names(&out)
    );
    assert!(
        !out.join("trace.ct").exists(),
        "a killed writer must not leave a trace.ct"
    );

    let output = run_writer(
        &["--out-dir", out_str, "--program", "/tmp/args.sh"],
        ARGS_SCRIPT_EVENTS,
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "the next run must exit 0; status {:?}, stderr={stderr}",
        output.status
    );
    assert!(
        stderr.contains("warning: removed the staging directory"),
        "the next run must report the staging directory it removed; stderr={stderr}"
    );
    assert_eq!(
        entry_names(&out),
        ["files", "symbols.json", "trace.ct"],
        "the next run must leave its bundle and nothing of the killed run"
    );
    assert_eq!(read_program(&out.join("trace.ct")), "/tmp/args.sh");
}

/// A stream records one run, so a second START is reported and ignored: the
/// trace is the first START's, the run succeeds, and the warning names the
/// program of the START that was ignored.
#[test]
fn test_cli_ignores_a_second_start() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let out_dir = tmp_dir.path().to_str().expect("utf-8 temp dir");
    let events = "START program=/tmp/args.sh shell=bash shell_version=5.2.0\n\
                  PATH file=/tmp/args.sh\n\
                  STEP file=/tmp/args.sh line=1\n\
                  START program=/tmp/other.sh shell=bash shell_version=5.2.0\n\
                  STEP file=/tmp/args.sh line=2\n\
                  EXIT code=0\n";
    let output = run_writer(&["--out-dir", out_dir, "--program", "/tmp/args.sh"], events);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "a second START must not fail the recording; status {:?}, stderr={stderr}",
        output.status
    );
    assert!(
        stderr.contains("warning: a second START (program=/tmp/other.sh); ignored"),
        "stderr must report the ignored START; stderr={stderr}"
    );
    assert_eq!(
        entry_names(tmp_dir.path()),
        ["files", "symbols.json", "trace.ct"]
    );
    assert_eq!(
        read_program(&tmp_dir.path().join("trace.ct")),
        "/tmp/args.sh"
    );
}

/// The working directory, whether `--workdir` names it or it is the
/// writer's own, is left out of `meta.dat` when its name is not UTF-8, as
/// `meta.dat` requires, with a warning: the recording itself succeeds. Before
/// the writer read its arguments as the operating system's strings, such a
/// `--workdir` made it panic.
#[cfg(unix)]
#[test]
fn test_cli_leaves_out_a_working_directory_that_is_not_utf8() {
    use std::ffi::OsStr;
    use std::os::unix::ffi::OsStrExt;

    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let out = tmp_dir.path().join("out");
    let read_workdir = |label: &str, output: std::process::Output| -> String {
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            output.status.success(),
            "{label}: the writer must exit 0; status {:?}, stderr={stderr}",
            output.status
        );
        assert!(
            stderr.contains("is not UTF-8, which meta.dat requires, so the trace names none"),
            "{label}: stderr must say why the trace names no working directory; stderr={stderr}"
        );
        NimTraceReaderHandle::open(&out.join("trace.ct").to_string_lossy())
            .unwrap_or_else(|e| panic!("{label}: failed to open trace.ct: {e}"))
            .workdir()
    };
    let raw = OsStr::from_bytes(b"/home/someone/cwd-\xff");

    let args: [&OsStr; 6] = [
        OsStr::new("--out-dir"),
        out.as_os_str(),
        OsStr::new("--program"),
        OsStr::new("/tmp/args.sh"),
        OsStr::new("--workdir"),
        raw,
    ];
    let output = run_writer_with(None, args, ARGS_SCRIPT_EVENTS);
    assert_eq!(read_workdir("--workdir", output), "");

    // Without `--workdir`, from a directory of such a name. Linux only:
    // macOS and Windows file systems do not take the name.
    #[cfg(target_os = "linux")]
    {
        let cwd = tmp_dir.path().join(OsStr::from_bytes(b"cwd-\xff"));
        fs::create_dir(&cwd).expect("create the working directory");
        let output = run_writer_with(
            Some(&cwd),
            [
                OsStr::new("--out-dir"),
                out.as_os_str(),
                OsStr::new("--program"),
                OsStr::new("/tmp/args.sh"),
            ],
            ARGS_SCRIPT_EVENTS,
        );
        assert_eq!(read_workdir("the writer's own", output), "");
    }
}

/// A program path that is not UTF-8 cannot be recorded as text: the writer
/// refuses it by name and exits 1, rather than panic (exit 101) as it did
/// when it read its arguments with `std::env::args`.
#[cfg(unix)]
#[test]
fn test_cli_refuses_a_program_that_is_not_utf8() {
    use std::ffi::OsStr;
    use std::os::unix::ffi::OsStrExt;

    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let output = run_writer_with(
        None,
        [
            OsStr::new("--out-dir"),
            tmp_dir.path().as_os_str(),
            OsStr::new("--program"),
            OsStr::from_bytes(b"/tmp/\xff.sh"),
        ],
        ARGS_SCRIPT_EVENTS,
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(
        output.status.code(),
        Some(1),
        "the writer must exit 1; stderr={stderr}"
    );
    assert!(
        stderr.contains("ct-shell-trace-writer: error: --program is not UTF-8: /tmp/\u{FFFD}.sh"),
        "stderr must name the argument it refused; stderr={stderr}"
    );
    assert!(
        entry_names(tmp_dir.path()).is_empty(),
        "nothing may be written"
    );
}

/// An output directory whose name is not UTF-8 is refused by name, exit 1,
/// before anything is created: the trace writer library takes the
/// container's path as text, so it would look for a directory of another
/// name and fail with a misleading error.
#[cfg(unix)]
#[test]
fn test_cli_refuses_an_output_directory_that_is_not_utf8() {
    use std::ffi::OsStr;
    use std::os::unix::ffi::OsStrExt;

    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let out = tmp_dir.path().join(OsStr::from_bytes(b"out-\xff"));
    let output = run_writer_with(
        None,
        [
            OsStr::new("--out-dir"),
            out.as_os_str(),
            OsStr::new("--program"),
            OsStr::new("/tmp/args.sh"),
        ],
        ARGS_SCRIPT_EVENTS,
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(
        output.status.code(),
        Some(1),
        "the writer must exit 1; stderr={stderr}"
    );
    assert!(
        stderr.contains(&format!(
            "ct-shell-trace-writer: error: --out-dir is not UTF-8: {}",
            out.to_string_lossy()
        )),
        "stderr must name the argument it refused; stderr={stderr}"
    );
    assert!(
        entry_names(tmp_dir.path()).is_empty(),
        "nothing may be written"
    );
}

/// Two runs in one output directory at once are not supported, but they
/// must not leave a bundle of mixed parts. The later run's `START` removes
/// the earlier run's staging directory, and says so; the earlier run then
/// fails at its end, saying why, before it writes its `symbols.json` or its
/// source copies into the later run's bundle, which stays whole.
///
/// Unix only: Windows cannot remove a directory holding an open file, so
/// there the removal fails with a warning and both runs finish.
#[cfg(unix)]
#[test]
fn test_cli_a_run_whose_staging_directory_another_run_removed_writes_nothing() {
    use std::io::Write;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let out = tmp_dir.path().join("out");
    let out_str = out.to_str().expect("utf-8 temp dir");
    // A script per run, `a.sh` defining and calling `from_a`, `b.sh`
    // `from_b`, so each run's `symbols.json` and source copy are its own.
    let script = |name: &str| -> String {
        let path = tmp_dir.path().join(format!("{name}.sh"));
        fs::write(&path, format!("from_{name}() {{ :; }}\nfrom_{name}\n"))
            .expect("write the script");
        path.to_str().expect("utf-8 temp dir").to_string()
    };
    let events = |path: &str, name: &str| -> String {
        format!(
            "START program={path} shell=bash shell_version=5.2.0\n\
             PATH file={path}\n\
             FUNC name=from_{name} file={path} line=1\n\
             STEP file={path} line=2\n\
             CALL name=from_{name}\n\
             STEP file={path} line=1\n\
             RETURN status=0\n"
        )
    };
    let (a, b) = (script("a"), script("b"));

    // Run A records up to the end of its script, its stream left open.
    let bin = locate_trace_writer_binary();
    let mut run_a = Command::new(&bin)
        .args(["--out-dir", out_str, "--program", a.as_str()])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap_or_else(|e| panic!("failed to execute {bin:?}: {e}"));
    let mut stdin_a = run_a.stdin.take().expect("piped stdin");
    stdin_a
        .write_all(events(&a, "a").as_bytes())
        .expect("write run A's stream");
    stdin_a.flush().expect("flush run A's stream");
    // Wait until run A's START has created its container in its staging
    // directory, not only the directory: run B removing the directory in
    // between would fail run A at START, which is not the case here.
    let container_staged = || -> bool {
        fs::read_dir(&out).is_ok_and(|entries| {
            entries.flatten().any(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".trace.ct.")
                    && fs::read_dir(entry.path()).is_ok_and(|mut inside| inside.next().is_some())
            })
        })
    };
    let deadline = Instant::now() + Duration::from_secs(30);
    while !container_staged() {
        assert!(
            Instant::now() < deadline,
            "run A staged no container in {out:?} after START"
        );
        std::thread::sleep(Duration::from_millis(20));
    }

    // Run B records a whole script in the same output directory.
    let output_b = run_writer(
        &["--out-dir", out_str, "--program", b.as_str()],
        &(events(&b, "b") + "EXIT code=0\n"),
    );
    let stderr_b = String::from_utf8_lossy(&output_b.stderr);
    assert!(
        output_b.status.success(),
        "run B must exit 0; status {:?}, stderr={stderr_b}",
        output_b.status
    );
    assert!(
        stderr_b.contains("warning: removed the staging directory"),
        "run B must report the staging directory it removed; stderr={stderr_b}"
    );

    // Run A ends.
    stdin_a
        .write_all(b"EXIT code=0\n")
        .expect("write run A's EXIT");
    drop(stdin_a);
    let output_a = run_a.wait_with_output().expect("wait for run A");
    let stderr_a = String::from_utf8_lossy(&output_a.stderr);
    assert_eq!(
        output_a.status.code(),
        Some(1),
        "run A must fail; stderr={stderr_a}"
    );
    assert!(
        stderr_a.contains("is gone") && stderr_a.contains("two runs in one output directory"),
        "run A must say why it failed; stderr={stderr_a}"
    );

    // The bundle is run B's, whole.
    assert_eq!(entry_names(&out), ["files", "symbols.json", "trace.ct"]);
    assert_eq!(read_program(&out.join("trace.ct")), b);
    assert_eq!(
        fs::read_to_string(out.join("symbols.json")).expect("read symbols.json"),
        r#"["from_b"]"#,
        "symbols.json must be run B's"
    );
    let copy = |path: &str| common::files_copy_path(&out, std::path::Path::new(path));
    assert!(copy(&b).is_file(), "files/ must hold run B's script");
    assert!(
        !copy(&a).exists(),
        "files/ must not hold run A's script: {:?}",
        copy(&a)
    );
}
