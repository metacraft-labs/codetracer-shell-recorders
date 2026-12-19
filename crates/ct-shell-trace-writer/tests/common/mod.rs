// Shared helpers for the recorder tests in `bash_recording_test.rs` and
// `zsh_recording_test.rs`: the exit-code claims, reading the variables
// recorded at a step back out of a `.ct` container, and the path
// expectations (see "Path expectations" below).
//
// The exit-code claims are identical for both shells (in each, the
// recorder's `EXIT` trap records the program's exit code), so the assertions
// live here once and each shell's test file calls them with its own recorder,
// launcher and fixture directory.
//
// No mocks: every helper runs the real shell on the real recorder script and
// the real `ct-shell-trace-writer` binary, and reads the real `.ct` container
// back through the Nim reader.
#![allow(dead_code)] // each test crate uses a different subset

use std::path::{Component, Path, PathBuf};
use std::process::{Command, Output};

use codetracer_trace_types::ValueRecord;
use codetracer_trace_writer_nim::{decode_cbor_value_record, NimTraceReaderHandle};
use ct_shell_trace_writer::wire_protocol::{parse_line, WireEvent};
use tempfile::TempDir;

/// The warning the writer prints when the event stream ends without the
/// `EXIT` event that closes the `<script>` frame.
pub const MISSING_EXIT_WARNING: &str = "EOF reached without EXIT event";

/// One shell's recorder layout: which interpreter runs it, where its
/// recorder and launcher scripts live, and where its fixtures are.
pub struct Shell {
    pub interpreter: &'static str,
    pub recorder: &'static str,
    pub launcher: &'static str,
    pub fixture_dir: &'static str,
    pub fixture_ext: &'static str,
    /// The launcher's environment variable that names the writer to run
    /// instead of looking it up (see `launcher_command`).
    pub writer_env: &'static str,
    /// The environment variable by which the launcher hands the recorder
    /// the scratch directory it owns, for a recorder that needs one (see
    /// `run_recorder`); `None` for a recorder that needs none.
    pub scratch_dir_env: Option<&'static str>,
    /// A command for `<interpreter> -c` that prints the interpreter's
    /// version with no suffix (see `interpreter_version`).
    pub version_script: &'static str,
}

pub const BASH: Shell = Shell {
    interpreter: "bash",
    recorder: "bash-recorder/recorder.sh",
    launcher: "bash-recorder/launcher.sh",
    fixture_dir: "tests/fixtures/bash",
    fixture_ext: "sh",
    writer_env: "CODETRACER_BASH_RECORDER_TRACE_WRITER",
    scratch_dir_env: Some("_CT_BASH_RECORDER_SCRATCH_DIR"),
    version_script: r#"printf '%s' "${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}.${BASH_VERSINFO[2]}""#,
};

pub const ZSH: Shell = Shell {
    interpreter: "zsh",
    recorder: "zsh-recorder/recorder.zsh",
    launcher: "zsh-recorder/launcher.zsh",
    fixture_dir: "tests/fixtures/zsh",
    fixture_ext: "zsh",
    writer_env: "CODETRACER_ZSH_RECORDER_TRACE_WRITER",
    scratch_dir_env: None,
    version_script: r#"printf '%s' "$ZSH_VERSION""#,
};

pub fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap() // crates/
        .parent()
        .unwrap() // repo root
        .to_path_buf()
}

impl Shell {
    pub fn fixture(&self, stem: &str) -> PathBuf {
        repo_root()
            .join(self.fixture_dir)
            .join(format!("{stem}.{}", self.fixture_ext))
    }
}

/// The result of running a recorder directly, with FD 3 sent to a file.
pub struct RecorderRun {
    /// Holds the event file alive for the caller.
    pub dir: TempDir,
    pub events_file: PathBuf,
    pub events: Vec<String>,
    pub status: Option<i32>,
    /// What the script printed: the recorder leaves standard output to the
    /// script, so this is the script's own output.
    pub stdout: String,
    pub stderr: String,
}

/// Run `shell`'s recorder on `script` with FD 3 redirected to a file, the
/// way the launcher runs it, and return the event lines and exit status.
pub fn run_recorder(shell: &Shell, script: &Path) -> RecorderRun {
    run_recorder_with_env(shell, script, &[])
}

/// `run_recorder`, with `env` added to the inherited environment.
///
/// The recorder is given what the launcher gives it. That includes, for a
/// recorder that needs one (`Shell::scratch_dir_env`), a scratch directory
/// that the harness owns and removes, as the launcher does: the recorder
/// takes no directory of its own, because a script that `exec`s ends its shell before
/// any cleanup of its could run. The directory is inside `dir`, so it goes
/// when the `RecorderRun` is dropped. An entry of `env` for the same
/// variable replaces it.
pub fn run_recorder_with_env(shell: &Shell, script: &Path, env: &[(&str, &str)]) -> RecorderRun {
    let dir = TempDir::new().expect("failed to create temp dir");
    let events_file = dir.path().join("events.txt");
    let mut command = Command::new("sh");
    if let Some(var) = shell.scratch_dir_env {
        let scratch = dir.path().join("scratch");
        std::fs::create_dir(&scratch).expect("failed to create the scratch dir");
        command.env(var, &scratch);
    }
    // `sh -c` opens FD 3 on the event file and then execs the shell, so the
    // recorder sees the same descriptor layout the launcher gives it. The
    // recorder is run by its repository-relative path, from the repository
    // root: the launchers run it by an absolute path, so this covers the
    // other spelling the recorder must recognise as its own file.
    let output = command
        .current_dir(repo_root())
        .args([
            "-c",
            r#"exec "$0" "$1" "$2" 3>"$3""#,
            shell.interpreter,
            shell.recorder,
            script.to_str().unwrap(),
            events_file.to_str().unwrap(),
        ])
        .envs(env.iter().copied())
        .output()
        .expect("failed to run the recorder");
    // Lossily: a fixture may give a variable bytes that are not UTF-8
    // (`string_values`), and the recorder passes them through.
    let events = String::from_utf8_lossy(
        &std::fs::read(&events_file).expect("failed to read the event file"),
    )
    .lines()
    .map(str::to_string)
    .collect();
    RecorderRun {
        dir,
        events_file,
        events,
        status: output.status.code(),
        stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
    }
}

/// Assert the recorder's event stream for `script` ends with exactly one
/// `EXIT code=<code>` event and that the recorder exits with `code`.
pub fn assert_recorder_exit(shell: &Shell, stem: &str, code: i32) -> RecorderRun {
    let run = run_recorder(shell, &shell.fixture(stem));
    let exits: Vec<&String> = run
        .events
        .iter()
        .filter(|l| l.starts_with("EXIT "))
        .collect();
    assert_eq!(
        exits.len(),
        1,
        "{} {stem}: expected exactly one EXIT event, got {:?}; last events: {:?}",
        shell.interpreter,
        exits,
        run.events.iter().rev().take(3).collect::<Vec<_>>()
    );
    assert_eq!(
        run.events.last().map(String::as_str),
        Some(format!("EXIT code={code}").as_str()),
        "{} {stem}: the last event must be the EXIT event",
        shell.interpreter
    );
    // Writing the EXIT event must not record the recorder's own code: no
    // step in, and no call of, the recorder's functions.
    let recorder_file = Path::new(shell.recorder)
        .file_name()
        .unwrap()
        .to_str()
        .unwrap();
    let leaked: Vec<&String> = run
        .events
        .iter()
        .filter(|l| l.contains(recorder_file) || l.contains("name=_ct_"))
        .collect();
    assert!(
        leaked.is_empty(),
        "{} {stem}: events from the recorder itself: {leaked:?}",
        shell.interpreter
    );
    assert_eq!(
        run.status,
        Some(code),
        "{} {stem}: recorder exit status; stderr={}",
        shell.interpreter,
        run.stderr
    );
    run
}

/// Assert the last `STEP` of a run is at `line`: the line of the script's
/// `exit`. Running the exit handler must not add a step of its own (bash
/// runs the DEBUG trap for a trap action's commands, reporting the script's
/// file and a line number counted within the action string).
pub fn assert_last_step_line(shell: &Shell, stem: &str, run: &RecorderRun, line: u32) {
    let last_step = run
        .events
        .iter()
        .rev()
        .find(|l| l.starts_with("STEP "))
        .expect("no STEP event");
    assert!(
        last_step.ends_with(&format!(" line={line}")),
        "{} {stem}: the last step should be the exit at line {line}, got {last_step}",
        shell.interpreter
    );
}

/// Feed a recorded event file to the `ct-shell-trace-writer` built for this
/// test run and return the output directory and the writer's stderr.
pub fn write_trace(events_file: &Path, program: &Path) -> (TempDir, String) {
    let out = TempDir::new().expect("failed to create temp dir");
    let input = std::fs::File::open(events_file).expect("failed to open the event file");
    let output: Output = Command::new(built_writer())
        .args([
            "--out-dir",
            out.path().to_str().unwrap(),
            "--program",
            program.to_str().unwrap(),
        ])
        .stdin(input)
        .output()
        .expect("failed to run ct-shell-trace-writer");
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    assert!(output.status.success(), "writer failed: {stderr}");
    (out, stderr)
}

/// The `ct-shell-trace-writer` cargo built for this test run, from the
/// sources under test.
pub fn built_writer() -> &'static Path {
    Path::new(env!("CARGO_BIN_EXE_ct-shell-trace-writer"))
}

/// A command that runs `shell`'s launcher with the writer cargo built for
/// this test run, and names that writer on the test's output.
///
/// The launcher is told the writer through `shell.writer_env` rather than
/// left to find one. Its lookup prefers a writer on `PATH`, then a release
/// build to a debug one, so a test that only rebuilt the debug profile
/// would otherwise record with whatever release binary an earlier
/// `just build` left in the tree, however old, without saying so.
/// Every test that records through a launcher starts it here.
pub fn launcher_command(shell: &Shell) -> Command {
    let writer = built_writer();
    eprintln!(
        "{} launcher records with the ct-shell-trace-writer at {}",
        shell.interpreter,
        writer.display()
    );
    let mut command = Command::new(shell.interpreter);
    command
        .arg(launcher_root().join(shell.launcher))
        .env(shell.writer_env, writer);
    command
}

/// The environment variable that names another directory to take the
/// launcher scripts from, in place of this checkout.
///
/// Only `leftover_writer_test.rs` sets it, in the child test it starts: it
/// copies the launchers into a scratch tree whose `target/release` holds a
/// stand-in writer, so that it can show the recording tests are not fooled
/// by one, without putting a stand-in in this checkout's own `target/`.
pub const LAUNCHER_ROOT_ENV: &str = "CT_TEST_LAUNCHER_ROOT";

/// The directory holding `bash-recorder/` and `zsh-recorder/`: this
/// checkout, unless `LAUNCHER_ROOT_ENV` names another.
fn launcher_root() -> PathBuf {
    match std::env::var_os(LAUNCHER_ROOT_ENV) {
        Some(root) if !root.is_empty() => PathBuf::from(root),
        _ => repo_root(),
    }
}

/// Run the launcher on `script` and return its output directory and output.
pub fn run_launcher(shell: &Shell, script: &Path) -> (TempDir, Output) {
    run_launcher_with_env(shell, script, &[])
}

/// Run the launcher on `script` with `env` added to the inherited
/// environment, and return its output directory and output. The launcher
/// records with the writer built for this test run (`launcher_command`).
pub fn run_launcher_with_env(
    shell: &Shell,
    script: &Path,
    env: &[(&str, &str)],
) -> (TempDir, Output) {
    let out = TempDir::new().expect("failed to create temp dir");
    let output = launcher_command(shell)
        .args([
            "--out-dir",
            out.path().to_str().unwrap(),
            script.to_str().unwrap(),
        ])
        .envs(env.iter().copied())
        .output()
        .expect("failed to run the launcher");
    (out, output)
}

/// The container of a launcher's output directory, `trace.ct`, opened
/// through the Nim reader.
fn open_trace(out_dir: &Path) -> NimTraceReaderHandle {
    let ct = out_dir.join(TRACE_CONTAINER);
    NimTraceReaderHandle::open(ct.to_str().expect("the trace path must be UTF-8"))
        .unwrap_or_else(|e| panic!("failed to open {}: {e}", ct.display()))
}

/// The variables recorded at the last step of the trace, as (name, decoded
/// value), in the order the trace holds them. The recorders emit the full
/// variable state after every step, so the last step carries every variable
/// the script created that is still set at its end.
pub fn last_step_vars(out_dir: &Path) -> Vec<(String, ValueRecord)> {
    let reader = open_trace(out_dir);
    let steps = reader.step_count();
    assert!(steps > 0, "the trace has no steps");
    let last = steps - 1;
    (0..reader.step_value_count(last))
        .map(|idx| {
            let (varname_id, _type_id, cbor) = reader.step_value(last, idx).expect("step_value");
            let name = reader.varname(varname_id).expect("varname");
            (name, decode_cbor_value_record(&cbor))
        })
        .collect()
}

/// The value of the variable `name` among `vars`, if it was recorded.
pub fn var<'a>(vars: &'a [(String, ValueRecord)], name: &str) -> Option<&'a ValueRecord> {
    vars.iter().find(|(n, _)| n == name).map(|(_, v)| v)
}

/// The recorded variable names, sorted, for set comparisons and messages.
pub fn var_names(vars: &[(String, ValueRecord)]) -> Vec<String> {
    let mut names: Vec<String> = vars.iter().map(|(n, _)| n.clone()).collect();
    names.sort();
    names
}

/// Assert `value` is `String <expected>`, with the text compared exactly.
pub fn assert_string(value: Option<&ValueRecord>, expected: &str, what: &str) {
    match value {
        Some(ValueRecord::String { text, .. }) if text == expected => {}
        other => panic!("{what}: expected String {expected:?}, got {other:?}"),
    }
}

// ============================================================================
// String values
// ============================================================================
//
// The recorders used to take a value from the text `declare -p` (Bash) or
// `typeset -p` (Zsh) prints and strip one pair of outer quotes, so the
// trace held the shell's quoting (`say \"hi\"`, `cost \$5`, `C:\\dir`,
// `$'line1\nline2'`) instead of the value. The recorded string must be the
// variable's value, byte for byte, and the same in both shells, so that the
// two shells produce interchangeable traces.

/// The string variables of the `string_values` fixtures, with their values.
/// The first five are the original failing cases; the others are further
/// characters the shells quote, a value whose second line looks like a
/// declaration, and
/// two bytes that are not UTF-8, which a trace String holds as U+FFFD each
/// (`read_event_line` in wire_protocol.rs).
pub const STRING_VALUES: &[(&str, &str)] = &[
    ("quoted", "say \"hi\""),
    ("dollar", "cost $5"),
    ("back", "C:\\dir"),
    ("tick", "a`b"),
    ("multi", "line1\nline2"),
    ("bait", "x\ndeclare -- phantom=\"injected\""),
    ("cr", "a\rb"),
    ("apos", "it's"),
    ("empty", ""),
    ("trail", "end\\"),
    ("high", "\u{FFFD}\u{FFFD}"),
];

/// Record `shell`'s `string_values` fixture with the writer this test run
/// built, and return the variables of its last step, after checking that
/// the script itself saw the values.
pub fn record_string_values(shell: &Shell) -> Vec<(String, ValueRecord)> {
    let (out, output) = run_launcher(shell, &shell.fixture("string_values"));
    assert!(
        output.status.success(),
        "{} string_values: the launcher failed: {}",
        shell.interpreter,
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        "say \"hi\"|cost $5|C:\\dir|a`b|11\n",
        "{} string_values: the script's own output",
        shell.interpreter
    );
    last_step_vars(out.path())
}

/// Assert that every variable of the `string_values` fixture is recorded as
/// a String whose text is exactly its value, and that no other variable is
/// recorded: in particular no `phantom` made from the second line of a
/// value. The array `lines` is recorded as its declaration text (see
/// `value_record_for_flag` in trace_bridge.rs), which must be complete: it
/// holds the text after its element's newline.
pub fn check_string_values_are_recorded_exactly(shell: &Shell) {
    let vars = record_string_values(shell);
    // Every mismatch is reported, not only the first.
    let mut wrong: Vec<String> = STRING_VALUES
        .iter()
        .filter_map(|(name, value)| match var(&vars, name) {
            Some(ValueRecord::String { text, .. }) if text == value => None,
            other => Some(format!("{name}: expected String {value:?}, got {other:?}")),
        })
        .collect();
    let mut expected: Vec<String> = STRING_VALUES
        .iter()
        .map(|(name, _)| name.to_string())
        .chain(std::iter::once("lines".to_string()))
        .collect();
    expected.sort();
    if var_names(&vars) != expected {
        wrong.push(format!(
            "recorded variables: expected {expected:?}, got {:?}",
            var_names(&vars)
        ));
    }
    match var(&vars, "lines") {
        Some(ValueRecord::String { text, .. }) if text.contains("phantom=") => {}
        other => wrong.push(format!(
            "lines: expected its whole declaration text, with the element's \
             second line, got {other:?}"
        )),
    }
    assert!(
        wrong.is_empty(),
        "{} string_values, at the last step:\n{}",
        shell.interpreter,
        wrong.join("\n")
    );
}

// ============================================================================
// Unicode spaces
// ============================================================================
//
// The wire protocol's whitespace is the space, the tab, the newline and the
// carriage return. The recorders quote a value on the shell's `[[:space:]]`,
// so a value holding a character that Unicode counts as whitespace and that
// class does not (any non-ASCII one in the C locale; U+00A0, U+2007, U+202F
// and U+0085 in glibc's UTF-8 locales) reaches the writer bare, and the
// writer must read it whole (`is_wire_whitespace` in wire_protocol.rs).

/// The variables of the `unicode_spaces` fixtures, with their values.
pub const UNICODE_SPACE_VALUES: &[(&str, &str)] = &[
    ("nbsp", "a\u{00A0}b"),
    ("figure", "1\u{2007}234"),
    ("narrow", "1\u{202F}234"),
    ("nel", "a\u{0085}b"),
    ("ideographic", "a\u{3000}b"),
    ("edges", "\u{00A0}a\u{00A0}"),
    ("only", "\u{00A0}"),
];

/// The locales the `unicode_spaces` fixtures are recorded in, each with the
/// length the script prints for `a<U+00A0>b`: 4 bytes in the C locale, where
/// the recorder matches `[[:space:]]` byte by byte, and 3 characters in a
/// glibc UTF-8 locale (Linux only), where it matches character by character.
fn unicode_space_locales() -> Vec<(&'static str, usize)> {
    let mut locales = vec![("C", 4)];
    if cfg!(target_os = "linux") {
        locales.push(("C.UTF-8", 3));
    }
    locales
}

/// Record `shell`'s `unicode_spaces` fixture in each locale, and assert
/// that the writer dropped no line and that the trace holds every value
/// exactly, the argument of the call included.
pub fn check_unicode_spaces_are_recorded(shell: &Shell) {
    for (locale, length) in unicode_space_locales() {
        let what = format!("{} unicode_spaces, LC_ALL={locale}", shell.interpreter);
        let (out, output) = run_launcher_with_env(
            shell,
            &shell.fixture("unicode_spaces"),
            &[("LC_ALL", locale)],
        );
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            output.status.success(),
            "{what}: the launcher failed: {stderr}"
        );
        assert!(
            !stderr.contains("parse error"),
            "{what}: the writer dropped a line:\n{stderr}"
        );
        assert_eq!(
            String::from_utf8_lossy(&output.stdout),
            format!("a\u{00A0}b {length}\n"),
            "{what}: the script's own output, with the length that shows its locale"
        );

        let vars = last_step_vars(out.path());
        for (name, value) in UNICODE_SPACE_VALUES {
            assert_string(var(&vars, name), value, &format!("{what}: {name}"));
        }
        let arguments = call_argument_values(out.path());
        assert!(
            arguments
                .iter()
                .any(|v| matches!(v, ValueRecord::String { text, .. } if text == "a\u{00A0}b")),
            "{what}: the call to `shout` must carry its argument, got {arguments:?}"
        );
    }
}

/// The argument values of every call in the trace in `out_dir`, decoded,
/// in call-key order.
pub fn call_argument_values(out_dir: &Path) -> Vec<ValueRecord> {
    let reader = open_trace(out_dir);
    (0..reader.call_count())
        .flat_map(|key| {
            let json: serde_json::Value =
                serde_json::from_str(&reader.call_json(key).expect("call_json"))
                    .expect("call JSON");
            json["args"].as_array().cloned().unwrap_or_default()
        })
        .map(|arg| {
            let bytes: Vec<u8> = arg["value"]
                .as_array()
                .expect("an argument's value is a byte array")
                .iter()
                .map(|b| b.as_u64().expect("byte") as u8)
                .collect();
            decode_cbor_value_record(&bytes)
        })
        .collect()
}

/// Every call in the trace, in call-key order, as (function name, decoded
/// return value). A frame that finalisation closed because no `RETURN` or
/// `EXIT` event reached it decodes to a non-`Int` value (`Void`).
pub fn call_returns(out_dir: &Path) -> Vec<(String, ValueRecord)> {
    let reader = open_trace(out_dir);
    (0..reader.call_count())
        .map(|key| {
            let (function_id, ..) = reader.call_fields(key).expect("call_fields");
            let name = reader.function(function_id).expect("function name");
            let json: serde_json::Value =
                serde_json::from_str(&reader.call_json(key).expect("call_json"))
                    .expect("call JSON");
            let bytes: Vec<u8> = json["return_value"]
                .as_array()
                .expect("return_value bytes")
                .iter()
                .map(|b| b.as_u64().expect("byte") as u8)
                .collect();
            (name, decode_cbor_value_record(&bytes))
        })
        .collect()
}

/// The decoded return value of the single call to `function` in the trace.
pub fn return_of(calls: &[(String, ValueRecord)], function: &str) -> ValueRecord {
    let matching: Vec<&ValueRecord> = calls
        .iter()
        .filter(|(n, _)| n == function)
        .map(|(_, v)| v)
        .collect();
    assert_eq!(
        matching.len(),
        1,
        "expected one call to {function}, calls: {calls:?}"
    );
    matching[0].clone()
}

/// Assert `value` is `Int <expected>`.
pub fn assert_int(value: &ValueRecord, expected: i64, what: &str) {
    match value {
        ValueRecord::Int { i, .. } if *i == expected => {}
        other => panic!("{what}: expected Int {expected}, got {other:?}"),
    }
}

/// The full set of exit-code claims for one shell: the recorder must emit
/// its `EXIT` event, with the right status, however the script ends,
/// including when the script calls `exit`. Each assertion maps to one claim.
pub fn check_exit_codes(shell: &Shell) {
    // A script that runs off its end still gets its EXIT event (regression
    // guard for the pre-existing path).
    assert_recorder_exit(shell, "simple", 0);

    // (a) `exit 0` / `exit 3` / `exit` inside a function: the event stream
    // ends with exactly one `EXIT code=<n>`.
    let zero = assert_recorder_exit(shell, "exit_zero", 0);
    assert_last_step_line(shell, "exit_zero", &zero, 4);
    let three = assert_recorder_exit(shell, "exit_three", 3);
    assert_last_step_line(shell, "exit_three", &three, 4);
    let in_fn = assert_recorder_exit(shell, "exit_in_function", 4);
    assert_last_step_line(shell, "exit_in_function", &in_fn, 5);

    // `exit 300` ends the process with status 44 (the low eight bits). zsh
    // keeps 300 in `$?`, so the recorded code must be reduced the same way
    // to match the status the parent sees.
    assert_recorder_exit(shell, "exit_out_of_range", 44);

    // `exit` in a subshell or a command substitution is not the script's
    // exit, and must not produce an EXIT event of its own.
    assert_recorder_exit(shell, "subshell_exits", 0);

    // (b) Through the launcher, the exit-0 script is recorded without the
    // missing-EXIT warning, and `<script>` returns Int 0.
    let (out0, output0) = run_launcher(shell, &shell.fixture("exit_zero"));
    let stderr0 = String::from_utf8_lossy(&output0.stderr);
    assert!(
        output0.status.success(),
        "launcher failed on exit_zero: {stderr0}"
    );
    assert!(
        !stderr0.contains(MISSING_EXIT_WARNING),
        "launcher stderr on exit_zero: {stderr0}"
    );
    let calls0 = call_returns(out0.path());
    assert_int(&return_of(&calls0, "<script>"), 0, "<script> of exit_zero");

    // (c) Non-zero exits. The recorder's event file is fed to the writer
    // directly, exactly as the launcher would, so these claims hold for the
    // writer on its own; the launcher's handling of a non-zero exit is
    // covered by `check_nonzero_exit_keeps_trace`.
    let (out3, stderr3) = write_trace(&three.events_file, &shell.fixture("exit_three"));
    assert!(
        !stderr3.contains(MISSING_EXIT_WARNING),
        "writer stderr on exit_three: {stderr3}"
    );
    let calls3 = call_returns(out3.path());
    assert_int(&return_of(&calls3, "<script>"), 3, "<script> of exit_three");

    // `exit 4` inside `die`: the `die` frame is closed with the exit status,
    // and `<script>` still returns the exit code rather than being left for
    // finalisation to close without a value.
    let (out4, stderr4) = write_trace(&in_fn.events_file, &shell.fixture("exit_in_function"));
    assert!(
        !stderr4.contains(MISSING_EXIT_WARNING),
        "writer stderr on exit_in_function: {stderr4}"
    );
    let calls4 = call_returns(out4.path());
    assert_int(&return_of(&calls4, "die"), 4, "die of exit_in_function");
    assert_int(
        &return_of(&calls4, "<script>"),
        4,
        "<script> of exit_in_function",
    );
}

/// Record the fixture `stem` through the launcher and assert the complete
/// recording a launcher promises, whatever status the script ends with:
///
/// - the launcher exits with exactly the script's status `status`, which
///   it passes through unchanged;
/// - the output directory holds the trace bundle (`trace.ct`, `files/` and
///   no entry but the shell recorder's sidecars), `symbols.json` among
///   them, and the script's copy under `files/`;
/// - the writer saw the `EXIT` event (no missing-EXIT warning), and the
///   `<script>` frame returns `Int <status>`;
/// - the container names the fixture as its program, and its last step is
///   at `exit_line` of the fixture: the line of the command that ended it.
pub fn assert_launcher_records(shell: &Shell, stem: &str, status: i32, exit_line: u64) {
    let fixture = shell.fixture(stem);
    let file_name = fixture.file_name().unwrap().to_str().unwrap().to_string();
    let (out, output) = run_launcher(shell, &fixture);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(
        output.status.code(),
        Some(status),
        "{} launcher must pass the script's exit status through for {file_name}: stderr={stderr}",
        shell.interpreter
    );
    let present: Vec<String> = std::fs::read_dir(out.path())
        .expect("failed to read the output dir")
        .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().into_owned()))
        .collect();
    assert!(
        !present.is_empty(),
        "a script exiting with status {status} must still produce a trace, but the output directory is empty ({file_name}); stderr={stderr}"
    );
    assert!(
        !stderr.contains(MISSING_EXIT_WARNING),
        "{} {file_name}: writer warned of a missing EXIT event: {stderr}",
        shell.interpreter
    );

    assert_bundle_matches_convention(out.path(), SHELL_RECORDER_SIDECARS);
    assert!(
        out.path().join("symbols.json").is_file(),
        "{} {file_name}: symbols.json missing from the output dir; present: {present:?}",
        shell.interpreter
    );
    // The writer copies each recorded source below `files/`, where the
    // readers look it up (`files_copy_path`; `copy_source_files` in
    // `src/trace_bridge.rs`).
    let copied = files_copy_path(out.path(), &fixture);
    assert!(
        copied.is_file(),
        "{} {file_name}: the script was not copied to {}; present: {present:?}",
        shell.interpreter,
        copied.display()
    );

    let reader = open_trace(out.path());
    let program = reader.program();
    assert!(
        program.contains(&file_name),
        "{} {file_name}: program should reference the fixture, got {program}",
        shell.interpreter
    );
    let steps = reader.step_count();
    assert!(
        steps > 0,
        "{} {file_name}: the trace has no steps",
        shell.interpreter
    );
    let (path_id, line) = reader.step_location(steps - 1).expect("step_location");
    let step_path = reader.path(path_id).expect("path of the last step");
    assert!(
        step_path.ends_with(&file_name) && line == exit_line,
        "{} {file_name}: the last step should be at line {exit_line} of the fixture, got {step_path}:{line}",
        shell.interpreter
    );
    drop(reader);

    let calls = call_returns(out.path());
    assert_int(
        &return_of(&calls, "<script>"),
        i64::from(status),
        &format!("<script> of {file_name}"),
    );
}

/// Recording a script that ends with a non-zero status must still write the
/// trace, and the launcher must still return the script's status: the
/// launcher preserves the recorded script's exit status, and the trace is
/// finalized however the script exits.
///
/// The control records `simple`, which ends with status 0 at line 5, through
/// the same assertions, so a failure of the non-zero case cannot come from
/// a launcher or writer that records nothing at all.
pub fn check_nonzero_exit_keeps_trace(shell: &Shell, stem: &str, status: i32, exit_line: u64) {
    assert_ne!(status, 0, "{stem}: this check is for non-zero statuses");
    assert_launcher_records(shell, "simple", 0, 5);
    assert_launcher_records(shell, stem, status, exit_line);
}

// ============================================================================
// Function return recording
// ============================================================================
//
// Every call must be closed, including a function called in a command
// substitution: a function that returns produces a `Return` carrying its
// exit status as an `Int`, and `$(...)` and `( ... )` are traced like the
// rest of the script. The claims are the same for both shells, so they live
// here once and each shell's test file calls them.

/// One recorded call: function name, call depth, and the integer return
/// value (`None` when the frame was closed without an `Int`, which is what
/// finalisation does to a frame no `RETURN` or `EXIT` event reached).
#[derive(Debug, Clone)]
pub struct RecordedCall {
    pub name: String,
    pub depth: u64,
    pub status: Option<i64>,
}

/// Every call in the trace in `out_dir`, in call-key order.
pub fn recorded_calls(out_dir: &Path) -> Vec<RecordedCall> {
    let reader = open_trace(out_dir);
    (0..reader.call_count())
        .map(|key| {
            let json: serde_json::Value =
                serde_json::from_str(&reader.call_json(key).expect("call_json"))
                    .expect("call JSON");
            let bytes: Vec<u8> = json["return_value"]
                .as_array()
                .map(|a| a.iter().map(|b| b.as_u64().expect("byte") as u8).collect())
                .unwrap_or_default();
            let status = if bytes.is_empty() {
                None
            } else {
                match decode_cbor_value_record(&bytes) {
                    ValueRecord::Int { i, .. } => Some(i),
                    _ => None,
                }
            };
            RecordedCall {
                name: reader
                    .function(json["function_id"].as_u64().expect("function_id"))
                    .expect("function name"),
                depth: json["depth"].as_u64().expect("depth"),
                status,
            }
        })
        .collect()
}

/// The calls of `function` among `calls`, in call-key order.
pub fn calls_of<'a>(calls: &'a [RecordedCall], function: &str) -> Vec<&'a RecordedCall> {
    calls.iter().filter(|c| c.name == function).collect()
}

/// Every step of the trace as (line, depth of the call that owns it).
pub fn step_lines_and_depths(out_dir: &Path) -> Vec<(u64, u64)> {
    let reader = open_trace(out_dir);
    (0..reader.step_count())
        .map(|n| {
            let (_path, line) = reader.step_location(n).expect("step_location");
            let call: serde_json::Value =
                serde_json::from_str(&reader.call_for_step_json(n).expect("call_for_step_json"))
                    .expect("call JSON");
            (line, call["depth"].as_u64().expect("depth"))
        })
        .collect()
}

/// Depth of the call that owns the last recorded step.
pub fn last_step_depth(out_dir: &Path) -> u64 {
    step_lines_and_depths(out_dir)
        .last()
        .expect("the trace has no steps")
        .1
}

/// Record `stem` through the launcher, assert it succeeded and that its
/// output contains `expect_stdout`, and return the output directory.
pub fn record_ok(shell: &Shell, stem: &str, expect_stdout: &str) -> TempDir {
    let (out, output) = run_launcher(shell, &shell.fixture(stem));
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "{} {stem}: launcher failed: stderr={stderr}",
        shell.interpreter
    );
    assert!(
        stdout.contains(expect_stdout),
        "{} {stem}: stdout should contain {expect_stdout:?}, got {stdout:?}",
        shell.interpreter
    );
    assert!(
        !stderr.contains(MISSING_EXIT_WARNING),
        "{} {stem}: writer warned of a missing EXIT event: {stderr}",
        shell.interpreter
    );
    out
}

/// Assert the recorder's raw event stream for `stem` has exactly one
/// `RETURN` for every `CALL`, and that no `RETURN` closes more than was
/// opened at any point (each prefix has at least as many CALLs). Returns
/// the run for further checks.
pub fn assert_stream_balanced(shell: &Shell, stem: &str) -> RecorderRun {
    let run = run_recorder(shell, &shell.fixture(stem));
    let mut open: i64 = 0;
    for (n, line) in run.events.iter().enumerate() {
        if line.starts_with("CALL ") {
            open += 1;
        } else if line.starts_with("RETURN ") {
            open -= 1;
            assert!(
                open >= 0,
                "{} {stem}: event {n} ({line}) returns from no open call; stream:\n{}",
                shell.interpreter,
                run.events.join("\n")
            );
        }
    }
    assert_eq!(
        open,
        0,
        "{} {stem}: every function CALL needs exactly one RETURN; stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
    run
}

/// Assert every call of `function` sits at `depth` and returns `Int` with
/// the statuses `statuses`, in order.
pub fn assert_calls(calls: &[RecordedCall], function: &str, depth: u64, statuses: &[i64]) {
    let found = calls_of(calls, function);
    assert_eq!(
        found.len(),
        statuses.len(),
        "expected {} calls of {function}; calls: {calls:?}",
        statuses.len()
    );
    for (n, (call, status)) in found.iter().zip(statuses).enumerate() {
        assert_eq!(
            call.depth,
            depth,
            "call {} of {function} should be at depth {depth} (a lower frame left open nests it deeper); calls: {calls:?}",
            n + 1
        );
        assert_eq!(
            call.status,
            Some(*status),
            "call {} of {function} should return Int {status}; calls: {calls:?}",
            n + 1
        );
    }
}

/// The original reproduction: `functions.sh` / `functions.zsh` style
/// script calling a function in `$(...)` three times in a loop.
pub fn check_function_in_command_substitution_is_closed(shell: &Shell) {
    assert_stream_balanced(shell, "cmdsubst_loop");
    let out = record_ok(shell, "cmdsubst_loop", "last: 6");
    let calls = recorded_calls(out.path());
    assert_calls(&calls, "double", 2, &[0, 0, 0]);
    assert_eq!(
        last_step_depth(out.path()),
        1,
        "the top-level `echo \"last: $r\"` must be recorded at script depth 1, not inside a leaked double frame"
    );
    assert_int(
        &return_of(&call_returns(out.path()), "<script>"),
        0,
        "<script> should return the script's exit code",
    );
}

/// A function used as a condition records its own status, not the status
/// of the finished `if` statement.
pub fn check_function_used_as_condition_records_its_status(shell: &Shell) {
    assert_stream_balanced(shell, "condition_status");
    let out = record_ok(shell, "condition_status", "ok");
    let calls = recorded_calls(out.path());
    // `check no` returns 1 and is read only by `if`; `check yes` returns 0.
    assert_calls(&calls, "check", 2, &[1, 0]);
}

/// Control: the same functions called directly, status read by the next
/// command. This shape was recorded correctly before the fix too.
pub fn check_directly_called_function_return_is_recorded(shell: &Shell) {
    assert_stream_balanced(shell, "direct_calls");
    let out = record_ok(shell, "direct_calls", "last: 7");
    let calls = recorded_calls(out.path());
    assert_calls(&calls, "double", 2, &[0, 0, 0]);
    assert_calls(&calls, "seven", 2, &[7]);
    assert_eq!(last_step_depth(out.path()), 1);
}

/// `return $rc` and `return "$((x + 1))"`: the status is the value of the
/// argument, whether the call is in `$(...)` or used as a condition, and
/// statuses above 23 (CBOR's one-byte integers) are read correctly.
pub fn check_explicit_return_values(shell: &Shell) {
    assert_stream_balanced(shell, "return_values");
    let out = record_ok(shell, "return_values", "done");
    let calls = recorded_calls(out.path());
    assert_calls(&calls, "rc_of", 2, &[42, 3]);
    assert_calls(&calls, "plus_one", 2, &[200, 7]);
    assert_eq!(last_step_depth(out.path()), 1);
}

/// `outer() { local x=9; inner "$1"; }` with `inner` doing `return $x` on
/// its own local `x`: `outer` returns `inner`'s status, not the value of
/// its own `x`, directly, in `$(...)` and as a condition.
pub fn check_nested_returns(shell: &Shell) {
    assert_stream_balanced(shell, "nested_returns");
    let out = record_ok(shell, "nested_returns", "end");
    let calls = recorded_calls(out.path());
    assert_calls(&calls, "inner", 3, &[5, 6, 7, 8]);
    assert_calls(&calls, "outer", 2, &[5, 6, 7]);
    assert_calls(&calls, "outer1", 2, &[8]);
    assert_eq!(last_step_depth(out.path()), 1);
}

/// Recursion through `$(...)`: every level is closed, so each call sits one
/// level below its caller.
pub fn check_recursion_in_command_substitution(shell: &Shell) {
    assert_stream_balanced(shell, "recursion_cmdsubst");
    let out = record_ok(shell, "recursion_cmdsubst", "fact: 24");
    let calls = recorded_calls(out.path());
    let facts = calls_of(&calls, "fact");
    let depths: Vec<u64> = facts.iter().map(|c| c.depth).collect();
    assert_eq!(depths, vec![2, 3, 4, 5], "calls: {calls:?}");
    for c in &facts {
        assert_eq!(c.status, Some(0), "calls: {calls:?}");
    }
    assert_eq!(last_step_depth(out.path()), 1);
}

/// `exit` inside a function in `$(...)` ends only the subshell: the frames
/// the subshell opened are closed with the exit status, the parent goes on
/// at script depth, and the script's own exit is unaffected. The same for a
/// subshell that `set -e` ends inside a function.
pub fn check_exit_in_command_substitution(shell: &Shell) {
    let run = assert_stream_balanced(shell, "exit_in_cmdsubst");
    let exits: Vec<&String> = run
        .events
        .iter()
        .filter(|l| l.starts_with("EXIT "))
        .collect();
    assert_eq!(
        exits,
        vec!["EXIT code=0"],
        "stream:\n{}",
        run.events.join("\n")
    );
    let out = record_ok(shell, "exit_in_cmdsubst", "after: bailing bailing");
    let calls = recorded_calls(out.path());
    let bails = calls_of(&calls, "bail");
    assert_eq!(bails.len(), 2, "calls: {calls:?}");
    assert_eq!(
        (bails[0].depth, bails[0].status),
        (2, Some(3)),
        "calls: {calls:?}"
    );
    assert_eq!(
        (bails[1].depth, bails[1].status),
        (3, Some(3)),
        "calls: {calls:?}"
    );
    assert_calls(&calls, "wrap", 2, &[3]);
    assert_calls(&calls, "fails", 2, &[1]);
    // `quick() { builtin exit 5; }`: the `exit` is the first command the
    // function runs, so it is seen together with the CALL.
    assert_calls(&calls, "quick", 2, &[5]);
    assert_eq!(last_step_depth(out.path()), 1);
    assert_int(
        &return_of(&call_returns(out.path()), "<script>"),
        0,
        "<script> of exit_in_cmdsubst",
    );
}

/// `exit` inside a function in the recorder's own shell writes no `RETURN`
/// for that function: the `EXIT` event closes it, with the script's exit
/// status. Both after another command of the function and as its first
/// command.
pub fn check_main_shell_exit_in_function_writes_no_return(shell: &Shell) {
    for stem in ["exit_in_function", "exit_first_in_function"] {
        assert_main_shell_exit_writes_no_return(shell, stem);
    }
}

fn assert_main_shell_exit_writes_no_return(shell: &Shell, stem: &str) {
    let run = run_recorder(shell, &shell.fixture(stem));
    assert!(
        run.events.iter().any(|l| l == "CALL name=die"),
        "stream:\n{}",
        run.events.join("\n")
    );
    let returns: Vec<&String> = run
        .events
        .iter()
        .filter(|l| l.starts_with("RETURN "))
        .collect();
    assert!(
        returns.is_empty(),
        "{} {stem}: `exit` in the main shell must leave `die` to the EXIT event; stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
    assert_eq!(
        run.events.last().map(String::as_str),
        Some("EXIT code=4"),
        "{} {stem}",
        shell.interpreter
    );
}

/// Sourced files: a sourced file with commands that ends with `return 5`,
/// and a file holding only a function definition, sourced from inside a
/// function. Every opened frame is closed exactly once, the enclosing
/// function at its real end: its last step is still inside it.
pub fn check_sourced_file_returns(shell: &Shell, main_end_line: u64) {
    assert_stream_balanced(shell, "source_returns");
    let out = record_ok(shell, "source_returns", "top end");
    let calls = recorded_calls(out.path());
    assert!(
        calls
            .iter()
            .all(|c| c.status.is_some() || c.name == "<toplevel>"),
        "every frame must be closed with an Int; calls: {calls:?}"
    );
    // The sourced file's own frame: bash names it `source`, zsh by its path.
    let lib = format!("source_returns_lib.{}", shell.fixture_ext);
    let lib_frames: Vec<&RecordedCall> = calls
        .iter()
        .filter(|c| c.depth == 2 && (c.name == "source" || c.name.ends_with(&lib)))
        .collect();
    assert_eq!(lib_frames.len(), 1, "calls: {calls:?}");
    assert_eq!(
        lib_frames[0].status,
        Some(5),
        "the sourced file ends with `return 5`; calls: {calls:?}"
    );
    assert_calls(&calls, "helper", 3, &[0]);
    assert_calls(&calls, "main", 2, &[0]);
    assert_calls(&calls, "libf", 3, &[0]);
    let steps = step_lines_and_depths(out.path());
    // The fixtures are the script plus two libraries, so a line number alone
    // is ambiguous; the `echo "main end"` line is one only the script has.
    let main_end: Vec<&(u64, u64)> = steps.iter().filter(|(l, _)| *l == main_end_line).collect();
    assert!(
        !main_end.is_empty() && main_end.iter().all(|(_, d)| *d == 2),
        "`echo \"main end\"` (line {main_end_line}) must be recorded inside main (depth 2); steps: {steps:?}"
    );
    assert_eq!(last_step_depth(out.path()), 1, "steps: {steps:?}");
}

/// `g && h`: both functions of an AND list are recorded and closed (zsh
/// runs one `DEBUG` trap for the whole list, so no trap follows `g`).
pub fn check_and_list_calls(shell: &Shell) {
    assert_stream_balanced(shell, "and_list");
    let out = record_ok(shell, "and_list", "end");
    let calls = recorded_calls(out.path());
    assert_calls(&calls, "g", 2, &[0]);
    assert_calls(&calls, "h", 2, &[0]);
    assert_eq!(last_step_depth(out.path()), 1);
}

// ============================================================================
// Traps set by the recorded script
// ============================================================================
//
// A script may set its own `DEBUG`, `RETURN`/`EXIT`, or `ERR`/`ZERR` traps,
// which would replace the recorder's. The recorder must chain them so that
// the script behaves as it does without the recorder and the recorder still
// captures its events.
//
// Two claims per fixture: the recorder keeps capturing (the events the
// recorder's own traps produce are all there), and the script behaves as it
// does without the recorder (its standard output is the same). The
// behaviour without the recorder is measured, not written down: each
// fixture is also run natively, in the environment the recorder gives a
// script (see `native_stdout`), and the two outputs are compared.

/// The text the recorders print to standard error, and record as an
/// `Error` event, when a trap of theirs was replaced behind their back.
pub const REPLACED_TRAP_WARNING: &str = "replaced the recorder's";

/// Run the fixture `stem` without the recorder, sourced as the recorder
/// sources it, and return its standard output.
///
/// The script runs with the shell's options as it would on its own: none of
/// the options the recorders set for themselves is set for it. The bash
/// recorder runs with `functrace`, `errtrace` and `extdebug` on
/// (`recorder.sh`), which change where Bash runs a `DEBUG`, `RETURN` or
/// `ERR` trap (they are inherited by functions and subshells), and it keeps
/// the script's `ERR` action where Bash runs it under the script's own
/// `errtrace`: so the baseline must not turn them on, or it would hide a
/// script whose `ERR` action runs where it does not without the recorder. A
/// fixture that needs one of them for what it shows turns it on itself.
/// The zsh recorder only sets `DEBUG_BEFORE_CMD`, which is on by default.
/// See: https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html (-E, -T)
///      https://www.gnu.org/software/bash/manual/html_node/The-Shopt-Builtin.html (extdebug)
pub fn native_stdout(shell: &Shell, stem: &str) -> String {
    String::from_utf8_lossy(&native_output(shell, stem).stdout).into_owned()
}

/// Run the fixture `stem` without the recorder, as `native_stdout` does,
/// and return its whole output, exit status included.
pub fn native_output(shell: &Shell, stem: &str) -> Output {
    let fixture = shell.fixture(stem);
    Command::new(shell.interpreter)
        .current_dir(repo_root())
        .args([
            "-c",
            r#"source "$1""#,
            shell.interpreter,
            fixture.to_str().unwrap(),
        ])
        .output()
        .expect("failed to run the fixture natively")
}

/// The native run `check_exit_action_sets_exit_code` compares with. Bash:
/// `native_output`. Zsh: the fixture run as a script file (`zsh <file>`),
/// as the recorder's own shell runs one. What a zsh script's exit shows
/// differs between that and `zsh -c 'source <file>'`: the `$?` the
/// zshexit hooks see (the status the EXIT trap was entered with, or, after
/// `-c`, the status an `exit` in the trap set) and the line and `$0` after
/// the script ran off its end.
pub fn native_exit_output(shell: &Shell, stem: &str) -> Output {
    if shell.interpreter != "zsh" {
        return native_output(shell, stem);
    }
    let fixture = shell.fixture(stem);
    Command::new(shell.interpreter)
        .current_dir(repo_root())
        .arg(fixture.to_str().unwrap())
        .output()
        .expect("failed to run the fixture natively")
}

/// The text of every `Error` IO event of the trace in `out_dir`, in order.
/// The reader gives an event as `{"kind": "Error", "data": [bytes...]}`,
/// the text as its UTF-8 bytes.
pub fn recorded_error_texts(out_dir: &Path) -> Vec<String> {
    let reader = open_trace(out_dir);
    (0..reader.event_count())
        .filter_map(|n| {
            let json: serde_json::Value =
                serde_json::from_str(&reader.event_json(n).expect("event_json"))
                    .expect("event JSON");
            (json["kind"] == "Error").then(|| {
                let bytes: Vec<u8> = json["data"]
                    .as_array()
                    .map(|a| a.iter().map(|b| b.as_u64().expect("byte") as u8).collect())
                    .unwrap_or_default();
                String::from_utf8_lossy(&bytes).into_owned()
            })
        })
        .collect()
}

/// The `ERROR` lines of a recorder run's raw event stream.
pub fn wire_errors(run: &RecorderRun) -> Vec<&String> {
    run.events
        .iter()
        .filter(|l| l.starts_with("ERROR "))
        .collect()
}

/// The line of every `STEP` of a recorder run's raw event stream, in order.
pub fn wire_step_lines(run: &RecorderRun) -> Vec<u64> {
    run.events
        .iter()
        .filter(|e| e.starts_with("STEP "))
        .map(|e| {
            e.rsplit_once(" line=")
                .and_then(|(_, line)| line.parse().ok())
                .expect("STEP line")
        })
        .collect()
}

/// For each `ERROR` line of a recorder run's raw event stream, the line of
/// the `STEP` before it: the command that failed.
pub fn error_step_lines(run: &RecorderRun) -> Vec<u64> {
    let mut last_step = 0;
    let mut lines = Vec::new();
    for event in &run.events {
        if event.starts_with("STEP ") {
            last_step = event
                .rsplit_once(" line=")
                .and_then(|(_, line)| line.parse().ok())
                .expect("STEP line");
        } else if event.starts_with("ERROR ") {
            lines.push(last_step);
        }
    }
    lines
}

/// Record `stem` through the launcher, assert that the script printed
/// exactly what it prints without the recorder (`native_stdout`) and that
/// the writer saw a complete stream, and return the output directory.
pub fn record_like_native(shell: &Shell, stem: &str) -> TempDir {
    let native = native_stdout(shell, stem);
    let (out, output) = run_launcher(shell, &shell.fixture(stem));
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "{} {stem}: launcher failed: stderr={stderr}",
        shell.interpreter
    );
    assert_eq!(
        stdout, native,
        "{} {stem}: the recorded script must print what it prints without the recorder; stderr={stderr}",
        shell.interpreter
    );
    for unexpected in [MISSING_EXIT_WARNING, REPLACED_TRAP_WARNING] {
        assert!(
            !stderr.contains(unexpected),
            "{} {stem}: unexpected warning {unexpected:?}: {stderr}",
            shell.interpreter
        );
    }
    out
}

/// The fixture `stem` run as its user runs it: as a script file
/// (`bash <file>`), from the repository root, with no option added.
/// `native_output` sources the file instead (`bash -c 'source <file>'`),
/// and the two differ for a script that has a `RETURN` action set as it
/// ends: the end of a sourced file is a return, where Bash runs the action
/// once more (`return_trap_set_in_function` prints one more `r`,
/// `return_trap_err_action` one more `top action`). The Bash recorder
/// sources the script too, but runs no action of the script's there, as a
/// script run as a file has no such return; the fixtures about the
/// `RETURN` action are compared with this run for that reason.
/// See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-trap (RETURN)
pub fn plain_output(shell: &Shell, stem: &str) -> Output {
    Command::new(shell.interpreter)
        .current_dir(repo_root())
        .arg(shell.fixture(stem))
        .output()
        .expect("failed to run the fixture as a plain script")
}

/// Record the fixture `stem` with the launcher and assert that the
/// recorded script prints the same on standard output and on standard
/// error (the path the script is named by normalised), and exits with the
/// same status, as the plain run (`plain_output`). Returns the launcher's
/// output directory.
pub fn record_like_plain(shell: &Shell, stem: &str) -> TempDir {
    let fixture = shell.fixture(stem);
    let plain = plain_output(shell, stem);
    let (out, output) = run_launcher(shell, &fixture);
    let stderr = normalize_fixture_path(&output.stderr, &fixture);
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&plain.stdout),
        "{} {stem}: the recorded script must print what it prints without the recorder; stderr={stderr}",
        shell.interpreter
    );
    assert_eq!(
        stderr,
        normalize_fixture_path(&plain.stderr, &fixture),
        "{} {stem}: the recorded script must report on standard error what it reports without the recorder",
        shell.interpreter
    );
    assert_eq!(
        output.status.code(),
        plain.status.code(),
        "{} {stem}: the recorded script must exit with the status it exits with without the recorder; stderr={stderr}",
        shell.interpreter
    );
    out
}

/// The first reproduction: two failing commands with the script's
/// own `ERR` / `ZERR` trap set between them. Both failures are recorded,
/// once each, in the raw stream and in the trace, and the script's handler
/// still runs (`handled`).
pub fn check_script_err_trap_keeps_capturing(shell: &Shell) {
    let run = assert_stream_balanced(shell, "trap_err");
    let errors = wire_errors(&run);
    assert_eq!(
        errors.len(),
        2,
        "{}: one ERROR per failing `false`; stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
    // The script's own handler still runs. `record_like_native` compares
    // with the native run; this names the handler's output directly.
    assert!(
        native_stdout(shell, "trap_err").contains("handled"),
        "{}: the fixture's own handler must print `handled` natively",
        shell.interpreter
    );
    let out = record_like_native(shell, "trap_err");
    let texts = recorded_error_texts(out.path());
    assert_eq!(
        texts.len(),
        2,
        "{}: the trace must hold two Error events; got {texts:?}",
        shell.interpreter
    );
}

/// The second reproduction: a script that sets a `DEBUG` trap at
/// line 3 still has a step for each of lines 4, 5 and 6, in the raw stream
/// and in the trace.
pub fn check_script_debug_trap_keeps_capturing(shell: &Shell) {
    let run = assert_stream_balanced(shell, "trap_debug");
    for line in [4, 5, 6] {
        assert!(
            run.events
                .iter()
                .any(|l| l.starts_with("STEP ") && l.ends_with(&format!(" line={line}"))),
            "{}: no STEP for line {line}; stream:\n{}",
            shell.interpreter,
            run.events.join("\n")
        );
    }
    let out = record_like_native(shell, "trap_debug");
    let lines: Vec<u64> = step_lines_and_depths(out.path())
        .into_iter()
        .map(|(line, _)| line)
        .collect();
    for line in [4, 5, 6] {
        assert!(
            lines.contains(&line),
            "{}: the trace has no step at line {line}; steps: {lines:?}",
            shell.interpreter
        );
    }
}

/// The script's own `DEBUG` action keeps running, before each command, with
/// the command's text and the status before it, exactly as without the
/// recorder; the recorder records the commands it runs before.
pub fn check_script_debug_action_runs(shell: &Shell) {
    let out = record_like_native(shell, "trap_debug_handler");
    let lines: Vec<u64> = step_lines_and_depths(out.path())
        .into_iter()
        .map(|(line, _)| line)
        .collect();
    for line in [6, 7, 8, 9] {
        assert!(
            lines.contains(&line),
            "{}: the trace has no step at line {line}; steps: {lines:?}",
            shell.interpreter
        );
    }
}

/// `trap -` and `trap ''` on the error trap reset and ignore the script's
/// action only: the recorder still records all three failures, and the
/// script's handler runs for the first only.
pub fn check_script_trap_reset_and_ignore(shell: &Shell) {
    let run = assert_stream_balanced(shell, "trap_reset");
    assert_eq!(
        wire_errors(&run).len(),
        3,
        "{}: one ERROR per failing `false`; stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
    let out = record_like_native(shell, "trap_reset");
    assert_eq!(recorded_error_texts(out.path()).len(), 3);
}

/// Listing traps (`trap`, `trap -p` in Bash) shows the script its own
/// actions, never the recorder's, so a script that saves and restores a
/// trap (`saved=$(trap -p ERR)`, `eval "$saved"`) behaves as without it.
pub fn check_script_trap_listing(shell: &Shell) {
    assert_stream_balanced(shell, "trap_listing");
    record_like_native(shell, "trap_listing");
}

/// A trap of the recorder replaced behind its back (`builtin trap`, which
/// the recorder cannot intercept) must not leave a recording that looks
/// complete: the recorder warns on standard error and records an `Error`
/// event saying so. The script itself is unaffected.
pub fn check_replaced_trap_is_reported(shell: &Shell) {
    let (out, output) = run_launcher(shell, &shell.fixture("trap_builtin_replaced"));
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "{}: launcher failed: stderr={stderr}",
        shell.interpreter
    );
    assert_eq!(stdout, "end\n", "{}: stdout", shell.interpreter);
    assert!(
        stderr.contains(REPLACED_TRAP_WARNING) && stderr.contains("DEBUG"),
        "{}: the replaced DEBUG trap must be reported on stderr, got: {stderr}",
        shell.interpreter
    );
    let texts = recorded_error_texts(out.path());
    assert!(
        texts
            .iter()
            .any(|t| t.contains(REPLACED_TRAP_WARNING) && t.contains("DEBUG")),
        "{}: the trace must carry an Error event naming the replaced trap; errors: {texts:?}",
        shell.interpreter
    );
}

/// The script's own `EXIT` trap: in the recorder's shell it runs after the
/// recorder's, so a script that sets one and calls `exit` still ends its
/// event stream with the `EXIT` event, and the script's action still runs
/// with the exit status. A subshell runs its own `EXIT` trap, never the
/// parent's (which Bash shows a subshell but does not run there).
pub fn check_script_exit_trap(shell: &Shell) {
    assert_stream_balanced(shell, "trap_exit");
    assert_recorder_exit(shell, "trap_exit", 0);
    // The fixture is meaningful only if its EXIT action runs natively, once,
    // in the script's own shell.
    let native = native_stdout(shell, "trap_exit");
    assert_eq!(
        native.lines().filter(|l| *l == "bye 0").count(),
        1,
        "{}: natively, the script's EXIT action runs once, with status 0: {native:?}",
        shell.interpreter
    );
    record_like_native(shell, "trap_exit");
}

/// The `EXIT` event must carry the status the process exits with, also when
/// the script's own `EXIT` action changes it by calling `exit` (the event
/// must not keep the old code). For the fixture `stem`, whose
/// `EXIT` action makes the shell exit with `status`:
///
/// - natively, the fixture exits with `status`, so the fixture shows what
///   it claims to;
/// - the recorder exits with `status`, and its event stream ends with
///   exactly one `EXIT code=<status>`, with nothing of the recorder's own
///   in it (`assert_recorder_exit`);
/// - through the launcher, the script prints what it prints natively, the
///   launcher passes `status` through, the writer sees the `EXIT` event,
///   and the `<script>` frame returns `Int <status>`; the script's `EXIT`
///   action is not recorded, so the last step is at `exit_line`, the line
///   of the command that started the exit (`assert_launcher_records`).
pub fn check_exit_action_sets_exit_code(shell: &Shell, stem: &str, status: i32, exit_line: u64) {
    let native = native_exit_output(shell, stem);
    assert_eq!(
        native.status.code(),
        Some(status),
        "{} {stem}: the fixture's native exit status; stderr={}",
        shell.interpreter,
        String::from_utf8_lossy(&native.stderr)
    );
    assert_recorder_exit(shell, stem, status);
    let (_out, output) = run_launcher(shell, &shell.fixture(stem));
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&native.stdout),
        "{} {stem}: the recorded script must print what it prints without the recorder; stderr={}",
        shell.interpreter,
        String::from_utf8_lossy(&output.stderr)
    );
    // Its messages too (the shell's own, for the script's commands), with
    // the one thing that must differ normalised: the path the script is
    // named by.
    assert_eq!(
        normalize_fixture_path(&output.stderr, &shell.fixture(stem)),
        normalize_fixture_path(&native.stderr, &shell.fixture(stem)),
        "{} {stem}: the recorded script must report on standard error what it reports without the recorder",
        shell.interpreter
    );
    assert_launcher_records(shell, stem, status, exit_line);
}

