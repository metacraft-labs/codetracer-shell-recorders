#!/usr/bin/env bash
# Values holding a character that Unicode counts as whitespace (the
# `White_Space` property) and the wire protocol does not: the protocol's
# whitespace is the space, the tab, the newline and the carriage return.
# The recorder quotes a value when the shell's `[[:space:]]` matches in it.
# In the C locale that matches no byte of these characters, and glibc's
# UTF-8 locales leave U+00A0, U+2007, U+202F and U+0085 out of it, so these
# values reach the trace writer bare, and it must read each one whole.
#
# The same script as tests/fixtures/zsh/unicode_spaces.zsh. `shout` prints
# its argument and its length: 3 characters in a UTF-8 locale and 4 bytes in
# the C locale, which shows the locale the script ran in.
# shellcheck disable=SC2034 # the variables are what the trace records
nbsp=$'a\xc2\xa0b'            # U+00A0 NO-BREAK SPACE
figure=$'1\xe2\x80\x87234'    # U+2007 FIGURE SPACE
narrow=$'1\xe2\x80\xaf234'    # U+202F NARROW NO-BREAK SPACE
nel=$'a\xc2\x85b'             # U+0085 NEXT LINE
ideographic=$'a\xe3\x80\x80b' # U+3000 IDEOGRAPHIC SPACE
edges=$'\xc2\xa0a\xc2\xa0'
only=$'\xc2\xa0'
shout() {
    echo "$1 ${#1}"
}
shout "$nbsp"
