alias t := test
alias fmt := format

# Build the trace writer binary
build:
    cargo build --release

# Run all tests: cargo (unit + integration) + CLI convention guards.
# The cargo recording tests and the CLI guards decode their recordings with
# `ct-print`, so it is rebuilt first from the sibling checkout they read it
# from.
test: build-ct-print
    cargo test
    just test-bash-4-0
    just test-bash-4-2
    just test-bash-4-3
    just verify-cli-convention
    just verify-cross-repo-gate
    just verify-bench
    just test-bash-cli
    just test-zsh-cli
    just verify-ci-reaches-every-test-recipe

# Build `ct-print` in the sibling codetracer-trace-format-nim checkout. The
# cargo recording tests (`ct_print_meta` in
# crates/ct-shell-trace-writer/tests/common/mod.rs, also run by the
# `test-bash-4-*` recipes) and the CLI guards (`test-bash-cli`,
# `test-zsh-cli`) decode recordings with
# `../codetracer-trace-format-nim/ct-print` (or `$CT_PRINT`), so a binary
# left there from another revision of the sibling would be used without a
# word. The sibling's own `buildCtPrint` nimble task owns the compile flags.
build-ct-print:
    cd ../codetracer-trace-format-nim && nimble buildCtPrint

# Verify both launchers and the trace writer follow the recorder CLI
# conventions: CTFS-only output with no `--format` flag, the `_OUT_DIR` /
# `_DISABLED` env-var fallbacks, and the `--help` / `--version` text.
# See tests/verify-cli-convention-no-silent-skip.sh for the assertion list.
verify-cli-convention:
    bash tests/verify-cli-convention-no-silent-skip.sh

# Verify the cross-repo gate (`just cross-test`) fails when codetracer's flow
# tests skipped, ran no test or did not compile, gives cargo
# CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false, and ends with a correct
# TEST-COUNTS line. Needs no sibling and no build.
verify-cross-repo-gate:
    bash tests/verify-cross-repo-gate-rejects-skips.sh

# The Bash recorder's cargo suite again, under Bash 4.0 (the oldest supported),
# named by CT_TEST_BASH_4_0 from the Linux dev shell. Fails on Linux when
# that variable is unset, rather than skipping; see the script's header.
test-bash-4-0 *ARGS:
    bash tests/test_bash_suite_under_old_bash.sh 4.0 {{ ARGS }}

# The same under Bash 4.2 (CT_TEST_BASH_4_2), whose trap actions share one
# saved status and leave LINENO at a function's line.
test-bash-4-2 *ARGS:
    bash tests/test_bash_suite_under_old_bash.sh 4.2 {{ ARGS }}

# The same under Bash 4.3.48 (CT_TEST_BASH_4_3), the first release that names
# a failing subshell in BASH_COMMAND, with all of upstream's 4.3 patches.
test-bash-4-3 *ARGS:
    bash tests/test_bash_suite_under_old_bash.sh 4.3 {{ ARGS }}

# Every test recipe is run by a workflow or carries a `# ci-test-audit:`
# reason directly above it. See the script's header for the rule.
verify-ci-reaches-every-test-recipe:
    bash tests/verify-ci-reaches-every-test-recipe.sh

# End-to-end Bash launcher CLI tests (env vars, format rejection,
# ct-print round-trip). Needs `just build-ct-print` first.
test-bash-cli:
    bash tests/test_bash_recorder_cli.sh

# End-to-end Zsh launcher CLI tests (skipped at runtime if zsh is
# missing — see require_zsh! in the cargo zsh tests for the convention).
test-zsh-cli:
    bash tests/test_zsh_recorder_cli.sh

# Benchmark what a recorded step costs in each recorder, over a direct run
# of the same loop, and fail when it is more than the per-step overhead
# bound (CT_BENCH_MAX_MS_PER_STEP, default 4 ms).
# See the script's header. Not part of `test`: CI runs it as a step of its
# own, so a slow runner is reported as what it is.
bench: build
    bash tests/bench_recorder_step_cost.sh

# Verify the benchmark above measures every recorder and fails only on its
# cost bound: run on a short loop, it passes with a bound no step can reach
# and fails on the bound when that is 0 ms. Unlike `bench`, it fails for no
# machine's speed, so `test` runs it. See the script's header.
verify-bench:
    bash tests/verify-bench-fails-only-on-the-cost-bound.sh

# Format Rust code
format-rust:
    cargo fmt

# Format Nix files
format-nix:
    if command -v nixfmt >/dev/null; then find . -name '*.nix' -print0 | xargs -0 nixfmt; fi

# Format all code
format:
    just format-rust
    just format-nix

# Lint Rust code, then run the CLI convention guard so a regression in
# launcher / writer help, env var handling, or `--format` rejection
# fails `just lint` exactly the same way `just test` does.
lint-rust:
    cargo fmt --check
    cargo clippy

# Lint Nix files
lint-nix:
    if command -v nixfmt >/dev/null; then find . -name '*.nix' -print0 | xargs -0 nixfmt --check; fi

# Lint all code
lint:
    just lint-rust
    just lint-nix
    just verify-cli-convention
    just verify-cross-repo-gate

# Run cross-repo integration tests against sibling codetracer repo
cross-test *ARGS:
    bash scripts/run-cross-repo-tests.sh {{ ARGS }}

# Bump version in Cargo.toml AND the top-level VERSION file (single
# source of truth for the launcher --version output).  Usage:
#   just bump-version 0.2.0
bump-version version:
    sed -i 's/^version = ".*"/version = "{{version}}"/' crates/ct-shell-trace-writer/Cargo.toml
    echo "{{version}}" > VERSION
    @echo "ct-shell-trace-writer → {{version}} (Cargo.toml + VERSION)"

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes; CI runs
# it as its own step of the `test` job.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh
