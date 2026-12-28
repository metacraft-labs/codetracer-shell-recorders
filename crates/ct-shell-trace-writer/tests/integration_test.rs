use std::fs;

use codetracer_trace_types::ValueRecord;
use codetracer_trace_writer_nim::{decode_cbor_value_record, NimTraceReaderHandle};

use ct_shell_trace_writer::trace_bridge::TraceBridge;
use ct_shell_trace_writer::wire_protocol::parse_line;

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
/// (CTFS format), regardless of the requested format. The container file is
/// named after the program basename (e.g. `test_script.ct` for a program
/// `/tmp/test_script.sh`). The paths passed to `begin_writing_trace_*` are
/// used internally by the Nim library but the final output is the `.ct` file
/// in the output directory.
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

    // The Nim writer produces a .ct container named after the program basename.
    let ct_path = output_dir.join("test_script.ct");

    assert!(
        ct_path.exists(),
        "test_script.ct should exist at {}. Files in output dir: {:?}",
        ct_path.display(),
        fs::read_dir(output_dir)
            .map(|rd| rd
                .filter_map(|e| e.ok().map(|e| e.file_name()))
                .collect::<Vec<_>>())
            .unwrap_or_default()
    );

    let ct_size = fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size > 0,
        "test_script.ct should be non-empty, got {} bytes",
        ct_size
    );

    // Sanity check: the file should be reasonably sized (at least a few KB for
    // the events, metadata, and paths streams in the container).
    assert!(
        ct_size >= 1024,
        "test_script.ct should be at least 1KB (contains multiple streams), got {} bytes",
        ct_size
    );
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

    let ct_path = output_dir.join("argy.ct");
    assert!(
        ct_path.exists(),
        "argy.ct should exist; files: {:?}",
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

    let stem = std::path::Path::new(program).file_stem().unwrap();
    let ct_path = output_dir.join(stem).with_extension("ct");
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
/// left there, not the one under test, and the tests would silently record
/// with a leftover writer.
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
// the script. A script argument of `-h`, `--help`, `-V` or `--version` must
// therefore be recorded as the script's `$1`, not answered with the writer's
// usage or version, and the writer must still write the trace (exit 0 means
// the recording completed and the trace was written).
// ---------------------------------------------------------------------------

/// The writer's own help and version flags, in both spellings.
const HELP_AND_VERSION_FLAGS: [&str; 4] = ["-h", "--help", "-V", "--version"];

/// Run the writer binary with `args`, feeding `stdin` to it, and return its
/// captured output.
fn run_writer(args: &[&str], stdin: &str) -> std::process::Output {
    use std::io::Write;
    use std::process::{Command, Stdio};

    let bin = locate_trace_writer_binary();
    let mut child = Command::new(&bin)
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

        let ct_path = tmp_dir.path().join("args.ct");
        assert!(
            ct_path.is_file(),
            "`--args {flag}`: args.ct must be written; files: {:?}; stderr={stderr}",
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
// Exit 0 means the recording completed and the trace was written; exit 1
// means the recording failed with a recorder error. A recorder that produced
// no trace but exited 0 would leave the caller with a silently incomplete
// recording. Only the writer knows whether it wrote the trace (a caller
// that tests for `<script>.ct` afterwards cannot tell a fresh container from
// one a previous run left), so the writer's own exit status must say so.
// These run the real binary on real filesystem conditions; nothing is
// mocked.
// ---------------------------------------------------------------------------

/// A well-formed event stream for `/tmp/args.sh`, from START to EXIT.
const ARGS_SCRIPT_EVENTS: &str = "START program=/tmp/args.sh shell=bash shell_version=5.2.0\n\
                                  PATH file=/tmp/args.sh\n\
                                  STEP file=/tmp/args.sh line=1\n\
                                  EXIT code=0\n";

/// The container cannot be created because `<out-dir>/args.ct` is already a
/// directory: the writer must fail, naming the container it could not create,
/// rather than warn and exit 0.
#[test]
fn test_cli_exits_nonzero_when_the_trace_container_cannot_be_created() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let ct_path = tmp_dir.path().join("args.ct");
    fs::create_dir(&ct_path).expect("create the blocking args.ct directory");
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
            && stderr.contains("failed to create streaming CTFS container")
            && stderr.contains(&*ct_path.to_string_lossy()),
        "stderr must report, as an error, the container that could not be created; \
         stderr={stderr}"
    );
    assert!(
        ct_path.is_dir(),
        "the blocking directory must be left as it was"
    );
    assert!(
        !tmp_dir.path().join("symbols.json").exists(),
        "a failed recording must not write the symbols.json sidecar"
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
        !tmp_dir.path().join("args.ct").exists(),
        "no container may appear for a stream without START"
    );
}

/// A `<script>.ct` left by a previous run is not this run's trace. With a
/// stream that has events but no START, the writer writes nothing and must
/// fail even though a regular `args.ct` is present, and must leave that old
/// file untouched.
#[test]
fn test_cli_exits_nonzero_without_start_even_over_a_stale_trace() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let ct_path = tmp_dir.path().join("args.ct");
    fs::write(&ct_path, b"stale trace from a previous run").expect("write stale args.ct");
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
            "{label}: a stale args.ct must not make a run without START succeed; \
             stderr={stderr}"
        );
        assert!(
            stderr.contains("no trace was written"),
            "{label}: stderr must say no trace was written; stderr={stderr}"
        );
        assert_eq!(
            fs::read(&ct_path).expect("read args.ct"),
            b"stale trace from a previous run",
            "{label}: the old file must be left as it was"
        );
    }
}