/// `bytes` as text, with every spelling of the path of `fixture` (as
/// given, and resolved) replaced by `<fixture>`.
fn normalize_fixture_path(bytes: &[u8], fixture: &Path) -> String {
    let mut text = String::from_utf8_lossy(bytes).into_owned();
    let mut spellings = vec![fixture.to_string_lossy().into_owned()];
    if let Ok(resolved) = fixture.canonicalize() {
        spellings.push(resolved.to_string_lossy().into_owned());
    }
    for spelling in spellings {
        text = text.replace(&spelling, "<fixture>");
    }
    text
}

/// The script is sourced into the recorder's shell, so a script that
/// redirects or closes descriptor 3 for its own use must not take the
/// recorder's event channel with it, nor see its event stream printed to
/// the terminal: the trace channel must stay invisible to the script and
/// the user.
///
/// For the fixture `stem` (five lines; line 2 does something to FD 3, line
/// 4 assigns `x=1`), recorded through the launcher:
///
/// - standard output is exactly the native run's, `progress` and `end`,
///   with no wire-protocol line in it;
/// - the trace has a step for every executable line, 2 to 5;
/// - the last step's variables include `x`;
/// - the writer saw the `EXIT` event (no missing-EXIT warning).
pub fn check_script_fd3_does_not_touch_the_trace_channel(shell: &Shell, stem: &str) {
    assert_eq!(
        native_stdout(shell, stem),
        "progress\nend\n",
        "{} {stem}: the fixture's native output",
        shell.interpreter
    );
    let out = record_like_native(shell, stem);
    let lines: Vec<u64> = step_lines_and_depths(out.path())
        .into_iter()
        .map(|(line, _)| line)
        .collect();
    for line in 2..=5 {
        assert!(
            lines.contains(&line),
            "{} {stem}: the trace has no step at line {line}; steps: {lines:?}",
            shell.interpreter
        );
    }
    let vars = last_step_vars(out.path());
    assert_string(
        var(&vars, "x"),
        "1",
        &format!("{} {stem}: `x` at the last step", shell.interpreter),
    );
}

// ============================================================================
// Paths and function names that need quoting on the wire
// ============================================================================
//
// A script whose path contains a space must be recordable. The wire
// protocol ends an unquoted value at the first whitespace and carries a
// value with whitespace, `"` or `\` double-quoted, with `\"` and `\\`
// escapes (module comment of `src/wire_protocol.rs`). A path
// or a function name is a value like any other: the recorders must quote
// it, or `START`, `PATH`, `FUNC`, `STEP` and `CALL` fail to parse and no
// trace is written.
//
// Each check writes its scripts into a fresh temporary directory, under a
// directory whose name carries the characters under test, and records them
// through the real launcher and the writer built for this test run.

/// A temporary directory holding scripts written by a test, and the
/// canonical path of its root (the launcher resolves the script's path, so
/// the expectations must use the resolved form: `/tmp` is a symlink on
/// macOS).
pub struct ScriptDir {
    _dir: TempDir,
    pub root: PathBuf,
}

impl ScriptDir {
    pub fn new() -> Self {
        let dir = TempDir::new().expect("failed to create temp dir");
        let canonical = std::fs::canonicalize(dir.path()).expect("canonical temp dir");
        let root = without_verbatim_drive_prefix(&canonical);
        ScriptDir { _dir: dir, root }
    }

    /// Write `body` to `<root>/<rel>`, creating its directories, and return
    /// the file's path.
    pub fn write(&self, rel: &str, body: &str) -> PathBuf {
        let path = self.root.join(rel);
        std::fs::create_dir_all(path.parent().unwrap()).expect("create script dir");
        std::fs::write(&path, body).expect("write script");
        path
    }
}

/// `path` without the verbatim marker `\\?\` that `std::fs::canonicalize`
/// puts before a drive-letter path on Windows (`\\?\C:\Users\x` ->
/// `C:\Users\x`); any other path is returned unchanged.
///
/// The scripts a test writes are recorded through the launcher by this
/// path, as a user would name them. An MSYS2 or Cygwin shell understands a
/// drive-letter path but not a verbatim one: the launcher's
/// `cd "$(dirname ...)"` then fails, or yields a path that names nothing,
/// and the script is never sourced. A verbatim UNC path
/// (`\\?\UNC\server\share`) is left as it is, since dropping the marker
/// alone does not make it a UNC path.
/// <https://learn.microsoft.com/en-us/windows/win32/fileio/naming-a-file#win32-file-namespaces>
/// <https://doc.rust-lang.org/std/fs/fn.canonicalize.html#platform-specific-behavior>
pub fn without_verbatim_drive_prefix(path: &Path) -> PathBuf {
    let text = path.to_str().expect("temp paths must be UTF-8");
    match text.strip_prefix(r"\\?\") {
        Some(rest)
            if rest.len() >= 2
                && rest.as_bytes()[0].is_ascii_alphabetic()
                && rest.as_bytes()[1] == b':' =>
        {
            PathBuf::from(rest)
        }
        _ => path.to_path_buf(),
    }
}

/// The path of `p` as the wire protocol and the trace carry it on this
/// host (see `recorded_form`).
fn path_str(p: &Path) -> String {
    recorded_form(p)
}

/// Parse every line of a recorder run's raw event stream with the writer's
/// own parser, failing on the first line it rejects.
pub fn parse_stream(shell: &Shell, run: &RecorderRun) -> Vec<WireEvent> {
    run.events
        .iter()
        .enumerate()
        .map(|(n, line)| {
            parse_line(line).unwrap_or_else(|e| {
                panic!(
                    "{}: event {} does not parse ({e}): {line}\nstream:\n{}",
                    shell.interpreter,
                    n + 1,
                    run.events.join("\n")
                )
            })
        })
        .collect()
}

/// Assert that every path in the parsed stream (`START program=`, `PATH`,
/// `FUNC` and `STEP` `file=`) is one of `expected`, and that `PATH`
/// registers each of `expected`: a path cut at a special character shows up
/// as a fragment that is none of them.
pub fn assert_stream_paths(shell: &Shell, events: &[WireEvent], expected: &[&Path]) {
    let expected: Vec<String> = expected.iter().map(|p| path_str(p)).collect();
    let mut registered = Vec::new();
    for event in events {
        let path = match event {
            WireEvent::Start { program, .. } => program,
            WireEvent::Path { file } => {
                registered.push(file.clone());
                file
            }
            WireEvent::Func { file, .. } | WireEvent::Step { file, .. } => file,
            _ => continue,
        };
        assert!(
            expected.contains(path),
            "{}: {event:?} carries a path that is not one of {expected:?}",
            shell.interpreter
        );
    }
    for path in &expected {
        assert!(
            registered.contains(path),
            "{}: no PATH event registers {path:?}; registered: {registered:?}",
            shell.interpreter
        );
    }
}

/// Record `main` through the launcher and assert the recording carries
/// every path in `sources` (with `main` first) exactly:
///
/// - the launcher succeeds, the script prints `expect_stdout`, and the
///   writer reports no parse error;
/// - the output directory holds the trace bundle: `trace.ct`, `files/`
///   and no entry but the shell recorder's sidecars;
/// - the trace's program is `main`, its path table is exactly `sources`
///   with `main` first, and every step is in one of them;
/// - every entry of the path table is absolute;
/// - each source is copied below `files/` where the readers look it up
///   (`files_copy_path`; `copy_source_files` in `src/trace_bridge.rs`), and
///   the copy's bytes equal the original's.
///
/// Returns the output directory for further checks.
pub fn assert_records_exact_paths(
    shell: &Shell,
    main: &Path,
    sources: &[&Path],
    expect_stdout: &str,
) -> TempDir {
    assert_eq!(
        sources.first(),
        Some(&main),
        "main must be the first source"
    );
    let main_str = path_str(main);
    let (out, output) = run_launcher(shell, main);
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "{} {main_str:?}: launcher failed: stderr={stderr}",
        shell.interpreter
    );
    assert!(
        !stderr.contains("parse error"),
        "writer reported parse errors for {main_str:?}:\n{stderr}"
    );
    assert!(
        stdout.contains(expect_stdout),
        "{} {main_str:?}: stdout should contain {expect_stdout:?}, got {stdout:?}",
        shell.interpreter
    );

    assert_bundle_matches_convention(out.path(), SHELL_RECORDER_SIDECARS);

    let reader = open_trace(out.path());
    assert_eq!(reader.program(), main_str, "program differs");
    let paths: Vec<String> = (0..reader.path_count())
        .map(|i| reader.path(i).expect("path entry"))
        .collect();
    // A path the recorder left relative means something only in the
    // directory the script was in when it was recorded, and the file it
    // names may not be found or copied into the trace folder.
    for path in &paths {
        assert!(
            Path::new(path).is_absolute(),
            "{} {main_str:?}: the path table holds a path that is not absolute: {path:?}; table: {paths:?}",
            shell.interpreter
        );
    }
    let expected: Vec<String> = sources.iter().map(|p| path_str(p)).collect();
    assert_eq!(paths, expected, "the trace's path table differs");
    let steps = reader.step_count();
    assert!(steps > 0, "{} {main_str:?}: no steps", shell.interpreter);
    for n in 0..steps {
        let (path_id, line) = reader.step_location(n).expect("step_location");
        let path = reader.path(path_id).expect("step path");
        assert!(
            expected.contains(&path),
            "step {n} at {path:?}:{line} is in none of {expected:?}"
        );
    }
    drop(reader);

    for source in sources {
        let copy = files_copy_path(out.path(), source);
        assert!(copy.is_file(), "no copy of {source:?} at {copy:?}");
        assert_eq!(
            std::fs::read(&copy).expect("read the copy"),
            std::fs::read(source).expect("read the original"),
            "the copy of {source:?} at {copy:?} differs from the original"
        );
    }
    out
}

/// The shebang line of a script for `shell`.
fn shebang(shell: &Shell) -> String {
    format!("#!/usr/bin/env {}\n", shell.interpreter)
}

/// The original reproduction: a three-line script in a directory named
/// `dir_name` is recorded with its exact path, and the raw stream parses
/// line by line and names no other path.
///
/// On Windows a name holding a `"`, a `\` or a control character such as a
/// tab cannot be created at all (`"` and characters 1-31 are reserved in
/// Win32 file names, and `\` is a separator), so those cases are skipped
/// there by name; a space is allowed and is still checked.
/// <https://learn.microsoft.com/en-us/windows/win32/fileio/naming-a-file#naming-conventions>
pub fn check_records_script_in_dir(shell: &Shell, dir_name: &str) {
    if cfg!(windows) && dir_name.contains(|c: char| c == '"' || c == '\\' || c.is_control()) {
        eprintln!(
            "skipped: {} script in {dir_name:?} — Win32 file names cannot hold `\"`, `\\` or control characters",
            shell.interpreter
        );
        return;
    }
    let dir = ScriptDir::new();
    let script = dir.write(
        &format!("{dir_name}/deploy.{}", shell.fixture_ext),
        &format!("{}x=1\necho \"ran\"\n", shebang(shell)),
    );
    let out = assert_records_exact_paths(shell, &script, &[&script], "ran");
    let run = run_recorder(shell, &script);
    let events = parse_stream(shell, &run);
    assert_stream_paths(shell, &events, &[&script]);
    let lines: Vec<u64> = step_lines_and_depths(out.path())
        .into_iter()
        .map(|(line, _)| line)
        .collect();
    assert!(
        lines.contains(&2) && lines.contains(&3),
        "{}: steps at lines 2 and 3 expected, got {lines:?}",
        shell.interpreter
    );
}

