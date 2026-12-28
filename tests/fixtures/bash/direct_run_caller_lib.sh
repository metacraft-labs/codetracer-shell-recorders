# Sourced by direct_run_caller.sh: here `${BASH_SOURCE[1]}` is the script
# and `caller 0` succeeds, as in a direct run of that script.
echo "lib_src1=${BASH_SOURCE[1]##*/}"
if caller 0 >/dev/null; then
    echo lib_caller_ok
else
    echo lib_caller_fail
fi
