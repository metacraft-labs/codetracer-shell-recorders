use std::ffi::{OsStr, OsString};
use std::fs;
use std::io;
use std::path::PathBuf;
use std::process;

use ct_shell_trace_writer::trace_bridge::TraceBridge;
use ct_shell_trace_writer::wire_protocol;

// CTFS-only.  The shell recorders always write the canonical CTFS `.ct`
// container, with no output-format choice, like every CodeTracer recorder.
// The previous `--format binary|json` flag was removed in the 2026-05 convention
// compliance pass; conversion to JSON for debugging or golden snapshots is
// the job of `ct print` from `codetracer-trace-format-nim`.

fn print_usage() {
    eprintln!(
        "Usage: ct-shell-trace-writer --out-dir <path> [--program <name>] \
         [--workdir <path>] [--args <arg1> <arg2> ...]"
    );
    eprintln!();
    eprintln!("Reads wire protocol events from stdin and writes a CodeTracer CTFS trace:");
    eprintln!("<out-dir>/trace.ct, the recorded sources under <out-dir>/files/, and");
    eprintln!("<out-dir>/symbols.json.");
    eprintln!();
    eprintln!("Options:");
    eprintln!("  --out-dir <path>      Directory where trace files are written (required)");
    eprintln!("  --program <name>      Override program name (normally from START event)");
    eprintln!("  --workdir <path>      Working directory to record (default: the writer's own)");
    eprintln!("  --args <arg> ...      Script arguments; must come last: every token after");
    eprintln!("                        it is the script's, even one spelled like an option");
    eprintln!("  --version, -V         Print version and exit");
    eprintln!("  --help, -h            Print this help and exit");
    eprintln!();
    eprintln!("Output: CTFS-only.  Use `ct print` from codetracer-trace-format-nim");
    eprintln!("to convert the recorded trace.ct to JSON / a follow stream.");
}

/// The settings of a recording run, parsed from the command line.
#[derive(Debug, PartialEq, Eq)]
struct CliArgs {
    output_dir: PathBuf,
    program: String,
    /// The working directory `--workdir` names, if given.
    workdir: Option<PathBuf>,
    args: Vec<String>,
}

/// What the command line asks the writer to do.
#[derive(Debug, PartialEq, Eq)]
enum CliCommand {
    /// Read the event stream and write a trace.
    Run(CliArgs),
    /// Print the usage text and exit 0.
    Help,
    /// Print the version line and exit 0.
    Version,
}

/// Parse the writer's command line, without the program name (`argv[1..]`).
///
/// Options are read left to right. `--args` ends them: every token after it
/// is an argument of the recorded script, recorded as `$1`, `$2`, ... and
/// never interpreted, even when it spells one of the writer's own options.
/// The launchers rely on this, since they pass the script's arguments
/// verbatim after `--args`: after the script path, everything on the
/// launcher's command line belongs to the script. `--help` / `-h` and
/// `--version` / `-V` are therefore honoured only among the options before
/// `--args`, and the first one seen wins; neither needs `--out-dir`.
///
/// The tokens are the operating system's, not necessarily UTF-8. A
/// `--workdir` is taken as it is, and one that is not UTF-8 is left out of
/// the trace later, with a warning (`TraceBridge::set_workdir`). The program
/// and the script's arguments are recorded as text, so one that is not UTF-8
/// is an error rather than a value recorded wrongly. So is an `--out-dir`
/// that is not UTF-8: the trace writer library takes the container's path
/// as text, converting it with replacement characters, so it would look
/// for a directory of another name and fail with a misleading error.
fn parse_cli_args(argv: &[OsString]) -> Result<CliCommand, String> {
    let mut output_dir: Option<PathBuf> = None;
    let mut program = String::from("unknown");
    let mut workdir: Option<PathBuf> = None;
    let mut extra_args: Vec<String> = Vec::new();

    let mut tokens = argv.iter();
    while let Some(token) = tokens.next() {
        match token.to_str() {
            Some("--version" | "-V") => return Ok(CliCommand::Version),
            Some("--help" | "-h") => return Ok(CliCommand::Help),
            Some("--out-dir") => {
                let value = tokens.next().ok_or("--out-dir requires a value")?;
                output_dir = Some(PathBuf::from(utf8_text(value, "--out-dir")?));
            }
            Some("--program") => {
                let value = tokens.next().ok_or("--program requires a value")?;
                program = utf8_text(value, "--program")?;
            }
            Some("--workdir") => {
                let value = tokens.next().ok_or("--workdir requires a value")?;
                workdir = Some(PathBuf::from(value));
            }
            Some("--args") => {
                // Everything that remains belongs to the script.
                for value in tokens.by_ref() {
                    extra_args.push(utf8_text(value, "a script argument")?);
                }
            }
            // `--format` was removed in the 2026-05 convention compliance pass.
            // Recorders never branch on output format — CTFS is the sole
            // output.  We reject it loudly
            // rather than ignoring it so a stale launcher / caller surfaces
            // immediately instead of silently writing the wrong format.
            Some("--format" | "-f") => {
                return Err(
                    "--format is no longer supported (CTFS is the sole output format; \
                     use `ct print` to convert the recorded .ct bundle to JSON)"
                        .to_string(),
                );
            }
            _ => {
                return Err(format!("unknown option: {}", token.to_string_lossy()));
            }
        }
    }

    let output_dir = output_dir.ok_or("--out-dir is required")?;

    Ok(CliCommand::Run(CliArgs {
        output_dir,
        program,
        workdir,
        args: extra_args,
    }))
}

