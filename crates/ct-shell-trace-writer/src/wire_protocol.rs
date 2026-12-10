// Wire protocol parser for shell trace events.
//
// The wire protocol is a line-oriented text format where each line represents
// one event. Format: `TYPE key=value key=value ...`
//
// Whitespace separates the event type and the pairs. It is the space, the
// tab, the newline and the carriage return, and no other character
// (`is_wire_whitespace`): not the other characters Unicode counts as
// whitespace, such as U+00A0 NO-BREAK SPACE, which a value written unquoted
// may hold.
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

/// Whether `c` is whitespace to the wire protocol: the space, the tab, the
/// newline or the carriage return, and no other character.
///
/// Whitespace separates the event type and the pairs, ends a key and an
/// unquoted value, and is trimmed from either end of a line. It is not
/// `char::is_whitespace`, the Unicode `White_Space` property, which also
/// holds the vertical tab, the form feed and non-ASCII spaces such as
/// U+00A0 NO-BREAK SPACE and U+202F NARROW NO-BREAK SPACE; nor
/// `char::is_ascii_whitespace`, which also holds the form feed. A producer
/// need not quote a value holding those, and the recorders do not always:
/// they quote a value when the shell's `[[:space:]]` matches in it, which in
/// the C locale matches no byte of a multibyte character, and in glibc's
/// UTF-8 locales leaves out U+0085, U+00A0, U+2007 and U+202F. Such a value
/// arrives unquoted and must be read whole.
/// See: https://doc.rust-lang.org/std/primitive.char.html#method.is_whitespace
/// and https://www.unicode.org/Public/UCD/latest/ucd/PropList.txt (`White_Space`).
fn is_wire_whitespace(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r')
}

/// Parse a sequence of `key=value` pairs from the remainder of a line.
///
/// Values may be unquoted (up to the first whitespace, `is_wire_whitespace`)
/// or double-quoted (holding any character). Inside quoted values, `\"`
/// produces a literal `"`, `\\` produces `\` and `\n` produces a newline;
/// any other backslash is kept with the character after it.
pub fn parse_key_values(rest: &str) -> Result<HashMap<String, String>, ParseError> {
    let mut map = HashMap::new();
    let chars: Vec<char> = rest.chars().collect();
    let len = chars.len();
    let mut i = 0;

    while i < len {
        // Skip whitespace
        while i < len && is_wire_whitespace(chars[i]) {
            i += 1;
        }
        if i >= len {
            break;
        }

        // Read key (up to '=')
        let key_start = i;
        while i < len && chars[i] != '=' && !is_wire_whitespace(chars[i]) {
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
            while i < len && !is_wire_whitespace(chars[i]) {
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

/// Parse one line of the wire protocol into a `WireEvent`.
///
/// A line that is empty once whitespace (`is_wire_whitespace`) is trimmed
/// from it is `ParseError::EmptyLine`.
pub fn parse_line(line: &str) -> Result<WireEvent, ParseError> {
    let line = line.trim_matches(is_wire_whitespace);
    if line.is_empty() {
        return Err(ParseError::EmptyLine);
    }

    // Split into event type and the rest
    let (event_type, rest) = match line.find(is_wire_whitespace) {
        Some(pos) => (&line[..pos], &line[pos..]),
        None => (line, ""),
    };

    let kv = parse_key_values(rest)?;

    match event_type {
        "START" => {
            let program = require_field(&kv, "program")?;
            let shell = require_field(&kv, "shell")?;
            let shell_version = kv.get("shell_version").cloned();
            Ok(WireEvent::Start {
                program,
                shell,
                shell_version,
            })
        }
        "PATH" => {
            let file = require_field(&kv, "file")?;
            Ok(WireEvent::Path { file })
        }
        "FUNC" => {
            let name = require_field(&kv, "name")?;
            let file = require_field(&kv, "file")?;
            let line = require_int_field(&kv, "line")?;
            Ok(WireEvent::Func { name, file, line })
        }
        "STEP" => {
            let file = require_field(&kv, "file")?;
            let line = require_int_field(&kv, "line")?;
            Ok(WireEvent::Step { file, line })
        }
        "CALL" => {
            let name = require_field(&kv, "name")?;
            Ok(WireEvent::Call { name })
        }
        "ARG" => {
            // ARG lines stage one positional argument for the next CALL event.
            // See WireEvent::Arg for the full contract.
            let name = require_field(&kv, "name")?;
            let value = require_field(&kv, "value")?;
            let type_flag = kv.get("type").cloned().unwrap_or_else(|| "s".to_string());
            Ok(WireEvent::Arg {
                name,
                value,
                type_flag,
            })
        }
        "VAR" => {
            let name = require_field(&kv, "name")?;
            let value = require_field(&kv, "value")?;
            let type_flag = kv.get("type").cloned().unwrap_or_else(|| "s".to_string());
            Ok(WireEvent::Var {
                name,
                value,
                type_flag,
            })
        }
        "WRITE" => {
            let content = require_field(&kv, "content")?;
            Ok(WireEvent::Write { content })
        }
        "RETURN" => {
            let status = require_int_field(&kv, "status")?;
            Ok(WireEvent::Return { status })
        }
        "EXIT" => {
            let code = require_int_field(&kv, "code")?;
            Ok(WireEvent::Exit { code })
        }
        "ERROR" => {
            let cmd = require_field(&kv, "cmd")?;
            let status = require_int_field(&kv, "status")?;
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

    // The protocol's whitespace is the space, the tab, the newline and the
    // carriage return, and nothing else: only those end a bare value, end a
    // key or the event type, or are trimmed from the line. The recorders
    // quote a value when the shell's `[[:space:]]` matches in it, which in
    // the C locale matches no byte of a multibyte character, and in glibc's
    // UTF-8 locales leaves out U+0085, U+00A0, U+2007 and U+202F; so values
    // holding these characters reach the writer bare (a thousands separator
    // under `LC_NUMERIC=fr_FR.UTF-8` is U+202F; text from a web page often
    // holds U+00A0). Read up to `char::is_whitespace`, the Unicode
    // `White_Space` property, such a value was cut short or read as empty,
    // or left a malformed pair that dropped its line: a dropped `START`
    // loses the whole recording.

    /// Every character `char::is_whitespace` accepts except the four the
    /// protocol separates on: the ASCII vertical tab and form feed (which
    /// the recorders quote anyway, and which another producer may write
    /// bare), U+0085, U+00A0, U+1680, U+2000 to U+200A, U+2028, U+2029,
    /// U+202F, U+205F and U+3000.
    /// See: https://www.unicode.org/Public/UCD/latest/ucd/PropList.txt
    /// (`White_Space`) and
    /// https://doc.rust-lang.org/std/primitive.char.html#method.is_whitespace
    fn whitespace_that_does_not_separate() -> Vec<char> {
        let chars: Vec<char> = (0..=u32::from(char::MAX))
            .filter_map(char::from_u32)
            .filter(|&c| c.is_whitespace() && !matches!(c, ' ' | '\t' | '\n' | '\r'))
            .collect();
        // The ones a recorder writes bare in a UTF-8 locale too must be
        // among them, or the tests below would check less than they claim.
        for expected in ['\u{0085}', '\u{00A0}', '\u{2007}', '\u{202F}'] {
            assert!(
                chars.contains(&expected),
                "U+{:04X} is not `char::is_whitespace`",
                u32::from(expected)
            );
        }
        chars
    }

    /// One line of each event that carries text, with `text` written bare
    /// in every text field (and in a path, at its end), paired with the
    /// event the line must parse to.
    fn lines_with_bare_text(text: &str) -> Vec<(String, WireEvent)> {
        let path = format!("/tmp/{text}");
        vec![
            (
                format!("START p=1 seq=1 program={path} shell=bash shell_version=5.2.21"),
                WireEvent::Start {
                    program: path.clone(),
                    shell: "bash".to_string(),
                    shell_version: Some("5.2.21".to_string()),
                },
            ),
            (
                format!("PATH p=1 seq=2 file={path}"),
                WireEvent::Path { file: path.clone() },
            ),
            (
                format!("FUNC p=1 seq=3 name={text} file={path} line=3"),
                WireEvent::Func {
                    name: text.to_string(),
                    file: path.clone(),
                    line: 3,
                },
            ),
            (
                format!("STEP p=1 seq=4 file={path} line=4"),
                WireEvent::Step {
                    file: path.clone(),
                    line: 4,
                },
            ),
            (
                format!("ARG p=1 seq=5 name=1 value={text} type=s"),
                WireEvent::Arg {
                    name: "1".to_string(),
                    value: text.to_string(),
                    type_flag: "s".to_string(),
                },
            ),
            (
                format!("CALL p=1 seq=6 name={text}"),
                WireEvent::Call {
                    name: text.to_string(),
                },
            ),
            (
                format!("VAR p=1 seq=7 name=x value={text} type=s"),
                WireEvent::Var {
                    name: "x".to_string(),
                    value: text.to_string(),
                    type_flag: "s".to_string(),
                },
            ),
            (
                format!("WRITE p=1 seq=8 content={text}"),
                WireEvent::Write {
                    content: text.to_string(),
                },
            ),
            (
                format!("ERROR p=1 seq=9 cmd={text} status=1"),
                WireEvent::Error {
                    cmd: text.to_string(),
                    status: 1,
                },
            ),
        ]
    }

    /// A bare value holding a no-break space is read whole, as the line
    /// text and as the bytes `x=$'a\xc2\xa0b'` puts on the wire. It was
    /// read as `a`, followed by the malformed pair `b type=s`, and the line
    /// was dropped.
    #[test]
    fn test_parse_bare_value_with_no_break_space() {
        let expected = WireEvent::Var {
            name: "x".to_string(),
            value: "a\u{00A0}b".to_string(),
            type_flag: "s".to_string(),
        };
        assert_eq!(
            parse_line("VAR name=x value=a\u{00A0}b type=s"),
            Ok(expected.clone())
        );

        let mut reader = io::BufReader::new(&b"VAR name=x value=a\xc2\xa0b type=s\n"[..]);
        let line = read_event_line(&mut reader, &mut Vec::new())
            .unwrap()
            .unwrap();
        assert_eq!(parse_line(&line), Ok(expected));
    }

    /// Every other `White_Space` character is part of a bare value, in
    /// every field that carries text: inside it, as the whole of it, and at
    /// either end of it, also where it ends the line.
    #[test]
    fn test_parse_bare_text_holding_whitespace_that_does_not_separate() {
        for ws in whitespace_that_does_not_separate() {
            for text in [format!("a{ws}b"), ws.to_string(), format!("{ws}a{ws}")] {
                for (line, expected) in lines_with_bare_text(&text) {
                    assert_eq!(
                        parse_line(&line),
                        Ok(expected),
                        "U+{:04X} in {line:?}",
                        u32::from(ws)
                    );
                }
            }
        }
    }

    /// Nor does such a character end a key or the event type, or make a
    /// line blank: a line of nothing else is not an event of any type.
    #[test]
    fn test_whitespace_that_does_not_separate_ends_no_key_or_event_type() {
        for ws in whitespace_that_does_not_separate() {
            let key = format!("{ws}k{ws}");
            assert_eq!(
                parse_key_values(&format!("{key}=v x=y")),
                Ok(HashMap::from([
                    (key, "v".to_string()),
                    ("x".to_string(), "y".to_string()),
                ])),
                "U+{:04X} around a key",
                u32::from(ws)
            );
            for line in [format!("EXIT{ws}code=0"), format!("{ws}EXIT code=0")] {
                let event_type = line.split(' ').next().unwrap().to_string();
                assert_eq!(
                    parse_line(&line),
                    Err(ParseError::UnknownEventType(event_type)),
                    "U+{:04X} in {line:?}",
                    u32::from(ws)
                );
            }
            assert_eq!(
                parse_line(&ws.to_string()),
                Err(ParseError::UnknownEventType(ws.to_string())),
                "a line of U+{:04X} alone",
                u32::from(ws)
            );
        }
    }

    /// The four separators still separate the event type and the pairs,
    /// any number of them in a row, and are trimmed from either end of the
    /// line; a line of nothing else is blank.
    #[test]
    fn test_parse_ascii_whitespace_separates() {
        assert_eq!(
            parse_line("\t\r\n VAR\tname=x \t\r\nvalue=1  type=i \t\r\n"),
            Ok(WireEvent::Var {
                name: "x".to_string(),
                value: "1".to_string(),
                type_flag: "i".to_string(),
            })
        );
        assert_eq!(
            parse_line("WRITE content=a\tb"),
            Err(ParseError::MalformedKeyValue("b".to_string()))
        );
        assert_eq!(parse_line(" \t\r\n"), Err(ParseError::EmptyLine));
    }
}
