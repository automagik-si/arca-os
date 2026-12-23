#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
lib=$repo/os2/mkosi.extra/usr/lib/arca-os2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

export ARCA_NODE_CONFIG="$tmp/node.json" ARCA_CONSOLE_NODE_CONFIG="$tmp/node.json"
export ARCA_CONSOLE_SECURITY_PROFILE="$tmp/security.json" ARCA_CONSOLE_ARCA="$tmp/arca"
export ARCA_CONSOLE_RUNUSER="$tmp/runuser" ARCA_CONSOLE_QRENCODE="$tmp/qrencode"
export ARCA_CONSOLE_PAIR_TRIES=2 ARCA_CONSOLE_PAIR_DELAY=0 ARCA_CONSOLE_RELAY_TRIES=3
ticket() { printf 'endpoint%s' "$(printf '%s' "$1" | base32 -w0 | tr -d = | tr A-Z a-z)"; }
RELAYED=$(ticket 'id https://relay.example.test/')
LOCAL=$(ticket 'id 192.0.2.10')
export RELAYED LOCAL
export CALLS="$tmp/calls"
cat >"$tmp/runuser" <<'SH'
#!/bin/sh
[ "$1" = -u ] && [ "$2" = arca ] && [ "$3" = -- ] && [ "$4" = "$ARCA_CONSOLE_ARCA" ] || exit 1
shift 3
exec "$@"
SH
cat >"$tmp/arca" <<'SH'
#!/bin/sh
set -eu
case "$*" in
    "link pair --config $ARCA_CONSOLE_NODE_CONFIG")
        echo pair >>"$CALLS"
        n=$(grep -c '^pair$' "$CALLS")
        echo 'CLI-generated QR on stderr' >&2
        [ "$n" -gt "${FAIL_FIRST:-0}" ] || exit 1
        ticket=$RELAYED
        [ "$n" -gt "${LOCAL_FIRST:-0}" ] || ticket=$LOCAL
        printf '{"link":"arca://pair?v=1&c=%s&t=%s","endpointId":"endpoint","name":"Example node"}\n' "$n" "$ticket"
        ;;
    "setup-code --config $ARCA_CONSOLE_NODE_CONFIG")
        echo setup >>"$CALLS"
        printf '%s\n' '{"code":"123456","page":"https://node.example.test/setup"}'
        ;;
    *) exit 1 ;;
esac
SH
cat >"$tmp/qrencode" <<'SH'
#!/bin/sh
[ "$#" -eq 3 ] && [ "$1" = -t ] && [ "$2" = ANSIUTF8 ] || exit 1
printf 'QR: %s\n' "$3"
SH
chmod +x "$tmp/arca" "$tmp/runuser" "$tmp/qrencode"
printf '%s\n' '{"profile":"test","encryption":"test","warnings":[]}' >"$tmp/security.json"

condition() {
    local status=0
    "$lib/link-standalone" || status=$?
    [[ $status == "$1" ]]
}
console() {
    : >"$CALLS"
    printf '%s' "$1" | "$lib/enrollment-console" >"$tmp/out" 2>"$tmp/err"
    [[ ! -s $tmp/err ]]
}
line() { grep -Fxq -- "$1" "$tmp/out"; }
pair() {
    line 'Node: Example node'
    line 'Endpoint ID: endpoint'
    line "Pairing link: arca://pair?v=1&c=$1&t=${2:-$RELAYED}"
    line "QR: arca://pair?v=1&c=$1&t=${2:-$RELAYED}"
}
menu="Press 'p' for a node link pairing code, or 's' / Enter for a passkey setup code."
prompt='Press Enter to request the first-passkey setup code.'

condition 1
printf '{' >"$ARCA_NODE_CONFIG"
condition 1
printf '%s\n' '{"link":null}' >"$ARCA_NODE_CONFIG"
condition 1
printf '%s\n' '{"link":{}}' >"$ARCA_NODE_CONFIG"
condition 0
printf '%s\n' '{"link":{},"fleet":{"enabled":false}}' >"$ARCA_NODE_CONFIG"
condition 0
FAIL_FIRST=1 console $'  p\t\n S \r\n\n'
[[ $(cat "$CALLS") == $'pair\npair\npair\nsetup\nsetup' ]]
pair 2
pair 3
line "$menu"
line 'Security profile: test, encryption test'
[[ $(grep -Fxc 'Setup code: 123456' "$tmp/out") == 2 ]]
[[ $(grep -Fxc 'Approval page: https://node.example.test/setup' "$tmp/out") == 2 ]]
[[ $(grep -Fxc 'QR: https://node.example.test/setup' "$tmp/out") == 2 ]]

printf '%s\n' '{"link":{},"fleet":{"enabled":true}}' >"$ARCA_NODE_CONFIG"
condition 1
printf '%s\n' '{"fleet":{"enabled":true}}' >"$ARCA_NODE_CONFIG"
console $'P\n'
[[ $(cat "$CALLS") == $'pair\npair' ]]
pair 1
pair 2
line "$menu"
FAIL_FIRST=3 console $'p\ns\n'
[[ $(cat "$CALLS") == $'pair\npair\npair\nsetup' ]]
[[ $(grep -Fxc "Node link pairing unavailable. Press 'p' to try again." "$tmp/out") == 2 ]]
line 'Setup code: 123456'

# A link made before the network is up is never shown; without any relay it comes with a warning.
warning="No relay reached yet, so this link may fail from other networks. Press 'p' for a new one."
LOCAL_FIRST=2 console ''
[[ $(cat "$CALLS") == $'pair\npair\npair' && $(grep -c '^Pairing link:' "$tmp/out") == 1 ]]
pair 3
if grep -Fq "$warning" "$tmp/out"; then exit 1; fi
LOCAL_FIRST=9 console ''
[[ $(cat "$CALLS") == $'pair\npair\npair' && $(grep -c '^Pairing link:' "$tmp/out") == 1 ]]
pair 3 "$LOCAL"
line "$warning"

cp "$lib/node.json" "$ARCA_NODE_CONFIG"
condition 1
console ''
line "$prompt"
[[ ! -s $CALLS ]]
if grep -Fq 'Pairing link:' "$tmp/out"; then exit 1; fi
console $'other\n\nP\n'
[[ $(cat "$CALLS") == $'setup\npair' ]]
line "$menu"
line 'Setup code: 123456'
pair 1
printf '%s\n' 'Enrollment console tests passed'
