#!/usr/bin/env zsh
# No EXIT action. As in `zshexit_hooks_after_exit_after_function`, but the
# list `f && exit 4` runs inside `main`: its `exit` is made inside a function
# too, so zsh runs only the first hook of `zshexit_functions`.
h1() { echo "h1 $?"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
f() { [[ -z $x ]] || exit 3; }
main() { f && exit 4; }
main
