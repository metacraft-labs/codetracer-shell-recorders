// Wire protocol parser for shell trace events.
//
// The wire protocol is a line-oriented text format where each line represents
// one event. Format: `TYPE key=value key=value ...`
//
// An unquoted value ends at the first whitespace. A value containing
// whitespace, a double quote or a backslash must be written double-quoted,
// with `"` escaped as \" and `\` as \\ inside the quotes. This holds for
// every value, including the paths (`START program=`, `PATH file=`,
// `FUNC file=`, `STEP file=`) and function names (`FUNC name=`,
// `CALL name=`) the recorders emit: a path or a name may contain any of
// these characters. The protocol is one event per line, so a newline in a
// value (a variable's value, a multi-line command text) is written as \n
// inside the quotes; the recorders escape `\` first, so a backslash
// followed by `n` in a value arrives as \\n and stays two characters. Any
// other character after a backslash is kept together with the backslash.
//
// Every line also names its producer, the shell process that wrote it:
// `p=<pid>` (`$BASHPID` in Bash, `$sysparams[pid]` in Zsh) and `seq=<n>`,
// the line's number among the lines that process wrote, from 1. A subshell
// (a background job, a `$(...)`, a pipeline element) writes to the same
// descriptor as the shell that started it, so without these the lines of
// two concurrent shells cannot be told apart. The first line of a subshell
// adds `pp=<pid>`, the producer it was started from, and `ps=<n>`, the
// `seq` of that producer's last line before the subshell was started, so
// that the writer can start it where it was forked even when its first
// line is read after a later call of its parent's. The recorders put
// them right after the type (`STEP p=4242 seq=7 file=... line=3`), so that
// a line cut short by another shell's write keeps its own producer; the
// parser takes them from anywhere among the other keys all the same. A line
// without them belongs to the shell that wrote `START` (see
// `trace_bridge::producers`).
//
// The stream is bytes, not text: a value is sent as the shell holds it, and
// a shell value need not be UTF-8 (`$'\x80'`). `read_event_line` decodes
// each line with every invalid UTF-8 sequence replaced by U+FFFD, the form
// a trace String can hold, so such a value does not end the stream.

use std::collections::HashMap;
use std::fmt;
use std::io::{self, BufRead};

/// Read the next event line from `reader` into `buf`, and return it without
/// its line terminator (`\n`, or `\r\n`, as `BufRead::lines` strips), or
/// `None` at the end of the stream.
///
/// Unlike `BufRead::lines`, a line that is not valid UTF-8 is not an error:
/// each invalid sequence is replaced by U+FFFD (`String::from_utf8_lossy`).
/// The recorders send values as the shell holds them, and one invalid byte
/// in a variable's value must not end the recording.
/// See: https://doc.rust-lang.org/std/string/struct.String.html#method.from_utf8_lossy
pub fn read_event_line<R: BufRead>(
    reader: &mut R,
    buf: &mut Vec<u8>,
) -> io::Result<Option<String>> {
    buf.clear();
    if reader.read_until(b'\n', buf)? == 0 {
        return Ok(None);
    }
    if buf.last() == Some(&b'\n') {
        buf.pop();
        if buf.last() == Some(&b'\r') {
            buf.pop();
        }
    }
    Ok(Some(String::from_utf8_lossy(buf).into_owned()))
}

/// All event types that can appear in the wire protocol.
#[derive(Debug, Clone, PartialEq)]
pub enum WireEvent {
    Start {
        program: String,
        shell: String,
        shell_version: Option<String>,
    },
    Path {
        file: String,
    },
    Func {
        name: String,
        file: String,
        line: i64,
    },
    Step {
        file: String,
        line: i64,
    },
    Call {
        name: String,
    },
    /// One positional argument staged for the *next* `CALL` event.
    ///
    /// The recorder shell scripts emit one `ARG` line per shell positional
    /// parameter (`$1`, `$2`, ...) immediately before the `CALL` event for a
    /// shell function invocation, so the trace bridge can stage them via
    /// `TraceWriter::arg(name, value)` and pass the resulting
    /// `FullValueRecord` vec into `register_call(fid, args)`.  Mirrors the
    /// canonical CTFS call-arg staging pattern used by every other audited
    /// recorder (Ruby 1.21 / Python 1.27 / Move 1.46 / Cairo 1.50 / etc.).
    Arg {
        name: String,
        value: String,
        type_flag: String,
    },
    Var {
        name: String,
        value: String,
        type_flag: String,
    },
    Write {
        content: String,
    },
    Return {
        status: i64,
    },
    Exit {
        code: i64,
    },
    Error {
        cmd: String,
        status: i64,
    },
}

