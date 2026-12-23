// Test that the zsh recorder produces valid trace files.
//
// The Nim CTFS backend always produces a binary `.ct` container file.
// Tests verify the container exists, has valid CTFS magic bytes, and
// expose the expected program / paths via the Nim reader.  Legacy
// `trace_metadata.json` / `trace_paths.json` sidecars were retired with
// the v3 CTFS rollout (follow-up #254 phase 2); the `symbols.json`
// sidecar is still emitted for shell-script consumers.
use std::path::PathBuf;
use std::process::Command;

use codetracer_trace_types::ValueRecord;
use codetracer_trace_writer_nim::NimTraceReaderHandle;
use tempfile::TempDir;

mod common;
use common::{files_copy_path, recorded_form};

/// CTFS magic bytes: 0xC0 0xDE 0x72 0xAC 0xE2
const CTFS_MAGIC: &[u8] = &[0xC0, 0xDE, 0x72, 0xAC, 0xE2];

/// Check if zsh is available on the system. Returns true if it is.
fn zsh_available() -> bool {
    Command::new("zsh")
        .arg("--version")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
}

/// Macro to skip tests when zsh is not available.
macro_rules! require_zsh {
    () => {
        if !zsh_available() {
            eprintln!("SKIPPED: zsh not available on this system");
            return;
        }
    };
}

fn fixture_path(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("tests/fixtures/zsh")
        .join(name)
}

/// Run the zsh recorder on a fixture and return (output_dir, stdout, stderr).
fn record_fixture(fixture: &str) -> (TempDir, String, String) {
    let output_dir = TempDir::new().expect("Failed to create temp dir");

    let output = common::launcher_command(&common::ZSH)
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
/// paths stream.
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

// ============================================================================
// Zsh Recording Tests
// ============================================================================

#[test]
fn test_zsh_step_events() {
    require_zsh!();
    let (output_dir, stdout, _stderr) = record_fixture("simple.zsh");

    // Verify script produced expected output
    assert!(
        stdout.contains("Result: 30"),
        "Expected 'Result: 30' in stdout, got: {}",
        stdout
    );

    // Verify .ct container exists with valid CTFS magic
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(ct_size > 0, ".ct file is empty");

    // Verify the script path appears in the .ct container's paths stream
    let paths = read_trace_paths(&output_dir);
    assert!(!paths.is_empty(), "paths should not be empty");
    let has_simple = paths.iter().any(|p| p.contains("simple.zsh"));
    assert!(has_simple, "paths should contain simple.zsh: {:?}", paths);

    // Verify the .ct container records the script as the program
    let program = read_trace_program(&output_dir);
    assert!(
        program.contains("simple.zsh"),
        "Program should reference simple.zsh, got: {}",
        program
    );
}

#[test]
fn test_zsh_function_call_return() {
    require_zsh!();
    let (output_dir, stdout, _stderr) = record_fixture("functions.zsh");

    // Verify script produced expected output
    assert!(
        stdout.contains("Hello, World!"),
        "Expected 'Hello, World!' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("Sum: 7"),
        "Expected 'Sum: 7' in stdout, got: {}",
        stdout
    );

    // Verify .ct container exists and is reasonably sized
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for a script with functions, got {} bytes",
        ct_size
    );

    // Verify symbols.json contains function names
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
    assert!(
        symbols.iter().any(|s| s == "add"),
        "symbols.json should contain 'add', found: {:?}",
        symbols
    );
}

