#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# opd-unlock-guard.sh — root LaunchDaemon. Nobody may stay locked out: when the last start ended with
# somebody at the login screen who could not get in, this start puts Apple's own rule back.
# A login screen that is up by then still has ours, and shows Apple's after one more restart.
# Needs neither opd-unlockd nor the plugin to work; that a login succeeded it learns from macOS itself.
#
# While nobody is logged in and our screen is switched on it keeps one word on the disk, and the next start
# reads what the last one left:
#   ok     somebody got to the desktop, by whichever way           nothing to do
#   start  the login screen was not up long enough to tell         nothing to do
#   idle   our screen stood there 10 minutes, nobody touched it    nothing to do: the timed reset
#   shown  the same, for less long                                 the third time in a row: switch off
#   tried  somebody was at it and did not get in                   switch off
#   gone   no screen of ours for half a minute, nobody logged in   switch off
# Tried and gone stay until somebody is at the desktop or Apple's rule is back for certain; until then the
# old word stays on the disk and every round tries again. A rule that was read and is neither Apple's nor
# ours is put back like that too.
# "On screen" is the plugin's own sign of life (OPDUnlockPresence.h), which stops when it closes, hangs or
# never loads; a dark display is not a missing screen. "Tried" comes from two sides: the plugin says so after
# a few taps or keys, and macOS's time since the last input says so even when the taps do not reach the plugin.
set -u
here=$(cd "$(dirname "$0")" && pwd)
opd_functions=1; . "$here/restore_authdb.sh"   # root, PATH, base, umask; limit, put, read_rule, kind, console
plugin="$root/Library/Security/SecurityAgentPlugins/OPDUnlockPlugin.bundle"
[ -n "$root" ] || exec > /dev/console 2>&1

say() { [ "$*" = "$said" ] || echo "opd-guard: $*"; said=$*; }
clock() { limit 5 perl -MTime::HiRes -e 'print int Time::HiRes::clock_gettime(8)'; }   # CLOCK_UPTIME_RAW: no sleep, not settable

record() {   # on the disk before we go on: the next thing may be a forced power-off
    case $state$1 in triedshown|triedidle|goneshown|goneidle) return ;; esac
    [ "$1 $strikes" != "$saved" ] || return 0
    if { printf '%s %s %s\n' "$boot" "$1" "$strikes" > "$base/guard-state.new" &&
        mv -f "$base/guard-state.new" "$base/guard-state" && sync; } 2>/dev/null; then
        saved="$1 $strikes" state=$1
        say "state $1"
    else
        say "cannot write state $1"   # the next round tries again
    fi
}

look() {   # one look at the login screen
    now=$(clock) && [ -n "$last" ] || return
    stamp=$(limit 5 notifyutil -g org.unixnu.opdunlock.visible 2>/dev/null | awk '{ print $NF; exit }')
    case $stamp in ''|*[!0-9]*) stamp=0 ;; esac
    age=$(($(date +%s) - stamp / 4)) dark=$((stamp / 2 % 2))
    if [ $age -lt -3 ] || [ $age -gt 3 ]; then
        [ $((now - last)) -lt 30 ] || record gone
        return
    fi
    last=$now
    [ $since$dark != 00 ] || since=$now
    [ $((stamp % 2)) = 0 ] || tried=1
    # An input clock that never rests is noise, not somebody: it counts only after one quiet look.
    idle=$(limit 5 ioreg -r -d 1 -c IOHIDSystem -k HIDIdleTime 2>/dev/null | awk '/"HIDIdleTime"/ { print int($NF / 1000000000); exit }')
    if [ "${idle:-999}" -ge 3 ]; then quiet=1; elif [ $quiet = 1 ]; then touched=$((touched + 1)); fi
    [ $touched -lt 3 ] || tried=1
    if [ $tried = 1 ]; then record tried
    elif [ $since = 0 ]; then :   # there, but on a dark display: nobody has seen it yet
    elif [ $((now - since)) -ge 600 ]; then strikes=0; record idle
    else record shown
    fi
}

