# A script run as a file has no caller: `${BASH_SOURCE[1]}` is unset and
# `caller 0` fails. Nested `source` still reports the sourcing file.
echo "src1=${BASH_SOURCE[1]-}"
if caller 0 >/dev/null; then
    echo caller_ok
else
    echo caller_fail
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/direct_run_caller_lib.sh"
