# shellcheck shell=bash
# shellcheck disable=SC2154 # the recorder's globals, which recorder.sh sets
# The Bash recorder's `declare -p` parser as it was at commit 9004ecc
# (bash-recorder/recorder.sh), before the recorder stopped running
# `[[ =~ ]]`: one regular-expression match per line gave the flags, the
# name and how the value starts. Frozen here, byte for byte, as the baseline
# that tests/bench_decl_parser_cost.sh times the current parser against in
# the same run, on the same machine. Nothing in the recorder sources it: the
# `=~` below replaces the script's BASH_REMATCH, which is why the recorder
# no longer parses this way.
#
# The benchmark defines `_ct_decl_re` and this function in place of the
# current `_ct_parse_declarations`, beside the current recorder's helpers
# (`_ct_decl_closing_quote`, `_ct_emit_array_var`, `_ct_strip_outer_quotes`,
# `_ct_inline_quote`), so that the parser is the only thing that differs.

# A line that starts a declaration: the flags, the name, the `=` if a
# value follows, and how the value starts: a `"` with the character after
# it, if any (none: the line may end with the opening quote), or the `'(` of
# an array in the wrapper. One match per line gives everything
# `_ct_parse_declarations` needs to know before the end of the line.
_ct_decl_re='^declare +([-[:alpha:]]+) +([_[:alpha:]][_[:alnum:]]*)(=("(.)?|'"'"'\()?)?'