#[test]
fn test_zsh_variable_capture() {
    require_zsh!();
    let (output_dir, stdout, _stderr) = record_fixture("variables.zsh");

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

// The recorder took a value from its `typeset -p` text and stripped one
// pair of outer quotes, so a value zsh prints in `$'...'` form (a newline,
// a carriage return) was recorded as that spelling. The recorder must take
// the printed value text with its quoting removed as zsh removes it, so
// that the recorded string is the variable's value, byte for byte.
#[test]
fn test_zsh_string_values_are_recorded_exactly() {
    require_zsh!();
    common::check_string_values_are_recorded_exactly(&common::ZSH);
}

/// Values holding a Unicode space that the recorder writes bare are
/// recorded whole, in the C locale and in a UTF-8 one (see the
/// `unicode_spaces` fixture).
#[test]
fn test_zsh_values_holding_unicode_spaces_are_recorded() {
    require_zsh!();
    common::check_unicode_spaces_are_recorded(&common::ZSH);
}

/// Environment for the exported-variable tests: an inherited `HOME` the test
/// controls, so that "HOME is not recorded" is a claim about a variable that
/// really is in the script's environment, and one more inherited variable
/// whose name no shell defines for itself.
fn inherited_env(home: &TempDir) -> [(&str, &str); 2] {
    [
        ("HOME", home.path().to_str().unwrap()),
        ("CT_INHERITED_MARKER", "inherited"),
    ]
}

/// Assert no variable inherited from the environment of `inherited_env` was
/// reported as a variable of the script.
fn assert_no_inherited_vars(vars: &[(String, ValueRecord)], what: &str) {
    for name in ["HOME", "CT_INHERITED_MARKER"] {
        assert!(
            common::var(vars, name).is_none(),
            "{what}: the inherited {name} must not be recorded as a variable of the script; \
             recorded: {:?}",
            common::var_names(vars)
        );
    }
}

/// Record `script` through `shell`'s launcher, with `inherited_env` added to
/// its environment, and return the variables of its last step.
fn record_last_step_vars(
    shell: &common::Shell,
    script: &std::path::Path,
) -> Vec<(String, ValueRecord)> {
    let home = TempDir::new().expect("failed to create temp dir");
    let (out, output) = common::run_launcher_with_env(shell, script, &inherited_env(&home));
    assert!(
        output.status.success(),
        "{} launcher failed on {}: {}",
        shell.interpreter,
        script.display(),
        String::from_utf8_lossy(&output.stderr)
    );
    common::last_step_vars(out.path())
}

// zsh's `typeset -p` prints an exported parameter with the keyword
// `export`, and the recorder accepted only `typeset` lines, so an exported
// variable of the script was never recorded. Exported (`-x`) and other
// attributes must not affect the type mapping.
#[test]
fn test_zsh_exported_variable_capture() {
    require_zsh!();
    let vars = record_last_step_vars(&common::ZSH, &fixture_path("exported_variables.zsh"));

    // `export DEPLOY_ENV=staging` is recorded, with its exact text.
    common::assert_string(
        common::var(&vars, "DEPLOY_ENV"),
        "staging",
        "DEPLOY_ENV at the last step",
    );
    // An inherited environment variable is not a variable of the script.
    assert_no_inherited_vars(&vars, "zsh exported_variables");
    // The non-exported variables are still recorded.
    assert!(
        common::var(&vars, "plain").is_some(),
        "plain missing at the last step: {:?}",
        common::var_names(&vars)
    );
    assert!(
        common::var(&vars, "FIXED").is_some(),
        "FIXED missing at the last step: {:?}",
        common::var_names(&vars)
    );
}

// The type of an exported parameter comes from its type flag, as for any
// other parameter: the exported (`-x`) attribute does not affect the type
// mapping. Each exported parameter must carry the same trace type as a
// non-exported one of the same zsh type: `export -i`, `export -F`, an
// exported array, and `typeset -gx` inside a function (printed `export`,
// like a plain string).
#[test]
fn test_zsh_exported_variable_types() {
    require_zsh!();
    let vars = record_last_step_vars(&common::ZSH, &fixture_path("exported_typed.zsh"));
    let get = |name: &str| {
        common::var(&vars, name).unwrap_or_else(|| {
            panic!(
                "{name} not recorded at the last step: {:?}",
                common::var_names(&vars)
            )
        })
    };

    common::assert_int(get("COUNT"), 3, "COUNT (export -i)");
    match get("RATIO") {
        ValueRecord::Float { f, .. } if *f == 1.5 => {}
        other => panic!("RATIO (export -F): expected Float 1.5, got {other:?}"),
    }
    // Arrays are recorded as their `typeset -p` text (trace_bridge.rs
    // `value_record_for_flag`), under the Array type.
    common::assert_string(Some(get("LIST")), "( 1 2 )", "LIST (typeset -ax)");
    common::assert_string(
        Some(get("FROM_FN")),
        "fn",
        "FROM_FN (typeset -gx in a function)",
    );

    for (exported, plain) in [
        ("COUNT", "plain_count"),
        ("RATIO", "plain_ratio"),
        ("LIST", "plain_list"),
        ("FROM_FN", "plain_str"),
    ] {
        assert_eq!(
            type_id_of(get(exported)),
            type_id_of(get(plain)),
            "{exported} must have the trace type of the non-exported {plain}: {:?} vs {:?}",
            get(exported),
            get(plain)
        );
    }
    assert_no_inherited_vars(&vars, "zsh exported_typed");
}

// `typeset -p` prints an integer base or a field width inside the flag word
// (`typeset -i16 h=255`, `typeset -Z5 z=42`, `export -Z4 gx=1`), and the
// recorder accepted only letters there, so every such variable was dropped.
// The type comes from the type flag (`-i` → Int); width and base attributes
// do not change it, so `-Z`/`-L`/`-R` parameters are Strings. Values are
// recorded as `typeset -p` prints them: the decimal value for `-i16`, the
// assigned text for `-Z5` (not the zero-filled `$z`).
#[test]
fn test_zsh_numeric_typeset_flags() {
    require_zsh!();
    let vars = record_last_step_vars(&common::ZSH, &fixture_path("numeric_flags.zsh"));
    let get = |name: &str| {
        common::var(&vars, name).unwrap_or_else(|| {
            panic!(
                "{name} not recorded at the last step: {:?}",
                common::var_names(&vars)
            )
        })
    };

    common::assert_int(get("h"), 255, "h (typeset -i16)");
    common::assert_int(get("xh"), 17, "xh (export -i16)");
    common::assert_int(get("gb"), 5, "gb (typeset -gi2 in a function)");
    for (name, value, what) in [
        ("z", "42", "z (typeset -Z5)"),
        ("l", "abcdef", "l (typeset -L3)"),
        ("r", "ab", "r (typeset -R4)"),
        ("rz", "7", "rz (typeset -Z3 -r)"),
        ("lz", "9", "lz (typeset -L4 -Z4)"),
        ("gx", "1", "gx (typeset -gxZ4 in a function)"),
        ("plain_str", "s", "plain_str"),
    ] {
        common::assert_string(Some(get(name)), value, what);
    }

    for name in ["xh", "gb"] {
        assert_eq!(
            type_id_of(get(name)),
            type_id_of(get("h")),
            "{name} must have the trace type of h: {:?} vs {:?}",
            get(name),
            get("h")
        );
    }
    for name in ["z", "l", "r", "rz", "lz", "gx"] {
        assert_eq!(
            type_id_of(get(name)),
            type_id_of(get("plain_str")),
            "{name} must have the trace type of plain_str: {:?} vs {:?}",
            get(name),
            get("plain_str")
        );
    }
    // Inherited numeric-flag parameters (`typeset -i10 COLUMNS=0`, ...) are
    // in the baseline now, and still not variables of the script.
    for name in ["COLUMNS", "RANDOM", "SECONDS", "TRY_BLOCK_ERROR"] {
        assert!(
            common::var(&vars, name).is_none(),
            "the inherited {name} must not be recorded; recorded: {:?}",
            common::var_names(&vars)
        );
    }
    assert_no_inherited_vars(&vars, "zsh numeric_flags");
}

/// The trace type of a scalar value record.
fn type_id_of(value: &ValueRecord) -> u64 {
    match value {
        ValueRecord::Int { type_id, .. }
        | ValueRecord::Float { type_id, .. }
        | ValueRecord::String { type_id, .. } => type_id.0 as u64,
        other => panic!("unexpected value record {other:?}"),
    }
}

#[test]
fn test_zsh_error_handling() {
    require_zsh!();
    let (output_dir, stdout, _stderr) = record_fixture("errors.zsh");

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
fn test_zsh_output_capture() {
    require_zsh!();
    let (output_dir, stdout, _stderr) = record_fixture("output.zsh");

    // Verify script produced expected output
    assert!(
        stdout.contains("Hello from zsh"),
        "Expected 'Hello from zsh' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("Echo test"),
        "Expected 'Echo test' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("Formatted: 42"),
        "Expected 'Formatted: 42' in stdout, got: {}",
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
fn test_zsh_exit_code() {
    require_zsh!();
    // The script's exit code reaches the event stream and the trace however
    // the script ends: off its last line, with `exit 0`, `exit 3`, or `exit`
    // inside a function. See `common::check_exit_codes` for the claims.
    common::check_exit_codes(&common::ZSH);
}

// The launcher writes the trace and passes the status through when the
// script ends non-zero. See `common::check_nonzero_exit_keeps_trace`.

#[test]
fn test_zsh_trace_written_when_script_calls_exit_nonzero() {
    require_zsh!();
    common::check_nonzero_exit_keeps_trace(&common::ZSH, "exit_three", 3, 4);
}

#[test]
fn test_zsh_trace_written_when_last_command_fails() {
    require_zsh!();
    common::check_nonzero_exit_keeps_trace(&common::ZSH, "exit_status_last_command", 1, 5);
}

#[test]
fn test_zsh_trace_written_when_errexit_stops_the_script() {
    require_zsh!();
    common::check_nonzero_exit_keeps_trace(&common::ZSH, "exit_status_errexit", 1, 7);
}

#[test]
fn e2e_zsh_metadata() {
    require_zsh!();
    let (output_dir, _stdout, _stderr) = record_fixture("simple.zsh");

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

    // Verify: language="zsh"
    assert_eq!(
        db_meta["language"].as_str(),
        Some("zsh"),
        "language should be 'zsh', got: {:?}",
        db_meta["language"]
    );

    // Verify: program is the script, in the form a native reader opens
    let program = db_meta["program"]
        .as_str()
        .expect("program field should be a string");
    let expected_program = recorded_form(&fixture_path("simple.zsh"));
    assert_eq!(
        program, expected_program,
        "program should be {}, got: {}",
        expected_program, program
    );

    // Verify: zsh_version is non-empty
    let zsh_version = db_meta["zsh_version"]
        .as_str()
        .expect("zsh_version field should be a string");
    assert!(!zsh_version.is_empty(), "zsh_version should be non-empty");
    // Should look like a version number (e.g., 5.9)
    assert!(
        zsh_version.contains('.'),
        "zsh_version should contain a dot (version number), got: {}",
        zsh_version
    );

    // Verify: recorder field
    let recorder = db_meta["recorder"]
        .as_str()
        .expect("recorder field should be a string");
    assert_eq!(
        recorder, "codetracer-zsh-recorder",
        "recorder should be 'codetracer-zsh-recorder', got: {}",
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
}

#[test]
fn e2e_zsh_symbols() {
    require_zsh!();
    let (output_dir, _stdout, _stderr) = record_fixture("functions.zsh");

    // Verify symbols.json exists and contains function names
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
    assert!(
        symbols.iter().any(|s| s == "add"),
        "symbols.json should contain 'add', found: {:?}",
        symbols
    );
}

#[test]
fn e2e_zsh_source_files_copy() {
    require_zsh!();
    let (output_dir, _stdout, _stderr) = record_fixture("simple.zsh");

    // Verify files/ directory exists with source file copy
    let files_dir = output_dir.path().join("files");
    assert!(files_dir.exists(), "files/ directory not found");
    assert!(files_dir.is_dir(), "files/ should be a directory");

    // Verify the source file was copied — it should be under files/<absolute-path>
    let fixture = fixture_path("simple.zsh");
    let copied = files_copy_path(output_dir.path(), &fixture);
    assert!(
        copied.exists(),
        "Source file copy not found at expected path: {}",
        copied.display()
    );

    // Verify the copied file has the same content as the original
    let original_content =
        std::fs::read_to_string(&fixture).expect("Failed to read original simple.zsh");
    let copied_content =
        std::fs::read_to_string(&copied).expect("Failed to read copied simple.zsh");
    assert_eq!(
        original_content, copied_content,
        "Copied source file content should match original"
    );
}

#[test]
fn e2e_zsh_builtin_filtering() {
    require_zsh!();
    let (output_dir, _stdout, _stderr) = record_fixture("simple.zsh");

    // Verify .ct container exists — builtin filtering is verified inside the
    // binary container events. Detailed event parsing is covered by
    // integration_test.rs via the wire protocol + TraceBridge pipeline.
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB, got {} bytes",
        ct_size
    );
}

// ============================================================================
// M9: Zsh End-to-End Validation & CLI Integration Tests
// ============================================================================

fn cross_shell_fixture_path(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("tests/fixtures/cross_shell")
        .join(name)
}

/// Run the bash recorder on a cross-shell fixture and return (output_dir, stdout, stderr).
fn record_bash_fixture(fixture: &str) -> (TempDir, String, String) {
    let output_dir = TempDir::new().expect("Failed to create temp dir");

    let output = common::launcher_command(&common::BASH)
        .args([
            "--out-dir",
            output_dir.path().to_str().unwrap(),
            cross_shell_fixture_path(fixture).to_str().unwrap(),
        ])
        .output()
        .expect("Failed to run bash launcher");

    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();

    assert!(
        output.status.success(),
        "Bash launcher exited with non-zero status for {}: stderr={}",
        fixture,
        stderr
    );

    (output_dir, stdout, stderr)
}

/// Run the zsh recorder on a cross-shell fixture and return (output_dir, stdout, stderr).
fn record_zsh_cross_fixture(fixture: &str) -> (TempDir, String, String) {
    let output_dir = TempDir::new().expect("Failed to create temp dir");

    let output = common::launcher_command(&common::ZSH)
        .args([
            "--out-dir",
            output_dir.path().to_str().unwrap(),
            cross_shell_fixture_path(fixture).to_str().unwrap(),
        ])
        .output()
        .expect("Failed to run zsh launcher");

    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();

    assert!(
        output.status.success(),
        "Zsh launcher exited with non-zero status for {}: stderr={}",
        fixture,
        stderr
    );

    (output_dir, stdout, stderr)
}

#[test]
fn test_zsh_sourced_file() {
    require_zsh!();
    let (output_dir, stdout, _stderr) = record_fixture("with_source.zsh");

    // Verify script produced expected output from sourced function and main script
    assert!(
        stdout.contains("lib: hello"),
        "Expected 'lib: hello' in stdout (from lib_func call), got: {}",
        stdout
    );
    assert!(
        stdout.contains("y=15"),
        "Expected 'y=15' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("LIB_VAR=from_zsh_lib"),
        "Expected 'LIB_VAR=from_zsh_lib' in stdout, got: {}",
        stdout
    );

    // Verify the .ct container's paths stream contains BOTH files
    let paths = read_trace_paths(&output_dir);

    let has_with_source = paths.iter().any(|p| p.contains("with_source.zsh"));
    assert!(
        has_with_source,
        "paths should contain with_source.zsh: {:?}",
        paths
    );

    let has_sourced_lib = paths.iter().any(|p| p.contains("zsh_sourced_lib.zsh"));
    assert!(
        has_sourced_lib,
        "paths should contain zsh_sourced_lib.zsh (the sourced file): {:?}",
        paths
    );

    // Both files are named in the form a native reader opens, not only by
    // a matching file name.
    for fixture in ["with_source.zsh", "zsh_sourced_lib.zsh"] {
        let expected = recorded_form(&fixture_path(fixture));
        assert!(
            paths.contains(&expected),
            "paths should contain {}: {:?}",
            expected,
            paths
        );
    }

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

    // Verify both source files are copied to files/ directory
    let files_dir = output_dir.path().join("files");
    assert!(files_dir.exists(), "files/ directory not found");

    let with_source_fixture = fixture_path("with_source.zsh");
    let copied_with_source = files_copy_path(output_dir.path(), &with_source_fixture);
    assert!(
        copied_with_source.exists(),
        "with_source.zsh copy not found at: {}",
        copied_with_source.display()
    );

    let sourced_lib_fixture = fixture_path("zsh_sourced_lib.zsh");
    let copied_sourced_lib = files_copy_path(output_dir.path(), &sourced_lib_fixture);
    assert!(
        copied_sourced_lib.exists(),
        "zsh_sourced_lib.zsh copy not found at: {}",
        copied_sourced_lib.display()
    );

    // Verify content matches for both files
    let original_ws =
        std::fs::read_to_string(&with_source_fixture).expect("Failed to read with_source.zsh");
    let copied_ws = std::fs::read_to_string(&copied_with_source)
        .expect("Failed to read copied with_source.zsh");
    assert_eq!(
        original_ws, copied_ws,
        "with_source.zsh content should match"
    );

    let original_sl =
        std::fs::read_to_string(&sourced_lib_fixture).expect("Failed to read zsh_sourced_lib.zsh");
    let copied_sl = std::fs::read_to_string(&copied_sourced_lib)
        .expect("Failed to read copied zsh_sourced_lib.zsh");
    assert_eq!(
        original_sl, copied_sl,
        "zsh_sourced_lib.zsh content should match"
    );
}

#[test]
fn e2e_zsh_complex_script() {
    require_zsh!();
    let (output_dir, stdout, _stderr) = record_fixture("comprehensive.zsh");

    // Verify script produced expected output
    assert!(
        stdout.contains("Processing: alpha (#1)"),
        "Expected 'Processing: alpha (#1)' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("Processing: beta (#2)"),
        "Expected 'Processing: beta (#2)' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("Processing: gamma (#3)"),
        "Expected 'Processing: gamma (#3)' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("lib: done"),
        "Expected 'lib: done' in stdout (from lib_func call), got: {}",
        stdout
    );
    assert!(
        stdout.contains("count=3"),
        "Expected 'count=3' in stdout, got: {}",
        stdout
    );
    assert!(
        stdout.contains("pi="),
        "Expected 'pi=' in stdout, got: {}",
        stdout
    );

    // Verify .ct container exists and is large enough for a complex script
    let ct_path = find_ct_file(&output_dir);
    let ct_size = std::fs::metadata(&ct_path).unwrap().len();
    assert!(
        ct_size >= 1024,
        ".ct file should be at least 1KB for comprehensive.zsh, got {} bytes",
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
        symbols.iter().any(|s| s == "process"),
        "symbols.json should contain 'process', found: {:?}",
        symbols
    );
    assert!(
        symbols.iter().any(|s| s == "lib_func"),
        "symbols.json should contain 'lib_func', found: {:?}",
        symbols
    );

    // Verify the sourced lib file is tracked in the .ct container's paths stream
    let paths = read_trace_paths(&output_dir);
    let has_sourced_lib = paths.iter().any(|p| p.contains("zsh_sourced_lib.zsh"));
    assert!(
        has_sourced_lib,
        "paths should contain zsh_sourced_lib.zsh: {:?}",
        paths
    );
    let has_comprehensive = paths.iter().any(|p| p.contains("comprehensive.zsh"));
    assert!(
        has_comprehensive,
        "paths should contain comprehensive.zsh: {:?}",
        paths
    );

    // Verify source files are copied (both comprehensive.zsh and zsh_sourced_lib.zsh)
    let files_dir = output_dir.path().join("files");
    assert!(files_dir.exists(), "files/ directory not found");

    let comprehensive_fixture = fixture_path("comprehensive.zsh");
    let copied_comprehensive = files_copy_path(output_dir.path(), &comprehensive_fixture);
    assert!(
        copied_comprehensive.exists(),
        "comprehensive.zsh copy not found at: {}",
        copied_comprehensive.display()
    );

    let sourced_lib_fixture = fixture_path("zsh_sourced_lib.zsh");
    let copied_sourced_lib = files_copy_path(output_dir.path(), &sourced_lib_fixture);
    assert!(
        copied_sourced_lib.exists(),
        "zsh_sourced_lib.zsh copy not found at: {}",
        copied_sourced_lib.display()
    );
}

#[test]
fn e2e_cross_shell_equivalence() {
    require_zsh!();

    // Record the same logic with both shells
    let (bash_output, bash_stdout, _bash_stderr) = record_bash_fixture("equivalent.sh");
    let (zsh_output, zsh_stdout, _zsh_stderr) = record_zsh_cross_fixture("equivalent.zsh");

    // Both should produce the same stdout output
    assert!(
        bash_stdout.contains("Hello, World!"),
        "Bash stdout should contain 'Hello, World!', got: {}",
        bash_stdout
    );
    assert!(
        zsh_stdout.contains("Hello, World!"),
        "Zsh stdout should contain 'Hello, World!', got: {}",
        zsh_stdout
    );
    assert!(
        bash_stdout.contains("result=30"),
        "Bash stdout should contain 'result=30', got: {}",
        bash_stdout
    );
    assert!(
        zsh_stdout.contains("result=30"),
        "Zsh stdout should contain 'result=30', got: {}",
        zsh_stdout
    );

    // Both should produce valid .ct containers
    let bash_ct = find_ct_file(&bash_output);
    let zsh_ct = find_ct_file(&zsh_output);
    let bash_ct_size = std::fs::metadata(&bash_ct).unwrap().len();
    let zsh_ct_size = std::fs::metadata(&zsh_ct).unwrap().len();
    assert!(
        bash_ct_size >= 1024,
        "Bash .ct should be at least 1KB, got {}",
        bash_ct_size
    );
    assert!(
        zsh_ct_size >= 1024,
        "Zsh .ct should be at least 1KB, got {}",
        zsh_ct_size
    );

    // Both should have symbols.json with "greet"
    let bash_symbols_path = bash_output.path().join("symbols.json");
    assert!(bash_symbols_path.exists(), "Bash symbols.json not found");
    let bash_symbols: Vec<String> = serde_json::from_str(
        &std::fs::read_to_string(&bash_symbols_path).expect("Failed to read bash symbols.json"),
    )
    .expect("Invalid bash symbols.json");
    assert!(
        bash_symbols.iter().any(|s| s == "greet"),
        "Bash symbols.json should contain 'greet', found: {:?}",
        bash_symbols
    );

    let zsh_symbols_path = zsh_output.path().join("symbols.json");
    assert!(zsh_symbols_path.exists(), "Zsh symbols.json not found");
    let zsh_symbols: Vec<String> = serde_json::from_str(
        &std::fs::read_to_string(&zsh_symbols_path).expect("Failed to read zsh symbols.json"),
    )
    .expect("Invalid zsh symbols.json");
    assert!(
        zsh_symbols.iter().any(|s| s == "greet"),
        "Zsh symbols.json should contain 'greet', found: {:?}",
        zsh_symbols
    );

    // Verify both traces have the correct language in their metadata
    let bash_db_meta_path = bash_output.path().join("trace_db_metadata.json");
    assert!(
        bash_db_meta_path.exists(),
        "Bash trace_db_metadata.json not found"
    );
    let bash_db_meta: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(&bash_db_meta_path)
            .expect("Failed to read bash trace_db_metadata.json"),
    )
    .expect("Invalid bash trace_db_metadata.json");
    assert_eq!(
        bash_db_meta["language"].as_str(),
        Some("bash"),
        "Bash trace should have language='bash', got: {:?}",
        bash_db_meta["language"]
    );

    let zsh_db_meta_path = zsh_output.path().join("trace_db_metadata.json");
    assert!(
        zsh_db_meta_path.exists(),
        "Zsh trace_db_metadata.json not found"
    );
    let zsh_db_meta: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(&zsh_db_meta_path)
            .expect("Failed to read zsh trace_db_metadata.json"),
    )
    .expect("Invalid zsh trace_db_metadata.json");
    assert_eq!(
        zsh_db_meta["language"].as_str(),
        Some("zsh"),
        "Zsh trace should have language='zsh', got: {:?}",
        zsh_db_meta["language"]
    );
}

// Both shells must produce interchangeable traces. The same script records
// the same variables in both, an exported one included, and neither reports
// an inherited environment variable.
#[test]
fn e2e_cross_shell_exported_variables() {
    require_zsh!();
    let bash_vars = record_last_step_vars(&common::BASH, &cross_shell_fixture_path("exported.sh"));
    let zsh_vars = record_last_step_vars(&common::ZSH, &cross_shell_fixture_path("exported.zsh"));

    assert_eq!(
        common::var_names(&zsh_vars),
        common::var_names(&bash_vars),
        "zsh and bash must record the same variables at the last step"
    );
    common::assert_string(
        common::var(&bash_vars, "DEPLOY_ENV"),
        "staging",
        "bash DEPLOY_ENV at the last step",
    );
    common::assert_string(
        common::var(&zsh_vars, "DEPLOY_ENV"),
        "staging",
        "zsh DEPLOY_ENV at the last step",
    );
    assert_no_inherited_vars(&bash_vars, "bash exported.sh");
    assert_no_inherited_vars(&zsh_vars, "zsh exported.zsh");
}

// Both shells must produce interchangeable traces, so a recorded string is
// identical across shells. The same script records the same variables with
// the same texts in both.
#[test]
fn e2e_cross_shell_string_values() {
    require_zsh!();
    let bash_vars = common::record_string_values(&common::BASH);
    let zsh_vars = common::record_string_values(&common::ZSH);

    assert_eq!(
        common::var_names(&zsh_vars),
        common::var_names(&bash_vars),
        "zsh and bash must record the same variables at the last step"
    );
    // The texts, not the whole records: a type id is a number each trace
    // assigns in its own registration order.
    let text = |vars: &[(String, ValueRecord)], name: &str| match common::var(vars, name) {
        Some(ValueRecord::String { text, .. }) => text.clone(),
        other => panic!("{name}: expected a String, got {other:?}"),
    };
    for (name, _) in common::STRING_VALUES {
        assert_eq!(
            text(&zsh_vars, name),
            text(&bash_vars, name),
            "zsh and bash must record the same text for {name}"
        );
    }
}

// ============================================================================
// Function return recording
// ============================================================================
//
// Every recorded call gets its return, a call made in a command
// substitution included. The claims are shared with the other shell; see "Function return
// recording" in `common/mod.rs`.

#[test]
fn test_zsh_every_call_in_event_stream_has_a_return() {
    require_zsh!();
    // `cmdsubst_loop` calls a function in `$(...)`; the raw stream must close it.
    common::assert_stream_balanced(&common::ZSH, "cmdsubst_loop");
}

#[test]
fn test_zsh_function_in_command_substitution_is_closed() {
    require_zsh!();
    common::check_function_in_command_substitution_is_closed(&common::ZSH);
}

#[test]
fn test_zsh_function_used_as_condition_records_its_status() {
    require_zsh!();
    common::check_function_used_as_condition_records_its_status(&common::ZSH);
}

#[test]
fn test_zsh_directly_called_function_return_is_recorded() {
    require_zsh!();
    common::check_directly_called_function_return_is_recorded(&common::ZSH);
}

#[test]
fn test_zsh_explicit_return_values_are_recorded() {
    require_zsh!();
    common::check_explicit_return_values(&common::ZSH);
}

#[test]
fn test_zsh_outer_function_returns_inner_status() {
    require_zsh!();
    common::check_nested_returns(&common::ZSH);
}

#[test]
fn test_zsh_recursion_in_command_substitution_is_closed() {
    require_zsh!();
    common::check_recursion_in_command_substitution(&common::ZSH);
}

#[test]
fn test_zsh_exit_in_command_substitution_closes_subshell_frames() {
    require_zsh!();
    common::check_exit_in_command_substitution(&common::ZSH);
}

#[test]
fn test_zsh_main_shell_exit_in_function_writes_no_return() {
    require_zsh!();
    common::check_main_shell_exit_in_function_writes_no_return(&common::ZSH);
}

#[test]
fn test_zsh_sourced_file_frames_are_closed_once() {
    require_zsh!();
    common::check_sourced_file_returns(&common::ZSH, 8);
}

#[test]
fn test_zsh_and_list_calls_are_closed() {
    require_zsh!();
    common::check_and_list_calls(&common::ZSH);
}

// ============================================================================
// Traps set by the recorded script
// ============================================================================
//
// The recorder must not lose events when the script sets its own error
// (ZERR) or DEBUG trap. The claims shared with the other shell are in "Traps set by the recorded
// script" in `common/mod.rs`.

#[test]
fn test_zsh_script_zerr_trap_keeps_error_capture() {
    require_zsh!();
    common::check_script_err_trap_keeps_capturing(&common::ZSH);
}

#[test]
fn test_zsh_script_debug_trap_keeps_step_capture() {
    require_zsh!();
    common::check_script_debug_trap_keeps_capturing(&common::ZSH);
}

#[test]
fn test_zsh_script_debug_action_still_runs() {
    require_zsh!();
    common::check_script_debug_action_runs(&common::ZSH);
}

#[test]
fn test_zsh_script_trap_reset_and_ignore_keep_capture() {
    require_zsh!();
    common::check_script_trap_reset_and_ignore(&common::ZSH);
}

#[test]
fn test_zsh_script_trap_listing_shows_script_actions() {
    require_zsh!();
    common::check_script_trap_listing(&common::ZSH);
}

#[test]
fn test_zsh_replaced_recorder_trap_is_reported() {
    require_zsh!();
    common::check_replaced_trap_is_reported(&common::ZSH);
}

/// Function-form traps (`TRAPZERR() { ... }`, `TRAPDEBUG() { ... }`) keep
/// working, and `unfunction TRAPZERR` removes the script's trap only: all
/// three failures (lines 8, 16 and 19) and the steps after `TRAPDEBUG` is
/// defined are still recorded, and the script's handler runs for the first
/// two only.
#[test]
fn test_zsh_script_function_form_traps_are_chained() {
    require_zsh!();
    let shell = &common::ZSH;
    let run = common::assert_stream_balanced(shell, "trap_fn_forms");
    assert_eq!(
        common::error_step_lines(&run),
        vec![8, 16, 19],
        "stream:\n{}",
        run.events.join("\n")
    );
    let out = common::record_like_native(shell, "trap_fn_forms");
    assert_eq!(common::recorded_error_texts(out.path()).len(), 3);
    let lines: Vec<u64> = common::step_lines_and_depths(out.path())
        .into_iter()
        .map(|(line, _)| line)
        .collect();
    for line in [12, 13, 14, 15, 16, 17, 18, 19, 20] {
        assert!(lines.contains(&line), "no step at line {line}: {lines:?}");
    }
}

/// An `EXIT` trap set inside a function runs when that function returns,
/// with `$?` its status, and does not replace the recorder's own per-function
/// `EXIT` trap: every frame is closed with the function's status.
#[test]
fn test_zsh_script_function_exit_trap_is_chained() {
    require_zsh!();
    let shell = &common::ZSH;
    common::assert_stream_balanced(shell, "trap_fn_exit");
    let out = common::record_like_native(shell, "trap_fn_exit");
    let calls = common::recorded_calls(out.path());
    common::assert_calls(&calls, "f", 2, &[2]);
    common::assert_calls(&calls, "g", 2, &[3]);
}

/// A function's own `EXIT` trap that cleans up also runs when `exit`
/// unwinds the function: zsh runs it, then exits. With `exit` pending, zsh
/// ends the trap's list as soon as a shell function it calls returns, so
/// the recorder's part of the trap must call none before the script's
/// action. The fixture exits a subshell from two nested functions, returns
/// 1 from a function whose last command could have run `exit`, then exits
/// the shell from a function: every cleanup prints what it prints natively,
/// the shell exits 3, the last step is the `exit` at line 28, and each
/// frame is closed with its status (the subshell's exit status for the
/// functions it unwound).
#[test]
fn test_zsh_script_function_exit_trap_runs_when_exit_unwinds_it() {
    require_zsh!();
    let shell = &common::ZSH;
    let stem = "trap_fn_exit_unwound_by_exit";
    common::check_exit_action_sets_exit_code(shell, stem, 3, 28);
    let (out, _output) = common::run_launcher(shell, &shell.fixture(stem));
    let calls = common::recorded_calls(out.path());
    common::assert_calls(&calls, "outer", 2, &[4]);
    common::assert_calls(&calls, "inner", 3, &[4]);
    common::assert_calls(&calls, "may_exit", 2, &[1]);
}

/// The same when the `exit` runs in the try block of an `always` block:
/// the always block's commands run on the way out, and the function's own
/// `EXIT` trap still runs after them, as it does natively. The shell exits
/// 3, and the last step is the always block's command at line 11.
#[test]
fn test_zsh_script_function_exit_trap_runs_when_exit_unwinds_an_always_block() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_fn_exit_unwound_from_always",
        3,
        11,
    );
}

/// The same when the `exit` is run through a parameter (`$leave 3`), so
/// no command the function runs is spelled `exit`: the function's own
/// `EXIT` trap still runs, as it does natively. The shell exits 3, and the
/// last step is that command at line 9.
#[test]
fn test_zsh_script_function_exit_trap_runs_when_a_hidden_exit_unwinds_it() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_fn_exit_unwound_by_hidden_exit",
        3,
        9,
    );
}