/// Errors that can occur while parsing a wire protocol line.
#[derive(Debug, Clone, PartialEq)]
pub enum ParseError {
    EmptyLine,
    UnknownEventType(String),
    MissingField(String),
    InvalidNumber { field: String, value: String },
    MalformedKeyValue(String),
    UnterminatedQuote,
}

impl fmt::Display for ParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ParseError::EmptyLine => write!(f, "empty line"),
            ParseError::UnknownEventType(t) => write!(f, "unknown event type: {t}"),
            ParseError::MissingField(field) => write!(f, "missing required field: {field}"),
            ParseError::InvalidNumber { field, value } => {
                write!(f, "invalid number for field '{field}': '{value}'")
            }
            ParseError::MalformedKeyValue(s) => write!(f, "malformed key=value pair: {s}"),
            ParseError::UnterminatedQuote => write!(f, "unterminated quoted value"),
        }
    }
}

impl std::error::Error for ParseError {}

/// Parse a sequence of `key=value` pairs from the remainder of a line.
///
/// Values may be unquoted (no spaces) or double-quoted (spaces allowed).
/// Inside quoted values, `\"` produces a literal `"`, `\\` produces `\` and
/// `\n` produces a newline; any other backslash is kept with the character
/// after it.
pub fn parse_key_values(rest: &str) -> Result<HashMap<String, String>, ParseError> {
    let mut map = HashMap::new();
    let chars: Vec<char> = rest.chars().collect();
    let len = chars.len();
    let mut i = 0;

    while i < len {
        // Skip whitespace
        while i < len && chars[i].is_whitespace() {
            i += 1;
        }
        if i >= len {
            break;
        }

        // Read key (up to '=')
        let key_start = i;
        while i < len && chars[i] != '=' && !chars[i].is_whitespace() {
            i += 1;
        }
        if i >= len || chars[i] != '=' {
            let fragment: String = chars[key_start..].iter().collect();
            return Err(ParseError::MalformedKeyValue(fragment));
        }
        let key: String = chars[key_start..i].iter().collect();
        i += 1; // skip '='

        // Read value
        if i >= len {
            // key= with no value -> empty string
            map.insert(key, String::new());
            continue;
        }

        if chars[i] == '"' {
            // Quoted value
            i += 1; // skip opening quote
            let mut value = String::new();
            loop {
                if i >= len {
                    return Err(ParseError::UnterminatedQuote);
                }
                if chars[i] == '\\' && i + 1 < len {
                    match chars[i + 1] {
                        '"' => {
                            value.push('"');
                            i += 2;
                        }
                        '\\' => {
                            value.push('\\');
                            i += 2;
                        }
                        'n' => {
                            value.push('\n');
                            i += 2;
                        }
                        other => {
                            value.push('\\');
                            value.push(other);
                            i += 2;
                        }
                    }
                } else if chars[i] == '"' {
                    i += 1; // skip closing quote
                    break;
                } else {
                    value.push(chars[i]);
                    i += 1;
                }
            }
            map.insert(key, value);
        } else {
            // Unquoted value (until next whitespace)
            let val_start = i;
            while i < len && !chars[i].is_whitespace() {
                i += 1;
            }
            let value: String = chars[val_start..i].iter().collect();
            map.insert(key, value);
        }
    }

    Ok(map)
}

/// Helper to extract a required field from the key-value map.
fn require_field(kv: &HashMap<String, String>, field: &str) -> Result<String, ParseError> {
    kv.get(field)
        .cloned()
        .ok_or_else(|| ParseError::MissingField(field.to_string()))
}

/// Helper to parse a required integer field.
fn require_int_field(kv: &HashMap<String, String>, field: &str) -> Result<i64, ParseError> {
    let s = require_field(kv, field)?;
    s.parse::<i64>().map_err(|_| ParseError::InvalidNumber {
        field: field.to_string(),
        value: s,
    })
}

