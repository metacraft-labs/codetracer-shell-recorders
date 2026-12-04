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
use common::{files_copy_path, recorded_form};

/// CTFS magic bytes: 0xC0 0xDE 0x72 0xAC 0xE2
const CTFS_MAGIC: &[u8] = &[0xC0, 0xDE, 0x72, 0xAC, 0xE2];

fn launcher_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap() // crates/
        .parent()
        .unwrap() // repo root
        .join("bash-recorder/launcher.sh")
}

fn fixture_path(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("tests/fixtures/bash")
        .join(name)
}

fn build_trace_writer() -> PathBuf {
    let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf();

    let build_status = Command::new("cargo")
        .args(["build"])
        .current_dir(&repo_root)
        .status()
        .expect("Failed to build");
    assert!(build_status.success(), "cargo build failed");

    repo_root
}

/// Run the bash recorder on a fixture and return (output_dir, stdout, stderr).
fn record_fixture(fixture: &str) -> (TempDir, String, String) {
    build_trace_writer();

    let output_dir = TempDir::new().expect("Failed to create temp dir");

    let output = Command::new("bash")
        .args([
            launcher_path().to_str().unwrap(),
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

/// Find a `.ct` file in the output directory and verify it has valid CTFS magic bytes.
/// Returns the path to the `.ct` file.
fn find_ct_file(output_dir: &TempDir) -> PathBuf {
    let entries: Vec<PathBuf> = std::fs::read_dir(output_dir.path())
        .expect("Failed to read output dir")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().map_or(false, |ext| ext == "ct"))
        .collect();

    assert!(
        !entries.is_empty(),
        "No .ct files found in output dir. Files present: {:?}",
        std::fs::read_dir(output_dir.path())
            .map(|rd| rd
                .filter_map(|e| e.ok().map(|e| e.file_name()))
                .collect::<Vec<_>>())
            .unwrap_or_default()
    );
    assert_eq!(
        entries.len(),
        1,
        "Expected exactly one .ct file, found: {:?}",
        entries
    );

    let ct_path = &entries[0];
    let data = std::fs::read(ct_path).expect("Failed to read .ct file");
    assert!(
        data.len() >= CTFS_MAGIC.len(),
        ".ct file is too small ({} bytes) to contain CTFS magic",
        data.len()
    );
    assert_eq!(
        &data[..CTFS_MAGIC.len()],
        CTFS_MAGIC,
        ".ct file does not start with CTFS magic bytes"
    );

    ct_path.clone()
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
    build_trace_writer();

    let output_dir = TempDir::new().expect("Failed to create temp dir");

    // Record with default format (CTFS)
    let output = Command::new("bash")
        .args([
            launcher_path().to_str().unwrap(),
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
    build_trace_writer();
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

    // trace_db_metadata.json exists with language="bash"
    let db_metadata_json = output_dir.path().join("trace_db_metadata.json");
    assert!(
        db_metadata_json.exists(),
        "trace_db_metadata.json not found"
    );
    let db_meta: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(&db_metadata_json).expect("Failed to read trace_db_metadata.json"),
    )
    .expect("Invalid trace_db_metadata.json");
    assert_eq!(
        db_meta["language"].as_str(),
        Some("bash"),
        "trace_db_metadata.json language should be 'bash'"
    );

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

#[test]
fn e2e_bash_metadata() {
    // Record simple.sh
    let (output_dir, _stdout, _stderr) = record_fixture("simple.sh");

    // Read trace_db_metadata.json
    let db_metadata_json = output_dir.path().join("trace_db_metadata.json");
    assert!(
        db_metadata_json.exists(),
        "trace_db_metadata.json not found"
    );
    let db_meta: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(&db_metadata_json).expect("Failed to read trace_db_metadata.json"),
    )
    .expect("Invalid trace_db_metadata.json");

    // Verify: language="bash"
    assert_eq!(
        db_meta["language"].as_str(),
        Some("bash"),
        "language should be 'bash', got: {:?}",
        db_meta["language"]
    );

    // Verify: program is the script, in the form a native reader opens
    let program = db_meta["program"]
        .as_str()
        .expect("program field should be a string");
    let expected_program = recorded_form(&fixture_path("simple.sh"));
    assert_eq!(
        program, expected_program,
        "program should be {}, got: {}",
        expected_program, program
    );

    // Verify: bash_version is non-empty
    let bash_version = db_meta["bash_version"]
        .as_str()
        .expect("bash_version field should be a string");
    assert!(!bash_version.is_empty(), "bash_version should be non-empty");
    // Should look like a version number (e.g., 5.2.0)
    assert!(
        bash_version.contains('.'),
        "bash_version should contain a dot (version number), got: {}",
        bash_version
    );

    // Verify: recorder field
    let recorder = db_meta["recorder"]
        .as_str()
        .expect("recorder field should be a string");
    assert_eq!(
        recorder, "codetracer-bash-recorder",
        "recorder should be 'codetracer-bash-recorder', got: {}",
        recorder
    );

    // Verify: workdir is non-empty
    let workdir = db_meta["workdir"]
        .as_str()
        .expect("workdir field should be a string");
    assert!(!workdir.is_empty(), "workdir should be non-empty");

    // Verify: args is an array
    assert!(
        db_meta["args"].is_array(),
        "args should be an array, got: {:?}",
        db_meta["args"]
    );

    // Also verify the .ct container's metadata records the script as the
    // program, named exactly as trace_db_metadata.json names it
    let meta_program = read_trace_program(&output_dir);
    assert_eq!(
        meta_program, expected_program,
        "meta.dat program should be {}, got: {}",
        expected_program, meta_program
    );
}

// ============================================================================
// Function return recording
// ============================================================================
//
// Codetracer-pm issue
// `2026-11-15-shell-recorders-never-close-a-function-called-in-command-substitution`.
// The claims are shared with the other shell; see "Function return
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
// Codetracer-pm issue
// `2026-11-15-shell-recorders-lose-events-when-the-script-sets-its-own-err-or-debug-trap`.
// The claims shared with the other shell are in "Traps set by the recorded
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

/// An ERR action left early by `break` is over once the loop is: the
/// commands after the loop (lines 11 and 12, in `f`) are the script's and
/// are recorded.
///
/// That holds on Bash 5.1 and later, where BASH_COMMAND stays the failing
/// command for the whole action and a different one shows that the action
/// has ended. Before 5.1 BASH_COMMAND follows the action's own commands,
/// so the recorder takes the action to last until `f` returns (a known
/// limitation, documented at `_ct_in_script_action_command` in
/// recorder.sh); there only the script's own output is checked.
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

#[test]
fn test_bash_script_err_trap_with_break() {
    let shell = &common::BASH;
    common::assert_stream_balanced(shell, "trap_err_break");
    let out = common::record_like_native(shell, "trap_err_break");
    if bash_version() < 501 {
        return;
    }
    let steps = common::step_lines_and_depths(out.path());
    assert!(
        steps.contains(&(11, 2)) && steps.contains(&(12, 2)),
        "the steps after the loop must be recorded; steps: {steps:?}"
    );
}

#[test]
fn test_bash_script_exit_trap_is_chained() {
    common::check_script_exit_trap(&common::BASH);
}

/// The issue's reproduction: the script runs off its end with status 0 and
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
/// - Bash 4.1 to 5.2: exits there with 2. Measured with 4.4.23, 5.0.11,
///   5.1.16, 5.2.15 and 5.2.37; 4.1 to 4.3 were not measured and are taken
///   to match 4.4.
/// - Bash 4.0 and earlier: exits there with 255. Measured with 3.2.0 and
///   4.0.0.
///
/// Each was a nixpkgs build, run as [`common::native_output`] runs the
/// fixture, on x86_64-linux.
fn plain_exit_status(version: u32) -> i32 {
    match version {
        503.. => 5,
        401..=502 => 2,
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
// Codetracer-pm issue
// `2026-11-15-shell-recorders-cannot-record-a-script-whose-path-contains-a-space`.
// The claims are shared with the other shell; see "Paths and function names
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

#[test]
fn test_bash_records_sourced_file_whose_path_contains_a_space() {
    common::check_records_sourced_file_with_space(&common::BASH);
}

/// A file sourced by `./name` after a `cd` is recorded by its absolute path
/// and copied (codetracer-pm issue
/// `2026-11-15-shell-recorders-record-a-relatively-sourced-file-by-its-relative-path-and-may-not-copy-it`).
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
    build_trace_writer();
    let output_dir = TempDir::new().expect("Failed to create temp dir");
    let output = Command::new("bash")
        .args([
            launcher_path().to_str().unwrap(),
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
/// (`native_stdout`). `tests/test_bash_suite_under_bash_4_0.sh` runs the
/// suite with Bash 4.0, the specification's floor, put first on `PATH`
/// that way, and sets `CT_TEST_EXPECT_BASH_VERSION` to `4.0.`. This test
/// then checks that the recorder really ran on that Bash, as its `START`
/// event and the launcher's metadata report it, so that a `PATH` that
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

    let (out, output) = common::run_launcher_with_built_writer(shell, &shell.fixture("exit_zero"));
    assert!(
        output.status.success(),
        "launcher failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let metadata: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(out.path().join("trace_db_metadata.json"))
            .expect("trace_db_metadata.json"),
    )
    .expect("metadata JSON");
    let launcher_bash = metadata["bash_version"].as_str().unwrap_or_default();
    assert!(
        launcher_bash.starts_with(&expected),
        "the launcher ran on Bash {launcher_bash}, expected {expected}*"
    );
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
    let writer_dir = PathBuf::from(env!("CARGO_BIN_EXE_ct-shell-trace-writer"))
        .parent()
        .expect("the writer binary has a parent directory")
        .to_path_buf();
    let inherited = std::env::var_os("PATH").unwrap_or_default();
    let path =
        std::env::join_paths(std::iter::once(writer_dir).chain(std::env::split_paths(&inherited)))
            .expect("PATH entries must be joinable");
    let (_out, output) = common::run_launcher_with_env(
        shell,
        &shell.fixture("exec_replaces_shell"),
        &[
            ("PATH", path.to_str().expect("UTF-8 PATH")),
            ("TMPDIR", tmp.path().to_str().expect("UTF-8 TMPDIR")),
        ],
    );
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert_eq!(
        stdout,
        "scratch=unset\n",
        "the script must not see the scratch directory; stderr={}",
        String::from_utf8_lossy(&output.stderr)
    );
    let left: Vec<String> = std::fs::read_dir(tmp.path())
        .expect("failed to read TMPDIR")
        .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().into_owned()))
        .filter(|name| name.starts_with("ct-bash-recorder."))
        .collect();
    assert!(
        left.is_empty(),
        "scratch directories left in TMPDIR after a script that execs: {left:?}"
    );
}