/// `setopt localtraps` in a function: the `ZERR` trap it sets there is the
/// script's until the function returns, then the outer one is back, and
/// both failures (lines 8 and 11) are recorded.
///
/// The `ERROR` lines are matched to the step before them rather than
/// counted: zsh runs the ZERR trap once more in the caller of a function
/// that returns non-zero when the function has an `EXIT` trap, and the
/// recorder gives every function one. Here the script's ZERR action ran
/// for `f`'s last command, so the recorder's `EXIT` trap leaves that ZERR
/// done and no `ERROR` is written for the call of `f`. Where the script has
/// no ZERR action at all, the recorder's own ZERR trap still runs in the
/// caller and the raw stream has an `ERROR` for the call (no handler of the
/// script's sees it; the standard-output comparison checks that).
#[test]
fn test_zsh_script_local_traps_are_restored() {
    require_zsh!();
    let shell = &common::ZSH;
    let run = common::assert_stream_balanced(shell, "trap_local");
    let mut lines = common::error_step_lines(&run);
    lines.dedup();
    assert_eq!(lines, vec![8, 11], "stream:\n{}", run.events.join("\n"));
    common::record_like_native(shell, "trap_local");
}

// zsh runs the ZERR trap, and applies ERR_RETURN and ERR_EXIT, once per
// failing command; the caller of a function whose last command failed and
// ran the script's ZERR trap neither runs it again nor returns. The
// recorder's per-function EXIT trap must leave that so: the recorder's own
// traps must not change how the script's traps behave.

