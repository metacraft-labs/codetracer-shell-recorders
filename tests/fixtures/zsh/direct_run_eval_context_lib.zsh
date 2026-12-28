# Sourced by direct_run_eval_context.zsh: `$ZSH_EVAL_CONTEXT` ends in
# `:file` and `return` leaves this file, not the script.
print -r -- "lib_ctx=$ZSH_EVAL_CONTEXT"
print -r -- "lib_depth=${#funcstack}"
return 3
print lib_after