/// A sourced file whose path has a space, from a main script whose path has
/// none: the sourced file is registered whole, its steps and its function's
/// `FUNC` event name it, and its function is recorded.
pub fn check_records_sourced_file_with_space(shell: &Shell) {
    let dir = ScriptDir::new();
    let ext = shell.fixture_ext;
    let lib = dir.write(
        &format!("lib dir/my lib.{ext}"),
        &format!(
            "{}lib_func() {{\n    echo \"from lib\"\n}}\n",
            shebang(shell)
        ),
    );
    let main = dir.write(
        &format!("plain_dir/main.{ext}"),
        &format!(
            "{}source \"{}\"\nlib_func\necho \"done\"\n",
            shebang(shell),
            path_str(&lib)
        ),
    );

    let out = assert_records_exact_paths(shell, &main, &[&main, &lib], "from lib");
    let calls = recorded_calls(out.path());
    assert_eq!(
        calls_of(&calls, "lib_func").len(),
        1,
        "{}: lib_func should be called once; calls: {calls:?}",
        shell.interpreter
    );

    let run = run_recorder(shell, &main);
    let events = parse_stream(shell, &run);
    assert_stream_paths(shell, &events, &[&main, &lib]);
    let lib_str = path_str(&lib);
    assert!(
        events.iter().any(|e| matches!(
            e,
            WireEvent::Func { name, file, .. } if name == "lib_func" && *file == lib_str
        )),
        "{}: no FUNC event for lib_func in {lib_str:?}; stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
    assert!(
        events
            .iter()
            .any(|e| matches!(e, WireEvent::Step { file, .. } if *file == lib_str)),
        "{}: no STEP in the sourced file; stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
}

/// A function defined and called in a script whose path has a space: its
/// `FUNC` event carries the script's exact path, the `CALL` names it, the
/// argument with a space arrives whole, and the trace holds the call.
/// `define` is the definition line, `call` the call, `name` the function's
/// name as the shell reports it.
pub fn check_records_function_in_dir_with_space(
    shell: &Shell,
    name: &str,
    define: &str,
    call: &str,
) {
    let dir = ScriptDir::new();
    let script = dir.write(
        &format!("my scripts/funcs.{}", shell.fixture_ext),
        &format!(
            "{}{define}\n    echo \"hello $1\"\n}}\n{call} \"a b\"\necho \"done\"\n",
            shebang(shell)
        ),
    );
    let script_str = path_str(&script);

    let out = assert_records_exact_paths(shell, &script, &[&script], "hello a b");
    let calls = recorded_calls(out.path());
    assert_calls(&calls, name, 2, &[0]);
    let lines: Vec<u64> = step_lines_and_depths(out.path())
        .into_iter()
        .map(|(line, _)| line)
        .collect();
    assert!(
        lines.contains(&3),
        "{}: the function body (line 3) has no step; steps: {lines:?}",
        shell.interpreter
    );

    let run = run_recorder(shell, &script);
    let events = parse_stream(shell, &run);
    assert_stream_paths(shell, &events, &[&script]);
    let funcs: Vec<&WireEvent> = events
        .iter()
        .filter(|e| matches!(e, WireEvent::Func { name: n, .. } if n == name))
        .collect();
    assert!(
        matches!(funcs.as_slice(), [WireEvent::Func { file, .. }] if *file == script_str),
        "{}: expected one FUNC event for {name:?} in {script_str:?}, got {funcs:?}",
        shell.interpreter
    );
    assert!(
        events
            .iter()
            .any(|e| matches!(e, WireEvent::Call { name: n } if n == name)),
        "{}: no CALL of {name:?}; stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
    assert!(
        events.iter().any(|e| matches!(
            e,
            WireEvent::Arg { name: n, value, .. } if n == "$1" && value == "a b"
        )),
        "{}: no ARG $1=\"a b\"; stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
}

// A file sourced by a relative path is recorded by its absolute path, the
// one the relative path named in the working directory the script had when
// it sourced the file, so that the trace's path table and the copy of the
// file in the trace folder do not depend on that working directory. Each
// script changes into an absolute directory before it sources, so the
// working directory differs from the launcher's, and changes to `/` before
// it calls the sourced function, so a path resolved at any later step than
// the file's first would be wrong.

/// How a relative-source check's main script reaches the sourced file.
pub enum RelativeSource {
    /// The original reproduction: `cd <proj>/lib; source ./helpers.<ext>`.
    DotSlash,
    /// A path with `..` and `.` components to fold:
    /// `cd <proj>/sub; source ../lib/./helpers.<ext>`.
    DotDot,
    /// A name without a slash, found through a relative `PATH` entry:
    /// `cd <proj>/w; PATH="../lib:$PATH"; source helpers.<ext>`. Both shells
    /// report the path they found the file at, `../lib/helpers.<ext>`.
    PathSearch,
    /// A `..` that follows a symlinked directory, which the system resolves
    /// from the link's target, not from the directory the link is in:
    /// `cd <proj>/a/link; source ../lib/helpers.<ext>` with `<proj>/a/link`
    /// a link to `<proj>/w`, so the file opened is `<proj>/lib/helpers.<ext>`.
    /// Folding the `..` lexically names `<proj>/a/lib/helpers.<ext>`, a
    /// decoy with other contents. The path that names the opened file
    /// without resolving the link is the joined `<proj>/a/link/../lib/...`,
    /// as the system resolves it.
    DotDotThroughSymlink,
}

/// Create `link` as a symlink to the directory `target` (a path relative to
/// the link's directory) for the `DotDotThroughSymlink` case, whose
/// expectation is that the system resolves a `..` after `link` from the
/// link's target, as POSIX path resolution does.
///
/// Returns `Err(reason)` on a host where that expectation does not hold, so
/// the caller skips the case by name instead of asserting something false.
#[cfg(unix)]
fn symlink_dir_resolving_dot_dot(target: &str, link: &Path) -> Result<(), &'static str> {
    std::os::unix::fs::symlink(target, link).expect("create the link");
    Ok(())
}

/// On Windows the case's expectation cannot be computed the way it is on
/// Unix. Win32 normalises a path lexically before it opens it, removing each
/// `..` together with the component before it without consulting the file
/// system
/// (<https://learn.microsoft.com/en-us/dotnet/standard/io/file-path-formats#normalize-paths>).
/// So this harness's own `std::fs` reads of `<proj>/a/link/../lib/...`, and
/// the `canonicalize` in [`recorded_form`], reach `<proj>/a/lib/...`, the
/// decoy, rather than the file the shell opened through the link. Creating
/// the link would also need the symlink privilege, which a runner account
/// does not reliably hold. The case is therefore skipped there by name.
#[cfg(not(unix))]
fn symlink_dir_resolving_dot_dot(_target: &str, _link: &Path) -> Result<(), &'static str> {
    Err(
        "Win32 folds `..` lexically before opening a path, so this harness \
         cannot name the file a `..` after a symlinked directory reaches",
    )
}

/// Record a main script `<proj>/main.<ext>` that sources
/// `<proj>/lib/helpers.<ext>` the way `how` says and then calls its
/// function, and assert that the recording names the sourced file by its
/// absolute path everywhere and carries a byte-identical copy of it.
pub fn check_records_relatively_sourced_file(shell: &Shell, how: RelativeSource) {
    let dir = ScriptDir::new();
    let ext = shell.fixture_ext;
    let proj = dir.root.join("proj");
    // A file that only defines functions, except in `DotDot`, where it
    // starts with a command: Bash runs no DEBUG trap for a definition, so
    // the recorder first sees the definitions-only file in `helper`, after
    // the `cd /`, and sees the other one while it is being sourced.
    let top_level = match how {
        RelativeSource::DotDot => "helpers_loaded=1\n",
        _ => "",
    };
    let helpers = dir.write(
        &format!("proj/lib/helpers.{ext}"),
        &format!("{top_level}helper() {{\n    echo \"helper ran\"\n}}\n"),
    );
    let body_line: i64 = if top_level.is_empty() { 2 } else { 3 };
    // The path the recording must name the sourced file by.
    let recorded = match how {
        RelativeSource::DotDotThroughSymlink => {
            std::fs::create_dir_all(proj.join("w")).expect("create the link target");
            std::fs::create_dir_all(proj.join("a")).expect("create the link's directory");
            if let Err(reason) = symlink_dir_resolving_dot_dot("../w", &proj.join("a/link")) {
                eprintln!(
                    "skipped: {} DotDotThroughSymlink relative-source case — {reason}",
                    shell.interpreter
                );
                return;
            }
            dir.write(
                &format!("proj/a/lib/helpers.{ext}"),
                "helper() {\n    echo \"decoy ran\"\n}\n",
            );
            proj.join(format!("a/link/../lib/helpers.{ext}"))
        }
        _ => helpers.clone(),
    };
    let (cwd, prelude) = match how {
        RelativeSource::DotSlash => ("lib", format!("source ./helpers.{ext}\n")),
        RelativeSource::DotDot => ("sub", format!("source ../lib/./helpers.{ext}\n")),
        RelativeSource::PathSearch => (
            "w",
            format!("PATH=\"../lib:$PATH\"\nsource helpers.{ext}\n"),
        ),
        RelativeSource::DotDotThroughSymlink => {
            ("a/link", format!("source ../lib/helpers.{ext}\n"))
        }
    };
    std::fs::create_dir_all(proj.join(cwd)).expect("create the working directory");
    let main = dir.write(
        &format!("proj/main.{ext}"),
        &format!(
            "{}cd \"{}\"\n{prelude}cd /\nhelper\necho \"done\"\n",
            shebang(shell),
            path_str(&proj.join(cwd))
        ),
    );

    // The trace: every path absolute, the path table exactly the two files,
    // and a byte-identical copy of each under `files/<absolute path>`.
    let out = assert_records_exact_paths(shell, &main, &[&main, &recorded], "helper ran");
    let calls = recorded_calls(out.path());
    assert_eq!(
        calls_of(&calls, "helper").len(),
        1,
        "{}: helper should be called once; calls: {calls:?}",
        shell.interpreter
    );

    // The raw stream: no event names a path but the two absolute ones, and
    // the function's `FUNC` event and its steps name the sourced file.
    let run = run_recorder(shell, &main);
    let events = parse_stream(shell, &run);
    assert_stream_paths(shell, &events, &[&main, &recorded]);
    let helpers_str = path_str(&recorded);
    assert!(
        events.iter().any(|e| matches!(
            e,
            WireEvent::Func { name, file, .. } if name == "helper" && *file == helpers_str
        )),
        "{}: no FUNC event for helper in {helpers_str:?}; stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
    assert!(
        events
            .iter()
            .any(|e| matches!(e, WireEvent::Step { file, line, .. } if *file == helpers_str && *line == body_line)),
        "{}: no STEP at the body of helper ({helpers_str:?}:{body_line}); stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
}

// Path expectations.
//
// A recording names each source file in the form a native reader can open,
// and copies it below `files/` where the readers look it up.  The helpers
// below compute both from a fixture's path independently of the recorder and
// the writer, so a test compares the recording against what a reader needs
// rather than against what the recorder happens to produce.

/// The form a recording names `path` in on this host.
///
/// On Linux and macOS it is the path itself: the launchers keep the logical
/// path the shell resolved, symlinks included.
///
/// On Windows the shell is an MSYS2 or Cygwin one, and the launchers convert
/// its paths with `cygpath -m -l`: drive letter, forward slashes, long names
/// (`C:/Users/runner/x.sh`).  `canonicalize` yields the long names; it also
/// prefixes the verbatim marker `\\?\`, which is dropped.
/// <https://cygwin.com/cygwin-ug-net/cygpath.html>
pub fn recorded_form(path: &Path) -> String {
    if cfg!(windows) {
        let canonical = std::fs::canonicalize(path)
            .unwrap_or_else(|e| panic!("cannot canonicalize {}: {e}", path.display()));
        let canonical = canonical.to_str().expect("fixture path must be UTF-8");
        canonical
            .strip_prefix(r"\\?\")
            .unwrap_or(canonical)
            .replace('\\', "/")
    } else {
        path.to_str()
            .expect("fixture path must be UTF-8")
            .to_string()
    }
}

/// Where a recording in `output_dir` must hold its copy of the source file
/// at `path`: below `files/`, at the recorded path with its root and, on
/// Windows, its drive dropped (`C:/a/b.sh` -> `files/a/b.sh`), which is how
/// the trace readers look the copy up.
pub fn files_copy_path(output_dir: &Path, path: &Path) -> PathBuf {
    let recorded = recorded_form(path);
    let mut copy = output_dir.join("files");
    for component in Path::new(&recorded).components() {
        match component {
            Component::Prefix(_) | Component::RootDir => {}
            other => copy.push(other.as_os_str()),
        }
    }
    copy
}

// ---------------------------------------------------------------------------
// The trace bundle, and its `meta.dat` read back through `ct print`.
// ---------------------------------------------------------------------------

/// The name of the container in a recording's output directory: the CodeTracer
/// recorder CLI conventions ("Output Directory Structure") name it `trace.ct`,
/// whatever the recorded script is called.
pub const TRACE_CONTAINER: &str = "trace.ct";

/// The sidecars a shell recorder may write beside `trace.ct` and `files/`:
/// `symbols.json`, the recorded function names, for symbol search. `ct`
/// reads none of them.
pub const SHELL_RECORDER_SIDECARS: &[&str] = &["symbols.json"];

/// The magic bytes a CTFS container opens with.
pub const CTFS_MAGIC: &[u8] = &[0xC0, 0xDE, 0x72, 0xAC, 0xE2];

/// The container of the recording in `output_dir`: exactly one `.ct` file,
/// named `trace.ct`, that opens with the CTFS magic. Returns its path.
pub fn find_ct_file(output_dir: &TempDir) -> PathBuf {
    let names = || -> Vec<std::ffi::OsString> {
        std::fs::read_dir(output_dir.path())
            .map(|rd| rd.filter_map(|e| e.ok().map(|e| e.file_name())).collect())
            .unwrap_or_default()
    };
    let entries: Vec<PathBuf> = std::fs::read_dir(output_dir.path())
        .expect("Failed to read output dir")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|ext| ext == "ct"))
        .collect();
    assert_eq!(
        entries.len(),
        1,
        "expected exactly one .ct file in the output directory; entries: {:?}",
        names()
    );

    let ct_path = &entries[0];
    assert_eq!(
        ct_path.file_name().and_then(|n| n.to_str()),
        Some(TRACE_CONTAINER),
        "the container must be named trace.ct, whatever the script is called"
    );
    let data = std::fs::read(ct_path).expect("Failed to read .ct file");
    assert!(
        data.starts_with(CTFS_MAGIC),
        "{} does not start with the CTFS magic; it starts with {:02x?}",
        ct_path.display(),
        &data[..data.len().min(CTFS_MAGIC.len())]
    );
    ct_path.clone()
}

/// Run `tests/check-trace-bundle.sh`, the one predicate for the bundle
/// layout, on `out_dir` with `sidecars` allowed, and return its exit status
/// and its output (one line per violation).
pub fn check_trace_bundle(out_dir: &Path, sidecars: &[&str]) -> (Option<i32>, String) {
    let mut command = Command::new("bash");
    command
        .arg(repo_root().join("tests/check-trace-bundle.sh"))
        .arg(out_dir);
    for sidecar in sidecars {
        command.args(["--sidecar", sidecar]);
    }
    let output = command
        .output()
        .expect("failed to run tests/check-trace-bundle.sh");
    let mut report = String::from_utf8_lossy(&output.stdout).into_owned();
    report.push_str(&String::from_utf8_lossy(&output.stderr));
    (output.status.code(), report)
}

/// Assert that `out_dir` holds exactly the bundle: `trace.ct`, `files/`, and
/// no entry but the `sidecars` named.
pub fn assert_bundle_matches_convention(out_dir: &Path, sidecars: &[&str]) {
    let (status, report) = check_trace_bundle(out_dir, sidecars);
    assert_eq!(
        status,
        Some(0),
        "{} does not hold the trace bundle (trace.ct, files/, sidecars {sidecars:?}):\n{report}",
        out_dir.display()
    );
}

/// The `ct-print` the tests decode a container with: the one `CT_PRINT`
/// names, or else the one `just build-ct-print` builds in the sibling
/// `codetracer-trace-format-nim` checkout, where the CLI tests take it from
/// too. Missing, it fails the test, naming the recipe that builds it: a test
/// that reads `meta.dat` must not pass without reading it.
pub fn ct_print() -> PathBuf {
    let path = match std::env::var_os("CT_PRINT") {
        Some(path) if !path.is_empty() => PathBuf::from(path),
        _ => repo_root()
            .parent()
            .expect("the repository has a parent directory")
            .join("codetracer-trace-format-nim")
            .join("ct-print"),
    };
    // A Windows build of it is `ct-print.exe`.
    let exe = path.with_extension("exe");
    if path.is_file() {
        path
    } else if cfg!(windows) && exe.is_file() {
        exe
    } else {
        panic!(
            "ct-print not found at {}: build it with `just build-ct-print`, or name it with CT_PRINT",
            path.display()
        )
    }
}

/// The `meta.dat` of the container `trace`, as `ct-print --meta-json`
/// decodes it: its `metadata` object (`program`, `args`, `workdir`,
/// `recorder`, `flags`).
pub fn ct_print_meta(trace: &Path) -> serde_json::Value {
    let ct_print = ct_print();
    let output = Command::new(&ct_print)
        .arg("--meta-json")
        .arg(trace)
        .output()
        .unwrap_or_else(|e| panic!("failed to run {}: {e}", ct_print.display()));
    assert!(
        output.status.success(),
        "ct-print --meta-json {} exited {:?}: {}",
        trace.display(),
        output.status.code(),
        String::from_utf8_lossy(&output.stderr)
    );
    let document: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap_or_else(|e| {
        panic!(
            "ct-print --meta-json {} printed no JSON ({e}): {}",
            trace.display(),
            String::from_utf8_lossy(&output.stdout)
        )
    });
    let metadata = document["metadata"].clone();
    assert!(
        metadata.is_object(),
        "ct-print --meta-json {} printed no metadata object: {document}",
        trace.display()
    );
    metadata
}

/// Run `shell`'s launcher on `script` with `args`, from the working
/// directory `workdir`, into a fresh output directory (`out/` inside the
/// returned `TempDir`), and return that directory and the launcher's output.
///
/// `PWD` is set with the working directory: a shell takes its logical working
/// directory from an inherited `PWD` that names the directory it starts in,
/// and the one inherited from the test process would not.
pub fn run_launcher_in(
    shell: &Shell,
    workdir: &Path,
    script: &Path,
    args: &[&str],
) -> (TempDir, PathBuf, Output) {
    let out = TempDir::new().expect("failed to create temp dir");
    let out_dir = out.path().join("out");
    let output = launcher_command(shell)
        .current_dir(workdir)
        .env("PWD", workdir)
        .args([
            "--out-dir",
            out_dir.to_str().expect("the output path must be UTF-8"),
            script.to_str().expect("the script path must be UTF-8"),
        ])
        .args(args)
        .output()
        .expect("failed to run the launcher");
    (out, out_dir, output)
}

/// Assert that the `meta.dat` of the recording in `out_dir`, read through
/// `ct print`, names `script` as the program, `args` as its arguments and
/// `workdir` as the working directory, each in the form a native reader
/// opens (`recorded_form`).
///
/// `meta.dat` has no language or shell-version field, and the streaming
/// writer leaves its `recorder` empty, so none of the three is checked
/// here; each is held as a strict expected failure instead
/// (`check_meta_dat_records_the_language`,
/// `check_meta_dat_records_the_shell_version`,
/// `check_meta_dat_names_a_recorder`).
pub fn assert_meta_dat_names(out_dir: &Path, script: &Path, args: &[&str], workdir: &Path) {
    let meta = ct_print_meta(&out_dir.join(TRACE_CONTAINER));
    assert_eq!(
        meta["program"].as_str(),
        Some(recorded_form(script).as_str()),
        "meta.dat program; meta.dat: {meta}"
    );
    assert_eq!(
        meta["args"],
        serde_json::json!(args),
        "meta.dat args; meta.dat: {meta}"
    );
    assert_eq!(
        meta["workdir"].as_str(),
        Some(recorded_form(workdir).as_str()),
        "meta.dat workdir must be the directory the launcher ran in; meta.dat: {meta}"
    );
}

/// A new directory `name` in `base`, reached through a symbolic link where
/// the host has them: `base/name` links to `base/name-target`. Returns
/// `base/name`.
///
/// A recording names its working directory in the logical form the shell
/// keeps, through the link, while the writer's own working directory, from
/// `getcwd`, is the physical one. So a recording made from such a directory
/// shows which of the two the launcher handed the writer: `meta.dat` names
/// the link only when the launcher passes its `--workdir`. On Windows a link
/// needs a privilege the tests may not hold, and `recorded_form` resolves
/// it anyway, so there the directory is a plain one.
pub fn linked_dir(base: &Path, name: &str) -> PathBuf {
    let dir = base.join(name);
    #[cfg(unix)]
    {
        let target = base.join(format!("{name}-target"));
        std::fs::create_dir(&target).expect("failed to create the link's target");
        std::os::unix::fs::symlink(&target, &dir).expect("failed to create the link");
    }
    #[cfg(not(unix))]
    std::fs::create_dir(&dir).expect("failed to create the directory");
    dir
}

/// Record `shell`'s fixture `stem` with an argument, an argument with a
/// space and an empty one, from a working directory of its own reached
/// through a link (`linked_dir`), and assert that `meta.dat` names the
/// recording (`assert_meta_dat_names`): the fields the launchers' retired
/// `trace_db_metadata.json` sidecar repeated, but for the language, the
/// shell's version and the recorder, which `meta.dat` does not hold yet.
pub fn check_meta_dat_names_the_recording(shell: &Shell, stem: &str) {
    let work = TempDir::new().expect("failed to create temp dir");
    let workdir = linked_dir(work.path(), "workdir");
    let script = shell.fixture(stem);
    let args = ["one", "two words", ""];
    let (_out, out_dir, output) = run_launcher_in(shell, &workdir, &script, &args);
    assert!(
        output.status.success(),
        "{} launcher exited {:?} for {stem}: stderr={}",
        shell.interpreter,
        output.status.code(),
        String::from_utf8_lossy(&output.stderr)
    );
    assert_meta_dat_names(&out_dir, &script, &args, &workdir);
}

/// A recording made through `shell`'s launcher of a two-line script, from
/// the script's own directory, reached through a link (`linked_dir`).
pub struct TwoLineRecording {
    /// The temporary directory the script's directory is in.
    _work: TempDir,
    /// The temporary directory the output directory is in.
    _out: TempDir,
    pub script: PathBuf,
    pub project: PathBuf,
    pub out_dir: PathBuf,
    pub output: Output,
}

/// Record a two-line script through `shell`'s launcher (see
/// `TwoLineRecording`), and assert that the launcher exited 0 and that the
/// script's output is its own.
pub fn record_two_line_script(shell: &Shell) -> TwoLineRecording {
    let work = TempDir::new().expect("failed to create temp dir");
    let project = linked_dir(work.path(), "project");
    let script = project.join(format!("two_lines.{}", shell.fixture_ext));
    std::fs::write(&script, "greeting=\"hello\"\necho \"$greeting\"\n")
        .expect("failed to write the script");
    let (out, out_dir, output) = run_launcher_in(shell, &project, &script, &[]);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "{} launcher exited {:?}: stderr={stderr}",
        shell.interpreter,
        output.status.code()
    );
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        "hello\n",
        "{} launcher: the script's output; stderr={stderr}",
        shell.interpreter
    );
    TwoLineRecording {
        _work: work,
        _out: out,
        script,
        project,
        out_dir,
        output,
    }
}

/// Record a two-line script through `shell`'s launcher, run from the
/// script's directory (`record_two_line_script`), and assert the bundle the
/// recorder CLI conventions give a recording:
///
/// - the launcher exits 0, and the script's output is its own;
/// - `--out-dir` holds exactly `trace.ct`, `files/` and the shell recorder's
///   sidecars (`SHELL_RECORDER_SIDECARS`), whatever the script is called:
///   no `<script>.ct`, and no `trace_db_metadata.json`, which `ct` does not
///   read (`tests/check-trace-bundle.sh`);
/// - `files/` holds the script, byte for byte;
/// - `meta.dat`, read through `ct print`, names the recording: the script
///   as the program, no arguments, and the directory the launcher ran in as
///   the working directory, each in the form a native reader opens
///   (`recorded_form`).
///
/// `meta.dat` has no language field, so the recording's language is not
/// checked here: `ct` derives it from the program's extension.
pub fn check_bundle_matches_the_convention(shell: &Shell) {
    let TwoLineRecording {
        script,
        project,
        out_dir,
        ..
    } = &record_two_line_script(shell);

    assert_bundle_matches_convention(out_dir, SHELL_RECORDER_SIDECARS);

    let copied = files_copy_path(out_dir, script);
    assert_eq!(
        std::fs::read(&copied)
            .unwrap_or_else(|e| panic!("no copy of the script at {}: {e}", copied.display())),
        std::fs::read(script).expect("failed to read the script"),
        "{}: the copy of the script under files/ differs from the script",
        shell.interpreter
    );

    assert_meta_dat_names(out_dir, script, &[], project);
}

/// Record a script through `shell`'s launcher from a working directory whose
/// name is not UTF-8 (`cwd-\xff`), and assert that the recording succeeds
/// with that directory left out of `meta.dat`: `meta.dat` holds only UTF-8
/// text, and the writer says so on stderr rather than fail the recording or
/// record a mangled path. Linux only: macOS and Windows file systems do not
/// take such a name.
#[cfg(target_os = "linux")]
pub fn check_records_from_a_working_directory_that_is_not_utf8(shell: &Shell) {
    use std::os::unix::ffi::OsStrExt;
    let work = TempDir::new().expect("failed to create temp dir");
    let workdir = work.path().join(std::ffi::OsStr::from_bytes(b"cwd-\xff"));
    std::fs::create_dir(&workdir).expect("failed to create the working directory");
    let script = work.path().join(format!("two_lines.{}", shell.fixture_ext));
    std::fs::write(&script, "greeting=\"hello\"\necho \"$greeting\"\n")
        .expect("failed to write the script");

    let (_out, out_dir, output) = run_launcher_in(shell, &workdir, &script, &[]);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "{} launcher exited {:?} from a working directory that is not UTF-8: stderr={stderr}",
        shell.interpreter,
        output.status.code()
    );
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        "hello\n",
        "{}: the script's output; stderr={stderr}",
        shell.interpreter
    );
    assert!(
        stderr.contains("is not UTF-8, which meta.dat requires, so the trace names none"),
        "{}: the writer must say why the trace names no working directory; stderr={stderr}",
        shell.interpreter
    );
    assert_bundle_matches_convention(&out_dir, SHELL_RECORDER_SIDECARS);
    let meta = ct_print_meta(&out_dir.join(TRACE_CONTAINER));
    assert_eq!(
        meta["program"].as_str(),
        Some(recorded_form(&script).as_str()),
        "meta.dat program; meta.dat: {meta}"
    );
    assert_eq!(
        meta["workdir"].as_str(),
        Some(""),
        "meta.dat must name no working directory; meta.dat: {meta}"
    );
}