/// Each caller shape of the fixture goes on after its call, as natively:
/// a plain call, `return N`, a nested call, `eval`, a loop, `always`, a
/// command substitution, a function whose own EXIT trap ends in a failure,
/// and a call at the top level of the script.
#[test]
fn test_zsh_err_return_does_not_leave_the_caller_after_a_zerr() {
    require_zsh!();
    let shell = &common::ZSH;
    let native = common::native_stdout(shell, "err_return_after_zerr");
    assert!(
        native.contains("k_plain goes on\n")
            && native.contains("after k_chain\n")
            && native.ends_with("top level goes on\n"),
        "natively, the callers go on: {native:?}"
    );
    common::assert_stream_balanced(shell, "err_return_after_zerr");
    common::record_like_native(shell, "err_return_after_zerr");
}

/// The same with ERR_RETURN set by the caller with LOCAL_OPTIONS, and with
/// a function-form ZERR trap and a LOCAL_TRAPS one.
#[test]
fn test_zsh_local_err_return_does_not_leave_the_caller_after_a_zerr() {
    require_zsh!();
    let shell = &common::ZSH;
    let native = common::native_stdout(shell, "err_return_after_zerr_local");
    assert!(
        native.contains("k_local goes on\n") && native.contains("k_local_traps goes on\n"),
        "natively, the callers go on: {native:?}"
    );
    common::assert_stream_balanced(shell, "err_return_after_zerr_local");
    common::record_like_native(shell, "err_return_after_zerr_local");
}

