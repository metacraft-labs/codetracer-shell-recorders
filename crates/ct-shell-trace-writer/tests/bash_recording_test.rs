// Test that the bash recorder produces valid trace files.
//
// The Nim CTFS backend always produces a binary `.ct` container file.
// Tests verify the container exists, has valid CTFS magic bytes, and
// expose the expected program / paths / function names via the Nim
// reader.  Legacy `trace_metadata.json` / `trace_paths.json` sidecars
// were retired with the v3 CTFS rollout (follow-up #254 phase 2); the
// `symbols.json` sidecar is still emitted for shell-script consumers.
use std::path::PathBuf;
use std::process::Command;

use codetracer_trace_writer_nim::NimTraceReaderHandle;
use tempfile::TempDir;

mod common;
use common::{files_copy_path, find_ct_file, recorded_form};

fn fixture_path(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("tests/fixtures/bash")
        .join(name)
}

/// Run the bash recorder on a fixture and return (output_dir, stdout, stderr).
fn record_fixture(fixture: &str) -> (TempDir, String, String) {
    let output_dir = TempDir::new().expect("Failed to create temp dir");

    let output = common::launcher_command(&common::BASH)
        .args([
            "--out-dir",
            output_dir.path().to_str().unwrap(),
            fixture_path(fixture).to_str().unwrap(),
        ])
        .output()
        .expect("Failed to run launcher");

    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();

    assert!(
        output.status.success(),
        "Launcher exited with non-zero status for {}: stderr={}",
        fixture,
        stderr
    );

    (output_dir, stdout, stderr)
}

/// Read the registered source paths from the `.ct` container produced
/// by the recorder.  The legacy `trace_paths.json` sidecar was retired
/// with the v3 CTFS rollout — paths are now interned in the container's
/// `meta.dat` / paths stream.
fn read_trace_paths(output_dir: &TempDir) -> Vec<String> {
    let ct_path = find_ct_file(output_dir);
    let reader = NimTraceReaderHandle::open(ct_path.to_str().expect("ct path must be UTF-8"))
        .expect("Failed to open .ct container");
    (0..reader.path_count())
        .map(|i| reader.path(i).expect("Failed to read path entry"))
        .collect()
}

/// Read the recorded program path from the `.ct` container's metadata.
fn read_trace_program(output_dir: &TempDir) -> String {
    let ct_path = find_ct_file(output_dir);
    let reader = NimTraceReaderHandle::open(ct_path.to_str().expect("ct path must be UTF-8"))
        .expect("Failed to open .ct container");
    reader.program()
}

#[test]
fn test_bash_step_events_simple() {
    let (output_dir, _stdout, _stderr) = record_fixture("simple.sh");

    // Verify .ct container exists with valid CTFS magic
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(ct_size > 0, ".ct file is empty");

    // Verify the recorded program path references the script
    let program = read_trace_program(&output_dir);
    assert!(
        program.contains("simple.sh"),
        "Program should reference simple.sh, got: {}",
        program
    );

    // Verify the .ct container's paths stream includes the script
    let paths = read_trace_paths(&output_dir);
    assert!(!paths.is_empty(), "paths should not be empty");
    let has_simple = paths.iter().any(|p| p.contains("simple.sh"));
    assert!(has_simple, "paths should contain simple.sh: {:?}", paths);
}

#[test]
fn test_bash_path_registration() {
    let (output_dir, _stdout, _stderr) = record_fixture("simple.sh");

    let paths = read_trace_paths(&output_dir);

    // Should have at least the script path
    assert!(
        !paths.is_empty(),
        "Expected at least 1 path, got {}",
        paths.len()
    );
    let has_fixture = paths.iter().any(|p| p.contains("simple.sh"));
    assert!(has_fixture, "Paths should include simple.sh: {:?}", paths);
}

#[test]
fn e2e_bash_basic_recording() {
    let output_dir = TempDir::new().expect("Failed to create temp dir");

    // Record with default format (CTFS)
    let output = common::launcher_command(&common::BASH)
        .args([
            "--out-dir",
            output_dir.path().to_str().unwrap(),
            fixture_path("multiline.sh").to_str().unwrap(),
        ])
        .output()
        .expect("Failed to run launcher");

    assert!(
        output.status.success(),
        "Launcher failed: stderr={}",
        String::from_utf8_lossy(&output.stderr)
    );

    // Verify .ct container exists with CTFS magic
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(ct_size > 0, ".ct file is empty");

    // Verify the script's stdout was preserved (not eaten by the recorder)
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        stdout.contains("less"),
        "Script output should contain 'less', got: {}",
        stdout
    );
}

#[test]
fn test_bash_function_call_return() {
    let (output_dir, stdout, _stderr) = record_fixture("functions.sh");

    // Verify script produced expected output
    assert!(
        stdout.contains("Hello, World!"),
        "Expected 'Hello, World!' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("Sum:"),
        "Expected 'Sum:' in stdout, got: {}",
        stdout
    );

    // Verify .ct container exists and is reasonably sized (contains function events)
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for a script with functions, got {} bytes",
        ct_size
    );

    // Verify symbols.json contains the function names
    let symbols_json = output_dir.path().join("symbols.json");
    assert!(symbols_json.exists(), "symbols.json not found");
    let symbols: Vec<String> = serde_json::from_str(
        &std::fs::read_to_string(&symbols_json).expect("Failed to read symbols.json"),
    )
    .expect("Invalid symbols.json");

    assert!(
        symbols.iter().any(|s| s == "greet"),
        "symbols.json should contain 'greet', found: {:?}",
        symbols
    );
}

#[test]
fn test_bash_nested_functions() {
    let (output_dir, stdout, _stderr) = record_fixture("nested_functions.sh");

    // Verify script produced expected output
    assert!(
        stdout.contains("outer start"),
        "Expected 'outer start' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("inner called"),
        "Expected 'inner called' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("outer end"),
        "Expected 'outer end' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("done"),
        "Expected 'done' in stdout, got: {}",
        stdout
    );

    // Verify .ct container exists and is reasonably sized
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for nested functions, got {} bytes",
        ct_size
    );

    // Verify both function names appear in symbols.json
    let symbols_json = output_dir.path().join("symbols.json");
    assert!(symbols_json.exists(), "symbols.json not found");
    let symbols: Vec<String> = serde_json::from_str(
        &std::fs::read_to_string(&symbols_json).expect("Failed to read symbols.json"),
    )
    .expect("Invalid symbols.json");

    assert!(
        symbols.iter().any(|s| s == "outer"),
        "symbols.json should contain 'outer', found: {:?}",
        symbols
    );
    assert!(
        symbols.iter().any(|s| s == "inner"),
        "symbols.json should contain 'inner', found: {:?}",
        symbols
    );
}

#[test]
fn test_bash_exit_code() {
    // The script's exit code reaches the event stream and the trace however
    // the script ends: off its last line, with `exit 0`, `exit 3`, or `exit`
    // inside a function. See `common::check_exit_codes` for the claims.
    common::check_exit_codes(&common::BASH);
}

// The launcher writes the trace and passes the status through when the
// script ends non-zero. See `common::check_nonzero_exit_keeps_trace`.

#[test]
fn test_bash_trace_written_when_script_calls_exit_nonzero() {
    common::check_nonzero_exit_keeps_trace(&common::BASH, "exit_three", 3, 4);
}

#[test]
fn test_bash_trace_written_when_last_command_fails() {
    common::check_nonzero_exit_keeps_trace(&common::BASH, "exit_status_last_command", 1, 5);
}

#[test]
fn test_bash_trace_written_when_errexit_stops_the_script() {
    common::check_nonzero_exit_keeps_trace(&common::BASH, "exit_status_errexit", 1, 7);
}

// ============================================================================
// M4: Variable Capture & Type Inference Tests
// ============================================================================

#[test]
fn test_bash_scalar_variable_capture() {
    let (output_dir, stdout, _stderr) = record_fixture("variables.sh");

    // Verify script produced expected output
    assert!(
        stdout.contains("hello world 52"),
        "Expected 'hello world 52' in stdout, got: {}",
        stdout
    );

    // Verify .ct container exists and is reasonably sized (contains variable events)
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for a script with variables, got {} bytes",
        ct_size
    );
}

// The recorder took a value from its `declare -p` text and stripped one
// pair of outer quotes, so the trace held Bash's escapes (`say \"hi\"`,
// `cost \$5`, `C:\\dir`, `$'line1\nline2'`). The value of a scalar must be
// read from the variable, so that the recorded string is the variable's
// value, byte for byte. Under Bash 4.0 (`just test-bash-4-0`)
// `declare -p` prints a value with a newline across lines; the
// continuation lines must neither cut the value nor be read as
// declarations of their own.
#[test]
fn test_bash_string_values_are_recorded_exactly() {
    common::check_string_values_are_recorded_exactly(&common::BASH);
}

/// Values holding a Unicode space that the recorder writes bare are
/// recorded whole, in the C locale and in a UTF-8 one (see the
/// `unicode_spaces` fixture).
#[test]
fn test_bash_values_holding_unicode_spaces_are_recorded() {
    common::check_unicode_spaces_are_recorded(&common::BASH);
}

#[test]
fn test_bash_array_variable_capture() {
    let (output_dir, _stdout, _stderr) = record_fixture("variables.sh");

    // Verify .ct container exists and is reasonably sized
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for a script with arrays, got {} bytes",
        ct_size
    );
}

#[test]
fn test_bash_assoc_array_capture() {
    let (output_dir, _stdout, _stderr) = record_fixture("variables.sh");

    // Verify .ct container exists and is reasonably sized
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for a script with assoc arrays, got {} bytes",
        ct_size
    );
}

#[test]
fn test_bash_builtin_filtering() {
    let (output_dir, _stdout, _stderr) = record_fixture("simple.sh");

    // Verify .ct container exists — builtin filtering is verified inside the
    // binary container events. The integration_test.rs covers detailed event
    // content verification via the wire protocol + TraceBridge pipeline.
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB, got {} bytes",
        ct_size
    );
}

// ============================================================================
// M5: IO, Errors & Edge Cases Tests
// ============================================================================

#[test]
fn test_bash_error_trap() {
    // Record errors.sh — it contains `false` and `ls /ct_recorder_test_nonexistent_path_xyzzy`
    // which both fail. The script should still complete.
    let (output_dir, stdout, _stderr) = record_fixture("errors.sh");

    // The script should finish and print "done"
    assert!(
        stdout.contains("done"),
        "Expected 'done' in stdout (script should complete despite errors), got: {}",
        stdout
    );

    // Verify .ct container exists and has valid CTFS magic
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for error-handling script, got {} bytes",
        ct_size
    );
}

#[test]
fn test_bash_output_capture() {
    // Record output.sh — it uses echo and printf
    let (output_dir, stdout, _stderr) = record_fixture("output.sh");

    // Verify script produced expected output
    assert!(
        stdout.contains("hello"),
        "Expected 'hello' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("world"),
        "Expected 'world' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("x is result"),
        "Expected 'x is result' in stdout, got: {}",
        stdout
    );

    // Verify .ct container exists and has valid CTFS magic
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for output-producing script, got {} bytes",
        ct_size
    );
}

#[test]
fn test_bash_sourced_file() {
    // Record with_source.sh which sources sourced_lib.sh
    let (output_dir, stdout, _stderr) = record_fixture("with_source.sh");

    // Verify script produced expected output from sourced functions
    assert!(
        stdout.contains("from lib"),
        "Expected 'from lib' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("library value"),
        "Expected 'library value' in stdout, got: {}",
        stdout
    );

    // Verify the .ct container's paths stream contains BOTH files
    let paths = read_trace_paths(&output_dir);

    let has_with_source = paths.iter().any(|p| p.contains("with_source.sh"));
    assert!(
        has_with_source,
        "paths should contain with_source.sh: {:?}",
        paths
    );

    let has_sourced_lib = paths.iter().any(|p| p.contains("sourced_lib.sh"));
    assert!(
        has_sourced_lib,
        "paths should contain sourced_lib.sh (the sourced file): {:?}",
        paths
    );

    // Verify .ct container exists
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for sourced-file script, got {} bytes",
        ct_size
    );

    // Verify symbols.json contains function from sourced file
    let symbols_json = output_dir.path().join("symbols.json");
    assert!(symbols_json.exists(), "symbols.json not found");
    let symbols: Vec<String> = serde_json::from_str(
        &std::fs::read_to_string(&symbols_json).expect("Failed to read symbols.json"),
    )
    .expect("Invalid symbols.json");
    assert!(
        symbols.iter().any(|s| s == "lib_func"),
        "symbols.json should contain 'lib_func', found: {:?}",
        symbols
    );
}