[ -d "$base" ] || mkdir -m 700 "$base"
said='' saved='' why='' last=''
boot=$(sysctl -n kern.bootsessionuuid)
old_boot='' state='' strikes=0 mark=''
[ ! -r "$base/guard-state" ] || read -r old_boot state strikes < "$base/guard-state"
case $strikes in ''|*[!0-9]*) strikes=0 ;; esac
[ ! -r "$base/rule-pending" ] || read -r mark < "$base/rule-pending"

[ -z "$mark" ] || [ "$mark" = "$boot" ] || why=switch_interrupted   # the power went while the rule was being changed
if [ "$old_boot" != "$boot" ]; then
    case $state in
    gone) why=not_shown ;;
    tried) why=not_logged_in ;;
    shown) strikes=$((strikes + 1)); [ $strikes -lt 3 ] || why=never_logged_in ;;
    esac
    [ -n "$why" ] || record start
fi

# Zero-exec builtin sleep via persistent RDWR FIFO (avoids /bin/sleep DYLD unnest every 10s).
nap_builtin=0
nap_fifo="$root/var/run/opd-unlock-guard.fifo"
if rm -f "$nap_fifo" && mkfifo -m 600 "$nap_fifo" 2>/dev/null && exec 3<>"$nap_fifo" 2>/dev/null; then
    nap_builtin=1
fi
nap() {
    if [ "$nap_builtin" = 1 ]; then
        read -r -t "$1" _ <&3 2>/dev/null || :
    else
        sleep "$1"
    fi
}

user_ticks=0
while :; do
    echo "$boot" > "$root/var/run/opd-unlock-guard.beat"   # opd-unlockd switches nothing on without it
    # While logged into the desktop (state == ok), keep the heartbeat fresh every 10s via pure shell
    # without spawning timeout/pgrep/scutil (each exec triggers 114 MiB DYLD shared-region unnest);
    # re-verify daemon and console state once per minute (6 ticks).
    if [ "$state" = ok ] && [ "$user_ticks" -gt 0 ] && [ "$user_ticks" -lt 6 ]; then
        user_ticks=$((user_ticks + 1))
        nap 10
        continue
    fi
    # opd-unlockd stops an audiomxd that spins; without opd-unlockd nobody would let it go on.
    limit 5 pgrep -x opd-unlockd > /dev/null
    [ $? != 1 ] || case $(limit 5 ps -axo state=,comm= | awk '/\/audiomxd$/ { print $1 }') in
        *T*) limit 5 pkill -CONT -x audiomxd && say "audiomxd goes on" ;;
    esac

    case $(console) in
    user)
        last='' strikes=0 why='' user_ticks=1
        record ok
        nap 10
        continue ;;
    login) user_ticks=0 ;;
    *) user_ticks=0; nap 3; continue ;;
    esac

    if [ -z "$last" ]; then   # each start and each lock begins afresh, and the half minute runs from here
        last=$(clock) checked=0 since=0 tried=0 touched=0 quiet=0
    fi
    rule=$(read_rule) || { nap 3; continue; }   # not read: again in the next round
    rule=$(put "$rule" | kind)
    [ "$rule" != bad ] || why=${why:-rule_damaged}
    if [ "$rule$checked" = ours0 ]; then
        checked=1
        limit 20 codesign --verify --strict "$plugin" 2>/dev/null
        case $? in 0|124|137) ;; *) why=plugin_damaged ;; esac   # too slow is not damaged
    fi
    if [ "$rule" = apple ]; then
        why='' strikes=0
        record start
    elif [ -z "$why" ]; then
        look
    elif out=$(sh "$here/restore_authdb.sh" 2>&1); then
        echo "$why" > "$base/auto-restored"   # the settings show it
        say "$out"
    else
        say "$why: $out"
    fi
    nap 3
done