/// ERR_EXIT back on in the caller of a function that turned it off and
/// whose last command failed: the shell does not exit, as natively.
#[test]
fn test_zsh_errexit_does_not_end_the_caller_after_a_zerr() {
    require_zsh!();
    let shell = &common::ZSH;
    let native = common::native_stdout(shell, "errexit_after_zerr_in_noerrexit_function");
    assert_eq!(native, "Z 1\nk goes on\nend\n", "native output");
    common::assert_stream_balanced(shell, "errexit_after_zerr_in_noerrexit_function");
    common::record_like_native(shell, "errexit_after_zerr_in_noerrexit_function");
}

/// ERR_EXIT ending the shell at a `return 3` inside nested functions:
/// the recorded shell exits with status 3, as natively, though the
/// recorder's per-function EXIT traps run on the way out.
#[test]
fn test_zsh_errexit_exit_status_survives_the_function_exit_traps() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "errexit_after_zerr_keeps_the_status",
        3,
        7,
    );
}

/// A function with its own EXIT trap called on the left of `&&`: zsh
/// suppresses ZERR and ERR_RETURN for the call and marks no failure done,
/// whatever the trap's last command did, so the caller's caller returns.
#[test]
fn test_zsh_err_return_after_an_and_list_call_leaves_the_outer_caller() {
    require_zsh!();
    let shell = &common::ZSH;
    let native = common::native_stdout(shell, "err_return_after_and_list_call");
    assert!(
        !native.contains("(wrong)") && native.ends_with("m3 returned: 1\n"),
        "native output: {native:?}"
    );
    common::assert_stream_balanced(shell, "err_return_after_and_list_call");
    common::record_like_native(shell, "err_return_after_and_list_call");
}

/// The same under ERR_EXIT: the shell exits with status 1 in the caller's
/// caller, as natively.
#[test]
fn test_zsh_errexit_after_an_and_list_call_ends_the_shell() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "errexit_after_and_list_call", 1, 7);
}

/// Where zsh does apply ERR_RETURN in the caller (no ZERR trap, also above a
/// function whose own EXIT trap ends in a failure; a function EXIT trap of
/// the script's that ends in success; or a function whose last command ran
/// no ZERR), the recorded script still returns there, and the
/// script's handler runs for the caller's ZERR; a script EXIT trap that
/// ends in a failure lets the caller go on.
#[test]
fn test_zsh_err_return_still_leaves_the_caller_where_zsh_applies_it() {
    require_zsh!();
    let shell = &common::ZSH;
    let native = common::native_stdout(shell, "err_return_after_zerr_controls");
    assert!(
        !native.contains("(wrong)")
            && native.contains("after k_outer: 1\n")
            && native.contains("k_failing_exit_trap goes on\n")
            && native.ends_with("Z 1\nafter k_genuine\nend\n"),
        "native output: {native:?}"
    );
    common::assert_stream_balanced(shell, "err_return_after_zerr_controls");
    common::record_like_native(shell, "err_return_after_zerr_controls");
}

// A function that ERR_RETURN leaves through an `always` block, with no ZERR
// trap of the script's, returns the try block's failure, and ERR_RETURN
// applies in its caller too. With a DEBUG trap set, zsh 5.9 runs a
// function's EXIT trap at the end of such an `always` block, inside the
// function, and then clears it (Src/exec.c, `execlist`), so the recorder's
// per-function EXIT trap, which clears the ZERR flag its own ZERR trap set
// so that the script's traps behave as without the recorder, did not run
// when the function returned, and the caller went on.

/// Each caller shape of the fixture returns after its call, as natively:
/// the try block's command fails, a function called in it fails, the
/// `always` block calls a function and fails itself, the try/always list
/// is the function's last command, it is in a loop, and two callers up.
/// A function without ERR_RETURN goes on after its `always` block.
#[test]
fn test_zsh_err_return_leaves_the_caller_of_a_function_left_through_always() {
    require_zsh!();
    let shell = &common::ZSH;
    let native = common::native_stdout(shell, "err_return_through_always");
    assert!(
        !native.contains("(wrong)")
            && native.contains("k_cmd always\nafter m_cmd: 1\n")
            && native.contains("k_call always\nafter m_call: 1\n")
            && native.contains("g runs\nafter m_busy: 1\n")
            && native.contains("after m_last: 1\n")
            && native.contains("k_loop always 1\nafter m_loop: 1\n")
            && native.contains("k_cmd always\nafter n_two: 1\n")
            && native.ends_with("k_plain goes on\nm_plain goes on\nafter m_plain: 0\nend\n"),
        "native output: {native:?}"
    );
    common::assert_stream_balanced(shell, "err_return_through_always");
    common::record_like_native(shell, "err_return_through_always");
}

/// The plainest case, called at the top level of the script: ERR_RETURN
/// ends the script with status 1 after the function returns, as natively.
#[test]
fn test_zsh_err_return_through_always_at_top_level_ends_the_script() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "err_return_through_always_top_level",
        1,
        7,
    );
}

/// As above, with an EXIT trap of the script's in the function: zsh runs
/// the trap, composed with the recorder's, with `$?` 0 at the end of the
/// `always` block, and that early run must be noted like the one of the
/// recorder's own trap, so that the caller still returns.
#[test]
fn test_zsh_err_return_leaves_the_caller_of_a_function_with_an_exit_trap() {
    require_zsh!();
    let shell = &common::ZSH;
    let stem = "err_return_through_always_with_exit_trap";
    let native = common::native_stdout(shell, stem);
    assert!(
        !native.contains("(wrong)")
            && native.contains("after m_cmd: 1\n")
            && native.contains("after n_two: 1\n"),
        "native output: {native:?}"
    );
    common::assert_stream_balanced(shell, stem);
    common::record_like_native(shell, stem);
}

/// The same at the top level of the script: ERR_RETURN ends it with
/// status 1 after the function returns.
#[test]
fn test_zsh_err_return_through_always_with_exit_trap_at_top_level_ends_the_script() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "err_return_through_always_with_exit_trap_top_level",
        1,
        7,
    );
}

/// An `exit` three functions deep in a command substitution and in a
/// subshell closes every frame it unwinds: while the `exit` is pending,
/// zsh ends the recorder's per-function EXIT trap as soon as a function it
/// calls returns, so the trap must close the frame before any such call.
#[test]
fn test_zsh_exit_three_functions_deep_in_subshells_closes_every_frame() {
    require_zsh!();
    let shell = &common::ZSH;
    let stem = "exit_unwinds_three_functions_in_subshells";
    common::assert_stream_balanced(shell, stem);
    let out = common::record_like_native(shell, stem);
    let calls = common::recorded_calls(out.path());
    common::assert_calls(&calls, "a", 2, &[5, 5]);
    common::assert_calls(&calls, "b", 3, &[5, 5]);
    common::assert_calls(&calls, "c", 4, &[5, 5]);
}

#[test]
fn test_zsh_script_exit_trap_is_chained() {
    require_zsh!();
    common::check_script_exit_trap(&common::ZSH);
}

// The `EXIT` event carries the status the process exits with, also when the
// script's own `EXIT` action changes it. Each fixture's native status is
// checked first, so that it shows what it claims to.