/// The producer of an event line: the shell process that wrote it.
///
/// See the module comment for the `p=`, `seq=` and `pp=` keys.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Producer {
    /// `p=`: the process id of the shell that wrote the line.
    pub pid: u64,
    /// `seq=`: the line's number among the lines this process wrote,
    /// counted from 1.
    pub seq: u64,
    /// `pp=`: on the first line of a subshell, the process id of the
    /// producer it was started from.
    pub parent: Option<u64>,
    /// `ps=`: with `pp=`, the `seq` of the parent's last line before the
    /// subshell was started: where in the parent's lines it was forked.
    pub fork_seq: Option<u64>,
}

/// One parsed line: the event and, when the line names it, its producer.
#[derive(Debug, Clone, PartialEq)]
pub struct WireRecord {
    pub producer: Option<Producer>,
    pub event: WireEvent,
}

/// Helper to parse an optional non-negative integer field.
fn optional_u64_field(
    kv: &HashMap<String, String>,
    field: &str,
) -> Result<Option<u64>, ParseError> {
    match kv.get(field) {
        None => Ok(None),
        Some(s) => s
            .parse::<u64>()
            .map(Some)
            .map_err(|_| ParseError::InvalidNumber {
                field: field.to_string(),
                value: s.clone(),
            }),
    }
}

/// The producer fields of a line, if it has them.
///
/// `p` and `seq` come together: a line with only one of them is refused
/// rather than guessed at, and so is `pp` without `p`. `seq` counts from 1.
fn parse_producer(kv: &HashMap<String, String>) -> Result<Option<Producer>, ParseError> {
    let pid = optional_u64_field(kv, "p")?;
    let seq = optional_u64_field(kv, "seq")?;
    let parent = optional_u64_field(kv, "pp")?;
    let fork_seq = optional_u64_field(kv, "ps")?;
    if fork_seq.is_some() && parent.is_none() {
        return Err(ParseError::MissingField("pp".to_string()));
    }
    match (pid, seq) {
        (None, None) if parent.is_none() => Ok(None),
        (None, _) => Err(ParseError::MissingField("p".to_string())),
        (Some(_), None) => Err(ParseError::MissingField("seq".to_string())),
        (Some(_), Some(0)) => Err(ParseError::InvalidNumber {
            field: "seq".to_string(),
            value: "0".to_string(),
        }),
        (Some(pid), Some(seq)) => Ok(Some(Producer {
            pid,
            seq,
            parent,
            fork_seq,
        })),
    }
}

/// Parse one line of the wire protocol into a `WireEvent`, leaving out its
/// producer (see [`parse_record`]).
pub fn parse_line(line: &str) -> Result<WireEvent, ParseError> {
    parse_record(line).map(|record| record.event)
}

/// Parse one line of the wire protocol into its event and its producer.
pub fn parse_record(line: &str) -> Result<WireRecord, ParseError> {
    let line = line.trim();
    if line.is_empty() {
        return Err(ParseError::EmptyLine);
    }

    // Split into event type and the rest
    let (event_type, rest) = match line.find(char::is_whitespace) {
        Some(pos) => (&line[..pos], &line[pos..]),
        None => (line, ""),
    };

    let kv = parse_key_values(rest)?;
    let event = parse_event(event_type, &kv)?;
    let producer = parse_producer(&kv)?;
    Ok(WireRecord { producer, event })
}

