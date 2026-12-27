#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
# restore_authdb.sh
# Puts Apple's own login screen back, as root, without the daemon, the plugin or the settings:
#     sudo /private/var/ngpu/bin/restore_authdb.sh
# Writes system.login.console only. In the present rule our one entry is turned back and all else stays as
# it is; only a rule that was read and is no good any more is replaced by the backup, and one that cannot
# be read is left alone. Reads the result back before it says OK. A login screen that is up keeps the rule
# it came up with: that takes a restart of the tablet, which is left to whoever knows what is open on it.
# From UniXNU tools/tablet/OPDUnlock. It no longer deletes the plugin or touches the automatic login.
set -u
root=${OPD_ROOT:-}   # tests only
PATH=${OPD_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}; export PATH
base="$root/Library/Application Support/org.unixnu.OPDUnlock"
umask 077

limit() { timeout -k 2 "$@"; }   # limit SECONDS COMMAND: nothing of the system's may hold us up for good
put() { printf '%s\n' "$1"; }
read_rule() { text=$(limit 10 security authorizationdb read system.login.console 2>/dev/null) && [ -n "$text" ] && put "$text"; }
kind() {   # of the rule on the standard input: apple, ours or bad
    awk '/<key>/ { key = $0; gsub(/.*<key>|<\/key>.*/, "", key) }
        /<string>/ { v = $0; gsub(/.*<string>|<\/string>.*/, "", v)
            if (key == "class") class = v
            if (key != "mechanisms") next
            if (v == "loginwindow:login") apple++
            else if (v == "OPDUnlockPlugin:pin") ours++
            else if (v ~ /OPDUnlock/) bad = 1
            else if (v == "builtin:authenticate,privileged" && apple + ours) asks = 1 }
        END { print ((bad || class != "evaluate-mechanisms" || apple + ours != 1 || !asks) ? "bad" : ours ? "ours" : "apple") }'
}
console() {   # user, login, or nothing when it cannot be told
    text=$(echo 'show State:/Users/ConsoleUser' | limit 5 scutil 2>/dev/null) || return 0
    case $text in
    *'No such key'*) limit 5 pgrep -x 'Dock|Finder' > /dev/null; [ $? != 1 ] || echo login ;;
    *'<dictionary> {'*'}') put "$text" | awk '$1 == "UID" { n++; uid = $3 }
        END { if (n != 1 || uid !~ /^[0-9]+$/) exit; if (uid == 0) print "login"; else if (uid >= 501 && uid < 60000) print "user" }' ;;
    esac
}
[ -z "${opd_functions:-}" ] || return 0   # opd-unlock-guard.sh wants the above only

fail() { echo "FAIL: $*" >&2; exit 1; }
body() { awk '/<key>(created|modified|version)<\/key>/ { getline; next } { print }'; }   # what authd itself counts up

[ "$(id -u)" = 0 ] || fail "run this as root"
[ -d "$base" ] || mkdir -p "$base" || fail "cannot make $base"
if [ -z "${OPD_LOCKED:-}" ]; then   # the same lock as opd-unlockd's
    export OPD_LOCKED=1
    exec lockf -k -t 90 "$base/authdb.lock" sh "$0"
fi

i=0
until now=$(read_rule); do
    i=$((i + 1))
    [ $i -lt 5 ] || fail "the login rule cannot be read, nothing changed"
    sleep 2
done
if [ "$(put "$now" | kind)" = apple ]; then
    echo "OK: the login rule is Apple's already"
else
    want=$(put "$now" | sed 's/>OPDUnlockPlugin:pin</>loginwindow:login</')
    if [ "$(put "$want" | kind)" != apple ]; then
        echo "NOTE: the present rule is no good, using the backup"
        want=$(cat "$base/backup/system.login.console.plist" 2>/dev/null)
        [ "$(put "$want" | kind)" = apple ] || fail "neither the present rule nor the backup can be used"
    fi
    put "$want" | limit 10 security authorizationdb write system.login.console > /dev/null 2>&1 || fail "the login rule was not accepted"
    now=$(read_rule) || fail "the login rule cannot be read back"
    [ "$(put "$now" | kind)" = apple ] || fail "the login rule read back is not the one written"
    [ "$(put "$now" | body)" = "$(put "$want" | body)" ] || echo "NOTE: macOS changed other parts of the rule while taking it"
    echo "OK: login rule changed back to Apple's"
fi
true > "$base/rule-pending"
echo "If our login screen is still up: save your work, then restart the tablet once"