/// `value` as text, or an error naming it as `what` when it is not UTF-8.
fn utf8_text(value: &OsStr, what: &str) -> Result<String, String> {
    value
        .to_str()
        .map(str::to_owned)
        .ok_or_else(|| format!("{what} is not UTF-8: {}", value.to_string_lossy()))
}

/// Exit with `run`'s status. `process::exit` runs no destructors, so it is
/// called only here, once `run` has returned and dropped everything it
/// held: the trace bridge removes its staging directory when it is dropped
/// after a failed run.
fn main() {
    process::exit(run());
}

/// The writer's work: parse the command line, read the event stream, write
/// the trace. Returns the process exit status: 0 when the trace was written
/// (or help or the version was printed), 1 when it was not.
fn run() -> i32 {
    // `args_os`, not `args`: `args` panics on a token that is not UTF-8,
    // such as the path of a working directory named in another encoding.
    let argv: Vec<OsString> = std::env::args_os().skip(1).collect();
    let cli = match parse_cli_args(&argv) {
        Ok(CliCommand::Run(c)) => c,
        Ok(CliCommand::Version) => {
            println!("ct-shell-trace-writer {}", env!("CARGO_PKG_VERSION"));
            return 0;
        }
        Ok(CliCommand::Help) => {
            print_usage();
            return 0;
        }
        Err(e) => {
            eprintln!("ct-shell-trace-writer: error: {e}");
            print_usage();
            return 1;
        }
    };

    // Ensure the output directory exists
    if let Err(e) = fs::create_dir_all(&cli.output_dir) {
        eprintln!(
            "ct-shell-trace-writer: error: failed to create output directory '{}': {}",
            cli.output_dir.display(),
            e
        );
        return 1;
    }

    let mut bridge = TraceBridge::new(&cli.output_dir, &cli.program, &cli.args);
    // The recording's working directory: the one the caller names, or else
    // the writer's own, which a caller that starts it in the recorded
    // program's working directory leaves the same. One that cannot be read
    // (a directory removed while the writer runs), or that is not UTF-8,
    // which `meta.dat` cannot hold, is left out of `meta.dat`, with a
    // warning, rather than failing the recording.
    match cli.workdir.map_or_else(std::env::current_dir, Ok) {
        Ok(workdir) => {
            if let Err(e) = bridge.set_workdir(&workdir) {
                eprintln!("ct-shell-trace-writer: warning: {e}");
            }
        }
        Err(e) => eprintln!(
            "ct-shell-trace-writer: warning: cannot read the working directory, \
             so the trace names none: {e}"
        ),
    }

    let stdin = io::stdin();
    let mut reader = stdin.lock();
    let mut got_exit = false;
    let mut buf = Vec::new();

    for line_number in 0.. {
        let line = match wire_protocol::read_event_line(&mut reader, &mut buf) {
            Ok(Some(l)) => l,
            Ok(None) => break,
            Err(e) => {
                eprintln!(
                    "ct-shell-trace-writer: error reading stdin at line {}: {}",
                    line_number + 1,
                    e
                );
                break;
            }
        };

        let event = match wire_protocol::parse_line(&line) {
            Ok(e) => e,
            // A blank line carries no event. The parser says which lines are
            // blank, so the writer has one notion of whitespace, the wire
            // protocol's (`str::trim` would also skip a line of U+00A0).
            Err(wire_protocol::ParseError::EmptyLine) => continue,
            Err(e) => {
                eprintln!(
                    "ct-shell-trace-writer: warning: line {}: parse error: {}",
                    line_number + 1,
                    e
                );
                continue;
            }
        };

        let is_exit = matches!(event, wire_protocol::WireEvent::Exit { .. });
        let is_start = matches!(event, wire_protocol::WireEvent::Start { .. });

        if let Err(e) = bridge.handle_event(event) {
            // A failed START means the trace container could not be created
            // (for instance `<out-dir>/trace.ct` is a directory). Nothing
            // that follows can be recorded, so the run has failed: exit 1
            // rather than warn and go on to exit 0 without a trace: exit 0
            // must mean the trace was written, and a recorder that writes
            // nothing yet reports success would leave the caller with a
            // silently missing recording. Feeding the remaining events to a
            // writer that never started would only produce discard warnings.
            if is_start {
                eprintln!(
                    "ct-shell-trace-writer: error: line {}: {}",
                    line_number + 1,
                    e
                );
                return 1;
            }
            eprintln!(
                "ct-shell-trace-writer: warning: line {}: event handling error: {}",
                line_number + 1,
                e
            );
            continue;
        }

        if is_exit {
            got_exit = true;
            break;
        }
    }

    if !got_exit {
        eprintln!("ct-shell-trace-writer: warning: EOF reached without EXIT event");
    }

    // `finish` fails both when the trace could not be finalized and when no
    // trace was written at all (no START event arrived). Either way the run
    // wrote no usable trace, and exit 0 would claim it had: only the writer
    // knows, since a caller testing for `trace.ct` cannot tell a fresh
    // container from one a previous run left in the same directory.
    if let Err(e) = bridge.finish() {
        eprintln!("ct-shell-trace-writer: error: {e}");
        return 1;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn argv(tokens: &[&str]) -> Vec<String> {
        tokens.iter().map(|t| t.to_string()).collect()
    }

    /// `tokens` as the command line the writer receives.
    fn os_argv(tokens: &[&str]) -> Vec<OsString> {
        tokens.iter().map(OsString::from).collect()
    }

    fn run(output_dir: &str, program: &str, args: &[&str]) -> CliCommand {
        CliCommand::Run(CliArgs {
            output_dir: PathBuf::from(output_dir),
            program: program.to_string(),
            workdir: None,
            args: argv(args),
        })
    }

    #[test]
    fn workdir_names_the_recorded_working_directory() {
        assert_eq!(
            parse_cli_args(&os_argv(&[
                "--out-dir",
                "o",
                "--workdir",
                "/home/user/project dir",
                "--program",
                "p",
                "--args",
                "--workdir",
                "x"
            ])),
            Ok(CliCommand::Run(CliArgs {
                output_dir: PathBuf::from("o"),
                program: "p".to_string(),
                workdir: Some(PathBuf::from("/home/user/project dir")),
                args: argv(&["--workdir", "x"]),
            })),
            "--workdir before --args is the writer's; after it, the script's"
        );
        assert_eq!(
            parse_cli_args(&os_argv(&["--out-dir", "o", "--workdir"])),
            Err("--workdir requires a value".to_string())
        );
    }

    /// The working directory is taken as the operating system gives it,
    /// UTF-8 or not; the output directory, the program and the script's
    /// arguments must be text, so one that is not UTF-8 is refused by name
    /// instead of panicking (`std::env::args` would).
    #[cfg(unix)]
    #[test]
    fn tokens_that_are_not_utf8() {
        use std::os::unix::ffi::OsStrExt;
        let raw = OsStr::from_bytes(b"/tmp/cwd-\xff");
        let with = |before: &[&str], after: &[&str]| -> Vec<OsString> {
            let mut tokens = os_argv(before);
            tokens.push(raw.to_owned());
            tokens.extend(os_argv(after));
            tokens
        };

        assert_eq!(
            parse_cli_args(&with(&["--out-dir", "o", "--workdir"], &[])),
            Ok(CliCommand::Run(CliArgs {
                output_dir: PathBuf::from("o"),
                program: "unknown".to_string(),
                workdir: Some(PathBuf::from(raw)),
                args: Vec::new(),
            })),
            "a --workdir that is not UTF-8 is parsed as it is"
        );
        assert_eq!(
            parse_cli_args(&with(&["--out-dir"], &[])),
            Err("--out-dir is not UTF-8: /tmp/cwd-\u{FFFD}".to_string())
        );
        assert_eq!(
            parse_cli_args(&with(&["--out-dir", "o", "--program"], &[])),
            Err("--program is not UTF-8: /tmp/cwd-\u{FFFD}".to_string())
        );
        assert_eq!(
            parse_cli_args(&with(&["--out-dir", "o", "--args", "one"], &[])),
            Err("a script argument is not UTF-8: /tmp/cwd-\u{FFFD}".to_string())
        );
        assert_eq!(
            parse_cli_args(&with(&["--out-dir", "o"], &[])),
            Err("unknown option: /tmp/cwd-\u{FFFD}".to_string())
        );
    }

    #[test]
    fn help_and_version_flags_after_args_are_script_arguments() {
        for flag in ["-h", "--help", "-V", "--version"] {
            assert_eq!(
                parse_cli_args(&os_argv(&[
                    "--out-dir",
                    "o",
                    "--program",
                    "p",
                    "--args",
                    flag
                ])),
                Ok(run("o", "p", &[flag])),
                "`--args {flag}`"
            );
        }
    }

    #[test]
    fn every_token_after_args_is_kept_verbatim() {
        assert_eq!(
            parse_cli_args(&os_argv(&[
                "--out-dir",
                "o",
                "--args",
                "--out-dir",
                "x",
                "--format",
                "json",
                "--args",
                "",
                "-V",
                "unknown"
            ])),
            Ok(run(
                "o",
                "unknown",
                &[
                    "--out-dir",
                    "x",
                    "--format",
                    "json",
                    "--args",
                    "",
                    "-V",
                    "unknown"
                ]
            ))
        );
    }

    #[test]
    fn args_with_nothing_after_it_records_no_arguments() {
        assert_eq!(
            parse_cli_args(&os_argv(&["--out-dir", "o", "--args"])),
            Ok(run("o", "unknown", &[]))
        );
    }

    #[test]
    fn help_and_version_before_args_are_answered() {
        for (flag, expected) in [
            ("-h", CliCommand::Help),
            ("--help", CliCommand::Help),
            ("-V", CliCommand::Version),
            ("--version", CliCommand::Version),
        ] {
            assert_eq!(
                parse_cli_args(&os_argv(&[flag])),
                Ok(expected),
                "`{flag}` alone"
            );
        }
        assert_eq!(
            parse_cli_args(&os_argv(&["--out-dir", "o", "-V", "--args", "-h"])),
            Ok(CliCommand::Version)
        );
        assert_eq!(
            parse_cli_args(&os_argv(&["--program", "p", "--help", "--args", "x"])),
            Ok(CliCommand::Help)
        );
    }

    #[test]
    fn first_of_help_and_version_wins() {
        assert_eq!(
            parse_cli_args(&os_argv(&["--help", "--version"])),
            Ok(CliCommand::Help)
        );
        assert_eq!(
            parse_cli_args(&os_argv(&["-V", "-h"])),
            Ok(CliCommand::Version)
        );
    }

    #[test]
    fn options_parse_without_args() {
        assert_eq!(
            parse_cli_args(&os_argv(&["--program", "p", "--out-dir", "o"])),
            Ok(run("o", "p", &[]))
        );
    }

    #[test]
    fn errors_are_reported() {
        assert_eq!(
            parse_cli_args(&os_argv(&[])),
            Err("--out-dir is required".to_string())
        );
        assert_eq!(
            parse_cli_args(&os_argv(&["--args", "-h"])),
            Err("--out-dir is required".to_string())
        );
        assert_eq!(
            parse_cli_args(&os_argv(&["--out-dir"])),
            Err("--out-dir requires a value".to_string())
        );
        assert_eq!(
            parse_cli_args(&os_argv(&["--out-dir", "o", "--program"])),
            Err("--program requires a value".to_string())
        );
        assert_eq!(
            parse_cli_args(&os_argv(&["--out-dir", "o", "--bogus"])),
            Err("unknown option: --bogus".to_string())
        );
        for flag in ["--format", "-f"] {
            let err = parse_cli_args(&os_argv(&[flag, "json", "--out-dir", "o"]))
                .expect_err("--format must be rejected");
            assert!(err.contains("--format is no longer supported"), "{err}");
        }
    }

    /// An option that takes a value consumes the next token whatever it is,
    /// as before: `--program --help` names a program called `--help`.
    #[test]
    fn option_values_are_not_reinterpreted() {
        assert_eq!(
            parse_cli_args(&os_argv(&["--out-dir", "o", "--program", "--help"])),
            Ok(run("o", "--help", &[]))
        );
    }
}