/// Build the event of type `event_type` from the key-value pairs of its line.
fn parse_event(event_type: &str, kv: &HashMap<String, String>) -> Result<WireEvent, ParseError> {
    match event_type {
        "START" => {
            let program = require_field(kv, "program")?;
            let shell = require_field(kv, "shell")?;
            let shell_version = kv.get("shell_version").cloned();
            Ok(WireEvent::Start {
                program,
                shell,
                shell_version,
            })
        }
        "PATH" => {
            let file = require_field(kv, "file")?;
            Ok(WireEvent::Path { file })
        }
        "FUNC" => {
            let name = require_field(kv, "name")?;
            let file = require_field(kv, "file")?;
            let line = require_int_field(kv, "line")?;
            Ok(WireEvent::Func { name, file, line })
        }
        "STEP" => {
            let file = require_field(kv, "file")?;
            let line = require_int_field(kv, "line")?;
            Ok(WireEvent::Step { file, line })
        }
        "CALL" => {
            let name = require_field(kv, "name")?;
            Ok(WireEvent::Call { name })
        }
        "ARG" => {
            // ARG lines stage one positional argument for the next CALL event.
            // See WireEvent::Arg for the full contract.
            let name = require_field(kv, "name")?;
            let value = require_field(kv, "value")?;
            let type_flag = kv.get("type").cloned().unwrap_or_else(|| "s".to_string());
            Ok(WireEvent::Arg {
                name,
                value,
                type_flag,
            })
        }
        "VAR" => {
            let name = require_field(kv, "name")?;
            let value = require_field(kv, "value")?;
            let type_flag = kv.get("type").cloned().unwrap_or_else(|| "s".to_string());
            Ok(WireEvent::Var {
                name,
                value,
                type_flag,
            })
        }
        "WRITE" => {
            let content = require_field(kv, "content")?;
            Ok(WireEvent::Write { content })
        }
        "RETURN" => {
            let status = require_int_field(kv, "status")?;
            Ok(WireEvent::Return { status })
        }
        "EXIT" => {
            let code = require_int_field(kv, "code")?;
            Ok(WireEvent::Exit { code })
        }
        "ERROR" => {
            let cmd = require_field(kv, "cmd")?;
            let status = require_int_field(kv, "status")?;
            Ok(WireEvent::Error { cmd, status })
        }
        other => Err(ParseError::UnknownEventType(other.to_string())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_start_event() {
        let event =
            parse_line("START program=/path/to/script.sh shell=bash shell_version=5.2.0").unwrap();
        assert_eq!(
            event,
            WireEvent::Start {
                program: "/path/to/script.sh".to_string(),
                shell: "bash".to_string(),
                shell_version: Some("5.2.0".to_string()),
            }
        );

        // Without shell_version
        let event2 = parse_line("START program=/my/script.sh shell=zsh").unwrap();
        assert_eq!(
            event2,
            WireEvent::Start {
                program: "/my/script.sh".to_string(),
                shell: "zsh".to_string(),
                shell_version: None,
            }
        );
    }

    #[test]
    fn test_parse_path_event() {
        let event = parse_line("PATH file=/some/dir/source.sh").unwrap();
        assert_eq!(
            event,
            WireEvent::Path {
                file: "/some/dir/source.sh".to_string()
            }
        );
    }

    #[test]
    fn test_parse_func_event() {
        let event = parse_line("FUNC name=my_function file=/path/to/source.sh line=10").unwrap();
        assert_eq!(
            event,
            WireEvent::Func {
                name: "my_function".to_string(),
                file: "/path/to/source.sh".to_string(),
                line: 10,
            }
        );
    }

    #[test]
    fn test_parse_step_event() {
        let event = parse_line("STEP file=/foo/bar.sh line=42").unwrap();
        assert_eq!(
            event,
            WireEvent::Step {
                file: "/foo/bar.sh".to_string(),
                line: 42,
            }
        );
    }

    /// Paths and function names are quoted like any other value
    /// (codetracer-pm issue
    /// `2026-11-15-shell-recorders-cannot-record-a-script-whose-path-contains-a-space`):
    /// a space, a tab, a `"` and a `\` reach the event whole.
    #[test]
    fn test_parse_quoted_paths_and_names() {
        let path = "/tmp/my scripts/we\"ird\\dir/tab\there.sh";
        let quoted = "\"/tmp/my scripts/we\\\"ird\\\\dir/tab\there.sh\"";

        assert_eq!(
            parse_line(&format!(
                "START program={quoted} shell=bash shell_version=5.2.0"
            ))
            .unwrap(),
            WireEvent::Start {
                program: path.to_string(),
                shell: "bash".to_string(),
                shell_version: Some("5.2.0".to_string()),
            }
        );
        assert_eq!(
            parse_line(&format!("PATH file={quoted}")).unwrap(),
            WireEvent::Path {
                file: path.to_string()
            }
        );
        assert_eq!(
            parse_line(&format!("STEP file={quoted} line=3")).unwrap(),
            WireEvent::Step {
                file: path.to_string(),
                line: 3,
            }
        );
        assert_eq!(
            parse_line(&format!(
                r#"FUNC name="my \"odd\\ func" file={quoted} line=2"#
            ))
            .unwrap(),
            WireEvent::Func {
                name: r#"my "odd\ func"#.to_string(),
                file: path.to_string(),
                line: 2,
            }
        );
        assert_eq!(
            parse_line(r#"CALL name="my \"odd\\ func""#).unwrap(),
            WireEvent::Call {
                name: r#"my "odd\ func"#.to_string(),
            }
        );

        // The failure the quoting prevents: unquoted, the path ends at the
        // space and the rest of it is a malformed pair.
        assert!(matches!(
            parse_line("STEP file=/tmp/my scripts/deploy.sh line=3").unwrap_err(),
            ParseError::MalformedKeyValue(_)
        ));
    }

    #[test]
    fn test_parse_call_return_sequence() {
        let call = parse_line("CALL name=do_something").unwrap();
        assert_eq!(
            call,
            WireEvent::Call {
                name: "do_something".to_string()
            }
        );

        let ret = parse_line("RETURN status=0").unwrap();
        assert_eq!(ret, WireEvent::Return { status: 0 });

        let ret_nonzero = parse_line("RETURN status=127").unwrap();
        assert_eq!(ret_nonzero, WireEvent::Return { status: 127 });
    }

    #[test]
    fn test_parse_var_with_types() {
        // Integer type
        let var_int = parse_line("VAR name=count value=42 type=i").unwrap();
        assert_eq!(
            var_int,
            WireEvent::Var {
                name: "count".to_string(),
                value: "42".to_string(),
                type_flag: "i".to_string(),
            }
        );

        // String type (explicit)
        let var_str = parse_line("VAR name=greeting value=hello type=s").unwrap();
        assert_eq!(
            var_str,
            WireEvent::Var {
                name: "greeting".to_string(),
                value: "hello".to_string(),
                type_flag: "s".to_string(),
            }
        );

        // Float type
        let var_float = parse_line("VAR name=pi value=3.14 type=F").unwrap();
        assert_eq!(
            var_float,
            WireEvent::Var {
                name: "pi".to_string(),
                value: "3.14".to_string(),
                type_flag: "F".to_string(),
            }
        );

        // Seq (indexed array)
        let var_seq = parse_line(r#"VAR name=arr value="(1 2 3)" type=a"#).unwrap();
        assert_eq!(
            var_seq,
            WireEvent::Var {
                name: "arr".to_string(),
                value: "(1 2 3)".to_string(),
                type_flag: "a".to_string(),
            }
        );

        // TableKind (associative array)
        let var_assoc = parse_line(r#"VAR name=map value="([a]=1 [b]=2)" type=A"#).unwrap();
        assert_eq!(
            var_assoc,
            WireEvent::Var {
                name: "map".to_string(),
                value: "([a]=1 [b]=2)".to_string(),
                type_flag: "A".to_string(),
            }
        );

        // Default type (no type key -> String)
        let var_default = parse_line("VAR name=x value=stuff").unwrap();
        assert_eq!(
            var_default,
            WireEvent::Var {
                name: "x".to_string(),
                value: "stuff".to_string(),
                type_flag: "s".to_string(),
            }
        );
    }

    #[test]
    fn test_parse_write_event() {
        let event = parse_line(r#"WRITE content="hello world""#).unwrap();
        assert_eq!(
            event,
            WireEvent::Write {
                content: "hello world".to_string()
            }
        );
    }

    #[test]
    fn test_parse_exit_event() {
        let event = parse_line("EXIT code=0").unwrap();
        assert_eq!(event, WireEvent::Exit { code: 0 });

        let event2 = parse_line("EXIT code=1").unwrap();
        assert_eq!(event2, WireEvent::Exit { code: 1 });
    }

    #[test]
    fn test_parse_error_event() {
        let event = parse_line(r#"ERROR cmd="false" status=1"#).unwrap();
        assert_eq!(
            event,
            WireEvent::Error {
                cmd: "false".to_string(),
                status: 1,
            }
        );

        // cmd with spaces
        let event2 = parse_line(r#"ERROR cmd="ls /nonexistent" status=2"#).unwrap();
        assert_eq!(
            event2,
            WireEvent::Error {
                cmd: "ls /nonexistent".to_string(),
                status: 2,
            }
        );
    }

    #[test]
    fn test_parse_quoted_value() {
        // Value with spaces
        let event = parse_line(r#"VAR name=msg value="hello world" type=s"#).unwrap();
        assert_eq!(
            event,
            WireEvent::Var {
                name: "msg".to_string(),
                value: "hello world".to_string(),
                type_flag: "s".to_string(),
            }
        );

        // Value with escaped quotes
        let event2 = parse_line(r#"VAR name=msg value="he said \"hi\"" type=s"#).unwrap();
        assert_eq!(
            event2,
            WireEvent::Var {
                name: "msg".to_string(),
                value: r#"he said "hi""#.to_string(),
                type_flag: "s".to_string(),
            }
        );

        // Value with escaped backslash
        let event3 = parse_line(r#"VAR name=path value="C:\\Users\\test" type=s"#).unwrap();
        assert_eq!(
            event3,
            WireEvent::Var {
                name: "path".to_string(),
                value: r"C:\Users\test".to_string(),
                type_flag: "s".to_string(),
            }
        );
    }

    // Codetracer-pm issue
    // `2026-11-15-shell-recorders-record-string-values-in-declare-p-quoting-instead-of-the-value`:
    // a value with a newline must reach the trace, and the line protocol
    // cannot carry a raw one. Spec `Recording-Backends/Shell-Recorder.md`,
    // "Wire Protocol (FD 3)", "Value Quoting": a newline is written `\n`
    // inside the double quotes.
    #[test]
    fn test_parse_quoted_newline_escape() {
        let event = parse_line(r#"VAR name=multi value="line1\nline2" type=s"#).unwrap();
        assert_eq!(
            event,
            WireEvent::Var {
                name: "multi".to_string(),
                value: "line1\nline2".to_string(),
                type_flag: "s".to_string(),
            }
        );

        // A command text over several lines, and newlines at either end.
        assert_eq!(
            parse_line(r#"ERROR cmd="\nfalse\n&& true\n" status=1"#).unwrap(),
            WireEvent::Error {
                cmd: "\nfalse\n&& true\n".to_string(),
                status: 1,
            }
        );
    }

    // The recorders escape `\` before they escape a newline, so `\\n` on
    // the wire is a backslash followed by the letter `n`, never a newline;
    // and `\\` followed by `\n` is a backslash and then a newline.
    #[test]
    fn test_parse_escaped_backslash_before_n_is_not_a_newline() {
        assert_eq!(
            parse_line(r#"WRITE content="C:\\new\\name""#).unwrap(),
            WireEvent::Write {
                content: r"C:\new\name".to_string(),
            }
        );
        assert_eq!(
            parse_line(r#"WRITE content="end\\\nnext""#).unwrap(),
            WireEvent::Write {
                content: "end\\\nnext".to_string(),
            }
        );
        // An escape the protocol does not define keeps its backslash.
        assert_eq!(
            parse_line(r#"WRITE content="tab\there""#).unwrap(),
            WireEvent::Write {
                content: r"tab\there".to_string(),
            }
        );
    }

    // A value that is not UTF-8 reaches the writer as raw bytes now that the
    // recorders send a variable's value instead of the shell's `$'...'`
    // spelling of it. The line is decoded lossily, and the lines after it
    // are still read.
    #[test]
    fn test_read_event_line_replaces_invalid_utf8_and_goes_on() {
        let input: &[u8] =
            b"VAR name=c value=\x80\xff type=s\nSTEP file=/a.sh line=2\r\nEXIT code=0";
        let mut reader = io::BufReader::new(input);
        let mut buf = Vec::new();
        let first = read_event_line(&mut reader, &mut buf).unwrap().unwrap();
        assert_eq!(first, "VAR name=c value=\u{FFFD}\u{FFFD} type=s");
        assert_eq!(
            parse_line(&first).unwrap(),
            WireEvent::Var {
                name: "c".to_string(),
                value: "\u{FFFD}\u{FFFD}".to_string(),
                type_flag: "s".to_string(),
            }
        );
        assert_eq!(
            read_event_line(&mut reader, &mut buf).unwrap().as_deref(),
            Some("STEP file=/a.sh line=2")
        );
        // The last line needs no terminator.
        assert_eq!(
            read_event_line(&mut reader, &mut buf).unwrap().as_deref(),
            Some("EXIT code=0")
        );
        assert_eq!(read_event_line(&mut reader, &mut buf).unwrap(), None);
    }

    #[test]
    fn test_parse_arg_event() {
        // ARG event with explicit type
        let event = parse_line("ARG name=arg0 value=hello type=s").unwrap();
        assert_eq!(
            event,
            WireEvent::Arg {
                name: "arg0".to_string(),
                value: "hello".to_string(),
                type_flag: "s".to_string(),
            }
        );

        // ARG event with integer
        let event_int = parse_line("ARG name=count value=42 type=i").unwrap();
        assert_eq!(
            event_int,
            WireEvent::Arg {
                name: "count".to_string(),
                value: "42".to_string(),
                type_flag: "i".to_string(),
            }
        );

        // ARG event with quoted spaces
        let event_quoted = parse_line(r#"ARG name=arg1 value="hello world""#).unwrap();
        assert_eq!(
            event_quoted,
            WireEvent::Arg {
                name: "arg1".to_string(),
                value: "hello world".to_string(),
                // Default flag is "s"
                type_flag: "s".to_string(),
            }
        );
    }

    #[test]
    fn test_parse_record_names_the_producer() {
        assert_eq!(
            parse_record("STEP p=4242 seq=7 file=/a.sh line=3").unwrap(),
            WireRecord {
                producer: Some(Producer {
                    pid: 4242,
                    seq: 7,
                    parent: None,
                    fork_seq: None,
                }),
                event: WireEvent::Step {
                    file: "/a.sh".to_string(),
                    line: 3
                },
            }
        );
        // The first line of a subshell names its parent; the keys may stand
        // anywhere, and a quoted value that looks like them is a value.
        assert_eq!(
            parse_record(r#"VAR p=5 name=x value="p=1 seq=2" seq=1 type=s pp=4242"#).unwrap(),
            WireRecord {
                producer: Some(Producer {
                    pid: 5,
                    seq: 1,
                    parent: Some(4242),
                    fork_seq: None,
                }),
                event: WireEvent::Var {
                    name: "x".to_string(),
                    value: "p=1 seq=2".to_string(),
                    type_flag: "s".to_string(),
                },
            }
        );
        // `ps=`, where in its parent's lines the subshell was started.
        assert_eq!(
            parse_record("CALL p=5 seq=1 pp=4242 ps=17 name=f")
                .unwrap()
                .producer,
            Some(Producer {
                pid: 5,
                seq: 1,
                parent: Some(4242),
                fork_seq: Some(17),
            })
        );
        // A line without them names no producer, and `parse_line` leaves
        // them out.
        assert_eq!(
            parse_record("EXIT code=0").unwrap(),
            WireRecord {
                producer: None,
                event: WireEvent::Exit { code: 0 }
            }
        );
        assert_eq!(
            parse_line("RETURN status=1 p=9 seq=3").unwrap(),
            WireEvent::Return { status: 1 }
        );
    }

    #[test]
    fn test_parse_record_refuses_partial_producer_fields() {
        assert_eq!(
            parse_record("EXIT code=0 p=9").unwrap_err(),
            ParseError::MissingField("seq".to_string())
        );
        assert_eq!(
            parse_record("EXIT code=0 seq=1").unwrap_err(),
            ParseError::MissingField("p".to_string())
        );
        assert_eq!(
            parse_record("EXIT code=0 pp=1").unwrap_err(),
            ParseError::MissingField("p".to_string())
        );
        assert_eq!(
            parse_record("EXIT code=0 p=9 seq=1 ps=3").unwrap_err(),
            ParseError::MissingField("pp".to_string())
        );
        for line in [
            "EXIT code=0 p=9 seq=0",
            "EXIT code=0 p=x seq=1",
            "EXIT code=0 p=9 seq=-1",
            "EXIT code=0 p=9 seq=1 pp=",
            "EXIT code=0 p=9 seq=1 pp=3 ps=x",
        ] {
            assert!(
                matches!(
                    parse_record(line).unwrap_err(),
                    ParseError::InvalidNumber { .. }
                ),
                "{line}"
            );
        }
    }

    #[test]
    fn test_parse_invalid_line() {
        // Empty line
        assert_eq!(parse_line("").unwrap_err(), ParseError::EmptyLine);
        assert_eq!(parse_line("   ").unwrap_err(), ParseError::EmptyLine);

        // Unknown event type
        assert!(matches!(
            parse_line("UNKNOWN foo=bar").unwrap_err(),
            ParseError::UnknownEventType(_)
        ));

        // Missing required field
        assert!(matches!(
            parse_line("STEP file=/foo.sh").unwrap_err(),
            ParseError::MissingField(ref f) if f == "line"
        ));

        // Invalid number
        assert!(matches!(
            parse_line("STEP file=/foo.sh line=abc").unwrap_err(),
            ParseError::InvalidNumber { .. }
        ));

        // Malformed key=value (no equals sign)
        assert!(matches!(
            parse_line("STEP badtoken").unwrap_err(),
            ParseError::MalformedKeyValue(_)
        ));

        // Unterminated quote
        assert!(matches!(
            parse_line(r#"WRITE content="unterminated"#).unwrap_err(),
            ParseError::UnterminatedQuote
        ));
    }
}