/// The original failure: the script runs off its end with status 0 and
/// its EXIT action calls `exit 7`, so the process exits 7 and the `EXIT`
/// event must say 7.
#[test]
fn test_zsh_exit_action_calling_exit_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_calls_exit", 7, 5);
}

/// The script exits from inside a function, and its EXIT action exits from
/// inside a function of its own with an out-of-range status (303, so 47),
/// after an `exit` in a subshell and in a command substitution of the
/// action, which end only those. The action goes on after that function,
/// as zsh runs it.
#[test]
fn test_zsh_exit_action_exiting_from_a_function_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_calls_exit_in_function",
        47,
        15,
    );
}

/// An `exit` ends the action where it runs, through a loop and an `eval`,
/// and the action's `trap` lists the action itself.
#[test]
fn test_zsh_exit_action_stops_at_its_exit() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_stops_after_exit", 6, 6);
}

/// `exit 1 2` is refused and the action goes on; `exit` without an argument
/// exits with `$?`.
#[test]
fn test_zsh_exit_action_plain_exit_uses_the_last_status() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_plain_exit", 4, 6);
}

/// An argument that is not an arithmetic expression ends the action with
/// status 0.
#[test]
fn test_zsh_exit_action_exit_with_a_bad_argument_exits_zero() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_bad_argument", 0, 6);
}

/// Under ERR_EXIT, the EXIT action of a script that a failing command ends
/// calls `exit 9`.
#[test]
fn test_zsh_exit_action_after_errexit_calling_exit_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_errexit", 9, 7);
}

/// Under ERR_EXIT, a failing command of the EXIT action ends the shell with
/// its own status.
#[test]
fn test_zsh_exit_action_failing_after_errexit_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_errexit_fails_in_action",
        4,
        6,
    );
}

/// Under ERR_EXIT, an `exit` in a function the EXIT action calls sets the
/// status, and the action goes on after it.
#[test]
fn test_zsh_exit_action_after_errexit_exiting_from_a_function_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_errexit_runs_off", 5, 9);
}

/// An EXIT action that turns ERR_EXIT on and fails ends the shell with the
/// status it was exiting with, and the recording still ends with its
/// `EXIT` event.
#[test]
fn test_zsh_exit_action_turning_errexit_on_keeps_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_errexit_in_action", 2, 5);
}

/// After a ZERR trap, zsh runs the EXIT trap too early when a DEBUG trap is
/// set, as the recorder's is: the script's EXIT action still runs at the
/// exit, with the exit status.
#[test]
fn test_zsh_exit_action_after_a_zerr_runs_at_the_exit() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_after_zerr", 3, 9);
}

/// Under NO_UNSET, the recorder's own code around the EXIT action keeps
/// working and the action's `exit 4` sets the status.
#[test]
fn test_zsh_exit_action_under_nounset_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_nounset", 4, 7);
}

/// Under NO_UNSET, an unset parameter in the EXIT action ends it with zsh's
/// own message, naming the script's file and line.
#[test]
fn test_zsh_exit_action_unset_parameter_reports_as_natively() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_nounset_error", 3, 7);
}

/// The EXIT action runs before a `zshexit` function and the hooks of
/// `zshexit_functions`, as zsh runs them.
#[test]
fn test_zsh_exit_action_runs_before_the_zshexit_hooks() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_zshexit_order", 3, 8);
}

/// Under ERR_EXIT, an EXIT action that calls `exit` in its own list runs
/// the hooks of `zshexit_functions`, with that `exit`'s status.
#[test]
fn test_zsh_exit_action_after_errexit_runs_the_hooks() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_errexit_hooks", 16, 8);
}

/// `trap` in the EXIT action lists the EXIT trap the action set.
#[test]
fn test_zsh_exit_action_lists_the_trap_it_sets() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_listing_in_action", 0, 5);
}

/// `$LINENO` in the EXIT action, and zsh's messages there, name the line
/// the exit began at.
#[test]
fn test_zsh_exit_action_lineno_is_the_line_of_the_exit() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_lineno", 5, 8);
}

/// An `exit` in an `always` block's try list in the EXIT action: the
/// `always` block runs, the code after it does not.
#[test]
fn test_zsh_exit_action_runs_the_always_block_after_exit() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_always", 6, 5);
}

/// The same in a function the EXIT action calls.
#[test]
fn test_zsh_exit_action_runs_the_always_block_after_exit_in_a_function() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_always_in_function", 4, 9);
}

/// A `zshexit` the EXIT action defines runs after the action.
#[test]
fn test_zsh_exit_action_defining_zshexit_runs_it() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_zshexit_defined_in_action",
        5,
        4,
    );
}

/// A script without a `zshexit` sees none, also after zsh ran the EXIT trap
/// too early.
#[test]
fn test_zsh_exit_action_leaves_no_zshexit_of_the_recorder_visible() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_zshexit_hidden", 0, 9);
}

/// An `exit` in the script's `zshexit` sets the status the EXIT event says.
#[test]
fn test_zsh_exit_action_zshexit_calling_exit_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_zshexit_calls_exit", 9, 6);
}

/// An EXIT action that calls `zshexit` itself does not end the recording
/// early.
#[test]
fn test_zsh_exit_action_calling_zshexit_keeps_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_action_calls_zshexit", 15, 5);
}

/// The hooks that run are those the EXIT action leaves in
/// `zshexit_functions`.
#[test]
fn test_zsh_exit_action_changing_the_hooks_runs_the_new_ones() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_hooks_changed_in_action",
        6,
        8,
    );
}

/// An `exit` in a hook of `zshexit_functions` ends that hook only.
#[test]
fn test_zsh_exit_action_exit_in_a_hook_lets_the_next_hooks_run() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_hook_calls_exit", 9, 8);
}

/// Without an EXIT action, an `exit` in a hook of `zshexit_functions` run
/// after the script's own `exit` sets the status the process exits with,
/// and the EXIT event says that status, not the script's.
#[test]
fn test_zsh_exit_in_a_hook_without_exit_action_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "zshexit_hook_calls_exit", 6, 9);
}

/// Without an EXIT action, a hook that takes the next one out of
/// `zshexit_functions` does not stop it: zsh runs the hooks the array held
/// when they started, each once.
#[test]
fn test_zsh_hook_rewriting_the_hooks_without_exit_action_runs_each_once() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "zshexit_hook_rewrites_hooks", 6, 8);
}

/// A function that a zshexit hook calls keeps its own EXIT trap: zsh runs
/// it when the function returns, inside the hook, also while the recorder
/// runs the script's hooks itself.
#[test]
fn test_zsh_hook_calling_a_function_with_an_exit_trap_runs_that_trap() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "zshexit_hook_function_exit_trap", 0, 8);
}

/// As above, after the script's own `exit 4`: the function's EXIT trap
/// runs, and the process still exits 4.
#[test]
fn test_zsh_hook_calling_a_function_with_an_exit_trap_after_exit_runs_that_trap() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hook_function_exit_trap_after_exit",
        4,
        9,
    );
}

/// A zshexit hook that sets an EXIT trap of its own and calls `exit` runs
/// that trap as the `exit` ends it, and the next hook still runs.
#[test]
fn test_zsh_hook_with_its_own_exit_trap_runs_it_when_it_exits() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hook_own_exit_trap_and_exit",
        3,
        8,
    );
}

/// An EXIT trap set in a zshexit hook is the hook's own, and runs when the
/// hook returns.
#[test]
fn test_zsh_exit_trap_set_in_a_hook_runs() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "zshexit_hook_sets_exit_trap", 0, 6);
}

/// As above, under LOCAL_TRAPS.
#[test]
fn test_zsh_exit_trap_set_in_a_hook_under_localtraps_runs() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hook_sets_exit_trap_localtraps",
        0,
        8,
    );
}

/// After an `exit` made inside a function, a function that a zshexit hook
/// calls runs whole through its `trap` command, and its EXIT trap runs.
#[test]
fn test_zsh_trap_in_a_hook_after_exit_in_a_function_runs() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hook_trap_after_exit_in_function",
        5,
        9,
    );
}

/// `${name?message}` on an unset name in a zshexit hook ends the shell with
/// status 1 and runs no hook after it; the EXIT event is still written,
/// last, and says 1.
#[test]
fn test_zsh_hook_unset_parameter_error_writes_the_exit_event() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hook_unset_parameter_error",
        1,
        8,
    );
}

/// A NO_UNSET error in a zshexit hook ends that hook and runs no hook
/// after it; the shell exits with the status it was exiting with, and the
/// EXIT event is still written, last, with that status.
#[test]
fn test_zsh_hook_nounset_error_writes_the_exit_event() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "zshexit_hook_nounset_error", 2, 9);
}

/// As above, for an assignment to a read-only parameter.
#[test]
fn test_zsh_hook_readonly_error_writes_the_exit_event() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "zshexit_hook_readonly_error", 2, 9);
}

/// With an EXIT action, `${name?message}` on an unset name in a later hook
/// still ends the shell with status 1, and the EXIT event says 1.
#[test]
fn test_zsh_exit_action_hook_unset_parameter_error_writes_the_exit_event() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_hook_unset_parameter_error",
        1,
        9,
    );
}

/// With an EXIT action, an error in a later hook ends the hooks, and the
/// EXIT event says the status the shell was exiting with.
#[test]
fn test_zsh_exit_action_hook_readonly_error_writes_the_exit_event() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_hook_readonly_error", 2, 10);
}

