// The recording tests run the `ct-shell-trace-writer` cargo built for them,
// never another build the launchers' lookup would prefer.
//
// codetracer-pm issue
// `2026-11-15-shell-recorder-tests-run-a-leftover-release-writer-instead-of-the-one-they-just-built`:
// the launchers look for the writer on `PATH`, then under
// `$CARGO_TARGET_DIR`, then in `target/release` before `target/debug`. The
// tests only build the debug profile, so a release binary left by an
// earlier `just build` was what they recorded with, however old, and
// nothing in their output said so. They now name the writer to the
// launcher (`common::launcher_command`) and print which one it is.
//
// The test recreates the issue's conditions and then runs one recording
// test as a child process of this test binary, the way `cargo test` runs it:
// no `CARGO_TARGET_DIR`, no writer on `PATH`, and an executable stand-in at
// the launcher's own `../target/release/ct-shell-trace-writer`. Its
// assertions, one per claim of the issue:
//
// 1. the stand-in did not run (it would have written a marker file);
// 2. the recording test passed, with the writer built for this run;
// 3. the recording test's output names that writer, exactly.
//
// A positive control comes first: the same launcher, in the same
// environment but not told which writer to run, does run the stand-in. So
// the stand-in is where the lookup finds it, and (1) is a claim about the
// tests, not about a stand-in nothing would reach.
//
// Why a stand-in, and why in a scratch tree. The stand-in is a fake writer:
// a real release build of older sources cannot be produced in a test (it
// takes minutes, and it is not older), and the property under test is which
// file the launcher executes, not what an old writer would record. It is put
// in a scratch copy of the launcher directories rather than in this
// checkout's `target/release`, because that directory holds the developer's
// own release build and the output of the release build edge of `repro.nim`;
// replacing it, even briefly, would break a concurrent build, and a test
// killed before restoring it would leave the stand-in behind as a fresh
// binary cargo does not rebuild. The launchers resolve `target/` relative to
// their own directory, so the copy sees exactly the layout the issue
// describes. Because the tree is private to the test, it cannot disturb the
// recording tests that run in parallel with it.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use tempfile::TempDir;

mod common;
use common::Shell;

const WRITER: &str = "ct-shell-trace-writer";
const STAND_IN_MESSAGE: &str = "stand-in at target/release ran";

/// The recording test the child process runs, for each shell. They are
/// ordinary tests too: a plain `cargo test` runs them like any other.
const INNER_TESTS: [(&Shell, &str); 2] = [
    (&common::BASH, "records_exit_zero_with_bash"),
    (&common::ZSH, "records_exit_zero_with_zsh"),
];

#[test]
fn records_exit_zero_with_bash() {
    assert_records_exit_zero(&common::BASH);
}

#[test]
fn records_exit_zero_with_zsh() {
    assert_records_exit_zero(&common::ZSH);
}

/// Record the `exit_zero` fixture through `shell`'s launcher, as the
/// recording tests do, and check that the recording succeeded.
fn assert_records_exit_zero(shell: &Shell) {
    let (out, output) = common::run_launcher(shell, &shell.fixture("exit_zero"));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(
        output.status.code(),
        Some(0),
        "{} launcher failed on exit_zero: stderr={stderr}",
        shell.interpreter
    );
    assert_eq!(String::from_utf8_lossy(&output.stdout), "working\n");
    let trace = out.path().join(common::TRACE_CONTAINER);
    assert!(
        trace.is_file(),
        "{} launcher wrote no {}; stderr={stderr}",
        shell.interpreter,
        trace.display()
    );
}

#[test]
fn test_recording_tests_do_not_run_a_leftover_release_writer() {
    for (shell, inner_test) in INNER_TESTS {
        check_shell(shell, inner_test);
    }
}