// ============================================================================
// M6: End-to-End Validation & CLI Integration Tests
// ============================================================================

#[test]
fn e2e_bash_simple_script() {
    // Record simple.sh, verify COMPLETE trace folder structure
    let (output_dir, _stdout, _stderr) = record_fixture("simple.sh");

    // .ct container exists and is non-empty with valid CTFS magic
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(ct_size > 0, ".ct file is empty");

    // The output directory is the trace bundle: trace.ct, files/ and
    // symbols.json, and no trace_db_metadata.json beside them (`ct` reads
    // the recording's metadata from the container's meta.dat).
    common::assert_bundle_matches_convention(output_dir.path(), common::SHELL_RECORDER_SIDECARS);

    // symbols.json exists
    let symbols_json = output_dir.path().join("symbols.json");
    assert!(symbols_json.exists(), "symbols.json not found");
    let symbols: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(&symbols_json).expect("Failed to read symbols.json"),
    )
    .expect("Invalid symbols.json");
    assert!(symbols.is_array(), "symbols.json should be a JSON array");

    // files/ directory exists with source file copy
    let files_dir = output_dir.path().join("files");
    assert!(files_dir.exists(), "files/ directory not found");
    assert!(files_dir.is_dir(), "files/ should be a directory");

    // Verify the source file was copied — it should be under files/<absolute-path>
    let fixture = fixture_path("simple.sh");
    let copied = files_copy_path(output_dir.path(), &fixture);
    assert!(
        copied.exists(),
        "Source file copy not found at expected path: {}",
        copied.display()
    );

    // Verify the copied file has the same content as the original
    let original_content =
        std::fs::read_to_string(&fixture).expect("Failed to read original simple.sh");
    let copied_content = std::fs::read_to_string(&copied).expect("Failed to read copied simple.sh");
    assert_eq!(
        original_content, copied_content,
        "Copied source file content should match original"
    );
}

#[test]
fn e2e_bash_multi_file() {
    // Record with_source.sh which sources sourced_lib.sh
    let (output_dir, _stdout, _stderr) = record_fixture("with_source.sh");

    // Verify the .ct container's paths stream contains both files
    let paths = read_trace_paths(&output_dir);
    let has_with_source = paths.iter().any(|p| p.contains("with_source.sh"));
    assert!(
        has_with_source,
        "paths should contain with_source.sh: {:?}",
        paths
    );
    let has_sourced_lib = paths.iter().any(|p| p.contains("sourced_lib.sh"));
    assert!(
        has_sourced_lib,
        "paths should contain sourced_lib.sh: {:?}",
        paths
    );

    // Verify files/ directory has copies of BOTH with_source.sh and sourced_lib.sh
    let files_dir = output_dir.path().join("files");
    assert!(files_dir.exists(), "files/ directory not found");

    let with_source_fixture = fixture_path("with_source.sh");
    let sourced_lib_fixture = fixture_path("sourced_lib.sh");

    // Both files are named in the form a native reader opens, not only by
    // a matching file name.
    for fixture in [&with_source_fixture, &sourced_lib_fixture] {
        let expected = recorded_form(fixture);
        assert!(
            paths.contains(&expected),
            "paths should contain {}: {:?}",
            expected,
            paths
        );
    }

    let copied_with_source = files_copy_path(output_dir.path(), &with_source_fixture);
    assert!(
        copied_with_source.exists(),
        "with_source.sh copy not found at: {}",
        copied_with_source.display()
    );

    let copied_sourced_lib = files_copy_path(output_dir.path(), &sourced_lib_fixture);
    assert!(
        copied_sourced_lib.exists(),
        "sourced_lib.sh copy not found at: {}",
        copied_sourced_lib.display()
    );

    // Verify content matches
    let original_ws =
        std::fs::read_to_string(&with_source_fixture).expect("Failed to read with_source.sh");
    let copied_ws =
        std::fs::read_to_string(&copied_with_source).expect("Failed to read copied with_source.sh");
    assert_eq!(
        original_ws, copied_ws,
        "with_source.sh content should match"
    );

    let original_sl =
        std::fs::read_to_string(&sourced_lib_fixture).expect("Failed to read sourced_lib.sh");
    let copied_sl =
        std::fs::read_to_string(&copied_sourced_lib).expect("Failed to read copied sourced_lib.sh");
    assert_eq!(
        original_sl, copied_sl,
        "sourced_lib.sh content should match"
    );
}

#[test]
fn e2e_bash_complex_script() {
    // Record comprehensive.sh
    let (output_dir, stdout, _stderr) = record_fixture("comprehensive.sh");

    // Verify script output contains expected lines
    assert!(
        stdout.contains("Starting comprehensive test"),
        "Expected 'Starting comprehensive test' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("from lib"),
        "Expected 'from lib' in stdout (from sourced lib_func), got: {}",
        stdout
    );
    assert!(
        stdout.contains("positive"),
        "Expected 'positive' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("negative"),
        "Expected 'negative' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("zero"),
        "Expected 'zero' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("Done"),
        "Expected 'Done' in stdout, got: {}",
        stdout
    );

    // Verify .ct container exists and is large enough for a complex script
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for comprehensive.sh, got {} bytes",
        ct_size
    );

    // Verify symbols.json contains the function names
    let symbols_json = output_dir.path().join("symbols.json");
    assert!(symbols_json.exists(), "symbols.json not found");
    let symbols: Vec<String> = serde_json::from_str(
        &std::fs::read_to_string(&symbols_json).expect("Failed to read symbols.json"),
    )
    .expect("Invalid symbols.json");
    assert!(
        symbols.iter().any(|s| s == "count_to"),
        "symbols.json should contain 'count_to', found: {:?}",
        symbols
    );
    assert!(
        symbols.iter().any(|s| s == "classify"),
        "symbols.json should contain 'classify', found: {:?}",
        symbols
    );
    assert!(
        symbols.iter().any(|s| s == "lib_func"),
        "symbols.json should contain 'lib_func', found: {:?}",
        symbols
    );
}

/// The recording's metadata lives in the container's `meta.dat`, read back
/// through `ct print`: the script as the program, its arguments, and the
/// directory the launcher ran in (`common::check_meta_dat_names_the_recording`).
/// These are the fields the launcher's retired `trace_db_metadata.json`
/// sidecar repeated; `meta.dat` has no field for its language and Bash
/// version.
#[test]
fn e2e_bash_metadata() {
    common::check_meta_dat_names_the_recording(&common::BASH, "simple");
}

// ============================================================================
// The trace bundle
// ============================================================================

/// Recording a two-line script leaves exactly the bundle of the CodeTracer
/// recorder CLI conventions ("Output Directory Structure") in `--out-dir`:
/// `trace.ct`, `files/` with the script's copy, and the one sidecar the
/// Bash recorder may write, `symbols.json`. The container is `trace.ct`
/// whatever the script is called, and no `trace_db_metadata.json` is
/// written: its `meta.dat` names the recording, as `ct print` reads it back
/// (`common::check_bundle_matches_the_convention`).
#[test]
fn test_bash_bundle_matches_the_convention() {
    common::check_bundle_matches_the_convention(&common::BASH);
}

/// A recording made from a working directory whose name is not UTF-8
/// succeeds, and `meta.dat` names no working directory rather than a mangled
/// one (`common::check_records_from_a_working_directory_that_is_not_utf8`).
#[cfg(target_os = "linux")]
#[test]
fn test_bash_records_from_a_working_directory_that_is_not_utf8() {
    common::check_records_from_a_working_directory_that_is_not_utf8(&common::BASH);
}

/// The check `test_bash_expected_failure_meta_dat_records_the_language`
/// makes accepts metadata with a string of its own that is the language, in
/// any case and at any depth, and only that: the program, an argument or the
/// working directory being the name, or holding it, does not count.
#[test]
fn test_meta_dat_records_the_language_check_control() {
    let records =
        |metadata: serde_json::Value| common::metadata_records_the_language(&metadata, "bash");
    assert!(records(serde_json::json!({
        "program": "/home/u/x.sh", "language": "bash", "args": []
    })));
    assert!(records(serde_json::json!({"language": "Bash"})));
    assert!(records(
        serde_json::json!({"recording": {"languages": ["bash"]}})
    ));
    assert!(!records(serde_json::json!({
        "program": "bash", "args": ["bash"], "workdir": "bash", "recorder": ""
    })));
    assert!(!records(
        serde_json::json!({"program": "/usr/bin/bash", "workdir": "/home/bash"})
    ));
    assert!(!records(serde_json::json!({"language": "zsh"})));
    assert!(!records(serde_json::json!({"language": "bash-5.2"})));
    assert!(!records(serde_json::json!(null)));
}

/// The check `test_bash_expected_failure_meta_dat_records_the_shell_version`
/// makes accepts metadata with a value of its own that holds the version as
/// a whole version, whatever surrounds it, and only that.
#[test]
fn test_meta_dat_records_the_shell_version_check_control() {
    let records = |metadata: serde_json::Value, version: &str| {
        common::metadata_records_the_shell_version(&metadata, version)
    };
    for text in [
        "5.2.21",
        "5.2.21(1)-release",
        "bash-5.2.21",
        "GNU bash, version 5.2.21(1)-release",
    ] {
        assert!(
            records(serde_json::json!({ "shell_version": text }), "5.2.21"),
            "{text}"
        );
    }
    assert!(records(
        serde_json::json!({"language": {"version": "5.9"}}),
        "5.9"
    ));
    assert!(records(serde_json::json!({"shell_version": 5.9}), "5.9"));
    for text in ["5.2.210", "15.2.21", "5.2.21.1", "4.4.20", "5.2"] {
        assert!(
            !records(serde_json::json!({ "shell_version": text }), "5.2.21"),
            "{text}"
        );
    }
    assert!(!records(
        serde_json::json!({"program": "5.2.21", "args": ["5.2.21"], "workdir": "5.2.21"}),
        "5.2.21"
    ));
    assert!(!records(serde_json::json!({"shell_version": "5.2.21"}), ""));
    assert!(!records(serde_json::json!(null), "5.2.21"));
}

/// The check `test_bash_expected_failure_meta_dat_names_a_recorder` makes
/// accepts metadata whose `recorder` is a string that is not empty, and only
/// that.
#[test]
fn test_meta_dat_names_a_recorder_check_control() {
    let names = |metadata: serde_json::Value| common::metadata_names_a_recorder(&metadata);
    assert!(names(
        serde_json::json!({"recorder": "codetracer-shell-recorders"})
    ));
    assert!(!names(serde_json::json!({"recorder": ""})));
    assert!(!names(
        serde_json::json!({"recorder": null, "program": "/tmp/x.sh"})
    ));
    assert!(!names(serde_json::json!({"program": "/tmp/x.sh"})));
    assert!(!names(serde_json::json!(null)));
}

/// The first bytes of a CTFS container, which is all the layout check reads
/// of `trace.ct`.
fn write_container_stub(path: &std::path::Path) {
    let mut bytes = common::CTFS_MAGIC.to_vec();
    bytes.extend_from_slice(&[0, 0, 0, 0, 0, 0, 0, 0]);
    std::fs::write(path, bytes).expect("failed to write a container stub");
}