/// After an `exit` made inside a function, zsh runs only the first hook of
/// `zshexit_functions`. The recorder's own hook is the first entry there and
/// runs the script's hooks itself: it must run that one and no other.
#[test]
fn test_zsh_hooks_after_exit_in_a_function_run_only_the_first() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hooks_after_exit_in_function",
        2,
        9,
    );
}

/// As above, with an `exit` in that first hook: the process exits with its
/// status, which the EXIT event says, and still no hook after it runs.
#[test]
fn test_zsh_hooks_after_exit_in_a_function_when_the_first_exits() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hooks_after_exit_in_function_first_exits",
        6,
        9,
    );
}

/// An `exit` at the top level of a sourced file is not made inside a
/// function: every hook still runs.
#[test]
fn test_zsh_hooks_after_exit_in_a_sourced_file_all_run() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hooks_after_exit_in_sourced_file",
        2,
        6,
    );
}

/// A function whose last command names `exit` without running it makes no
/// `exit`: when the script then runs off its end, every hook still runs.
#[test]
fn test_zsh_hooks_after_an_exit_not_run_in_a_function_all_run() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hooks_after_exit_not_run_in_function",
        0,
        8,
    );
}

/// With an EXIT action, after an `exit` made inside a function, zsh runs
/// the first hook of `zshexit_functions` that names a function, and no
/// other: the recorder runs that one too, after the action.
#[test]
fn test_zsh_exit_action_hooks_after_exit_in_a_function_run_only_the_first() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_hooks_after_exit_in_function",
        2,
        9,
    );
}

/// As above, with an `exit` in that first hook: the process exits with its
/// status, and the EXIT event says it.
#[test]
fn test_zsh_exit_action_hooks_after_exit_in_a_function_when_the_first_exits() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_hooks_after_exit_in_function_first_exits",
        6,
        9,
    );
}

/// With an EXIT action and a `zshexit` function, after an `exit` made
/// inside a function, `zshexit` is the first exit hook: no hook of
/// `zshexit_functions` runs after it.
#[test]
fn test_zsh_exit_action_zshexit_after_exit_in_a_function_runs_alone() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_zshexit_after_exit_in_function",
        2,
        9,
    );
}

/// With an EXIT action, an `exit` at the top level of a sourced file is not
/// made inside a function: every hook runs after the action.
#[test]
fn test_zsh_exit_action_hooks_after_exit_in_a_sourced_file_all_run() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_hooks_after_exit_in_sourced_file",
        2,
        6,
    );
}

/// With an EXIT action, a function whose last command names `exit` without
/// running it makes no `exit`: when the script then runs off its end, every
/// hook runs after the action.
#[test]
fn test_zsh_exit_action_hooks_after_an_exit_not_run_in_a_function_all_run() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_hooks_after_exit_not_run_in_function",
        0,
        9,
    );
}

/// `f && exit 4` at the top level, where the last command of `f` names
/// `exit` without running it: the `exit` is made at the top level, so every
/// hook runs, though the last command the recorder saw was inside `f`.
#[test]
fn test_zsh_hooks_after_an_exit_after_a_function_all_run() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hooks_after_exit_after_function",
        4,
        9,
    );
}

/// As above, with an EXIT action: every hook runs after the action.
#[test]
fn test_zsh_exit_action_hooks_after_an_exit_after_a_function_all_run() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_hooks_after_exit_after_function",
        4,
        9,
    );
}

/// The same list run inside a function: its `exit` is made inside that
/// function, so only the first hook runs.
#[test]
fn test_zsh_hooks_after_an_exit_after_a_function_in_a_function_run_only_the_first() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hooks_after_exit_after_function_in_function",
        4,
        8,
    );
}

/// `g && exit 4`, where `g` runs an `exit` alone: the `exit` is made inside
/// `g`, so only the first hook runs, though the list names `exit` as well.
#[test]
fn test_zsh_hooks_after_an_exit_in_a_function_of_a_list_run_only_the_first() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "zshexit_hooks_after_exit_in_function_in_list",
        2,
        8,
    );
}

/// An `exit` in an `always` block of the EXIT action ends that block.
#[test]
fn test_zsh_exit_action_exit_in_an_always_block_ends_it() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_exit_in_always", 6, 5);
}

/// `${name?message}` on an unset name in the EXIT action ends the shell with
/// status 1, and no hook runs after it.
#[test]
fn test_zsh_exit_action_unset_parameter_error_exits_one() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_unset_parameter_error", 1, 7);
}

/// The same inside the try list of an `always` block of the action.
#[test]
fn test_zsh_exit_action_unset_parameter_error_in_an_always_block_exits_one() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_unset_parameter_error_in_always",
        1,
        5,
    );
}

/// An error that does not end the shell ends the action and keeps the
/// status; the hooks run with `$?` at 1.
#[test]
fn test_zsh_exit_action_other_error_keeps_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_other_error", 2, 7);
}

/// Under KSH_ARRAYS, an `exit` in a function the EXIT action calls sets
/// the status, and the recording is complete.
#[test]
fn test_zsh_exit_action_under_ksharrays_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_ksharrays", 6, 8);
}

/// Under KSH_ARRAYS, the script's own ZERR, DEBUG and function EXIT traps,
/// `trap` and `trap -` behave natively.
#[test]
fn test_zsh_script_traps_under_ksharrays_behave_natively() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_ksharrays_script_traps",
        0,
        18,
    );
}

/// `%x` and `%N` in the EXIT action name the script's file, as in the trap.
#[test]
fn test_zsh_exit_action_prompt_file_is_the_scripts() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_prompt_file", 0, 5);
}

/// The same for a script that runs off its end.
#[test]
fn test_zsh_exit_action_prompt_file_is_the_scripts_after_running_off_its_end() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_prompt_file_runoff", 0, 5);
}

/// No function named after the script is defined while the script runs,
/// also after zsh ran the EXIT trap too early.
#[test]
fn test_zsh_exit_action_defines_no_function_mid_script() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(
        &common::ZSH,
        "trap_exit_no_function_mid_script",
        0,
        15,
    );
}

/// A TRAPEXIT function is the shell's EXIT action as well.
#[test]
fn test_zsh_exit_action_function_form_calling_exit_sets_the_exit_code() {
    require_zsh!();
    common::check_exit_action_sets_exit_code(&common::ZSH, "trap_exit_function_form", 6, 8);
}

/// `setopt localtraps` in a function when the script has no `DEBUG` or
/// `ZERR` trap outside it: the function's traps are restored away when it
/// returns (the script's handlers do not run for the commands after it),
/// and both failures (lines 10 and 14) are recorded.
#[test]
fn test_zsh_script_local_traps_without_outer_trap_are_restored() {
    require_zsh!();
    let shell = &common::ZSH;
    let run = common::assert_stream_balanced(shell, "trap_local_first");
    let mut lines = common::error_step_lines(&run);
    lines.dedup();
    assert_eq!(lines, vec![10, 14], "stream:\n{}", run.events.join("\n"));
    let native = common::native_stdout(shell, "trap_local_first");
    assert!(
        native.ends_with("h zerr\nend\n"),
        "natively, no handler runs after `h` returns: {native:?}"
    );
    common::record_like_native(shell, "trap_local_first");
}

/// A script that takes descriptor 3 for itself (`exec 3>&1`) neither sees
/// the event stream on its output nor cuts the recording short.
#[test]
fn test_zsh_script_redirecting_fd3_keeps_the_trace_channel() {
    require_zsh!();
    common::check_script_fd3_does_not_touch_the_trace_channel(&common::ZSH, "fd3_redirected");
}

/// A script that closes descriptor 3 (`exec 3>&-`) keeps being recorded.
#[test]
fn test_zsh_script_closing_fd3_keeps_the_trace_channel() {
    require_zsh!();
    common::check_script_fd3_does_not_touch_the_trace_channel(&common::ZSH, "fd3_closed");
}

// ============================================================================
// Paths and function names that need quoting on the wire
// ============================================================================
//
// A script or sourced file whose path contains a space, and a function
// whose name needs quoting on the wire, must still be recorded. The claims are shared with the other shell; see "Paths and function names
// that need quoting on the wire" in `common/mod.rs`.

/// Control: the same recording from a directory with no special character.
#[test]
fn test_zsh_records_script_in_plain_directory() {
    require_zsh!();
    common::check_records_script_in_dir(&common::ZSH, "plain_dir");
}

/// A path with a space must reach the writer quoted, so that the trace is
/// written and carries the exact path.
#[test]
fn test_zsh_records_script_path_containing_a_space() {
    require_zsh!();
    common::check_records_script_in_dir(&common::ZSH, "my scripts");
}

/// A tab ends an unquoted value too.
#[test]
fn test_zsh_records_script_path_containing_a_tab() {
    require_zsh!();
    common::check_records_script_in_dir(&common::ZSH, "tab\tdir");
}

/// `"` and `\` are the characters the quoted form escapes.
#[test]
fn test_zsh_records_script_path_containing_a_quote_and_a_backslash() {
    require_zsh!();
    common::check_records_script_in_dir(&common::ZSH, "we\"ird\\dir");
}

/// A no-break space is not whitespace to the wire protocol, and the
/// recorder writes the path bare: the writer must read it whole, or the
/// `START` line is dropped and no trace is written.
#[test]
fn test_zsh_records_script_path_containing_a_no_break_space() {
    require_zsh!();
    common::check_records_script_in_dir(&common::ZSH, "no\u{00A0}break\u{202F}dir");
}

#[test]
fn test_zsh_records_sourced_file_whose_path_contains_a_space() {
    require_zsh!();
    common::check_records_sourced_file_with_space(&common::ZSH);
}