fn check_shell(shell: &Shell, inner_test: &str) {
    let scratch = TempDir::new().expect("failed to create the scratch tree");
    let markers = TempDir::new().expect("failed to create the marker dir");
    let marker = markers.path().join("stand-in-ran");
    copy_launcher_tree(scratch.path());
    install_stand_in(scratch.path(), &marker);
    let env = issue_environment();

    // Positive control: not told which writer to run, the launcher finds
    // and runs the stand-in.
    let control_out = TempDir::new().expect("failed to create temp dir");
    let control = launcher_without_override(shell, scratch.path(), &env)
        .args([
            "--out-dir",
            control_out.path().to_str().unwrap(),
            shell.fixture("exit_zero").to_str().unwrap(),
        ])
        .output()
        .expect("failed to run the launcher");
    let control_stderr = String::from_utf8_lossy(&control.stderr);
    assert!(
        marker.exists() && control_stderr.contains(STAND_IN_MESSAGE),
        "control: the {} launcher's lookup should have run the stand-in at {}, \
         status {:?}, stderr={control_stderr}",
        shell.interpreter,
        scratch.path().join("target/release").join(WRITER).display(),
        control.status
    );
    std::fs::remove_file(&marker).expect("failed to remove the marker");

    // The recording test, in the same environment.
    let child = run_inner_test(inner_test, scratch.path(), &env);
    let stdout = String::from_utf8_lossy(&child.stdout);
    let stderr = String::from_utf8_lossy(&child.stderr);

    assert!(
        !marker.exists(),
        "{inner_test} ran the stand-in writer left in target/release\n\
         stdout={stdout}\nstderr={stderr}"
    );
    assert!(
        child.status.success() && stdout.contains("test result: ok. 1 passed"),
        "{inner_test} did not pass with the writer built for it: status {:?}\n\
         stdout={stdout}\nstderr={stderr}",
        child.status
    );
    let announcement = format!(
        "{} launcher records with the ct-shell-trace-writer at {}\n",
        shell.interpreter,
        common::built_writer().display()
    );
    assert!(
        stdout.contains(&announcement) || stderr.contains(&announcement),
        "{inner_test}'s output must name the writer it ran ({announcement:?})\n\
         stdout={stdout}\nstderr={stderr}"
    );
}

/// Copy the launcher directories, and the `VERSION` file the launchers
/// read, into `root`, so that `root/target/` is the target directory the
/// launchers there look in.
fn copy_launcher_tree(root: &Path) {
    let repo = common::repo_root();
    for dir in ["bash-recorder", "zsh-recorder"] {
        let dest = root.join(dir);
        std::fs::create_dir_all(&dest).expect("failed to create a launcher dir");
        for entry in std::fs::read_dir(repo.join(dir)).expect("failed to list a launcher dir") {
            let path = entry.expect("failed to read a launcher dir entry").path();
            assert!(
                path.is_file(),
                "{} is not a file; the launcher directories are flat",
                path.display()
            );
            // `fs::copy` keeps the permission bits, so the entry points stay
            // executable.
            std::fs::copy(&path, dest.join(path.file_name().unwrap()))
                .expect("failed to copy a launcher file");
        }
    }
    std::fs::copy(repo.join("VERSION"), root.join("VERSION")).expect("failed to copy VERSION");
}

/// An executable stand-in at `root/target/release/ct-shell-trace-writer`
/// that creates `marker`, says so on stderr and fails.
fn install_stand_in(root: &Path, marker: &Path) {
    let release = root.join("target/release");
    std::fs::create_dir_all(&release).expect("failed to create target/release");
    let marker = marker.to_str().expect("UTF-8 marker path");
    assert!(
        !marker.contains('\''),
        "the marker path is quoted with single quotes"
    );
    let stand_in = release.join(WRITER);
    std::fs::write(
        &stand_in,
        format!("#!/bin/sh\n: > '{marker}'\necho '{STAND_IN_MESSAGE}' >&2\nexit 3\n"),
    )
    .expect("failed to write the stand-in");
    set_executable(&stand_in);
}

#[cfg(unix)]
fn set_executable(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
        .expect("failed to make the stand-in executable");
}

/// Windows has no executable bit; the shell that runs the launchers there
/// decides from the `#!` line.
#[cfg(not(unix))]
fn set_executable(_path: &Path) {}

/// The environment of the issue, as changes to the inherited one: no
/// `CARGO_TARGET_DIR`, no writer named to either launcher, and no
/// directory on `PATH` that holds a writer. `None` removes a variable.
fn issue_environment() -> Vec<(&'static str, Option<OsString>)> {
    let inherited = std::env::var_os("PATH").unwrap_or_default();
    let path = std::env::join_paths(
        std::env::split_paths(&inherited).filter(|dir| !dir.join(WRITER).exists()),
    )
    .expect("PATH entries must be joinable");
    vec![
        ("CARGO_TARGET_DIR", None),
        (common::BASH.writer_env, None),
        (common::ZSH.writer_env, None),
        (common::LAUNCHER_ROOT_ENV, None),
        ("PATH", Some(path)),
    ]
}

fn apply(command: &mut Command, env: &[(&str, Option<OsString>)]) {
    for (name, value) in env {
        match value {
            Some(value) => command.env(name, value),
            None => command.env_remove(name),
        };
    }
}

