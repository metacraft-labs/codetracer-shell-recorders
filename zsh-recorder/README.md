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

## Output

```
<out-dir>/
  trace.ct                     # CTFS container (program, args, working
                               #   directory and the interned source paths
                               #   live inside meta.dat / the paths stream)
  symbols.json                 # function names for symbol search
  files/                       # copies of every source file referenced by the trace
```

As for the Bash recorder, the container is `trace.ct` whatever the script is
called, and no metadata sidecar is written beside it: `ct` reads the
recording's metadata from the container's `meta.dat`.

The `files/` directory is populated by the trace writer, which copies each
source file interned in the container's paths stream to
`files/<absolute-path-without-leading-slash>`, so the bundle is
self-contained. There is no `trace_paths.json` (retired with the v3 CTFS
rollout) — the source paths live inside the `.ct` container.

Use `ct print --json|--summary|--follow <out-dir>/trace.ct` from
`codetracer-trace-format-nim` to inspect the bundle.

## Environment variables

| Variable                           | Effect                                                                   |
| ---------------------------------- | ------------------------------------------------------------------------ |
| `CODETRACER_ZSH_RECORDER_OUT_DIR`  | Default value for `--out-dir`.                                           |
| `CODETRACER_ZSH_RECORDER_DISABLED` | When set to `1`/`true`/`yes`, exec the target script directly with no recording. |
| `CODETRACER_ZSH_RECORDER_TRACE_WRITER` | Path of the `ct-shell-trace-writer` to run. When set, it must name an executable file, and the launcher uses it instead of looking for the writer on `PATH`, under `$CARGO_TARGET_DIR` and in `target/` (release before debug). A caller that has just built the writer, such as this repository's tests, sets it so that the recording uses exactly that build. |