// ---------------------------------------------------------------------------
// Filesystem paths keep their original bytes.
//
// `--out-dir` is a directory this process creates and writes into. Decoding
// it as UTF-8 with replacement would send the recording to a different
// folder. `--program` names the `.ct` file; the format stores the program
// as UTF-8, so the writer first writes the lossy stem and then restores
// the original bytes.
// ---------------------------------------------------------------------------

/// Run the writer with arguments that may hold bytes that are not UTF-8.
fn run_writer_os(args: &[&std::ffi::OsStr], stdin: &str) -> std::process::Output {
    use std::io::Write;
    use std::process::{Command, Stdio};

    let bin = locate_trace_writer_binary();
    let mut child = Command::new(&bin)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap_or_else(|e| panic!("failed to execute {bin:?}: {e}"));
    let _ = child
        .stdin
        .take()
        .expect("piped stdin")
        .write_all(stdin.as_bytes());
    child
        .wait_with_output()
        .unwrap_or_else(|e| panic!("failed to wait for {bin:?}: {e}"))
}

/// A directory name that is not UTF-8, or `None` when this filesystem
/// refuses such names (APFS on macOS does).
fn non_utf8_dir(parent: &std::path::Path, prefix: &str) -> Option<std::path::PathBuf> {
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStringExt;
        let mut name = prefix.as_bytes().to_vec();
        name.push(0x80);
        let path = parent.join(std::ffi::OsString::from_vec(name));
        match fs::create_dir(&path) {
            Ok(()) => Some(path),
            Err(_) => None,
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (parent, prefix);
        None
    }
}

#[test]
fn test_cli_out_dir_keeps_bytes_that_are_not_utf8() {
    let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
    let Some(bad_out) = non_utf8_dir(tmp_dir.path(), "out") else {
        eprintln!(
            "skipped: --out-dir with bytes that are not UTF-8 — this filesystem rejects such names"
        );
        return;
    };
    let lossy_out = tmp_dir.path().join("out\u{FFFD}");
    fs::create_dir(&lossy_out).expect("create the lossy-named sibling");
    fs::write(lossy_out.join("stale.txt"), b"stale-recording\n").expect("write stale marker");

    let output = run_writer_os(
        &[
            std::ffi::OsStr::new("--out-dir"),
            bad_out.as_os_str(),
            std::ffi::OsStr::new("--program"),
            std::ffi::OsStr::new("/tmp/args.sh"),
        ],
        ARGS_SCRIPT_EVENTS,
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "writer must exit 0 for a non-UTF-8 --out-dir; status {:?}, stderr={stderr}",
        output.status
    );
    assert!(
        bad_out.join("args.ct").is_file(),
        "the recording must be written to the requested --out-dir; stderr={stderr}"
    );
    assert_eq!(
        fs::read(lossy_out.join("stale.txt")).expect("read stale marker"),
        b"stale-recording\n",
        "the lossy-named folder must be left as it was"
    );
    assert!(
        !lossy_out.join("args.ct").exists(),
        "args.ct must not appear in the lossy-named folder"
    );
}

