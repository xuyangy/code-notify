#!/bin/bash

# Create a lock directory, succeeding for exactly one of several concurrent
# callers. The exit status of mkdir alone cannot decide that: the uutils
# coreutils mkdir (Ubuntu 25.10 and later) up to 0.9.0 also reports success
# when another process creates the directory between its own existence check
# and its mkdir(2) call. With -v it names only a directory it really created,
# so a silent success means the lock went to someone else. Other mkdirs that
# stay silent with -v are atomic, so their status is trusted.
lock_mkdir() {
    local created
    created=$(mkdir -v "$1" 2>/dev/null) || return 1
    [[ -z "$created" ]] || return 0

    case "$(mkdir --version 2>/dev/null)" in
        *"uutils"*) return 1 ;;
    esac
    return 0
}