_ct_parse_declarations() {
    local _ct_mode=$1 _ct_from=$2
    # Bash 4.0 matches `_ct_inline_quote`'s `[[:space:]]` pattern wrongly
    # under a script's `IFS=:` (a value `a:b c` was left unquoted), so the
    # parse runs with the IFS the fast path of `_ct_capture_variables` has.
    local IFS=' '
    [[ "$_ct_mode" == full ]] && _ct_declared_names=()
    # An array whose declaration goes on over several lines is emitted once
    # its last line has been read: `_ct_pending_name` names it, and
    # `_ct_pending_text` holds its text so far.
    local _ct_decl_line _ct_pending_name="" _ct_pending_text="" _ct_pending_type=""
    local _ct_flags _ct_varname _ct_type_flag _ct_value _ct_decl_open=0
    while IFS= read -r -u "$_ct_from" _ct_decl_line; do
        if (( _ct_decl_open )); then
            # A line that continues the declaration before it: is it the
            # last one?
            if (( _ct_decl_open == 2 )); then
                [[ "$_ct_decl_line" == *\)\' ]] && _ct_decl_open=0
            elif [[ "$_ct_decl_line" == \" || "$_ct_decl_line" == *[!\\]\" ]] ||
                 { [[ "$_ct_decl_line" == *\" ]] && _ct_decl_closing_quote "$_ct_decl_line"; }; then
                _ct_decl_open=0
            fi
            # It completes a pending array.
            if [[ -n "$_ct_pending_name" ]]; then
                _ct_pending_text+=$'\n'"$_ct_decl_line"
                if (( ! _ct_decl_open )); then
                    _ct_emit_array_var "$_ct_pending_name" "$_ct_pending_text" "$_ct_pending_type"
                    _ct_pending_name=""
                fi
            fi
            continue
        fi
        [[ "$_ct_decl_line" =~ $_ct_decl_re ]] || continue
        if (( _ct_decl_multiline )); then
            # Does the declaration go on over the following lines? The usual
            # line, a value in double quotes that it closes, takes one match.
            case "${BASH_REMATCH[4]}" in
                \"?)
                    [[ "$_ct_decl_line" == *[!\\]\" ]] ||
                        { [[ "$_ct_decl_line" == *\" ]] && _ct_decl_closing_quote "$_ct_decl_line"; } ||
                        _ct_decl_open=1
                    ;;
                \")
                    # The line may end with the opening quote, so that the
                    # value starts with a newline. (`.` in `_ct_decl_re`
                    # matches no byte that is not a character of the locale,
                    # so the comparison tells this from a value that starts
                    # with one.)
                    if [[ "$_ct_decl_line" == "${BASH_REMATCH[0]}" ]]; then
                        _ct_decl_open=1
                    else
                        [[ "$_ct_decl_line" == *[!\\]\" ]] ||
                            { [[ "$_ct_decl_line" == *\" ]] && _ct_decl_closing_quote "$_ct_decl_line"; } ||
                            _ct_decl_open=1
                    fi
                    ;;
                \'\()
                    [[ "$_ct_decl_line" == *\)\' ]] || _ct_decl_open=2
                    ;;
            esac
        fi
        # Nothing below runs a regular expression until the next line, so
        # BASH_REMATCH still holds this line's match where it is read.
        _ct_varname="${BASH_REMATCH[2]}"

        if [[ "$_ct_mode" == baseline ]]; then
            _ct_baseline_vars["$_ct_varname"]=1
            continue
        fi

        # Skip internal recorder variables
        [[ "$_ct_varname" == _ct_* ]] && continue
        # Skip any variable that existed before the user script was sourced
        [[ -n "${_ct_baseline_vars[$_ct_varname]+x}" ]] && continue
        # Skip bash internals that may be created dynamically
        [[ "$_ct_varname" == BASH_* ]] && continue
        [[ "$_ct_varname" == COMP_* ]] && continue
        [[ "$_ct_varname" == READLINE_* ]] && continue

        # Determine type flag from declare flags
        _ct_flags="${BASH_REMATCH[1]}"

        # A variable of the script without a value, which no name listing
        # shows, or a nameref (see "Variable capture").
        if [[ "$_ct_mode" == full ]] && [[ -z "${BASH_REMATCH[3]}" || "$_ct_flags" == *n* ]]; then
            _ct_declared_names["$_ct_varname"]=1
        elif [[ "$_ct_mode" == declared ]]; then
            if [[ -z "${BASH_REMATCH[3]}" || "$_ct_flags" == *n* ]]; then
                _ct_declared_names["$_ct_varname"]=1
            else
                unset "_ct_declared_names[$_ct_varname]"
            fi
            continue
        fi
        _ct_type_flag="s"
        if [[ "$_ct_flags" == *A* ]]; then
            _ct_type_flag="A"
        elif [[ "$_ct_flags" == *a* ]]; then
            _ct_type_flag="a"
        elif [[ "$_ct_flags" == *i* ]]; then
            _ct_type_flag="i"
        fi

        # The text after the `=`, for an array or a nameref (empty when
        # there is none, as for `declare -a arr`).
        _ct_value=""
        if [[ -n "${BASH_REMATCH[3]}" && "$_ct_flags" == *[aAn]* ]]; then
            _ct_value="${_ct_decl_line:${#BASH_REMATCH[0]}-${#BASH_REMATCH[4]}}"
        fi

        if [[ "$_ct_type_flag" == [aA] ]]; then
            # An array is recorded as its declaration text (the trace bridge
            # stores it as a String). One that goes on over more lines is
            # completed from them first.
            if (( _ct_decl_open )); then
                _ct_pending_name=$_ct_varname
                _ct_pending_text=$_ct_value
                _ct_pending_type=$_ct_type_flag
            else
                _ct_emit_array_var "$_ct_varname" "$_ct_value" "$_ct_type_flag"
            fi
            continue
        fi

        if [[ "$_ct_flags" == *n* ]]; then
            # A nameref is recorded as the name it refers to, which is its
            # declaration text: a variable name needs no escapes.
            _ct_strip_outer_quotes "$_ct_value"
            _ct_value=$_ct_sv
        else
            # A scalar: the value is read from the variable itself, not
            # undone from Bash's quoting of it, which escapes `"`, `\`, `$`
            # and `` ` `` and prints control characters in `$'...'` form
            # (Bash 5.2 and later) or a newline across lines (before 5.2).
            # The default keeps a declared but unset variable
            # (`declare -- x`, no `=`) from failing under the script's
            # `set -u`.
            _ct_value=${!_ct_varname-}
        fi

        # Emit VAR event with quoted value
        _ct_inline_quote "$_ct_value"
        printf 'VAR name=%s value=%s type=%s\n' "$_ct_varname" "$_ct_qv" "$_ct_type_flag" >&"$_ct_events_fd"
    done
    # A declaration the file ended inside of (it cannot be, unless the file
    # was cut short) is emitted with the text that was read.
    if [[ -n "$_ct_pending_name" ]]; then
        _ct_emit_array_var "$_ct_pending_name" "$_ct_pending_text" "$_ct_pending_type"
    fi
    return 0
}