#[test]
fn test_cli_program_name_keeps_bytes_that_are_not_utf8() {
    #[cfg(not(unix))]
    {
        eprintln!(
            "skipped: --program with bytes that are not UTF-8 — this platform's paths are not Unix bytes"
        );
        return;
    }

    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStringExt;

        let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
        let mut name = b"/tmp/bad".to_vec();
        name.push(0x80);
        name.extend_from_slice(b".sh");
        let program = std::ffi::OsString::from_vec(name);

        // Probe whether this filesystem can hold the original stem at all, by
        // creating the `.ct` name the launcher will look for.
        let mut stem = b"bad".to_vec();
        stem.push(0x80);
        stem.extend_from_slice(b".ct");
        let original_ct = tmp_dir.path().join(std::ffi::OsString::from_vec(stem));
        if fs::write(&original_ct, b"").is_err() {
            eprintln!(
                "skipped: --program with bytes that are not UTF-8 — this filesystem rejects such names"
            );
            return;
        }
        fs::remove_file(&original_ct).expect("remove the probe file");

        let out_dir = tmp_dir.path().to_str().expect("utf-8 temp dir");
        let events = "START program=/tmp/bad.sh shell=bash shell_version=5.2.0\n\
                      PATH file=/tmp/bad.sh\n\
                      STEP file=/tmp/bad.sh line=1\n\
                      EXIT code=0\n";
        let output = run_writer_os(
            &[
                std::ffi::OsStr::new("--out-dir"),
                std::ffi::OsStr::new(out_dir),
                std::ffi::OsStr::new("--program"),
                program.as_os_str(),
            ],
            events,
        );
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            output.status.success(),
            "writer must exit 0 for a non-UTF-8 --program; status {:?}, stderr={stderr}",
            output.status
        );
        assert!(
            original_ct.is_file(),
            "the container must keep the original stem of --program; files: {:?}; stderr={stderr}",
            fs::read_dir(tmp_dir.path())
                .map(|rd| rd
                    .filter_map(|e| e.ok().map(|e| e.file_name()))
                    .collect::<Vec<_>>())
                .unwrap_or_default()
        );
    }
}

/// `--out-dir` and `--program` can both hold bytes that are not UTF-8.
/// The CTFS writer opens the lossy form of both; the finished container
/// must still land under the original directory and the original stem.
#[test]
fn test_cli_out_dir_and_program_keep_bytes_that_are_not_utf8() {
    #[cfg(not(unix))]
    {
        eprintln!(
            "skipped: non-UTF-8 --out-dir and --program — this platform's paths are not Unix bytes"
        );
        return;
    }

    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStringExt;

        let tmp_dir = tempfile::tempdir().expect("failed to create temp dir");
        let Some(bad_out) = non_utf8_dir(tmp_dir.path(), "out") else {
            eprintln!(
                "skipped: non-UTF-8 --out-dir and --program — this filesystem rejects such names"
            );
            return;
        };

        let mut program_bytes = b"/tmp/both".to_vec();
        program_bytes.push(0x80);
        program_bytes.extend_from_slice(b".sh");
        let program = std::ffi::OsString::from_vec(program_bytes);

        let mut stem = b"both".to_vec();
        stem.push(0x80);
        stem.extend_from_slice(b".ct");
        let original_ct = bad_out.join(std::ffi::OsString::from_vec(stem));
        if fs::write(&original_ct, b"").is_err() {
            eprintln!(
                "skipped: non-UTF-8 --out-dir and --program — this filesystem rejects such names"
            );
            return;
        }
        fs::remove_file(&original_ct).expect("remove the probe file");

        let events = "START program=/tmp/both.sh shell=bash shell_version=5.2.0\n\
                      PATH file=/tmp/both.sh\n\
                      STEP file=/tmp/both.sh line=1\n\
                      EXIT code=0\n";
        let output = run_writer_os(
            &[
                std::ffi::OsStr::new("--out-dir"),
                bad_out.as_os_str(),
                std::ffi::OsStr::new("--program"),
                program.as_os_str(),
            ],
            events,
        );
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            output.status.success(),
            "writer must exit 0 when --out-dir and --program are not UTF-8; status {:?}, stderr={stderr}",
            output.status
        );
        assert!(
            original_ct.is_file(),
            "the container must land in the original --out-dir under the original stem; stderr={stderr}"
        );
    }
}