/// A file sourced by `./name` after a `cd` is recorded by its absolute path
/// and copied.
#[test]
fn test_zsh_records_file_sourced_by_a_relative_path_after_cd() {
    require_zsh!();
    common::check_records_relatively_sourced_file(&common::ZSH, common::RelativeSource::DotSlash);
}

/// The `.` and `..` components of a relative source path are folded.
#[test]
fn test_zsh_records_file_sourced_by_a_relative_path_with_dot_components() {
    require_zsh!();
    common::check_records_relatively_sourced_file(&common::ZSH, common::RelativeSource::DotDot);
}

/// A file found through a relative `PATH` entry is recorded by its absolute
/// path.
#[test]
fn test_zsh_records_file_sourced_through_a_relative_path_entry() {
    require_zsh!();
    common::check_records_relatively_sourced_file(&common::ZSH, common::RelativeSource::PathSearch);
}

/// A `..` after a symlinked directory names the file the shell opened, not
/// the one folding it lexically would name.
#[test]
fn test_zsh_records_file_sourced_by_a_relative_path_through_a_symlinked_dir() {
    require_zsh!();
    common::check_records_relatively_sourced_file(
        &common::ZSH,
        common::RelativeSource::DotDotThroughSymlink,
    );
}

#[test]
fn test_zsh_records_function_in_script_whose_path_contains_a_space() {
    require_zsh!();
    common::check_records_function_in_dir_with_space(&common::ZSH, "greet", "greet() {", "greet");
}

/// Zsh, unlike Bash, accepts any function name: one with a space, a `"`
/// and a `\` must reach the writer whole in `FUNC` and `CALL`.
#[test]
fn test_zsh_records_function_whose_name_needs_quoting() {
    require_zsh!();
    common::check_records_function_in_dir_with_space(
        &common::ZSH,
        r#"my "odd\ func"#,
        r#"function 'my "odd\ func' {"#,
        r#"'my "odd\ func'"#,
    );
}

// Known defects held as strict expected failures; see "Known defects" in
// common/mod.rs for how the pinned `should_panic` message makes them strict.

#[test]
fn test_zsh_foreground_calls_keep_their_frames_control() {
    require_zsh!();
    common::check_foreground_calls_keep_their_frames(&common::ZSH);
}

// No wire event names the shell that wrote it, so the writer attaches one
// background job's steps, locals and return to the frame another job opened
// last; this is a known limitation, as background jobs' output interleaves
// with the main script's trace.
#[test]
#[should_panic(
    expected = "DEFECT STILL PRESENT: the events of two concurrent background jobs land in one another's frames"
)]
fn test_zsh_expected_failure_background_jobs_keep_their_frames() {
    require_zsh!();
    common::check_background_jobs_keep_their_frames(&common::ZSH);
}

#[test]
fn test_zsh_exit_is_last_when_the_job_is_waited_for_control() {
    require_zsh!();
    common::check_exit_is_last_when_the_job_is_waited_for(&common::ZSH);
}

// Every command inherits the trace descriptor, so a recorded background job
// that outlives the script writes its events after the script's EXIT,
// which must be the last event of the stream however the script ends.
#[test]
#[should_panic(
    expected = "DEFECT STILL PRESENT: a background job that outlives the script writes events after EXIT"
)]
fn test_zsh_expected_failure_exit_is_last_when_a_job_outlives_the_script() {
    require_zsh!();
    common::check_exit_is_last_when_a_job_outlives_the_script(&common::ZSH);
}

/// The fixtures the variable listings are compared on: every kind of
/// parameter the capture reads in its own way (`variable_kinds`), values
/// `typeset -p` quotes, exported and numerically flagged parameters,
/// locals, command substitutions and subshells, a sourced file, the
/// script's own DEBUG trap and KSH_ARRAYS.
const LISTING_FIXTURES: &[&str] = &[
    "variable_kinds",
    "variable_names_non_ascii",
    "variables",
    "string_values",
    "exported_variables",
    "exported_typed",
    "numeric_flags",
    "comprehensive",
    "functions",
    "recursion_cmdsubst",
    "cmdsubst_loop",
    "subshell_exits",
    "with_source",
    "trap_debug_handler",
    "trap_exit_ksharrays",
    "return_values",
];

/// The Zsh recorder's capture from the `parameters` hash records, at every
/// step, exactly what parsing a `typeset -p` of every parameter records
/// (zsh-recorder/recorder.zsh, "Variable capture").
#[test]
fn test_zsh_parameters_listing_records_what_a_full_listing_does() {
    require_zsh!();
    common::check_listings_record_what_a_full_listing_does(
        &common::ZSH,
        LISTING_FIXTURES,
        &["parameters"],
        &|_| "parameters".to_string(),
    );
}

/// The reference the listing is compared with records what the fixture
/// makes, with the value each kind is recorded by: an integer in base 16
/// in base 10, a zero-filled string as assigned, an array as its printed
/// text, an associative array as `typeset -p` prints it. Without this the
/// comparison above could pass on two recordings that both lost them.
#[test]
fn test_zsh_variable_kinds_are_recorded() {
    require_zsh!();
    let run = common::run_recorder(&common::ZSH, &common::ZSH.fixture("variable_kinds"));
    assert_eq!(run.status, Some(0), "stderr: {}", run.stderr);
    let has = |event: &str| run.events.iter().any(|e| e == event);
    for event in [
        "VAR name=count value=1 type=i",
        "VAR name=hex value=255 type=i",
        "VAR name=fl value=1.500000000e+00 type=F",
        "VAR name=fixed value=2.250 type=F",
        "VAR name=zero value=42 type=s",
        "VAR name=lower value=ABC type=s",
        "VAR name=empty value=\"(  )\" type=a",
        "VAR name=uniq value=\"( b a )\" type=a",
        "VAR name=map value=\"( [k]=v ['k ey']='it'\\\\''s' [x]='y z' )\" type=A",
        "VAR name=exported value=yes type=s",
        "VAR name=dyn_var value=dynamic type=s",
        "VAR name=by_print value=pf type=s",
        "VAR name=li value=5 type=i",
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
    assert!(
        run.events
            .iter()
            .any(|e| e
                .starts_with("VAR name=arr value=\"( one 'two three' 'it'\\\\''s' '' $'nl\\\\nx'")),
        "arr is not recorded as its printed text"
    );
    for name in ["PATH", "HOME", "options", "parameters", "MATCH"] {
        assert!(
            !run.events
                .iter()
                .any(|e| e.starts_with(&format!("VAR name={name} "))),
            "{name} was recorded as a variable of the script"
        );
    }
}

/// The positive control of `variable_names_non_ascii`, on whose order the
/// comparison above relies: the names with bytes above 127 are recorded, so
/// the comparison did not pass on a script that made none of them.
#[test]
fn test_zsh_non_ascii_names_are_recorded() {
    require_zsh!();
    let run = common::run_recorder(
        &common::ZSH,
        &common::ZSH.fixture("variable_names_non_ascii"),
    );
    assert_eq!(run.status, Some(0), "stderr: {}", run.stderr);
    for event in [
        "VAR name=\u{e9} value=1 type=s",
        "VAR name=a\u{e9} value=6 type=s",
        "VAR name=\u{f9} value=7 type=s",
    ] {
        assert!(
            run.events.iter().any(|e| e == event),
            "no `{event}` in the recording:\n{}",
            run.events.join("\n")
        );
    }
}

/// An `echo`/`printf`/`print` command that prints to standard output emits
/// its `WRITE` *after* the `STEP` of the printing line, with the command's
/// text as `ZSH_DEBUG_CMD` holds it (`print "hello $x"`, unexpanded): the
/// recorder never runs the command again to capture what it prints (see
/// `test_zsh_output_command_runs_once`). An output command whose output the
/// text shows going elsewhere (`| cat >/dev/null`, `>&2`) emits no `WRITE`.
#[test]
fn test_zsh_write_event_is_the_command_text_after_its_step() {
    require_zsh!();
    let dir = tempfile::TempDir::new().unwrap();
    let script = dir.path().join("write_order.zsh");
    std::fs::write(
        &script,
        "x=42\nprint \"hello $x\"\necho \"piped\" | cat >/dev/null\necho \"stderr\" >&2\n",
    )
    .unwrap();

    let run = common::run_recorder(&common::ZSH, &script);
    assert_eq!(run.status, Some(0), "stderr: {}", run.stderr);

    let step_idx = run
        .events
        .iter()
        .position(|e| e.starts_with("STEP ") && e.ends_with(" line=2"))
        .unwrap_or_else(|| panic!("no STEP for line 2:\n{}", run.events.join("\n")));
    let write_idx = run
        .events
        .iter()
        .position(|e| e == r#"WRITE content="print \"hello $x\"""#)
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

/// A command whose text starts like an output command but does more than
/// print to its own standard output runs once, as without the recorder:
/// `print -u` to a copy of standard output the script opened, and a helper
/// named `echo` that writes to that copy, print one line each. The recorder
/// takes the WRITE event of such a command from its text and runs nothing
/// of the script's itself. Running the command again in the DEBUG trap, to
/// capture what it prints, printed each line twice.
#[test]
fn test_zsh_output_command_runs_once() {
    require_zsh!();
    let shell = &common::ZSH;
    assert_eq!(
        common::native_stdout(shell, "output_command_runs_once"),
        "one\ntwo\n",
        "without the recorder, each command prints one line"
    );
    common::record_like_native(shell, "output_command_runs_once");
}
