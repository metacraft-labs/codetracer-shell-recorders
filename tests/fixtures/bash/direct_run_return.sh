# Top-level `return` is an error in a script run as a file: Bash prints
# the diagnostic, leaves `$?` at 2, and goes on to the next command. The
# usual sourced-file guard `return 0 2>/dev/null || true` therefore lets
# the rest of a directly run script execute. `return` in a function, and
# in a file the script sources, still returns from that function or file.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-return
echo before
return 5
echo after
echo "status_after_return=$?"

return 0 2>/dev/null || true
echo main

f() {
    echo in_f
    return 7
    echo f_after
}
f
echo "f_status=$?"

set -e
g() {
    echo in_g
    return 0
    echo g_after
}
g
echo after_g
set +e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/direct_run_return_lib.sh"
echo "lib_status=$?"
echo done