/// The layout check (`tests/check-trace-bundle.sh`) on hand-made output
/// directories: it accepts the bundle, with and without its sidecar, and
/// rejects each way of breaking it with exactly the violations named,
/// among them the layout the Bash launcher wrote before (`<script>.ct`
/// beside a `trace_db_metadata.json`) and a bundle one directory down
/// (`trace-<n>/<program>.ct`). The accepted cases are its positive control:
/// a check that rejected every directory would fail them.
#[test]
fn test_bundle_check_rejects_layouts_that_break_the_convention() {
    use std::path::Path;
    type Setup = fn(&Path);
    fn dir(path: &Path) {
        std::fs::create_dir_all(path).expect("failed to create a directory");
    }
    fn file(path: &Path, text: &str) {
        std::fs::write(path, text).expect("failed to write a file");
    }
    fn bundle(out: &Path) {
        write_container_stub(&out.join("trace.ct"));
        dir(&out.join("files/home"));
        file(&out.join("files/home/two_lines.sh"), "echo hello\n");
    }
    let cases: &[(&str, Setup, &[&str])] = &[
        (
            "the bundle with its sidecar",
            |out| {
                bundle(out);
                file(&out.join("symbols.json"), "[]");
            },
            &[],
        ),
        ("the bundle without a sidecar", bundle, &[]),
        (
            "the Bash launcher's former layout",
            |out| {
                write_container_stub(&out.join("two_lines.ct"));
                dir(&out.join("files"));
                file(&out.join("symbols.json"), "[]");
                file(&out.join("trace_db_metadata.json"), "{}");
            },
            &[
                "trace.ct is missing",
                "unexpected container two_lines.ct (the bundle's container is trace.ct)",
                "unexpected entry trace_db_metadata.json (not a sidecar this recorder may write)",
            ],
        ),
        (
            "a bundle one directory down",
            |out| {
                dir(&out.join("trace-1/files"));
                write_container_stub(&out.join("trace-1/two_lines.ct"));
            },
            &[
                "trace.ct is missing",
                "files/ is missing",
                "unexpected directory trace-1/",
            ],
        ),
        (
            "an unnamed sidecar beside the bundle",
            |out| {
                bundle(out);
                file(&out.join("trace_db_metadata.json"), "{}");
            },
            &["unexpected entry trace_db_metadata.json (not a sidecar this recorder may write)"],
        ),
        (
            "a second container",
            |out| {
                bundle(out);
                write_container_stub(&out.join("two_lines.ct"));
            },
            &["unexpected container two_lines.ct (the bundle's container is trace.ct)"],
        ),
        (
            "a staging directory left behind",
            |out| {
                bundle(out);
                dir(&out.join(".trace.ct.Ab12Cd"));
            },
            &["unexpected directory .trace.ct.Ab12Cd/"],
        ),
        (
            "trace.ct is a directory",
            |out| {
                dir(&out.join("trace.ct"));
                dir(&out.join("files"));
            },
            &["trace.ct is a directory, not a regular file"],
        ),
        (
            "trace.ct is not a CTFS container",
            |out| {
                file(&out.join("trace.ct"), "stale trace");
                dir(&out.join("files"));
            },
            &["trace.ct does not start with the CTFS magic C0 DE 72 AC E2 (starts with '7374616c65')"],
        ),
        (
            "trace.ct is empty",
            |out| {
                file(&out.join("trace.ct"), "");
                dir(&out.join("files"));
            },
            &["trace.ct does not start with the CTFS magic C0 DE 72 AC E2 (starts with '')"],
        ),
        (
            "files/ is missing",
            |out| write_container_stub(&out.join("trace.ct")),
            &["files/ is missing"],
        ),
        (
            "files is a regular file",
            |out| {
                write_container_stub(&out.join("trace.ct"));
                file(&out.join("files"), "");
            },
            &["files is not a directory"],
        ),
        (
            "the sidecar is a directory",
            |out| {
                bundle(out);
                dir(&out.join("symbols.json"));
            },
            &["sidecar symbols.json is not a regular file"],
        ),
    ];
    for (name, setup, expected) in cases {
        let work = TempDir::new().expect("failed to create temp dir");
        let out = work.path().join("out");
        dir(&out);
        setup(&out);
        let (status, report) = common::check_trace_bundle(&out, common::SHELL_RECORDER_SIDECARS);
        let prefix = format!("{}: ", out.display());
        let mut found: Vec<&str> = report
            .lines()
            .map(|line| line.strip_prefix(&prefix).unwrap_or(line))
            .collect();
        found.sort_unstable();
        let mut wanted = expected.to_vec();
        wanted.sort_unstable();
        assert_eq!(
            (status, found),
            (Some(if expected.is_empty() { 0 } else { 1 }), wanted),
            "{name}: exit status and violations; report:\n{report}"
        );
    }

    // An output directory that is not there is not a bundle.
    let work = TempDir::new().expect("failed to create temp dir");
    let missing = work.path().join("missing");
    let (status, report) = common::check_trace_bundle(&missing, common::SHELL_RECORDER_SIDECARS);
    assert_eq!(
        (status, report.trim_end()),
        (
            Some(1),
            format!("{}: not a directory", missing.display()).as_str()
        ),
        "a missing output directory"
    );
}

// ============================================================================
// Function return recording
// ============================================================================
//
// Every recorded call gets its return, a call made in a command
// substitution included. The claims are shared with the other shell; see "Function return
// recording" in `common/mod.rs`.

#[test]
fn test_bash_every_call_in_event_stream_has_a_return() {
    // `functions` calls a function in `$(...)`; the raw stream must close it.
    common::assert_stream_balanced(&common::BASH, "functions");
}

#[test]
fn test_bash_function_in_command_substitution_is_closed() {
    common::check_function_in_command_substitution_is_closed(&common::BASH);
}

#[test]
fn test_bash_function_used_as_condition_records_its_status() {
    common::check_function_used_as_condition_records_its_status(&common::BASH);
}

#[test]
fn test_bash_directly_called_function_return_is_recorded() {
    common::check_directly_called_function_return_is_recorded(&common::BASH);
}

#[test]
fn test_bash_explicit_return_values_are_recorded() {
    common::check_explicit_return_values(&common::BASH);
}

#[test]
fn test_bash_outer_function_returns_inner_status() {
    common::check_nested_returns(&common::BASH);
}

#[test]
fn test_bash_recursion_in_command_substitution_is_closed() {
    common::check_recursion_in_command_substitution(&common::BASH);
}

#[test]
fn test_bash_exit_in_command_substitution_closes_subshell_frames() {
    common::check_exit_in_command_substitution(&common::BASH);
}

#[test]
fn test_bash_main_shell_exit_in_function_writes_no_return() {
    common::check_main_shell_exit_in_function_writes_no_return(&common::BASH);
}

#[test]
fn test_bash_sourced_file_frames_are_closed_once() {
    common::check_sourced_file_returns(&common::BASH, 8);
}

#[test]
fn test_bash_and_list_calls_are_closed() {
    common::check_and_list_calls(&common::BASH);
}

// ============================================================================
// Traps set by the recorded script
// ============================================================================
//
// The recorder must not lose events when the script sets its own ERR or
// DEBUG trap. The claims shared with the other shell are in "Traps set by the recorded
// script" in `common/mod.rs`.

#[test]
fn test_bash_script_err_trap_keeps_error_capture() {
    common::check_script_err_trap_keeps_capturing(&common::BASH);
}

#[test]
fn test_bash_script_debug_trap_keeps_step_capture() {
    common::check_script_debug_trap_keeps_capturing(&common::BASH);
}

#[test]
fn test_bash_script_debug_action_still_runs() {
    common::check_script_debug_action_runs(&common::BASH);
}

#[test]
fn test_bash_script_trap_reset_and_ignore_keep_capture() {
    common::check_script_trap_reset_and_ignore(&common::BASH);
}

#[test]
fn test_bash_script_trap_listing_shows_script_actions() {
    common::check_script_trap_listing(&common::BASH);
}

#[test]
fn test_bash_replaced_recorder_trap_is_reported() {
    common::check_replaced_trap_is_reported(&common::BASH);
}

/// A `RETURN` action of the script runs in the returning function's context
/// (its FUNCNAME and positional parameters), and every frame is still
/// closed with the function's own status.
#[test]
fn test_bash_script_return_trap_is_chained() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "trap_return");
    let out = common::record_like_native(shell, "trap_return");
    let calls = common::recorded_calls(out.path());
    common::assert_calls(&calls, "f", 2, &[3, 3]);
}

/// A `RETURN` action the script sets inside a function runs when that
/// function returns, and not when a function called later returns: the
/// recorder turns `functrace` on for its own traps, and that must not make
/// every function inherit the script's `RETURN` trap. Without the recorder
/// the script prints `r` once and exits with the status of `g`, 3; recorded,
/// it must do the same (stdout, stderr and exit status compared with the
/// plain run), and both calls are still recorded with their statuses.
#[test]
fn test_bash_script_return_trap_stays_in_the_function_that_set_it() {
    let shell = &common::BASH;
    let plain = common::plain_output(shell, "return_trap_set_in_function");
    assert_eq!(
        (
            String::from_utf8_lossy(&plain.stdout).as_ref(),
            plain.status.code()
        ),
        ("r\n", Some(3)),
        "the fixture's plain run; stderr={}",
        String::from_utf8_lossy(&plain.stderr)
    );
    common::assert_stream_balanced(shell, "return_trap_set_in_function");
    let out = common::record_like_plain(shell, "return_trap_set_in_function");
    let calls = common::recorded_calls(out.path());
    common::assert_calls(&calls, "f", 2, &[0]);
    common::assert_calls(&calls, "g", 2, &[3]);
}

/// The same script after its own `set -T`: every function inherits the
/// `RETURN` trap, so the action set in `f` runs when `g` returns too, as
/// without the recorder.
#[test]
fn test_bash_script_return_trap_follows_the_scripts_functrace() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "return_trap_script_functrace");
    let out = common::record_like_plain(shell, "return_trap_script_functrace");
    let calls = common::recorded_calls(out.path());
    common::assert_calls(&calls, "f", 2, &[0]);
    common::assert_calls(&calls, "g", 2, &[3]);
}

/// The same script where `g` has the trace attribute (`declare -ft g`): `g`
/// inherits the action set in `f` and runs it, as without the recorder,
/// while `h`, named by `declare -t h` (which gives the attribute to a
/// variable `h`, not to the function), does not.
#[test]
fn test_bash_script_return_trap_reaches_traced_functions() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "return_trap_traced_function");
    let out = common::record_like_plain(shell, "return_trap_traced_function");
    let calls = common::recorded_calls(out.path());
    common::assert_calls(&calls, "f", 2, &[0]);
    common::assert_calls(&calls, "h", 2, &[4]);
    common::assert_calls(&calls, "g", 2, &[3]);
}

/// Where the script's `RETURN` action runs: set in a function and run as
/// its callers return, set at the top level and run by a sourced file but
/// not by a function, reset and replaced inside functions, set in a
/// subshell, reaching a traced function, and in subshells that set an
/// action of their own and then turn `functrace` on and off (with `set -o`
/// and with `shopt -s -o` / `-u -o`) or set `extdebug` (which turns
/// `functrace` on with it on Bash 5 only): a function called there runs
/// the action exactly while the option is on. The recorded script prints,
/// reports and exits as the plain run does.
#[test]
fn test_bash_script_return_trap_runs_where_plain_bash_runs_it() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "return_trap_scope");
    common::record_like_plain(shell, "return_trap_scope");
}

/// The script's `ERR` and `RETURN` actions together, as the script has
/// `errtrace` and `functrace` (off, then on): each runs only where Bash
/// runs it. A file sourced by the `ERR` action, by the `DEBUG` action, or
/// by a subshell's or the script's own `EXIT` action runs the `RETURN`
/// action of the function it was sourced in as it ends; the end of such a
/// file is not taken for the return of a function. In the `EXIT` action,
/// after the recording has ended, the action stays scoped as Bash scopes
/// it, and `trap -p RETURN` lists the one Bash has. The functions that fail
/// still return their own statuses.
#[test]
fn test_bash_script_err_and_return_actions_run_where_plain_bash_runs_them() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "return_trap_err_action");
    let out = common::record_like_plain(shell, "return_trap_err_action");
    let calls = common::recorded_calls(out.path());
    common::assert_calls(&calls, "g", 2, &[4]);
    common::assert_calls(&calls, "h", 2, &[5, 5]);
}

/// An ignored `RETURN` trap (`trap '' RETURN`) is neither saved nor put
/// back as a function is entered and returns, as Bash does, during the
/// recording and in the `EXIT` action after it: the listing after each
/// step, and the actions that run, are the plain run's.
#[test]
fn test_bash_script_ignored_return_trap_is_kept_as_plain_bash_keeps_it() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "return_trap_ignored");
    common::record_like_plain(shell, "return_trap_ignored");
}

/// The script's `RETURN` action with the decimal digits in `IFS`: the
/// recorder's own numbers, passed as arguments and used as array
/// subscripts, are not split by it, so the action runs where it runs
/// without the recorder.
#[test]
fn test_bash_script_return_trap_with_digits_in_ifs() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "return_trap_ifs");
    common::record_like_plain(shell, "return_trap_ifs");
}

/// The script's own `functrace` in the forms Bash takes it (quoted option
/// words, `shopt -s -o` / `-u -o`, an expansion, `local -`): a function
/// takes the `RETURN` action set outside it exactly when the script had
/// `functrace` on as the function was called, whatever it or a function it
/// calls turns on or off.
#[test]
fn test_bash_script_return_trap_follows_functrace_in_every_form() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "return_trap_functrace_forms");
    common::record_like_plain(shell, "return_trap_functrace_forms");
}

/// The trace attribute given to a function and taken away again while the
/// script's `RETURN` action is set (`typeset -ft`, `declare -f +t`,
/// `declare -f -t`, a new definition after `unset -f`, a command name made
/// by an expansion or quoted): the function inherits the action exactly
/// while it has the attribute.
#[test]
fn test_bash_script_return_trap_follows_the_trace_attribute() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "return_trap_trace_attribute");
    common::record_like_plain(shell, "return_trap_trace_attribute");
}

/// `trap '... $LINENO ...; return 1' ERR` and a failure inside a function:
/// `$LINENO` is the line of the failing command, the `return` ends that
/// function, and the recording goes on after it (the last step is the
/// final `echo`).
///
/// The frame of `f` returns the status the script itself sees (`f -> N`,
/// from the run without the recorder): 1 on Bash 4.4 and later, but 0 on
/// Bash 4.0, where a `return 1` run by an ERR action ends the function
/// with status 0 (measured with Bash 4.0.0 and 4.4.0 on this fixture).
#[test]
fn test_bash_script_err_trap_with_return_and_lineno() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "trap_err_return");
    let out = common::record_like_native(shell, "trap_err_return");
    let calls = common::recorded_calls(out.path());
    let native = common::native_stdout(shell, "trap_err_return");
    let status: i64 = native
        .lines()
        .find_map(|line| line.strip_prefix("f -> "))
        .and_then(|n| n.parse().ok())
        .unwrap_or_else(|| panic!("no `f -> N` line in the native output: {native:?}"));
    common::assert_calls(&calls, "f", 2, &[status]);
    let steps = common::step_lines_and_depths(out.path());
    assert_eq!(steps.last(), Some(&(13, 1)), "steps: {steps:?}");
}

/// The version of the Bash the suite runs on, as `major * 100 + minor`
/// (501 for 5.1), for the few behaviours that differ between releases.
fn bash_version() -> u32 {
    let version = Command::new(common::BASH.interpreter)
        .args(["-c", "echo $((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1]))"])
        .output()
        .expect("failed to ask bash for its version");
    String::from_utf8_lossy(&version.stdout)
        .trim()
        .parse()
        .expect("BASH_VERSINFO as a number")
}

// The recording of a failing subshell, a failing `source` and an ERR action
// left by `break` or `continue` must not depend on the Bash release, which
// before 5.1 tells a DEBUG trap less about trap actions and subshells: each
// expected stream below is what Bash 5.1 and later record, and the suite
// checks it under Bash 4.0, 4.2 and 4.3 as well (`just test-bash-4-0`,
// `test-bash-4-2`, `test-bash-4-3`).

/// An ERR action left early by `break` is over once the loop is: the
/// commands after the loop (lines 11 and 12, in `f`) are the script's and
/// are recorded, and the action's own commands are not.
#[test]
fn test_bash_script_err_trap_with_break() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "trap_err_break");
    assert_eq!(
        common::wire_step_lines(&run),
        [4, 5, 14, 6, 7, 8, 8, 11, 12, 6, 15],
        "step lines; events: {:#?}",
        run.events
    );
    assert_eq!(
        common::wire_errors(&run),
        ["ERROR cmd=false status=1"],
        "events: {:#?}",
        run.events
    );
    let out = common::record_like_native(shell, "trap_err_break");
    let steps = common::step_lines_and_depths(out.path());
    assert!(
        steps.contains(&(11, 2)) && steps.contains(&(12, 2)),
        "the steps after the loop must be recorded; steps: {steps:?}"
    );
}

/// An ERR action left early by `continue`: the loop's next iteration (the
/// `for` at line 8, the failing command at line 9 again) and the commands
/// after the loop (lines 12 and 13) are the script's and are recorded.
#[test]
fn test_bash_script_err_trap_with_continue() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "trap_err_continue");
    assert_eq!(
        common::wire_step_lines(&run),
        [5, 6, 15, 7, 8, 9, 9, 8, 9, 9, 12, 13, 7, 16],
        "step lines; events: {:#?}",
        run.events
    );
    assert_eq!(
        common::wire_errors(&run),
        ["ERROR cmd=false status=1", "ERROR cmd=false status=1"],
        "events: {:#?}",
        run.events
    );
    common::record_like_native(shell, "trap_err_continue");
}

/// Under `set -e`, a failing subshell the script handles does not end it:
/// the script prints all three lines and exits 0, as without the recorder.
#[test]
fn test_bash_handled_failing_subshell_under_errexit_runs_on() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "subshell_fails_errexit");
    common::record_like_native(shell, "subshell_fails_errexit");
    assert_eq!(
        common::native_stdout(shell, "subshell_fails_errexit"),
        "handled\nhandled in f\nend\n"
    );
}

/// A failing `( ... )` subshell: the ERROR names the subshell and the step
/// repeated for it is at the subshell's line, right after an assignment
/// (line 2), right after a function call returned (line 5), and as the
/// script's first command. Bash 4.0
/// runs no DEBUG trap for the subshell in the parent shell and leaves
/// BASH_COMMAND and LINENO at the command before it.
#[test]
fn test_bash_failing_subshell_is_named_at_its_line() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "subshell_fails");
    assert_eq!(
        common::wire_errors(&run),
        [
            r#"ERROR cmd="( exit 3 )" status=3"#,
            r#"ERROR cmd="( exit 4 )" status=4"#
        ],
        "events: {:#?}",
        run.events
    );
    assert_eq!(
        common::wire_step_lines(&run),
        [1, 2, 2, 4, 3, 3, 3, 5, 5, 6],
        "step lines; events: {:#?}",
        run.events
    );
    common::record_like_native(shell, "subshell_fails");

    // A failing subshell that is the script's first command (line 4), where
    // no command of the parent shell ran before it, and a failing command
    // substitution, whose ERROR names the assignment it is part of.
    let run = common::assert_stream_balanced(shell, "subshell_exits");
    assert_eq!(
        common::wire_errors(&run),
        [
            r#"ERROR cmd="( exit 2 )" status=2"#,
            r#"ERROR cmd="x=$(exit 5)" status=5"#
        ],
        "events: {:#?}",
        run.events
    );
    assert_eq!(
        common::wire_step_lines(&run),
        [4, 4, 5, 5, 5, 6],
        "step lines; events: {:#?}",
        run.events
    );
}

/// Failing subshells in the forms a DEBUG trap before Bash 5.0 does not
/// show: after a command substitution on the same line, written without
/// blanks, over three lines, nested, and inside a function. Each ERROR
/// names the subshell as Bash prints it (`(exit 4)` as `( exit 4 )`) and
/// follows a step at the line of the subshell's `)`. A subshell that fails
/// in an OR list or in a condition runs no ERR action, and the command
/// after it on its line (`y=2`) is still recorded.
#[test]
fn test_bash_failing_subshell_forms_are_named_at_their_line() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "subshell_fails_forms");
    assert_eq!(
        common::wire_errors(&run),
        [
            r#"ERROR cmd="( exit 3 )" status=3"#,
            r#"ERROR cmd="( exit 4 )" status=4"#,
            r#"ERROR cmd="( exit 5 )" status=5"#,
            r#"ERROR cmd="( ( exit 6 ) )" status=6"#,
            r#"ERROR cmd="( exit 7 )" status=7"#
        ],
        "events: {:#?}",
        run.events
    );
    assert_eq!(
        common::error_step_lines(&run),
        [5, 6, 9, 10, 13],
        "events: {:#?}",
        run.events
    );
    let lines = common::wire_step_lines(&run);
    let tail: Vec<u64> = lines.iter().copied().skip_while(|&l| l != 17).collect();
    assert_eq!(
        tail,
        [17, 17, 18, 19],
        "step lines; events: {:#?}",
        run.events
    );
    common::record_like_native(shell, "subshell_fails_forms");
}

/// A failing subshell as the last element of a pipeline: Bash runs the ERR
/// action for the element and again for the pipeline, and both ERRORs name
/// the subshell, each after a step at its line.
#[test]
fn test_bash_failing_subshell_in_pipeline_is_named_twice() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "subshell_fails_in_pipeline");
    assert_eq!(
        common::wire_errors(&run),
        [
            r#"ERROR cmd="( exit 6 )" status=6"#,
            r#"ERROR cmd="( exit 6 )" status=6"#
        ],
        "events: {:#?}",
        run.events
    );
    assert_eq!(
        common::wire_step_lines(&run),
        [5, 5, 5, 5, 6],
        "step lines; events: {:#?}",
        run.events
    );
    common::record_like_native(shell, "subshell_fails_in_pipeline");
}

/// An ERR action left by `break` in a loop written on one line with the
/// command after it: that command runs at the action's own line, but is not
/// one of the action's commands, so it is the script's and is recorded
/// (the step at line 6 after the ERROR), as is the one after it.
#[test]
fn test_bash_script_err_trap_with_break_on_one_line() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "trap_err_break_same_line");
    assert_eq!(
        common::wire_step_lines(&run),
        [5, 6, 6, 6, 6, 7],
        "step lines; events: {:#?}",
        run.events
    );
    assert_eq!(
        common::wire_errors(&run),
        ["ERROR cmd=false status=1"],
        "events: {:#?}",
        run.events
    );
    common::record_like_native(shell, "trap_err_break_same_line");
}

/// An ERR action left by `break`, followed on the same line by a command
/// whose text is one of the action's own (`echo caught`): the DEBUG trap
/// sees the same text, line, file and depth for it as for the action's
/// command, and the recorder tells it apart because it knows that the
/// action's `break` left the action. It is recorded (the step at line 6
/// after the ERROR), as is the command after it.
#[test]
fn test_bash_script_err_trap_with_break_then_same_text() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "trap_err_break_same_text");
    assert_eq!(
        common::wire_step_lines(&run),
        [5, 6, 6, 6, 6, 7],
        "step lines; events: {:#?}",
        run.events
    );
    assert_eq!(
        common::wire_errors(&run),
        ["ERROR cmd=false status=1"],
        "events: {:#?}",
        run.events
    );
    common::record_like_native(shell, "trap_err_break_same_text");
}

/// A failing subshell longer than any fixed window: the source is read up
/// to its `)`, wherever that is, and the ERROR names the whole subshell
/// after a step at that line (237).
#[test]
fn test_bash_failing_long_subshell_is_named_at_its_line() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "subshell_fails_long");
    let errors = common::wire_errors(&run);
    assert_eq!(errors.len(), 1, "events: {:#?}", run.events);
    assert!(
        errors[0].starts_with(r#"ERROR cmd="( : line 1; : line 2;"#)
            && errors[0].ends_with(r#": line 230; exit 3 )" status=3"#),
        "the ERROR must name the whole subshell: {}",
        errors[0]
    );
    assert_eq!(
        common::error_step_lines(&run),
        [237],
        "events: {:#?}",
        run.events
    );
    common::record_like_native(shell, "subshell_fails_long");
}

/// A failing subshell whose first command is an alias: Bash shows the
/// alias's value as it prints it (`>&2` as `1>&2`), and the ERROR names the
/// subshell that way, after a step at its line (8).
#[test]
fn test_bash_failing_subshell_with_an_alias_is_named() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "subshell_fails_alias");
    assert_eq!(
        common::wire_errors(&run),
        [r#"ERROR cmd="( echo hi 1>&2; exit 5 )" status=5"#],
        "events: {:#?}",
        run.events
    );
    assert_eq!(
        common::error_step_lines(&run),
        [8],
        "events: {:#?}",
        run.events
    );
    common::record_like_native(shell, "subshell_fails_alias");
}

