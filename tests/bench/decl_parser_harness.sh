#!/usr/bin/env bash
# Time one `declare -p` parser of the Bash recorder on one large declaration.
# Run by tests/bench_decl_parser_cost.sh, under the Bash and the locale it
# measures (Bash 4.0 among them, so nothing here needs a later release).
#
# Usage: bash decl_parser_harness.sh <helpers> <parser> <value file> <events> <mode> <parses>
#
# - <helpers>: the recorder's functions the parser calls, as the benchmark
#   extracted them from bash-recorder/recorder.sh;
# - <parser>: a file defining `_ct_parse_declarations` (the current one, or
#   tests/bench/decl_parser_baseline.sh);
# - <value file>: the value of the variable `big`, on one line;
# - <events>: where the VAR events of one first, untimed parse in `emit`
#   mode go, so that the benchmark can check that both parsers emit the same;
# - <mode>: the mode of the timed parses (see `_ct_parse_declarations`);
# - <parses>: how many parses are timed.
#
# It declares `big` with that value, writes `declare -p big` to a file, as
# the recorder does at every step, and parses that file <parses> times in
# <mode>. It prints the wall-clock
# seconds the timed parses took, from the `time` keyword (`TIMEFORMAT=%3R`),
# since Bash 4.0 has no EPOCHREALTIME.
# See: https://www.gnu.org/software/bash/manual/html_node/Pipelines.html
# and https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html#index-TIMEFORMAT

if (($# != 6)); then
  echo "usage: $0 <helpers> <parser> <value file> <events> <mode> <parses>" >&2
  exit 2
fi
helpers=$1
parser=$2
value_file=$3
events=$4
mode=$5
parses=$6
work_dir=${events%/*}

# shellcheck source=/dev/null # extracted from bash-recorder/recorder.sh at run time
. "${helpers}" || exit 1
# shellcheck source=/dev/null # the current parser, or tests/bench/decl_parser_baseline.sh
. "${parser}" || exit 1

# How this Bash prints a value that holds a newline, probed as the recorder
# probes it (`_ct_decl_multiline` in bash-recorder/recorder.sh): in Bash
# before 5.2 the declaration goes on over the following lines, and the
# parser then checks where each value ends.
_ct_decl_multiline=0
_ct_decl_probe=$'a\nb'
case "$(declare -p _ct_decl_probe)" in
  *$'\n'*) _ct_decl_multiline=1 ;;
esac
unset _ct_decl_probe

declare -A _ct_baseline_vars=()
declare -A _ct_declared_names=()

IFS= read -r big <"${value_file}" || exit 1
declare -p big >"${work_dir}/declaration" || exit 1

# The first parse emits into <events>; the timed ones into /dev/null.
exec 7>"${events}" || exit 1
_ct_events_fd=7
_ct_parse_declarations emit 0 <"${work_dir}/declaration"
exec 7>/dev/null

TIMEFORMAT=%3R
{
  time for ((i = 0; i < parses; i++)); do
    _ct_parse_declarations "${mode}" 0 <"${work_dir}/declaration"
  done
} 2>"${work_dir}/time" || exit 1
cat "${work_dir}/time"
