# codetracer-zsh-recorder

A Zsh trace recorder that captures step-by-step execution and emits the
canonical CodeTracer CTFS `.ct` container.  Architecturally identical
to the Bash recorder; see `../bash-recorder/README.md` for the wire
protocol and pipe layout — only the trap-handler implementation differs
(zsh's DEBUG/ZERR/RETURN traps + `funcstack`/`funcsourcetrace` instead
of bash's `BASH_LINENO[0]` + `FUNCNAME`).

## Usage

```zsh
codetracer-zsh-recorder --out-dir ./traces -- script.zsh arg1 arg2
codetracer-zsh-recorder --help
codetracer-zsh-recorder --version
```

Recording needs an open-files limit (`ulimit -n`) of at least 17: zsh puts
its own descriptors at 10 or above, and the recording takes up to four of them
on top of the script's. Under a lower limit `codetracer-zsh-recorder` exits 1
with a message naming the limit and runs nothing; with
`CODETRACER_ZSH_RECORDER_DISABLED` set it runs the script as usual.
`--help` and `--version` need a limit of 13.

The recorder follows the CLI conventions shared by every CodeTracer recorder:

| Convention          | Compliance                                                                     |
| ------------------- | ------------------------------------------------------------------------------ |
| Binary name         | `codetracer-zsh-recorder` (wrapper script delegates to `launcher.zsh`)         |
| `--out-dir`/`-o`    | Required (or `CODETRACER_ZSH_RECORDER_OUT_DIR`)                                |
| `--help`/`-h`       | Prints binary name + version, options, env vars, and `ct print` instructions   |
| `--version`/`-V`    | Prints `codetracer-zsh-recorder <version>` from the top-level `VERSION` file   |
| Output format       | CTFS-only — no `--format` flag; convert via `ct print` from the trace-format-nim repo |
| Env vars            | `CODETRACER_ZSH_RECORDER_OUT_DIR`, `CODETRACER_ZSH_RECORDER_DISABLED`, `CODETRACER_ZSH_RECORDER_TRACE_WRITER`          |

## Subshells and background jobs

A subshell of the script (a background job, a `$(...)`, a pipeline
element, a `( ... )`) is recorded too: it writes its events to the same
stream as the shell that started it. Every event line names the shell
process that wrote it (`$sysparams[pid]`, as `p=`, with a per-process line number
`seq=`; a subshell's first line also names the shell it was started from,
`pp=`, and that shell's last line before the fork, `ps=`), and the trace
writer records each such process as a thread of the
trace, with its own frames, written one call after another (the trace
has one call stack): the script's own shell is thread 0,
and the others are numbered 1, 2, ... in the order they first write, so
recording the same script again gives the same thread ids. Two background
jobs that run at the same time are written one call after the other, each
call whole, so that their steps, variables and returns stay in their own
frames. A background job that is still inside a function holds the script's
later events back until it returns or the script exits; a job still inside
a function when the script exits has that frame closed with no return value.

The writer holds back at most 100,000 events at once. Past that, it ends
the calls in the way with no return value, writes the events it held back
in the order they arrived, and records a trace log event in each thread
concerned, so that the trace shows where it is degraded; a later return
from a call ended this way is reported on stderr and ignored.

## Output

```
<out-dir>/
  <script>.ct                  # CTFS container (program, args, and interned
                               #   source paths live inside meta.dat / the
                               #   paths stream)
  symbols.json
  trace_db_metadata.json       # language=zsh, zsh_version=...
  files/                       # copies of every source file referenced by the trace
```

The `files/` directory is populated by the trace writer, which copies each
source file interned in the container's paths stream to
`files/<absolute-path-without-leading-slash>`, so the bundle is
self-contained. There is no `trace_paths.json` (retired with the v3 CTFS
rollout) — the source paths live inside the `.ct` container.

Use `ct print --json|--summary|--follow <out-dir>/<script>.ct` from
`codetracer-trace-format-nim` to inspect the bundle.

## Environment variables

| Variable                           | Effect                                                                   |
| ---------------------------------- | ------------------------------------------------------------------------ |
| `CODETRACER_ZSH_RECORDER_OUT_DIR`  | Default value for `--out-dir`.                                           |
| `CODETRACER_ZSH_RECORDER_DISABLED` | When set to `1`/`true`/`yes`, exec the target script directly with no recording. |
| `CODETRACER_ZSH_RECORDER_TRACE_WRITER` | Path of the `ct-shell-trace-writer` to run. When set, it must name an executable file, and the launcher uses it instead of looking for the writer on `PATH`, under `$CARGO_TARGET_DIR` and in `target/` (release before debug). A caller that has just built the writer, such as this repository's tests, sets it so that the recording uses exactly that build. |