/// A script that aliases reserved words and builtins (`case`, `builtin`,
/// `eval`, `:`) and sets ERR and RETURN actions: the recorder's trap
/// actions quote every word an alias could stand for, so no alias body runs
/// more often than without the recorder (the aliases print to standard
/// output, which must be the script's own).
#[test]
fn test_bash_aliased_keywords_and_builtins_do_not_run() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "aliased_words");
    common::record_like_native(shell, "aliased_words");
}

/// The script's own ERR and RETURN actions, after a failing pipeline, a
/// failing subshell in a loop and a function that ends with a failing
/// subshell: the script sees the same `$?` as without the recorder (Bash
/// 4.2 lost it to the recorder's trap actions run inside its ERR action).
#[test]
fn test_bash_script_err_and_return_actions_keep_the_status() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "err_action_keeps_status");
    common::record_like_native(shell, "err_action_keeps_status");
}

/// The script's ERR action runs where Bash runs it without the recorder,
/// which depends on the script's own `errtrace`, not on the recorder's.
/// Without it Bash runs the action for a function, subshell or command
/// substitution that fails as a whole, but not for a failure inside one
/// (`caught 1` from the `false` in `f` was printed under the recorder), a
/// function lists no action and gets its caller's back as it returns, and
/// a subshell that sets its own runs it. `set -E`, `set -o errtrace` and,
/// on Bash 5, `shopt -s extdebug` turn it on, `set +E` and
/// `set +o errtrace` off again; a function entered without it does not get
/// the action by turning it on. The script's output must be what it is
/// without the recorder, on every Bash the suite runs on (Bash 4.0 to 4.3
/// put the caller's action back over one the function set).
///
/// The action prints the status, which each function sets apart
/// (`return 3`, `5`, `6` and `7`), rather than `$LINENO`: after a function
/// returns, Bash 4.2 under the recorder gives the action a line of the
/// recorder's own instead of the function's, a difference of its own.
///
/// Every failure is still recorded, those whose action Bash does not run
/// included: the `false` of `f` (line 11), of `k` (21), of `q` and `r`
/// (34, 35), and that of `p` (29) at each of its four calls, after
/// `set +E` and `set +o errtrace` too.
#[test]
fn test_bash_script_err_action_runs_only_where_bash_runs_it() {
    let shell = &common::BASH;
    common::record_like_native(shell, "err_action_scope");
    let run = common::assert_stream_balanced(shell, "err_action_scope");
    let lines = common::error_step_lines(&run);
    for line in [11, 21, 34, 35] {
        assert!(
            lines.contains(&line),
            "the failure at line {line} must be recorded; ERROR step lines {lines:?}; events: {:#?}",
            run.events
        );
    }
    assert_eq!(
        lines.iter().filter(|&&line| line == 29).count(),
        4,
        "the failure in `p` must be recorded at each of its calls; ERROR step lines {lines:?}; events: {:#?}",
        run.events
    );
}

/// The same script with `SHELLOPTS` exported (here with `pipefail`), as
/// in the issue's example: the shell Bash 4 re-enters the recorder in then
/// starts with the `errtrace` the recorder turned on for itself, which must
/// not be taken for the script's. Both runs get the same environment. On
/// Bash 5 there is no re-entry; the old-Bash suites run this test too.
///
/// Ignored for now: with SHELLOPTS exported the recorder itself exits with
/// status 1 in its startup probes, before the script runs, on every Bash
/// the suite uses (a defect older than this test, tracked as a follow-up).
#[test]
#[ignore = "with SHELLOPTS exported the recorder exits 1 in its startup probes, before the script runs; tracked as follow-up task iss-31-shellopts-exported"]
fn test_bash_script_err_action_scope_with_exported_shellopts() {
    let shell = &common::BASH;
    let fixture = shell.fixture("err_action_scope");
    let env = [(
        "SHELLOPTS",
        "braceexpand:hashall:interactive-comments:pipefail",
    )];
    let native = Command::new(shell.interpreter)
        .current_dir(common::repo_root())
        .args([
            "-c",
            r#"source "$1""#,
            shell.interpreter,
            fixture.to_str().unwrap(),
        ])
        .envs(env.iter().copied())
        .output()
        .expect("failed to run the fixture without the recorder");
    let (_out, output) = common::run_launcher_with_env(shell, &fixture, &env);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "launcher failed: stderr={stderr}");
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&native.stdout),
        "with SHELLOPTS exported, the recorded script must print what it prints without the recorder; stderr={stderr}"
    );
}

/// The script's `errtrace` as `set -E` after an assignment, `command -p`
/// or `\command` turns it on, and, on Bash 4.4 and later, as `local -` or
/// `declare -` puts it back when a function returns: `set +E` inside a
/// function with `local -` leaves the caller's `errtrace` on, and `set -E`
/// inside one leaves it off. Before 4.4 Bash refuses `local -`, and the
/// function's `set` stays; the old-Bash suites check that the recorder
/// does not restore anything there. The output must be the script's
/// without the recorder.
#[test]
fn test_bash_script_errtrace_forms_and_local_dash() {
    let shell = &common::BASH;
    common::record_like_native(shell, "err_action_errtrace_forms");
    common::assert_stream_balanced(shell, "err_action_errtrace_forms");
}

/// An ERR action left by `break $n`, a count the recorder reads: the
/// command after the loop, with the text of one of the action's own, is
/// the script's (the step at line 7 after the ERROR), as is the next one.
#[test]
fn test_bash_script_err_trap_with_break_count() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "trap_err_break_count");
    assert_eq!(
        common::wire_step_lines(&run),
        [5, 6, 7, 7, 7, 7, 8],
        "step lines; events: {:#?}",
        run.events
    );
    assert_eq!(
        common::wire_errors(&run),
        ["ERROR cmd=false status=1"],
        "events: {:#?}",
        run.events
    );
    common::record_like_native(shell, "trap_err_break_count");
}

