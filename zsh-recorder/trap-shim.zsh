[[ "$1" == --ct-trap ]] && shift  # ct-zsh-recorder: the script's `trap`; see `_ct_shim_path` in recorder.zsh
_ct_shim_b=1
[[ -o ksharrays ]] && _ct_shim_b=0
_ct_shim_caller="${functrace[_ct_shim_b]}"
_ct_trap_plan "$@"
_ct_shim_rc=0
case "$_ct_trap_mode" in
    list)
        if _ct_trap_listing_open; then
            builtin trap >&$_ct_trap_fd
            _ct_trap_listing_read
            _ct_trap_print_listing
        else
            builtin trap || _ct_shim_rc=$?
        fi
        ;;
    apply)
        _ct_shim_i=$_ct_shim_b
        while (( _ct_shim_i < ${#_ct_trap_ops[@]} + _ct_shim_b )); do
            _ct_shim_n=${_ct_trap_ops[_ct_shim_i]}
            builtin trap "${(@)_ct_trap_ops[_ct_shim_i+1,_ct_shim_i+_ct_shim_n]}" 2>/dev/null ||
                _ct_trap_report_error "$_ct_shim_caller" "${(@)_ct_trap_ops[_ct_shim_i+1,_ct_shim_i+_ct_shim_n]}" ||
                _ct_shim_rc=$?
            _ct_shim_i=$(( _ct_shim_i + _ct_shim_n + 1 ))
        done
        ;;
    *)
        builtin trap "$@" 2>/dev/null || _ct_trap_report_error "$_ct_shim_caller" "$@" || _ct_shim_rc=$?
        ;;
esac
_ct_set_status $_ct_shim_rc
