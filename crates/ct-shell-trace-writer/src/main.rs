use std::ffi::{OsStr, OsString};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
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
         [--args <arg1> <arg2> ...]"
    );
    eprintln!();
    eprintln!("Reads wire protocol events from stdin and writes a CodeTracer CTFS trace.");
    eprintln!();
    eprintln!("Options:");
    eprintln!("  --out-dir <path>      Directory where trace files are written (required)");
    eprintln!("  --program <name>      Override program name (normally from START event)");
    eprintln!("  --args <arg> ...      Script arguments; must come last: every token after");
    eprintln!("                        it is the script's, even one spelled like an option");
    eprintln!("  --version, -V         Print version and exit");
    eprintln!("  --help, -h            Print this help and exit");
    eprintln!();
    eprintln!("Output: CTFS-only.  Use `ct print` from codetracer-trace-format-nim");
    eprintln!("to convert the recorded `.ct` bundle to JSON / a follow stream.");
}

/// The settings of a recording run, parsed from the command line.
#[derive(Debug, PartialEq, Eq)]
struct CliArgs {
    output_dir: PathBuf,
    /// Original `--program` bytes. The `.ct` file is named from this path;
    /// the recording itself stores the lossy UTF-8 form.
    program: OsString,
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
fn parse_cli_args(argv: &[OsString]) -> Result<CliCommand, String> {
    let mut output_dir: Option<PathBuf> = None;
    let mut program = OsString::from("unknown");
    let mut extra_args: Vec<String> = Vec::new();

    let mut tokens = argv.iter();
    while let Some(token) = tokens.next() {
        // Option names are ASCII. Values of `--out-dir` and `--program` stay
        // as `OsString` so a filesystem path keeps its original bytes.
        if token == "--version" || token == "-V" {
            return Ok(CliCommand::Version);
        } else if token == "--help" || token == "-h" {
            return Ok(CliCommand::Help);
        } else if token == "--out-dir" {
            let value = tokens.next().ok_or("--out-dir requires a value")?;
            output_dir = Some(PathBuf::from(value));
        } else if token == "--program" {
            program = tokens.next().ok_or("--program requires a value")?.clone();
        } else if token == "--args" {
            // Everything that remains belongs to the script. Arguments are
            // recording text, so bytes that are not UTF-8 become U+FFFD.
            extra_args.extend(
                tokens
                    .by_ref()
                    .map(|arg| arg.to_string_lossy().into_owned()),
            );
        } else if token == "--format" || token == "-f" {
            // `--format` was removed in the 2026-05 convention compliance pass.
            // Recorders never branch on output format — CTFS is the sole
            // output.  We reject it loudly
            // rather than ignoring it so a stale launcher / caller surfaces
            // immediately instead of silently writing the wrong format.
            return Err(
                "--format is no longer supported (CTFS is the sole output format; \
                 use `ct print` to convert the recorded .ct bundle to JSON)"
                    .to_string(),
            );
        } else {
            return Err(format!("unknown option: {}", token.to_string_lossy()));
        }
    }

    let output_dir = output_dir.ok_or("--out-dir is required")?;

    Ok(CliCommand::Run(CliArgs {
        output_dir,
        program,
        args: extra_args,
    }))
}

/// Move the finished container to the path named by the original bytes of
/// `--out-dir` and `--program`.
///
/// The CTFS writer takes paths as UTF-8 (`path_to_cstring` in
/// codetracer-trace-format `codetracer_trace_writer_nim`). A directory or
/// a program stem that is not UTF-8 is therefore opened under the lossy
/// form (`to_string_lossy`, U+FFFD for each invalid sequence). After the
/// writer has closed the container, rename it to the original `--out-dir`
/// and the original stem, which is the name the launchers look for.
///
/// When the lossy directory did not exist before this run, remove it if
/// the rename left it empty, so a recording does not leave a second
/// folder behind.
///
/// https://doc.rust-lang.org/std/path/struct.Path.html#method.file_stem
/// https://doc.rust-lang.org/std/ffi/struct.OsStr.html#method.to_string_lossy
fn place_trace_at_original_path(
    output_dir: &Path,
    program: &OsStr,
    program_text: &str,
    lossy_dir_existed: bool,
) -> io::Result<()> {
    let original_stem = Path::new(program)
        .file_stem()
        .unwrap_or_else(|| OsStr::new("unknown"));
    let lossy_stem = Path::new(program_text)
        .file_stem()
        .unwrap_or_else(|| OsStr::new("unknown"));
    let lossy_dir = PathBuf::from(output_dir.to_string_lossy().into_owned());

    let mut written_name = lossy_stem.to_os_string();
    written_name.push(".ct");
    let written = lossy_dir.join(&written_name);

    let mut final_name = original_stem.to_os_string();
    final_name.push(".ct");
    let dest = output_dir.join(&final_name);

    if written != dest {
        fs::rename(&written, &dest)?;
        if lossy_dir != output_dir && !lossy_dir_existed {
            // Best-effort: leave the directory if something else is in it.
            let _ = fs::remove_dir(&lossy_dir);
        }
    }
    Ok(())
}

fn main() {
    // `std::env::args` panics when an argument is not UTF-8. Keep argv as
    // `OsString`: `--out-dir` is a filesystem path and must keep its
    // original bytes, or a folder named with `$'\x80'` would be written as
    // a different folder. `--program` keeps its bytes for the `.ct` name.
    // Only text that is written into the recording (`--program` as stored
    // in the trace, and `--args`) is converted with U+FFFD, the same
    // replacement `read_event_line` applies in wire_protocol.rs.
    // https://doc.rust-lang.org/std/ffi/struct.OsString.html
    // https://doc.rust-lang.org/std/ffi/struct.OsStr.html#method.to_string_lossy
    let argv: Vec<OsString> = std::env::args_os().skip(1).collect();
    let cli = match parse_cli_args(&argv) {
        Ok(CliCommand::Run(c)) => c,
        Ok(CliCommand::Version) => {
            println!("ct-shell-trace-writer {}", env!("CARGO_PKG_VERSION"));
            return;
        }
        Ok(CliCommand::Help) => {
            print_usage();
            return;
        }
        Err(e) => {
            eprintln!("ct-shell-trace-writer: error: {e}");
            print_usage();
            process::exit(1);
        }
    };

    // Ensure the output directory exists. The CTFS writer opens the
    // container under the lossy UTF-8 form of this path, so remember
    // whether that other directory was already there: a later cleanup
    // must not remove a folder the caller already had.
    let lossy_output_dir = PathBuf::from(cli.output_dir.to_string_lossy().into_owned());
    let lossy_dir_existed = lossy_output_dir.exists();
    if let Err(e) = fs::create_dir_all(&cli.output_dir) {
        eprintln!(
            "ct-shell-trace-writer: error: failed to create output directory '{}': {}",
            cli.output_dir.display(),
            e
        );
        process::exit(1);
    }
    // The CTFS writer opens `<lossy --out-dir>/<lossy stem>.ct`. When
    // `--out-dir` is not UTF-8 that directory is a different path, and it
    // must exist before the container is created.
    if lossy_output_dir != cli.output_dir {
        if let Err(e) = fs::create_dir_all(&lossy_output_dir) {
            eprintln!(
                "ct-shell-trace-writer: error: failed to create output directory '{}': {}",
                lossy_output_dir.display(),
                e
            );
            process::exit(1);
        }
    }

    let program_text = cli.program.to_string_lossy().into_owned();
    let mut bridge = TraceBridge::new(&cli.output_dir, &program_text, &cli.args);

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
            // (for instance `<out-dir>/<script>.ct` is a directory). Nothing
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
                process::exit(1);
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
    // knows, since a caller testing for `<script>.ct` cannot tell a fresh
    // container from one a previous run left in the same directory.
    if let Err(e) = bridge.finish() {
        eprintln!("ct-shell-trace-writer: error: {e}");
        process::exit(1);
    }

    if let Err(e) = place_trace_at_original_path(
        &cli.output_dir,
        &cli.program,
        &program_text,
        lossy_dir_existed,
    ) {
        eprintln!(
            "ct-shell-trace-writer: error: failed to place the trace at the original path: {e}"
        );
        process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn argv(tokens: &[&str]) -> Vec<OsString> {
        tokens.iter().map(|t| OsString::from(*t)).collect()
    }

    fn run(output_dir: &str, program: &str, args: &[&str]) -> CliCommand {
        CliCommand::Run(CliArgs {
            output_dir: PathBuf::from(output_dir),
            program: OsString::from(program),
            args: args.iter().map(|t| t.to_string()).collect(),
        })
    }

    #[test]
    fn help_and_version_flags_after_args_are_script_arguments() {
        for flag in ["-h", "--help", "-V", "--version"] {
            assert_eq!(
                parse_cli_args(&argv(&["--out-dir", "o", "--program", "p", "--args", flag])),
                Ok(run("o", "p", &[flag])),
                "`--args {flag}`"
            );
        }
    }

    #[test]
    fn every_token_after_args_is_kept_verbatim() {
        assert_eq!(
            parse_cli_args(&argv(&[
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
            parse_cli_args(&argv(&["--out-dir", "o", "--args"])),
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
                parse_cli_args(&argv(&[flag])),
                Ok(expected),
                "`{flag}` alone"
            );
        }
        assert_eq!(
            parse_cli_args(&argv(&["--out-dir", "o", "-V", "--args", "-h"])),
            Ok(CliCommand::Version)
        );
        assert_eq!(
            parse_cli_args(&argv(&["--program", "p", "--help", "--args", "x"])),
            Ok(CliCommand::Help)
        );
    }

    #[test]
    fn first_of_help_and_version_wins() {
        assert_eq!(
            parse_cli_args(&argv(&["--help", "--version"])),
            Ok(CliCommand::Help)
        );
        assert_eq!(
            parse_cli_args(&argv(&["-V", "-h"])),
            Ok(CliCommand::Version)
        );
    }

    #[test]
    fn options_parse_without_args() {
        assert_eq!(
            parse_cli_args(&argv(&["--program", "p", "--out-dir", "o"])),
            Ok(run("o", "p", &[]))
        );
    }

    #[test]
    fn errors_are_reported() {
        assert_eq!(
            parse_cli_args(&argv(&[])),
            Err("--out-dir is required".to_string())
        );
        assert_eq!(
            parse_cli_args(&argv(&["--args", "-h"])),
            Err("--out-dir is required".to_string())
        );
        assert_eq!(
            parse_cli_args(&argv(&["--out-dir"])),
            Err("--out-dir requires a value".to_string())
        );
        assert_eq!(
            parse_cli_args(&argv(&["--out-dir", "o", "--program"])),
            Err("--program requires a value".to_string())
        );
        assert_eq!(
            parse_cli_args(&argv(&["--out-dir", "o", "--bogus"])),
            Err("unknown option: --bogus".to_string())
        );
        for flag in ["--format", "-f"] {
            let err = parse_cli_args(&argv(&[flag, "json", "--out-dir", "o"]))
                .expect_err("--format must be rejected");
            assert!(err.contains("--format is no longer supported"), "{err}");
        }
    }

    /// An option that takes a value consumes the next token whatever it is,
    /// as before: `--program --help` names a program called `--help`.
    #[test]
    fn option_values_are_not_reinterpreted() {
        assert_eq!(
            parse_cli_args(&argv(&["--out-dir", "o", "--program", "--help"])),
            Ok(run("o", "--help", &[]))
        );
    }

    /// `--out-dir` is a filesystem path: a byte that is not UTF-8 must stay
    /// in the `PathBuf`, not become U+FFFD.
    #[cfg(unix)]
    #[test]
    fn out_dir_keeps_bytes_that_are_not_utf8() {
        use std::os::unix::ffi::{OsStrExt, OsStringExt};

        let mut dir = b"/tmp/out".to_vec();
        dir.push(0x80);
        let argv = vec![OsString::from("--out-dir"), OsString::from_vec(dir.clone())];
        match parse_cli_args(&argv).expect("parse") {
            CliCommand::Run(cli) => {
                assert_eq!(cli.output_dir.as_os_str().as_bytes(), dir.as_slice());
            }
            other => panic!("expected a recording run, got {other:?}"),
        }
    }
}