/// `shell`'s launcher in `root`, started with `env` and no writer named.
fn launcher_without_override(
    shell: &Shell,
    root: &Path,
    env: &[(&str, Option<OsString>)],
) -> Command {
    let mut command = Command::new(shell.interpreter);
    command.arg(root.join(shell.launcher));
    apply(&mut command, env);
    command
}

/// Run the test `name` of this test binary, alone and with its output
/// shown, with the launchers taken from `root` and `env` applied.
fn run_inner_test(name: &str, root: &Path, env: &[(&str, Option<OsString>)]) -> Output {
    let this_binary: PathBuf = std::env::current_exe().expect("no current test binary");
    let mut command = Command::new(this_binary);
    command.args([name, "--exact", "--nocapture", "--test-threads=1"]);
    apply(&mut command, env);
    command.env(common::LAUNCHER_ROOT_ENV, root);
    command.output().expect("failed to run the recording test")
}

/// A writer override that names no executable file fails the recording,
/// naming the variable and its value, rather than falling back to the
/// lookup (which would bring a leftover writer back without a word). The
/// script does not run.
#[test]
fn test_launcher_refuses_an_override_that_names_no_executable() {
    for shell in [&common::BASH, &common::ZSH] {
        let dir = TempDir::new().expect("failed to create temp dir");
        let not_executable = dir.path().join("not-executable");
        std::fs::write(&not_executable, "#!/bin/sh\nexit 0\n").expect("failed to write a file");
        let missing = dir.path().join("missing");
        for bad in [&missing, &not_executable, &dir.path().to_path_buf()] {
            let bad = bad.to_str().expect("UTF-8 path");
            let (out, output) = common::run_launcher_with_env(
                shell,
                &shell.fixture("exit_zero"),
                &[(shell.writer_env, bad)],
            );
            let stderr = String::from_utf8_lossy(&output.stderr);
            assert_eq!(
                output.status.code(),
                Some(1),
                "{} launcher with {}={bad}: stderr={stderr}",
                shell.interpreter,
                shell.writer_env
            );
            assert!(
                stderr.contains(&format!(
                    "Error: {}={bad} does not name an executable file",
                    shell.writer_env
                )),
                "{} launcher must name the bad override: stderr={stderr}",
                shell.interpreter
            );
            assert_eq!(
                String::from_utf8_lossy(&output.stdout),
                "",
                "the script must not run"
            );
            let left: Vec<_> = std::fs::read_dir(out.path())
                .expect("failed to read the output dir")
                .collect();
            assert!(left.is_empty(), "no recording may be written: {left:?}");
        }
    }
}

/// An override with no directory part names a file in the launcher's
/// current directory, and that file is what runs: the launcher must not
/// hand the bare name to the shell, which would look it up on `PATH`
/// instead. The file here is a wrapper that leaves a marker and then runs
/// the writer built for this test run, so the recording succeeds only if
/// the wrapper ran.
#[test]
fn test_launcher_runs_a_relative_override_from_the_current_directory() {
    const NAME: &str = "writer-in-cwd";
    for shell in [&common::BASH, &common::ZSH] {
        let cwd = TempDir::new().expect("failed to create temp dir");
        let markers = TempDir::new().expect("failed to create the marker dir");
        let marker = markers.path().join("wrapper-ran");
        let marker_str = marker.to_str().expect("UTF-8 marker path");
        let writer = common::built_writer().to_str().expect("UTF-8 writer path");
        assert!(
            !marker_str.contains('\'') && !writer.contains('\''),
            "the paths are quoted with single quotes"
        );
        let wrapper = cwd.path().join(NAME);
        std::fs::write(
            &wrapper,
            format!("#!/bin/sh\n: > '{marker_str}'\nexec '{writer}' \"$@\"\n"),
        )
        .expect("failed to write the wrapper");
        set_executable(&wrapper);

        let out = TempDir::new().expect("failed to create temp dir");
        let output = common::launcher_command(shell)
            .current_dir(cwd.path())
            .env(shell.writer_env, NAME)
            .args([
                "--out-dir",
                out.path().to_str().unwrap(),
                shell.fixture("exit_zero").to_str().unwrap(),
            ])
            .output()
            .expect("failed to run the launcher");
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert_eq!(
            output.status.code(),
            Some(0),
            "{} launcher with {}={NAME}: stderr={stderr}",
            shell.interpreter,
            shell.writer_env
        );
        assert!(
            marker.exists(),
            "{} launcher did not run ./{NAME}: stderr={stderr}",
            shell.interpreter
        );
        assert!(
            out.path().join(common::TRACE_CONTAINER).is_file(),
            "{} launcher wrote no trace: stderr={stderr}",
            shell.interpreter
        );
    }
}