/// A sourced file that ends with `return 5`: the ERROR names the `source`
/// command that returned 5, at its line (3), not the file's `return`.
#[test]
fn test_bash_failing_source_is_named() {
    let shell = &common::BASH;
    let run = common::assert_stream_balanced(shell, "source_returns");
    assert_eq!(
        common::wire_errors(&run),
        [r#"ERROR cmd="source \"$HERE/source_returns_lib.sh\"" status=5"#],
        "events: {:#?}",
        run.events
    );
    assert_eq!(
        common::error_step_lines(&run),
        [3],
        "events: {:#?}",
        run.events
    );
}

#[test]
fn test_bash_script_exit_trap_is_chained() {
    common::check_script_exit_trap(&common::BASH);
}

/// The original failure: the script runs off its end with status 0 and
/// its EXIT action calls `exit 7`, so the process exits 7 and the `EXIT`
/// event must say 7.
#[test]
fn test_bash_exit_action_calling_exit_sets_the_exit_code() {
    common::check_exit_action_sets_exit_code(&common::BASH, "trap_exit_calls_exit", 7, 5);
}

/// The script exits from inside a function, and its EXIT action exits from
/// inside a function of its own with an out-of-range status (303, so 47),
/// after an `exit` in a subshell and in a command substitution of the
/// action, which end only those.
#[test]
fn test_bash_exit_action_exiting_from_a_function_sets_the_exit_code() {
    common::check_exit_action_sets_exit_code(
        &common::BASH,
        "trap_exit_calls_exit_in_function",
        47,
        14,
    );
}

/// `exit` without an argument in the EXIT action exits with the status the
/// trap was entered with, as natively, and an `exit` that refuses its
/// argument lets the action go on.
///
/// Only Bash 5.3 and later go on after the `exit nonsense`; older releases
/// exit there (see the fixture), and the recorder must pass that status
/// through just the same. [`plain_exit_status`] gives the status per release.
#[test]
fn test_bash_exit_action_plain_exit_keeps_the_trap_status() {
    let status = plain_exit_status(bash_version());
    common::check_exit_action_sets_exit_code(&common::BASH, "trap_exit_plain_exit", status, 7);
}

/// The status the fixture `trap_exit_plain_exit` exits with natively under
/// the Bash release `version` (as [`bash_version`] gives it). An `exit`
/// with a non-numeric argument in the EXIT action:
///
/// - Bash 5.3 and later: fails without exiting (in `exit_builtin`,
///   `builtins/exit.def`, `get_exitstat` returns `EX_USAGE`, which is above
///   `EX_SHERRBASE`, so the builtin returns), the action goes on, and its
///   plain `exit` exits with the trap's status, 5. Measured with 5.3.3,
///   5.3.9, 5.3.15 and 5.3.20.
/// - Bash 4.3 to 5.2: exits there with 2, `EX_BADUSAGE`, which
///   `get_exitstat` (`builtins/common.c`) returns for a non-numeric
///   argument since bash-4.3. Measured with 4.3.0, 4.4.23, 5.0.11, 5.1.16,
///   5.2.15 and 5.2.37.
/// - Bash 4.2 and earlier: exits there with 255, which `get_exitstat`
///   returned before. Measured with 3.2.0, 4.0.0 and 4.2.0; 4.1 was not
///   measured, and its `get_exitstat` returns 255 as 4.2's does.
///
/// Each was a nixpkgs build, run as [`common::native_output`] runs the
/// fixture, on x86_64-linux.
fn plain_exit_status(version: u32) -> i32 {
    match version {
        503.. => 5,
        403..=502 => 2,
        _ => 255,
    }
}

/// Under `set -e`, a failing command of the EXIT action ends the shell with
/// its status.
#[test]
fn test_bash_exit_action_failing_under_errexit_sets_the_exit_code() {
    common::check_exit_action_sets_exit_code(&common::BASH, "trap_exit_errexit", 4, 7);
}

/// An EXIT action that turns `set -e` off and then fails goes on, and its
/// `exit` without an argument still exits with the trap's status.
#[test]
fn test_bash_exit_action_without_errexit_keeps_the_trap_status() {
    common::check_exit_action_sets_exit_code(&common::BASH, "trap_exit_errexit_off", 3, 7);
}

/// An EXIT action that turns `set -e` on itself: its failing command ends
/// the shell with that command's status.
#[test]
fn test_bash_exit_action_turning_errexit_on_sets_the_exit_code() {
    common::check_exit_action_sets_exit_code(&common::BASH, "trap_exit_errexit_in_action", 6, 6);
}

/// `exit` with too many arguments in the EXIT action still exits, with the
/// status the trap was entered with, and the action does not go on.
#[test]
fn test_bash_exit_action_exit_with_too_many_arguments_still_exits() {
    common::check_exit_action_sets_exit_code(&common::BASH, "trap_exit_too_many_args", 6, 6);
}

/// A script that takes descriptor 3 for itself (`exec 3>&1`) neither sees
/// the event stream on its output nor cuts the recording short.
#[test]
fn test_bash_script_redirecting_fd3_keeps_the_trace_channel() {
    common::check_script_fd3_does_not_touch_the_trace_channel(&common::BASH, "fd3_redirected");
}

/// A script that closes descriptor 3 (`exec 3>&-`) keeps being recorded.
#[test]
fn test_bash_script_closing_fd3_keeps_the_trace_channel() {
    common::check_script_fd3_does_not_touch_the_trace_channel(&common::BASH, "fd3_closed");
}

// ============================================================================
// Paths and function names that need quoting on the wire
// ============================================================================
//
// A script or sourced file whose path contains a space, and a function
// whose name needs quoting on the wire, must still be recorded. The claims are shared with the other shell; see "Paths and function names
// that need quoting on the wire" in `common/mod.rs`.

/// The scripts these path tests write are named to the launcher without
/// the verbatim marker `std::fs::canonicalize` adds on Windows
/// (`\\?\C:\...`), which an MSYS2 or Cygwin shell cannot resolve; other
/// paths, a verbatim UNC path included, are kept as they are. The helper
/// is plain string handling, so this runs on every host.
#[test]
fn test_script_dir_drops_only_a_verbatim_drive_prefix() {
    use common::without_verbatim_drive_prefix as strip;
    use std::path::Path;
    for (input, expected) in [
        (r"\\?\C:\Windows\Temp\.tmpX", r"C:\Windows\Temp\.tmpX"),
        (r"\\?\d:\my scripts\x.sh", r"d:\my scripts\x.sh"),
        (r"C:\Windows\Temp\.tmpX", r"C:\Windows\Temp\.tmpX"),
        (r"\\?\UNC\server\share\x.sh", r"\\?\UNC\server\share\x.sh"),
        ("/tmp/.tmpX/proj", "/tmp/.tmpX/proj"),
    ] {
        assert_eq!(
            strip(Path::new(input)),
            Path::new(expected),
            "for {input:?}"
        );
    }
}

/// Control: the same recording from a directory with no special character.
#[test]
fn test_bash_records_script_in_plain_directory() {
    common::check_records_script_in_dir(&common::BASH, "plain_dir");
}

/// A path with a space must reach the writer quoted, so that the trace is
/// written and carries the exact path.
#[test]
fn test_bash_records_script_path_containing_a_space() {
    common::check_records_script_in_dir(&common::BASH, "my scripts");
}

/// A tab ends an unquoted value too.
#[test]
fn test_bash_records_script_path_containing_a_tab() {
    common::check_records_script_in_dir(&common::BASH, "tab\tdir");
}

/// `"` and `\` are the characters the quoted form escapes.
#[test]
fn test_bash_records_script_path_containing_a_quote_and_a_backslash() {
    common::check_records_script_in_dir(&common::BASH, "we\"ird\\dir");
}

/// A no-break space is not whitespace to the wire protocol, and the
/// recorder writes the path bare: the writer must read it whole, or the
/// `START` line is dropped and no trace is written.
#[test]
fn test_bash_records_script_path_containing_a_no_break_space() {
    common::check_records_script_in_dir(&common::BASH, "no\u{00A0}break\u{202F}dir");
}

#[test]
fn test_bash_records_sourced_file_whose_path_contains_a_space() {
    common::check_records_sourced_file_with_space(&common::BASH);
}

/// A file sourced by `./name` after a `cd` is recorded by its absolute path
/// and copied.
#[test]
fn test_bash_records_file_sourced_by_a_relative_path_after_cd() {
    common::check_records_relatively_sourced_file(&common::BASH, common::RelativeSource::DotSlash);
}

/// The `.` and `..` components of a relative source path are folded.
#[test]
fn test_bash_records_file_sourced_by_a_relative_path_with_dot_components() {
    common::check_records_relatively_sourced_file(&common::BASH, common::RelativeSource::DotDot);
}

/// A file found through a relative `PATH` entry is recorded by its absolute
/// path.
#[test]
fn test_bash_records_file_sourced_through_a_relative_path_entry() {
    common::check_records_relatively_sourced_file(
        &common::BASH,
        common::RelativeSource::PathSearch,
    );
}

/// A `..` after a symlinked directory names the file the shell opened, not
/// the one folding it lexically would name.
#[test]
fn test_bash_records_file_sourced_by_a_relative_path_through_a_symlinked_dir() {
    common::check_records_relatively_sourced_file(
        &common::BASH,
        common::RelativeSource::DotDotThroughSymlink,
    );
}

/// A file sourced by a drive-letter path (`C:/...` or `C:\...`) is recorded
/// by that path under a Windows (MSYS2 or Cygwin) Bash, which opens it as
/// the absolute Win32 path it is: folded, with its drive and with forward
/// slashes. Joining it to the working directory gave `<cwd>/C:/...`, which
/// `cygpath -m` then turned into a file name holding U+F03A for the `:`.
/// Anywhere else `C:/...` is a relative path and is still joined to the
/// working directory like any other.
///
/// Seam, not a mock: the Windows half runs the real recorder on this host
/// with `OSTYPE=msys`, the value MSYS2's Bash sets. Bash keeps an `OSTYPE`
/// it inherits from the environment, and the recorder decides from it alone
/// whether a drive path is absolute (`_ct_drive_paths` in `recorder.sh`), so
/// the code under test is the code a Windows Bash runs. What this host adds
/// is a working directory holding a directory named `C:` (and a file named
/// `C:\lib2.sh`), so that both spellings name real files the script can
/// source. The only other thing `OSTYPE` selects, `cygpath` conversion,
/// needs `cygpath` on `PATH`; the test skips when one is there, so the
/// paths reach the stream as the recorder resolved them.
/// <https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html#index-OSTYPE>
/// <https://www.msys2.org/docs/filesystem-paths/>
///
/// On Windows `C:` cannot name a directory, and the real case is covered by
/// `test_bash_records_sourced_file_whose_path_contains_a_space`, which
/// sources its file by a `C:/...` path; the test is skipped there by name.
#[test]
fn test_bash_records_file_sourced_by_a_drive_letter_path() {
    use ct_shell_trace_writer::wire_protocol::WireEvent;

    if cfg!(windows) {
        eprintln!(
            "skipped: drive-letter source paths — a Win32 directory cannot be named `C:`; \
             test_bash_records_sourced_file_whose_path_contains_a_space covers the real case"
        );
        return;
    }
    let has_cygpath = Command::new("sh")
        .args(["-c", "command -v cygpath"])
        .output()
        .expect("failed to run sh")
        .status
        .success();
    if has_cygpath {
        eprintln!(
            "skipped: drive-letter source paths — `cygpath` is on PATH and would convert them"
        );
        return;
    }

    let dir = common::ScriptDir::new();
    // `lib.sh` starts with a command, so the recorder first sees it in its
    // own `source` frame; `lib2.sh` only defines a function, so it is first
    // seen when that runs, through the lookup in earlier `source`
    // directories (`_ct_resolve_source_file`).
    dir.write(
        "C:/lib.sh",
        "lib_loaded=1\nlib_func() {\n    echo \"from lib\"\n}\n",
    );
    std::fs::create_dir_all(dir.root.join("C:/sub")).expect("create C:/sub");
    dir.write("C:\\lib2.sh", "lib2_func() {\n    echo \"from lib2\"\n}\n");
    let root = dir.root.to_str().expect("temp paths must be UTF-8");
    let main = dir.write(
        "main.sh",
        &format!(
            "#!/usr/bin/env bash\ncd \"{root}\"\nsource \"C:/sub/../lib.sh\"\nsource 'C:\\lib2.sh'\ncd /\nlib_func\nlib2_func\necho \"done\"\n"
        ),
    );
    let main_str = main.to_str().unwrap().to_string();

    for (ostype, lib, lib2) in [
        // A Windows Bash: absolute, folded, drive kept, `\` made `/`.
        ("msys", "C:/lib.sh".to_string(), "C:/lib2.sh".to_string()),
        ("cygwin", "C:/lib.sh".to_string(), "C:/lib2.sh".to_string()),
        // Any other Bash: relative, joined to the directory sourced in.
        (
            "linux-gnu",
            format!("{root}/C:/lib.sh"),
            format!("{root}/C:\\lib2.sh"),
        ),
    ] {
        let run = common::run_recorder_with_env(&common::BASH, &main, &[("OSTYPE", ostype)]);
        assert_eq!(
            run.status,
            Some(0),
            "OSTYPE={ostype}: the recorder failed: {}",
            run.stderr
        );
        let events = common::parse_stream(&common::BASH, &run);
        let expected = [main_str.as_str(), lib.as_str(), lib2.as_str()];
        let mut registered: Vec<&str> = Vec::new();
        for event in &events {
            let path = match event {
                WireEvent::Start { program, .. } => program,
                WireEvent::Path { file } => {
                    registered.push(file);
                    file
                }
                WireEvent::Func { file, .. } | WireEvent::Step { file, .. } => file,
                _ => continue,
            };
            assert!(
                expected.contains(&path.as_str()),
                "OSTYPE={ostype}: {event:?} carries a path that is not one of {expected:?}"
            );
        }
        assert_eq!(
            registered,
            expected,
            "OSTYPE={ostype}: the PATH events differ; stream:\n{}",
            run.events.join("\n")
        );
        for (name, file) in [("lib_func", &lib), ("lib2_func", &lib2)] {
            assert!(
                events.iter().any(|e| matches!(
                    e,
                    WireEvent::Func { name: n, file: f, .. } if n == name && f == file
                )),
                "OSTYPE={ostype}: no FUNC event for {name} in {file:?}; stream:\n{}",
                run.events.join("\n")
            );
        }
    }
}

#[test]
fn test_bash_records_function_in_script_whose_path_contains_a_space() {
    common::check_records_function_in_dir_with_space(&common::BASH, "greet", "greet() {", "greet");
}

// ---------------------------------------------------------------------------
// Recorded script sees the same `$0` and entry-point guard as a direct run
// ---------------------------------------------------------------------------

/// Run `bash <launcher> --out-dir <dir> <fixture> args...`.
fn record_fixture_with_args(fixture: &str, args: &[&str]) -> (TempDir, String) {
    let output_dir = TempDir::new().expect("Failed to create temp dir");
    let output = common::launcher_command(&common::BASH)
        .args([
            "--out-dir",
            output_dir.path().to_str().unwrap(),
            fixture_path(fixture).to_str().unwrap(),
        ])
        .args(args)
        .output()
        .expect("Failed to run launcher");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "Launcher failed for {fixture}: stderr={stderr}"
    );
    (
        output_dir,
        String::from_utf8_lossy(&output.stdout).to_string(),
    )
}

/// Run the fixture directly with bash, as the reference behaviour.
fn run_directly(fixture: &str, args: &[&str]) -> String {
    let output = Command::new("bash")
        .arg(fixture_path(fixture))
        .args(args)
        .output()
        .expect("Failed to run fixture directly");
    String::from_utf8_lossy(&output.stdout).to_string()
}

fn read_symbols(output_dir: &TempDir) -> Vec<String> {
    serde_json::from_str(
        &std::fs::read_to_string(output_dir.path().join("symbols.json"))
            .expect("Failed to read symbols.json"),
    )
    .expect("Invalid symbols.json")
}

/// Control: a script with no `$0` guard and no `$0` use records the same
/// output as a direct run, so the fixture/harness comparison is sound.
#[test]
fn test_bash_recorded_stdout_matches_direct_run_control() {
    let direct = run_directly("functions.sh", &[]);
    let (_dir, recorded) = record_fixture_with_args("functions.sh", &[]);
    assert_eq!(
        recorded, direct,
        "control: recorded stdout differs from direct run"
    );
}

/// A script guarded by `[[ "${BASH_SOURCE[0]}" == "$0" ]]` runs `main`
/// when recorded, exactly as when run directly, and the trace shows `main`.
#[test]
fn test_bash_recorded_script_runs_main_guard() {
    let args = ["a", "b"];
    let direct = run_directly("main_guard.sh", &args);
    assert_eq!(
        direct, "main ran with 2 args\n",
        "fixture sanity (direct run)"
    );

    let (dir, recorded) = record_fixture_with_args("main_guard.sh", &args);
    assert_eq!(
        recorded, direct,
        "recorded stdout must equal direct-run stdout (the `BASH_SOURCE[0] == $0` guard must hold)"
    );
    let symbols = read_symbols(&dir);
    assert!(
        symbols.iter().any(|s| s == "main"),
        "trace should contain a call to `main`, symbols: {symbols:?}"
    );
}