// ---------------------------------------------------------------------------
// Known defects held as strict expected failures.
//
// Each `check_*` below asserts the property a fix must give, unchanged. The
// test that calls it is marked `#[should_panic(expected = <one of the
// DEFECT_* messages>)]`, and that message is used by exactly one assertion,
// the property's. So the test stays green only while that assertion fails:
// once the property holds nothing panics and libtest fails the test ("did
// not panic as expected"), and a broken fixture panics with another message,
// which libtest also fails. When the defect is fixed, drop `should_panic`
// and keep the test.
// ---------------------------------------------------------------------------

/// Whether a value in `metadata`, the `metadata` object of
/// `ct print --meta-json`, read as text (a string, or a number's decimal
/// form), satisfies `matches`. Every value is looked at, at any depth (a
/// field, a nested object's field, an array's element), except the
/// recording's own text: `program`, `args` and `workdir`, which can hold any
/// word. So a fix that records a value under a name or in a shape not
/// settled yet is still seen.
fn metadata_has_text(metadata: &serde_json::Value, matches: &dyn Fn(&str) -> bool) -> bool {
    fn walk(value: &serde_json::Value, matches: &dyn Fn(&str) -> bool) -> bool {
        match value {
            serde_json::Value::String(text) => matches(text),
            serde_json::Value::Number(number) => matches(&number.to_string()),
            serde_json::Value::Array(items) => items.iter().any(|item| walk(item, matches)),
            serde_json::Value::Object(fields) => fields.values().any(|v| walk(v, matches)),
            serde_json::Value::Bool(_) | serde_json::Value::Null => false,
        }
    }
    metadata.as_object().is_some_and(|fields| {
        fields
            .iter()
            .filter(|(name, _)| !matches!(name.as_str(), "program" | "args" | "workdir"))
            .any(|(_, value)| walk(value, matches))
    })
}

/// Whether `metadata`, the `metadata` object of `ct print --meta-json`,
/// records the language `language`: a value of its own (`metadata_has_text`)
/// is that name, in any case (`bash`, `Bash`).
pub fn metadata_records_the_language(metadata: &serde_json::Value, language: &str) -> bool {
    metadata_has_text(metadata, &|text| text.eq_ignore_ascii_case(language))
}

pub const DEFECT_META_DAT_RECORDS_NO_LANGUAGE: &str =
    "DEFECT STILL PRESENT: meta.dat does not record the language";

/// Record a two-line script through `shell`'s launcher and assert that its
/// `meta.dat` records the language, `bash` or `zsh`, as the launchers'
/// retired `trace_db_metadata.json` sidecar did. The trace format's
/// `meta.dat` has no field for a language, so this fails until one is
/// chosen. (The fixture's own assertions, that the launcher exited 0 and
/// the script printed its output, panic with other messages.)
pub fn check_meta_dat_records_the_language(shell: &Shell) {
    let recording = record_two_line_script(shell);
    let meta = ct_print_meta(&recording.out_dir.join(TRACE_CONTAINER));
    assert!(
        metadata_records_the_language(&meta, shell.interpreter),
        "{DEFECT_META_DAT_RECORDS_NO_LANGUAGE}: {} expected; meta.dat: {meta}",
        shell.interpreter
    );
}

/// The version of `shell`'s interpreter, the one on `PATH` that runs the
/// launcher and the recorded script, with no suffix: `major.minor.patch`
/// from `BASH_VERSINFO` for Bash, `ZSH_VERSION` for Zsh
/// (`Shell::version_script`). It is the form the retired sidecar recorded
/// (`5.2.21`), and the version the recorder sends in `START` begins with it
/// (`$BASH_VERSION` is `5.2.21(1)-release`).
pub fn interpreter_version(shell: &Shell) -> String {
    let output = Command::new(shell.interpreter)
        .args(["-c", shell.version_script])
        .output()
        .unwrap_or_else(|e| panic!("fixture: cannot run {}: {e}", shell.interpreter));
    let version = String::from_utf8_lossy(&output.stdout).into_owned();
    assert!(
        output.status.success() && !version.is_empty(),
        "fixture: {} printed no version: status {:?}, stderr={}",
        shell.interpreter,
        output.status.code(),
        String::from_utf8_lossy(&output.stderr)
    );
    version
}

