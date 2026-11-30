#!/usr/bin/env zsh
# A TRAPEXIT function is the EXIT action too: called with 0, it exits 6.
TRAPEXIT() {
    echo "fn $1 $?"
    exit 6
    echo "not reached"
}
echo hi
