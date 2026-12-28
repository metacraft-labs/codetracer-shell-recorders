# A script run as a file has `$ZSH_EVAL_CONTEXT` = `toplevel` and
# `$#funcstack` = 0. The usual sourced-file guard
# `[[ $ZSH_EVAL_CONTEXT =~ :file$ ]] && return` therefore lets the rest of
# a directly run script execute. Nested `source` and functions still see
# `:file` / `:shfunc` and a non-zero funcstack, as in a direct run.
# See: https://zsh.sourceforge.io/Doc/Release/Parameters.html#index-ZSH_005fEVAL_005fCONTEXT
print -r -- "ctx=$ZSH_EVAL_CONTEXT"
print -r -- "depth=${#funcstack}"
[[ $ZSH_EVAL_CONTEXT =~ :file$ ]] && return
print main

f() {
    print -r -- "f_ctx=$ZSH_EVAL_CONTEXT"
    print -r -- "f_depth=${#funcstack}"
    return 0
    print f_after
}
f

HERE="${0:A:h}"
source "$HERE/direct_run_eval_context_lib.zsh"
print "lib_status=$?"
print done