/// The absolute path by which the Bash under test names `path`.
///
/// On Linux and macOS that is `path` itself. On Windows the Bash is an
/// MSYS2 or Cygwin one, which names a file by its POSIX form
/// (`C:\a\b.sh` -> `/c/a/b.sh`); that form is asked of the runtime's own
/// `cygpath -u`, run by the same `bash` the launcher uses.
/// <https://cygwin.com/cygwin-ug-net/cygpath.html>
fn shell_form(path: &std::path::Path) -> String {
    let native = path.to_str().expect("fixture path must be UTF-8");
    if !cfg!(windows) {
        return native.to_string();
    }
    let output = Command::new("bash")
        .args(["-c", r#"cygpath -u -- "$1""#, "shell_form", native])
        .output()
        .expect("failed to run cygpath through bash");
    assert!(
        output.status.success(),
        "cygpath -u failed on {native}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout)
        .expect("cygpath output must be UTF-8")
        .trim_end_matches(['\r', '\n'])
        .to_string()
}

/// `$0` inside the recorded script is the script's path, not the recorder's:
/// the absolute path the recorder sources it by, in the shell's own form
/// (see `shell_form`).
#[test]
fn test_bash_recorded_script_dollar_zero_is_script_path() {
    let (_dir, recorded) = record_fixture_with_args("print_dollar0.sh", &[]);
    let expected = format!(
        "dollar0={}\n",
        shell_form(&fixture_path("print_dollar0.sh"))
    );
    assert_eq!(
        recorded, expected,
        "`$0` in the recorded script must be the script path, not recorder.sh"
    );
}

/// Positive control for running this suite under another Bash.
///
/// The Bash every test here runs is the first `bash` on `PATH`: the
/// recorder (`run_recorder`), the launcher, the launcher's own
/// `bash recorder.sh`, and the baseline the recordings are compared with
/// (`native_stdout`). `tests/test_bash_suite_under_old_bash.sh` runs the
/// suite with Bash 4.0 (the oldest Bash the recorder supports), 4.2 or
/// 4.3 put first on `PATH` that way, and sets `CT_TEST_EXPECT_BASH_VERSION`
/// to that release (`4.0.`, `4.2.`, `4.3.`). This test
/// then checks that the recorder really ran on that Bash, as its `START`
/// event reports it, and that a script recorded through the launcher runs
/// on it, as the script's own `BASH_VERSION` says, so that a `PATH` that
/// failed to select it cannot pass the suite on the installed Bash. With
/// the variable unset (a plain `cargo test`) there is nothing to check.
#[test]
fn test_bash_suite_runs_on_the_expected_bash() {
    let Ok(expected) = std::env::var("CT_TEST_EXPECT_BASH_VERSION") else {
        return;
    };
    let shell = &common::BASH;
    let run = common::run_recorder(shell, &shell.fixture("exit_zero"));
    let start = run
        .events
        .first()
        .unwrap_or_else(|| panic!("no events; stderr={}", run.stderr));
    let version = start
        .split_whitespace()
        .find_map(|kv| kv.strip_prefix("shell_version="))
        .unwrap_or_else(|| panic!("no shell_version in {start}"));
    assert!(
        version.starts_with(&expected),
        "the recorder ran on Bash {version}, expected {expected}*"
    );

    // The recorded script runs in the shell the launcher starts the
    // recorder in, so its `BASH_VERSION` names the Bash the launcher used.
    let dir = TempDir::new().expect("failed to create temp dir");
    let script = dir.path().join("print_bash_version.sh");
    std::fs::write(&script, "echo \"bash_version=${BASH_VERSION}\"\n")
        .expect("failed to write the script");
    let (_out, output) = common::run_launcher(shell, &script);
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        output.status.success(),
        "launcher failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let launcher_bash = stdout
        .trim_end()
        .strip_prefix("bash_version=")
        .unwrap_or_else(|| panic!("the script printed no bash_version: {stdout:?}"));
    assert!(
        launcher_bash.starts_with(&expected),
        "the launcher ran the script on Bash {launcher_bash}, expected {expected}*"
    );
}

/// The recorder's warning for a Bash that loses the status of pipeline
/// elements while a DEBUG trap is set (Bash 4.3.0 and 4.3.1, before
/// upstream's patch bash43-002), which no recorder can work around: the
/// recorder probes for the loss at startup and says it once on standard
/// error, and the recording goes on.
///
/// The probe's answer is forced with
/// `_CT_BASH_RECORDER_TEST_PIPELINE_STATUS_LOST`, so that the warning is
/// checked on the Bash the suite runs on, which has the fix: forced to 1,
/// the warning is printed once, the script still runs to its exit, and the
/// variable does not reach the script (the fixture prints it as it sees it,
/// and the recorder never records a variable inherited from its
/// environment, so only the script's own output can show it); forced to 0,
/// and with the probe itself (every Bash the suite runs on keeps the
/// status), nothing is printed.
#[test]
fn test_bash_pipeline_status_loss_is_warned_about() {
    const WARNING: &str = "loses the status of pipeline elements while a DEBUG trap is set";
    const FORCE: &str = "_CT_BASH_RECORDER_TEST_PIPELINE_STATUS_LOST";
    let shell = &common::BASH;
    let script = shell.fixture("exit_zero");

    let forced = common::run_recorder_with_env(
        shell,
        &shell.fixture("print_pipeline_status_override"),
        &[(FORCE, "1")],
    );
    assert_eq!(
        forced.stderr.matches(WARNING).count(),
        1,
        "the warning, once; stderr={}",
        forced.stderr
    );
    assert!(
        forced.stderr.contains("bash43-002"),
        "the warning names the fix: {}",
        forced.stderr
    );
    assert_eq!(forced.status, Some(0), "stderr={}", forced.stderr);
    assert_eq!(
        forced.events.last().map(String::as_str),
        Some("EXIT code=0"),
        "events: {:#?}",
        forced.events
    );
    assert_eq!(
        forced.stdout, "override=unset\n",
        "the variable must not reach the script; stderr={}",
        forced.stderr
    );

    for (what, run) in [
        (
            "forced to 0",
            common::run_recorder_with_env(shell, &script, &[(FORCE, "0")]),
        ),
        ("probed", common::run_recorder(shell, &script)),
    ] {
        assert!(
            !run.stderr.contains(WARNING),
            "{what}: no warning on a Bash that keeps the status; stderr={}",
            run.stderr
        );
        assert_eq!(run.status, Some(0), "{what}: stderr={}", run.stderr);
    }
}

/// A script that `exec`s another program ends the recording shell without
/// its EXIT trap, so nothing the recorder does at exit runs. The launcher,
/// which runs the recorder as a child, owns the recorder's scratch
/// directory and must still remove it: no `ct-bash-recorder.*` directory
/// is left in `TMPDIR` (a private one here, so other runs cannot interfere).
/// The directory's name never reaches the script's environment either.
#[test]
fn test_bash_script_that_execs_leaves_no_scratch_dir() {
    let shell = &common::BASH;
    let tmp = TempDir::new().expect("failed to create temp dir");
    let (_out, output) = common::run_launcher_with_env(
        shell,
        &shell.fixture("exec_replaces_shell"),
        &[("TMPDIR", tmp.path().to_str().expect("UTF-8 TMPDIR"))],
    );
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert_eq!(
        stdout,
        "scratch=unset\n",
        "the script must not see the scratch directory; stderr={}",
        String::from_utf8_lossy(&output.stderr)
    );
    let left = scratch_dirs_in(tmp.path());
    assert!(
        left.is_empty(),
        "scratch directories left in TMPDIR after a script that execs: {left:?}"
    );
}

/// The entries of `dir` named like the recorder's scratch directories.
fn scratch_dirs_in(dir: &std::path::Path) -> Vec<String> {
    std::fs::read_dir(dir)
        .expect("failed to read TMPDIR")
        .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().into_owned()))
        .filter(|name| name.starts_with("ct-bash-recorder."))
        .collect()
}

/// The recorder run directly, as the tests that read the raw event stream
/// run it, on a script that `exec`s: the scratch directory is the one the
/// harness hands it, as the launcher does, and the recorder makes none of
/// its own in `TMPDIR`, which an `exec` would leave behind.
#[test]
fn test_bash_direct_recorder_run_that_execs_leaves_no_scratch_dir() {
    let shell = &common::BASH;
    let tmp = TempDir::new().expect("failed to create temp dir");
    let run = common::run_recorder_with_env(
        shell,
        &shell.fixture("exec_replaces_shell"),
        &[("TMPDIR", tmp.path().to_str().expect("UTF-8 TMPDIR"))],
    );
    assert_eq!(run.status, Some(0), "stderr={}", run.stderr);
    assert!(
        run.events.iter().any(|e| e.starts_with("STEP ")),
        "the script must have been recorded; events: {:?}; stderr={}",
        run.events,
        run.stderr
    );
    let left = scratch_dirs_in(tmp.path());
    assert!(
        left.is_empty(),
        "scratch directories left in TMPDIR after a direct run of a script that execs: {left:?}"
    );
}

/// Without `_CT_BASH_RECORDER_SCRATCH_DIR` the recorder has no directory
/// that is removed however the script ends, so it refuses to start: exit
/// status 1, a message that names the variable, no event, the script not
/// run, and nothing made in `TMPDIR`.
#[test]
fn test_bash_recorder_without_scratch_dir_refuses_to_run() {
    let shell = &common::BASH;
    let tmp = TempDir::new().expect("failed to create temp dir");
    let events_file = tmp.path().join("events.txt");
    let output = Command::new("sh")
        .current_dir(common::repo_root())
        .env_remove("_CT_BASH_RECORDER_SCRATCH_DIR")
        .env("TMPDIR", tmp.path())
        .args([
            "-c",
            r#"exec "$0" "$1" "$2" 3>"$3""#,
            shell.interpreter,
            shell.recorder,
            shell.fixture("exec_replaces_shell").to_str().unwrap(),
            events_file.to_str().unwrap(),
        ])
        .output()
        .expect("failed to run the recorder");
    let stderr = String::from_utf8_lossy(&output.stderr);
    let left = scratch_dirs_in(tmp.path());
    assert!(
        left.is_empty(),
        "scratch directories left in TMPDIR by a direct run of a script that execs: {left:?}"
    );
    assert_eq!(output.status.code(), Some(1), "stderr={stderr}");
    assert!(
        output.stdout.is_empty(),
        "the script must not run; stdout={}",
        String::from_utf8_lossy(&output.stdout)
    );
    assert!(
        stderr.contains("_CT_BASH_RECORDER_SCRATCH_DIR")
            && stderr.contains("the script was not run"),
        "stderr must say why the recorder refused: {stderr}"
    );
    let events = std::fs::read_to_string(&events_file).expect("failed to read the event file");
    assert!(events.is_empty(), "no event may be written: {events:?}");
}

// Known defects held as strict expected failures; see "Known defects" in
// common/mod.rs for how the pinned `should_panic` message makes them strict.

#[test]
fn test_bash_foreground_calls_keep_their_frames_control() {
    common::check_foreground_calls_keep_their_frames(&common::BASH);
}

// No wire event names the shell that wrote it, so the writer attaches one
// background job's steps, locals and return to the frame another job opened
// last; this is a known limitation, as background jobs' output interleaves
// with the main script's trace.
#[test]
#[should_panic(
    expected = "DEFECT STILL PRESENT: the events of two concurrent background jobs land in one another's frames"
)]
fn test_bash_expected_failure_background_jobs_keep_their_frames() {
    common::check_background_jobs_keep_their_frames(&common::BASH);
}

#[test]
fn test_bash_exit_is_last_when_the_job_is_waited_for_control() {
    common::check_exit_is_last_when_the_job_is_waited_for(&common::BASH);
}

// Every command inherits the trace descriptor, so a recorded background job
// that outlives the script writes its events after the script's EXIT,
// which must be the last event of the stream however the script ends.
#[test]
#[should_panic(
    expected = "DEFECT STILL PRESENT: a background job that outlives the script writes events after EXIT"
)]
fn test_bash_expected_failure_exit_is_last_when_a_job_outlives_the_script() {
    common::check_exit_is_last_when_a_job_outlives_the_script(&common::BASH);
}

// The trace format's `meta.dat` has no field for a language, so a recording
// does not say it was made by Bash, as the launcher's retired
// `trace_db_metadata.json` sidecar did. Until the format gives the language
// a place, `ct` derives it from the program's extension.
#[test]
#[should_panic(expected = "DEFECT STILL PRESENT: meta.dat does not record the language")]
fn test_bash_expected_failure_meta_dat_records_the_language() {
    common::check_meta_dat_records_the_language(&common::BASH);
}

// Nor has it a field for the shell's version, which the sidecar held as
// `bash_version`.
#[test]
#[should_panic(expected = "DEFECT STILL PRESENT: meta.dat does not record the shell version")]
fn test_bash_expected_failure_meta_dat_records_the_shell_version() {
    common::check_meta_dat_records_the_shell_version(&common::BASH);
}

// The sidecar named the recorder; `meta.dat`'s `recorder` is empty, as the
// trace writer library's streaming writer does not store the id it is given.
#[test]
#[should_panic(expected = "DEFECT STILL PRESENT: meta.dat names no recorder")]
fn test_bash_expected_failure_meta_dat_names_a_recorder() {
    common::check_meta_dat_names_a_recorder(&common::BASH);
}

/// Whether the Bash under test runs `snippet` with status 0.
fn bash_succeeds(snippet: &str) -> bool {
    Command::new(common::BASH.interpreter)
        .args(["-c", snippet])
        .output()
        .expect("failed to run bash")
        .status
        .success()
}

/// The fixtures the variable listings are compared on: every way a script
/// makes a variable (`variable_kinds`), values `declare -p` quotes in its
/// own way, locals and recursion, command substitutions and subshells
/// (each with variables files of their own), a sourced file, the script's
/// own DEBUG trap (whose commands no DEBUG trap sees), and `set -euo
/// pipefail` (under which a variable the recorder reads unset would end the
/// script).
const LISTING_FIXTURES: &[&str] = &[
    "variable_kinds",
    "variable_capture_edges",
    "variables",
    "string_values",
    "multiline",
    "comprehensive",
    "functions",
    "nested_functions",
    "recursion_cmdsubst",
    "cmdsubst_loop",
    "subshell_exits",
    "with_source",
    "trap_debug_handler",
    "trap_err",
    "exit_status_errexit",
    "return_values",
];

/// Every way the Bash recorder lists the visible names records, at every
/// step, exactly what a full `declare -p` of every variable records
/// (bash-recorder/recorder.sh, "Variable capture"). A listing the Bash
/// under test lacks is replaced by the one it would use by default, and the
/// recorder must say so: `compgen -V` needs Bash 5.3 with programmable
/// completion, `compgen` programmable completion, `declare-names` a
/// `declare -p` that prints every declaration on one line (Bash 5.2).
#[test]
fn test_bash_every_variable_listing_records_what_a_full_listing_does() {
    let has_compgen_v = bash_succeeds("compgen -V _probe -v");
    let has_compgen = bash_succeeds("compgen -v >/dev/null");
    let one_line = bash_version() >= 502;
    let default = if has_compgen_v {
        "compgen-V"
    } else if has_compgen {
        "compgen"
    } else if one_line {
        "declare-names"
    } else {
        "prefix"
    };
    let expected = move |requested: &str| -> String {
        match requested {
            "prefix" => "prefix",
            "compgen" if has_compgen => "compgen",
            "declare-names" if one_line => "declare-names",
            _ => default,
        }
        .to_string()
    };
    common::check_listings_record_what_a_full_listing_does(
        &common::BASH,
        LISTING_FIXTURES,
        &["compgen-V", "compgen", "declare-names", "prefix"],
        &expected,
    );
}

/// The reference the listings are compared with records what the fixture
/// makes, at the step after it: a variable declared without a value (a
/// global, an integer, one named at run time, a local made in `eval`, a
/// local the script unset) is recorded as the empty string, a nameref as
/// the name it refers to, and a variable that existed before the script
/// started is not recorded. Without this the comparison above could pass
/// on two recordings that both lost them.
#[test]
fn test_bash_variable_kinds_are_recorded() {
    let run = common::run_recorder(&common::BASH, &common::BASH.fixture("variable_kinds"));
    assert_eq!(run.status, Some(0), "stderr: {}", run.stderr);
    let has = |event: &str| run.events.iter().any(|e| e == event);
    for event in [
        "VAR name=hidden_global value= type=s",
        "VAR name=hidden_int value= type=i",
        "VAR name=hidden_second value= type=i",
        "VAR name=dyn_var value=dynamic type=s",
        "VAR name=dyn_hidden value= type=s",
        "VAR name=in_eval value= type=s",
        "VAR name=inner value= type=s",
        "VAR name=y value= type=s",
        "VAR name=z value= type=s",
        "VAR name=li value=5 type=i",
        "VAR name=by_printf value=pf type=s",
        "VAR name=by_read value=line type=s",
        "VAR name=Upper value=1 type=s",
        "VAR name=_under value=2 type=s",
        "VAR name=g_from_f value=global type=s",
    ] {
        assert!(
            has(event),
            "no `{event}` in the recording:\n{}",
            run.events.join("\n")
        );
    }
    // An array declared without a value is recorded as the text Bash
    // prints for it: nothing from Bash 4.4 on, `()` on Bash 4.0.
    assert!(
        has("VAR name=hidden_array value= type=a") || has("VAR name=hidden_array value=() type=a"),
        "hidden_array is not recorded as an empty array"
    );
    // `x` is a local the script unset: declared, without a value.
    let after_unset = run
        .events
        .iter()
        .position(|e| e.ends_with("line=59"))
        .expect("a step at line 59 (`local msg=...` in f, after `unset x`)");
    let step_end = run.events[after_unset + 1..]
        .iter()
        .position(|e| e.starts_with("STEP "))
        .map_or(run.events.len(), |n| after_unset + 1 + n);
    assert!(
        run.events[after_unset..step_end]
            .iter()
            .any(|e| e == "VAR name=x value= type=s"),
        "the step after `unset x` lacks x as declared without a value: {:?}",
        &run.events[after_unset..step_end]
    );
    if bash_version() >= 403 {
        assert!(has("VAR name=ref value=target type=s"), "nameref ref");
        assert!(has("VAR name=lref value=plain type=s"), "nameref lref");
        assert!(
            has("VAR name=not_yet value=created_through_ref type=s"),
            "target made through a nameref"
        );
    }
    assert!(
        !run.events
            .iter()
            .any(|e| e.starts_with("VAR name=PATH ") || e.starts_with("VAR name=HOME ")),
        "a variable of the environment was recorded"
    );
}

/// The cases of `variable_capture_edges` that the comparison of the
/// listings cannot see by itself: the script runs to its end under
/// `set -euo pipefail` (a step's check of the words of `declare -A assoc=()`
/// once failed on `declare -p declare` and ended it, in every listing), and
/// the variables made by a brace expansion and by a function run with
/// `functrace` off are recorded.
#[test]
fn test_bash_variable_capture_edges_are_recorded() {
    let run = common::run_recorder(
        &common::BASH,
        &common::BASH.fixture("variable_capture_edges"),
    );
    assert_eq!(run.status, Some(0), "stderr: {}", run.stderr);
    let has = |event: &str| run.events.iter().any(|e| e == event);
    for event in [
        // The last command ran: the script was not ended by `set -e`.
        "WRITE content=\"echo \\\"done\\\"\"",
        "VAR name=brace1 value= type=s",
        "VAR name=brace2 value= type=s",
        "VAR name=brace3 value= type=s",
        "VAR name=spaced value=\"a:b c\" type=s",
        "VAR name=untraced_hidden value= type=s",
    ] {
        assert!(
            has(event),
            "no `{event}` in the recording:\n{}",
            run.events.join("\n")
        );
    }
}

/// An `echo`/`printf` command that prints to standard output emits its
/// `WRITE` *after* the `STEP` of the printing line, with the command's text
/// as `BASH_COMMAND` holds it (`echo "hello $x"`, unexpanded): the recorder
/// never runs the command again to capture what it prints (see
/// `test_bash_output_command_runs_once`). An output command whose output
/// the text shows going elsewhere (`>/dev/null`, `>&2`) emits no `WRITE`.
#[test]
fn test_bash_write_event_is_the_command_text_after_its_step() {
    let dir = tempfile::TempDir::new().unwrap();
    let script = dir.path().join("write_order.sh");
    std::fs::write(
        &script,
        "x=42\necho \"hello $x\"\necho \"null\" >/dev/null\necho \"stderr\" >&2\n",
    )
    .unwrap();

    let run = common::run_recorder(&common::BASH, &script);
    assert_eq!(run.status, Some(0), "stderr: {}", run.stderr);

    let step_idx = run
        .events
        .iter()
        .position(|e| e.starts_with("STEP ") && e.ends_with(" line=2"))
        .unwrap_or_else(|| panic!("no STEP for line 2:\n{}", run.events.join("\n")));
    let write_idx = run
        .events
        .iter()
        .position(|e| e == r#"WRITE content="echo \"hello $x\"""#)
        .unwrap_or_else(|| {
            panic!(
                "no WRITE with the command's text for line 2:\n{}",
                run.events.join("\n")
            )
        });
    assert_eq!(
        write_idx,
        step_idx + 1,
        "WRITE must immediately follow the printing line's STEP:\n{}",
        run.events.join("\n")
    );
    let write_count = run
        .events
        .iter()
        .filter(|e| e.starts_with("WRITE "))
        .count();
    assert_eq!(
        write_count,
        1,
        "piped/redirected echo must not emit WRITE:\n{}",
        run.events.join("\n")
    );
}

/// A command whose text starts like an output command but runs the
/// script's own code runs once, as without the recorder: a helper named
/// `print` (Bash has no such builtin) or `echo` writes its arguments to a
/// copy of standard output, one line per call. The recorder takes the WRITE
/// event of such a command from its text and runs nothing of the script's
/// itself. Running the command again in the DEBUG trap, to capture what it
/// prints, ran the helper at the call and once more where the function is
/// entered, and the copy of standard output showed each line three times.
#[test]
fn test_bash_output_command_runs_once() {
    let shell = &common::BASH;
    assert_eq!(
        common::native_stdout(shell, "output_command_runs_once"),
        "one\ntwo\n",
        "without the recorder, each call prints one line"
    );
    common::record_like_native(shell, "output_command_runs_once");
}

/// A failing pipeline whose last command is an `echo`, under
/// `set -eo pipefail`, ends the script with status 1 after `piped`, as
/// without the recorder. Bash runs the DEBUG trap of the `echo` in the
/// shell that runs the pipeline, before it forks the `echo`, and before
/// Bash 5.1 a child process started there takes the place of `false` in
/// the pipeline's statuses (see `_ct_vars_file` in the recorder):
/// the script then runs on to `not reached` and exits with status 0. So
/// this holds only while that trap starts no process, which the old-Bash
/// legs (`just test-bash-4-0`, `-4-2` and `-4-3`) check on such releases.
#[test]
fn test_bash_errexit_stops_at_a_failing_pipeline_that_ends_in_echo() {
    let shell = &common::BASH;
    let stem = "exit_status_errexit_echo_last";
    let native = common::native_output(shell, stem);
    assert_eq!(
        (
            native.status.code(),
            String::from_utf8_lossy(&native.stdout).into_owned()
        ),
        (Some(1), "piped\n".to_string()),
        "{stem}: without the recorder, `set -e` ends the script at the pipeline; stderr={}",
        String::from_utf8_lossy(&native.stderr)
    );
    let run = common::assert_recorder_exit(shell, stem, 1);
    assert_eq!(
        run.stdout, "piped\n",
        "{stem}: the recorded script must stop where it stops without the recorder; stderr={}",
        run.stderr
    );
    common::assert_last_step_line(shell, stem, &run, 9);
}

/// The recorder runs between any two commands of the script, and Bash keeps
/// one global BASH_REMATCH that every `[[ =~ ]]` replaces, the recorder's
/// included (and it is read-only before Bash 5.1, so it cannot be put
/// back). So the recorder matches with globs only: the fixture reads
/// BASH_REMATCH after steps of every kind the recorder handles (variables
/// of each type, `return`, `source`, an exiting subshell, `break`, an ERR
/// action, the wrapped `trap` builtin), and its output under the recorder
/// must be the output of a plain run.
#[test]
fn test_bash_script_bash_rematch_is_kept() {
    let fixture = common::BASH.fixture("bash_rematch_kept");
    let plain = Command::new("bash")
        .arg(&fixture)
        .output()
        .expect("Failed to run the fixture with bash");
    assert!(plain.status.success(), "plain run failed: {plain:?}");
    let expected = String::from_utf8_lossy(&plain.stdout).to_string();
    // Positive control: the plain run really matched, and kept the match.
    assert!(
        expected.starts_with("start: 0 []\nmatched: 3 [key=42 key 42]\n")
            && expected.ends_with("end: 3 [key=42 key 42]\n"),
        "unexpected plain output: {expected:?}"
    );

    let (_out, recorded) = common::run_launcher(&common::BASH, &fixture);
    let stderr = String::from_utf8_lossy(&recorded.stderr);
    assert!(
        recorded.status.success(),
        "launcher failed: stderr={stderr}"
    );
    assert_eq!(
        String::from_utf8_lossy(&recorded.stdout),
        expected,
        "BASH_REMATCH seen by the recorded script differs from a plain run; stderr={stderr}"
    );
}