/// Whether `metadata`, the `metadata` object of `ct print --meta-json`,
/// records the shell version `version`: a value of its own
/// (`metadata_has_text`) holds `version` as a whole version, neither
/// preceded nor followed by a digit or a dot. So `5.2.21`,
/// `5.2.21(1)-release`, `bash-5.2.21` and `GNU bash, version 5.2.21` count
/// for `5.2.21`, and `5.2.210`, `15.2.21` and `5.2.21.1` do not; for `5.9`,
/// the number `5.9` counts too. An empty `version` counts for nothing.
pub fn metadata_records_the_shell_version(metadata: &serde_json::Value, version: &str) -> bool {
    let is_version_char = |c: char| c.is_ascii_digit() || c == '.';
    !version.is_empty()
        && metadata_has_text(metadata, &|text| {
            text.match_indices(version).any(|(at, _)| {
                let before = text[..at].chars().next_back();
                let after = text[at + version.len()..].chars().next();
                !before.is_some_and(is_version_char) && !after.is_some_and(is_version_char)
            })
        })
}

pub const DEFECT_META_DAT_RECORDS_NO_SHELL_VERSION: &str =
    "DEFECT STILL PRESENT: meta.dat does not record the shell version";

/// Record a two-line script through `shell`'s launcher and assert that its
/// `meta.dat` records the version of the shell that ran it
/// (`interpreter_version`), as the launchers' retired
/// `trace_db_metadata.json` sidecar did (`bash_version`, `zsh_version`).
/// The trace format's `meta.dat` has no field for it, so this fails until
/// one is chosen.
pub fn check_meta_dat_records_the_shell_version(shell: &Shell) {
    let version = interpreter_version(shell);
    let recording = record_two_line_script(shell);
    let meta = ct_print_meta(&recording.out_dir.join(TRACE_CONTAINER));
    assert!(
        metadata_records_the_shell_version(&meta, &version),
        "{DEFECT_META_DAT_RECORDS_NO_SHELL_VERSION}: {} {version} expected; meta.dat: {meta}",
        shell.interpreter
    );
}

/// Whether `metadata`, the `metadata` object of `ct print --meta-json`,
/// names the recorder that made the recording: its `recorder` field (the
/// format's `recorder_id`) is a string that is not empty.
pub fn metadata_names_a_recorder(metadata: &serde_json::Value) -> bool {
    metadata["recorder"]
        .as_str()
        .is_some_and(|recorder| !recorder.is_empty())
}

pub const DEFECT_META_DAT_NAMES_NO_RECORDER: &str =
    "DEFECT STILL PRESENT: meta.dat names no recorder";

/// Record a two-line script through `shell`'s launcher and assert that its
/// `meta.dat` names a recorder, as the launchers' retired
/// `trace_db_metadata.json` sidecar did (`recorder`). The writer hands the
/// trace writer library its recorder id, but the library's streaming writer
/// writes `meta.dat` before that and never stores it, so `recorder` stays
/// empty until the library is fixed. Which id a shell recording carries is
/// not checked: the sidecar named one per shell, and the writer passes one
/// for both.
///
/// `ct print` must still print the field as `recorder`: were it renamed,
/// this check would read nothing there and stay a passing expected failure
/// after a fix, so a missing key fails the fixture instead, with another
/// message.
pub fn check_meta_dat_names_a_recorder(shell: &Shell) {
    let recording = record_two_line_script(shell);
    let meta = ct_print_meta(&recording.out_dir.join(TRACE_CONTAINER));
    assert!(
        meta.get("recorder").is_some(),
        "fixture: ct-print --meta-json printed no `recorder` field, so the check below \
         cannot tell whether meta.dat names a recorder; meta.dat: {meta}"
    );
    assert!(
        metadata_names_a_recorder(&meta),
        "{DEFECT_META_DAT_NAMES_NO_RECORDER}: {} recording; meta.dat: {meta}",
        shell.interpreter
    );
}

/// Every step of the trace in `out_dir` as (line, name of the function whose
/// call owns it, that call's depth, names of the variables recorded at it).
pub fn steps_with_owner(out_dir: &Path) -> Vec<(u64, String, u64, Vec<String>)> {
    let reader = open_trace(out_dir);
    (0..reader.step_count())
        .map(|n| {
            let (_path, line) = reader.step_location(n).expect("step_location");
            let call: serde_json::Value =
                serde_json::from_str(&reader.call_for_step_json(n).expect("call_for_step_json"))
                    .expect("call JSON");
            let function = reader
                .function(call["function_id"].as_u64().expect("function_id"))
                .expect("function name");
            let vars = (0..reader.step_value_count(n))
                .map(|idx| {
                    let (varname_id, _type_id, _cbor) =
                        reader.step_value(n, idx).expect("step_value");
                    reader.varname(varname_id).expect("varname")
                })
                .collect();
            (line, function, call["depth"].as_u64().expect("depth"), vars)
        })
        .collect()
}

/// Two functions, `f` on line 1 and `g` on line 2, each with one local.
/// `body` on line 3 calls them.
fn write_two_function_script(dir: &Path, body: &str) -> PathBuf {
    let script = dir.join("two_jobs.sh");
    std::fs::write(
        &script,
        format!(
            "f() {{ local a=1; sleep 0.4; echo f; }}\n\
             g() {{ local b=2; sleep 0.2; echo g; }}\n\
             {body}\n"
        ),
    )
    .expect("write the script");
    script
}

pub const DEFECT_BACKGROUND_JOBS_SHARE_A_FRAME: &str =
    "DEFECT STILL PRESENT: the events of two concurrent background jobs land in one another's frames";

/// Record `body` (which calls `f` and `g`) through the launcher and assert
/// that each function has one call at script level whose steps, and only
/// whose steps, are on its own line and hold its own local.
fn check_two_calls_keep_their_frames(shell: &Shell, body: &str, failure: &str) {
    let dir = TempDir::new().expect("failed to create temp dir");
    let script = write_two_function_script(dir.path(), body);
    let (out, output) = run_launcher(shell, &script);
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    // Fixture: the launcher recorded, both functions ran, and the writer saw
    // EXIT.
    assert!(
        output.status.success(),
        "fixture: {} launcher failed: stderr={stderr}",
        shell.interpreter
    );
    assert!(
        stdout.contains('f') && stdout.contains('g'),
        "fixture: both functions ran, stdout={stdout:?}"
    );
    assert!(
        !stderr.contains(MISSING_EXIT_WARNING),
        "fixture: writer warned of a missing EXIT event: {stderr}"
    );
    let calls = recorded_calls(out.path());
    let steps = steps_with_owner(out.path());
    let script_depth = steps
        .iter()
        .find(|(_, function, _, _)| function == "<script>")
        .map(|(_, _, depth, _)| *depth)
        .unwrap_or_else(|| panic!("fixture: no step of the <script> frame; steps: {steps:?}"));
    // The property.
    let mut wrong = Vec::new();
    // The other job's line: a step there owned by this function is the other
    // job's step attached to this frame. (The frames above, `<toplevel>` and
    // `<script>`, step on the definition lines legitimately.)
    for (function, other_line, local, other) in [("f", 2, "a", "b"), ("g", 1, "b", "a")] {
        let found = calls_of(&calls, function);
        if found.len() != 1 || found[0].depth != script_depth + 1 || found[0].status != Some(0) {
            wrong.push(format!(
                "{function}: expected one call at depth {} returning Int 0, got {found:?}",
                script_depth + 1
            ));
        }
        for (step_line, owner, _, vars) in &steps {
            if *step_line == other_line && owner == function {
                wrong.push(format!(
                    "{function} owns a step on the other job's line {other_line}"
                ));
            }
            if owner == function && vars.iter().any(|v| v == other) {
                wrong.push(format!(
                    "a step of {function} holds the other job's local {other}"
                ));
            }
        }
        if !steps
            .iter()
            .any(|(_, owner, _, vars)| owner == function && vars.iter().any(|v| v == local))
        {
            wrong.push(format!("no step of {function} holds its own local {local}"));
        }
    }
    assert!(
        wrong.is_empty(),
        "{failure} ({}): {wrong:#?}\ncalls: {calls:?}\nsteps: {steps:?}",
        shell.interpreter
    );
}

/// Control: `f; g` in the foreground.
pub fn check_foreground_calls_keep_their_frames(shell: &Shell) {
    check_two_calls_keep_their_frames(shell, "f; g", "foreground calls share a frame");
}

/// `f & g & wait`: `g` starts while `f` sleeps, so their events interleave
/// on the one inherited trace descriptor, and no wire event names its
/// producer.
pub fn check_background_jobs_keep_their_frames(shell: &Shell) {
    check_two_calls_keep_their_frames(shell, "f & g & wait", DEFECT_BACKGROUND_JOBS_SHARE_A_FRAME);
}

pub const DEFECT_EVENTS_AFTER_EXIT: &str =
    "DEFECT STILL PRESENT: a background job that outlives the script writes events after EXIT";

/// A recorded background subshell that outlives the script (it sleeps 1 s;
/// the script exits at once) and then runs a command. The recorder must
/// write EXIT exactly once, as the last event of the stream, however the
/// script ends. The recorder is run the way the launcher runs it, with FD 3
/// on a file; `run_recorder` returns only when every holder of the captured
/// stdout and stderr has closed them, so the stream is complete when it is
/// read. With `drain_first`, the script waits for the job before it exits
/// (the control).
fn check_exit_is_last_with_a_late_job(shell: &Shell, drain_first: bool, failure: &str) {
    let dir = TempDir::new().expect("failed to create temp dir");
    let marker = dir.path().join("late-job-ran");
    let script = dir.path().join("late_job.sh");
    std::fs::write(
        &script,
        format!(
            "( sleep 1; x=late; echo \"$x\" > '{}' ) &\n{}exit 0\n",
            marker.display(),
            if drain_first { "wait\n" } else { "" }
        ),
    )
    .expect("write the script");
    let run = run_recorder(shell, &script);
    // Fixture: the late job ran to its end, the script exited 0, and exactly
    // one EXIT was written.
    assert!(
        marker.exists(),
        "fixture: the background job did not run; stderr={}",
        run.stderr
    );
    assert_eq!(
        run.status,
        Some(0),
        "fixture: recorder status; stderr={}",
        run.stderr
    );
    let exits = run.events.iter().filter(|l| l.starts_with("EXIT ")).count();
    assert_eq!(
        exits,
        1,
        "fixture: exactly one EXIT; stream:\n{}",
        run.events.join("\n")
    );
    // The property.
    assert_eq!(
        run.events.last().map(String::as_str),
        Some("EXIT code=0"),
        "{failure} ({}); stream:\n{}",
        shell.interpreter,
        run.events.join("\n")
    );
}

/// Control: the script waits for its background job before it exits.
pub fn check_exit_is_last_when_the_job_is_waited_for(shell: &Shell) {
    check_exit_is_last_with_a_late_job(shell, true, "EXIT is not last after a waited-for job");
}

pub fn check_exit_is_last_when_a_job_outlives_the_script(shell: &Shell) {
    check_exit_is_last_with_a_late_job(shell, false, DEFECT_EVENTS_AFTER_EXIT);
}

// ---------------------------------------------------------------------------
// Variable listings
// ---------------------------------------------------------------------------
//
// Each recorder captures the script's variables at a step without asking the
// shell for every variable it has (bash-recorder/recorder.sh and
// zsh-recorder/recorder.zsh, "Variable capture"). A selection variable
// makes it take a full listing at every step instead, the
// way both recorders worked before, which is the reference: every other way
// must record exactly the same events, step by step.

/// The stderr line a recorder prints, when its selection variable is set,
/// to name the listing it used.
fn listing_line(shell: &Shell) -> String {
    if shell.interpreter == "bash" {
        "recorder.sh: variable listing: ".to_string()
    } else {
        "recorder.zsh: variable listing: ".to_string()
    }
}

/// The name of each recorder's selection variable.
fn listing_env(shell: &Shell) -> &'static str {
    if shell.interpreter == "bash" {
        "_CT_BASH_RECORDER_VAR_LISTING"
    } else {
        "_CT_ZSH_RECORDER_VAR_LISTING"
    }
}

/// Record `stem` with the variable listing `listing` selected, and return
/// the run together with the listing the recorder says it used. The line
/// that names it is taken out of `stderr`.
pub fn record_with_listing(shell: &Shell, stem: &str, listing: &str) -> (RecorderRun, String) {
    let mut run = run_recorder_with_env(
        shell,
        &shell.fixture(stem),
        &[(listing_env(shell), listing)],
    );
    let prefix = listing_line(shell);
    let mut used = Vec::new();
    let mut rest = Vec::new();
    for line in run.stderr.lines() {
        match line.strip_prefix(&prefix) {
            Some(name) => used.push(name.to_string()),
            None => rest.push(line),
        }
    }
    assert_eq!(
        used.len(),
        1,
        "{stem}: expected one `{prefix}` line on stderr with {}={listing}, got:\n{}",
        listing_env(shell),
        run.stderr
    );
    run.stderr = rest.join("\n");
    (run, used.remove(0))
}

/// Assert that recording each of `stems` with each of `listings` gives
/// exactly the events, exit status and other stderr of the reference
/// listing `full`. `expected_listing` says which listing the recorder must
/// report for a requested one on the shell under test, so that a listing
/// the shell lacks is a known fallback, not a comparison that silently
/// tested something else.
pub fn check_listings_record_what_a_full_listing_does(
    shell: &Shell,
    stems: &[&str],
    listings: &[&str],
    expected_listing: &dyn Fn(&str) -> String,
) {
    let mut var_events = 0;
    for stem in stems {
        let (reference, used) = record_with_listing(shell, stem, "full");
        assert_eq!(
            used, "full",
            "{stem}: the reference run did not take the full listing"
        );
        var_events += reference
            .events
            .iter()
            .filter(|e| e.starts_with("VAR "))
            .count();
        for listing in listings {
            let (run, used) = record_with_listing(shell, stem, listing);
            assert_eq!(
                used,
                expected_listing(listing),
                "{stem}: {listing} was requested and {used} ran"
            );
            if run.events != reference.events {
                let first = run
                    .events
                    .iter()
                    .zip(reference.events.iter())
                    .position(|(a, b)| a != b)
                    .unwrap_or(run.events.len().min(reference.events.len()));
                panic!(
                    "{stem}: the {used} listing recorded other events than the full one, from event {first}:\n  {used}: {:?}\n  full: {:?}",
                    run.events.get(first..(first + 5).min(run.events.len())),
                    reference.events.get(first..(first + 5).min(reference.events.len())),
                );
            }
            assert_eq!(
                run.status, reference.status,
                "{stem}: exit status under {used}"
            );
            assert_eq!(run.stderr, reference.stderr, "{stem}: stderr under {used}");
        }
    }
    // Some fixtures make no variable at all; the set as a whole must, or
    // the comparison compared nothing.
    assert!(
        var_events > 0,
        "no fixture recorded a VAR event; the comparison was empty"
    );
}
