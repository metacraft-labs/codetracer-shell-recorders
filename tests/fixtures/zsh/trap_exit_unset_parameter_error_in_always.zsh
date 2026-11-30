#!/usr/bin/env zsh
# The same inside the try list of an `always` block: the block runs, and
# the shell still exits with status 1.
trap '{ echo ${undefined_ct_v?boom} } always { echo "alw $TRY_BLOCK_ERROR" }; echo "not reached"' EXIT
exit 2
