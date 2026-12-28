# A script run as a file sees the shell options it was started with:
# `extdebug` is off, and `$-` has neither `E` (errtrace) nor `T`
# (functrace) unless the caller exported them in SHELLOPTS.
shopt -q extdebug && echo extdebug_on || echo extdebug_off
case $- in
    *E*) echo errtrace_on ;;
    *) echo errtrace_off ;;
esac
case $- in
    *T*) echo functrace_on ;;
    *) echo functrace_off ;;
esac
