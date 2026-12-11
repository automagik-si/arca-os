#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Exercise the first-boot commissioning seed against a throwaway root and ESP.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
lib=$repo/os2/mkosi.extra/usr/lib/arca-os2
tmp=$(mktemp -d)
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$tmp"' EXIT
root=$tmp/root
esp=$tmp/esp
seed=$esp/arca-seed

# Stubs answer for the groups in SEED_GROUPS and accept every nft -c check.
stub=$tmp/stub
mkdir -p "$stub"
printf '%s\n' '#!/bin/sh' 'case " ${SEED_GROUPS-arca systemd-network} " in *" $2 "*) echo "$2:x:100:" ;; *) exit 2 ;; esac' \
    >"$stub/getent"
printf '%s\n' '#!/bin/sh' 'cat >/dev/null' >"$stub/nft"
chmod +x "$stub/getent" "$stub/nft"
sed "s|/usr/lib/arca-os2/nftables/|$lib/nftables/|" "$lib/perimeter" >"$tmp/perimeter"
chmod +x "$tmp/perimeter"
cp "$lib/apply-seed" "$tmp/apply-seed"
sed -e "s|/dev/|$tmp/|g" -e 's/\[ -c /[ -f /g; s/>"\$terminal"/>>"$terminal"/' \
    "$lib/boot-message" >"$tmp/boot-message"
apply() {
    PATH="$stub:$PATH" ARCA_SEED_ROOT=$root ARCA_SEED_ESP=$esp ARCA_SEED_PERIMETER=$tmp/perimeter sh "$tmp/apply-seed"
}

# A freshly provisioned root: first-boot marker, tmpfiles-style node.json link and a complete seed.
fresh() {
    rm -rf "$root" "$esp"
    mkdir -p "$root/run/arca-os2" "$root/etc/arca" "$seed/network"
    : >"$root/run/arca-os2/first-boot"
    : >"$tmp/tty0"
    : >"$tmp/console"
    ln -s /usr/lib/arca-os2/node.json "$root/etc/arca/node.json"
    printf '%s\n' '[Match]' 'MACAddress=02:00:00:00:00:01' '' '[Network]' 'Address=192.0.2.10/29' \
        'Gateway=192.0.2.9' 'Address=2001:db8::10/64' 'Gateway=2001:db8::1' 'DNS=192.0.2.53' \
        >"$seed/network/10-uplink.network"
    printf '%s\n' '[NetDev]' 'Name=wg0' 'Kind=wireguard' '' '[WireGuard]' 'PrivateKey=SYNTHETIC-FIXTURE-SECRET' \
        >"$seed/network/20-wg0.netdev"
    cp "$lib/nftables/ingress-ports.nft.example" "$seed/ingress-ports.nft"
    jq '.approvalOrigin = "https://node-a.example.test"' "$lib/node.json" >"$seed/node.json"
    printf 'node-a\n' >"$seed/hostname"
}

snapshot() { (cd "$root" && find . -printf '%p %y %m %l\n' | sort); }

mode() { stat -c %a "$root/$1"; }

# A rejected seed installs nothing, records nothing and keeps the ESP copy for inspection.
expect_rejected() {
    local pattern=$1 before
    before=$(snapshot)
    if apply >"$tmp/log" 2>&1; then
        printf 'Seed unexpectedly accepted: %s\n' "$pattern" >&2
        exit 1
    fi
    grep -Fq -- "$pattern" "$tmp/log" || { cat "$tmp/log" >&2; exit 1; }
    grep -Fq 'nothing was installed' "$tmp/log"
    [[ $(snapshot) == "$before" ]] || { printf 'Rejected seed changed the root: %s\n' "$pattern" >&2; exit 1; }
    [[ -e $seed || -L $seed ]]
}

# A valid seed installs every file with its mode, replaces the node.json link and scrubs the ESP.
fresh
apply >"$tmp/log" 2>"$tmp/err"
[[ $(mode etc/systemd/network/10-uplink.network) == 644 ]]
[[ $(mode etc/systemd/network/20-wg0.netdev) == 640 ]]
[[ $(mode etc/arca-os/ingress-ports.nft) == 644 ]]
[[ $(mode etc/arca/node.json) == 640 && ! -L $root/etc/arca/node.json ]]
jq -e '.approvalOrigin == "https://node-a.example.test"' "$root/etc/arca/node.json" >/dev/null
[[ $(mode etc/hostname) == 644 && $(cat "$root/etc/hostname") == node-a ]]
[[ ! -e $seed && $(mode var/lib/arca-os2/.seed-applied) == 600 && $(mode var/lib/arca-os2) == 700 ]]
grep -Fq '/etc/systemd/network/20-wg0.netdev' "$tmp/log"
if grep -Fq SYNTHETIC "$tmp/log" "$tmp/err"; then
    printf '%s\n' 'The seed helper logged a seed secret' >&2
    exit 1
fi
[[ -z $(find "$root" -name '.arca-seed.*') ]]

# Later boots never read the ESP, even when a new seed appears there.
installed=$(snapshot)
mkdir -p "$seed"
printf 'intruder\n' >"$seed/hostname"
apply
[[ $(snapshot) == "$installed" && -e $seed/hostname ]]
rm "$root/var/lib/arca-os2/.seed-applied" "$root/run/arca-os2/first-boot"
installed=$(snapshot)
apply
[[ $(snapshot) == "$installed" && -e $seed/hostname ]]

# A first boot without a seed keeps the unseeded DHCP defaults and closes the window.
fresh
rm -rf "$seed"
apply
[[ -L $root/etc/arca/node.json && ! -e $root/etc/systemd && -e $root/var/lib/arca-os2/.seed-applied ]]

# A 255-byte unit name stages under a short name; a link to a directory is replaced, not followed.
fresh
long=10-$(printf 'a%.0s' {1..244}).network
cp "$seed/network/10-uplink.network" "$seed/network/$long"
mkdir "$tmp/elsewhere"
ln -sfn "$tmp/elsewhere" "$root/etc/arca/node.json"
apply >"$tmp/log"
[[ $(mode "etc/systemd/network/$long") == 644 && -z $(ls -A "$tmp/elsewhere") ]]
[[ -f $root/etc/arca/node.json && ! -L $root/etc/arca/node.json ]]
[[ -z $(find "$root" -name '.arca-seed.*') ]]

# Cleanup removes only this run's temporaries, never a matching name it did not create.
fresh
rm -r "$seed/network" "$seed/ingress-ports.nft" "$seed/node.json"
mkdir -p "$root/etc/systemd/network"
: >"$root/etc/systemd/network/.arca-seed.abcdef"
apply >/dev/null
[[ -e $root/etc/systemd/network/.arca-seed.abcdef && $(cat "$root/etc/hostname") == node-a ]]

# A directory at a late destination is refused before the earlier network unit is published.
fresh
rm -r "$seed/network/20-wg0.netdev" "$seed/ingress-ports.nft" "$seed/node.json"
mkdir "$root/etc/hostname"
expect_rejected 'commissioning seed destination is a directory'
[[ ! -e $root/etc/systemd/network/10-uplink.network ]]

# A missing group is refused before anything is written.
fresh
SEED_GROUPS=arca expect_rejected 'the systemd-network group does not exist'
fresh
SEED_GROUPS=systemd-network expect_rejected 'the arca group does not exist'
fresh
rm "$seed/network/20-wg0.netdev" "$seed/node.json"
SEED_GROUPS='' apply >/dev/null

fresh
touch "$seed/authorized_keys"
expect_rejected 'unexpected entry in commissioning seed'
fresh
touch "$seed/.hidden"
expect_rejected 'unexpected entry in commissioning seed'
fresh
mkdir "$seed/network/nested"
expect_rejected 'invalid network unit filename'
fresh
rm "$seed/hostname"
ln -s /etc/passwd "$seed/hostname"
expect_rejected 'commissioning seed entry is not a regular file'
fresh
ln -s ../../../root/etc/shadow "$seed/network/30-escape.network"
expect_rejected 'commissioning seed entry is not a regular file'
fresh
mkdir "$seed/network/40-dir.network"
expect_rejected 'commissioning seed entry is not a regular file'
fresh
rm -r "$seed/network"
ln -s "$tmp" "$seed/network"
expect_rejected 'network is not a directory'
fresh
rm -r "$seed"
ln -s "$tmp" "$seed"
expect_rejected 'commissioning seed directory invalid'
fresh
rm -r "$seed"
: >"$seed"
expect_rejected 'commissioning seed directory invalid'
for name in 80-override.network 99-late.netdev 10-up.conf 1-short.network '10-up network' 10-.network \
    $'10-up.network\n20-wg0.netdev' $'10-up\t.network' 10-up.network.bak; do
    fresh
    : >"$seed/network/$name"
    expect_rejected 'invalid network unit filename'
done
for entry in 'SENSITIVE_MARKER_9999' 'network/SENSITIVE_MARKER_9999'; do
    fresh
    : >"$seed/$entry"
    reason='unexpected entry in commissioning seed'
    if [[ $entry == network/* ]]; then reason='invalid network unit filename'; fi
    expect_rejected "$reason"
    for output in "$tmp/tty0" "$tmp/console"; do
        grep -Fxq "arca-os2-seed: rejected the commissioning seed: $reason; nothing was installed." "$output"
        if grep -Fq 'SENSITIVE_MARKER_9999' "$output"; then exit 1; fi
    done
done
for body in '{' '[]' '"text"' '' '{}{}' '{} {"a": 1}'; do
    fresh
    printf '%s\n' "$body" >"$seed/node.json"
    expect_rejected 'node.json is not a single JSON object'
done
for body in 'flush ruleset' 'add rule inet arca_perimeter input accept' \
    'add element inet arca_perimeter ingress_tcp { 443; flush ruleset }' \
    'add element inet arca_perimeter admin_tcp { 2222 }' 'add element inet arca_perimeter ingress_tcp {' \
    'add element inet arca_perimeter ingress_tcp { 443,,80 }'; do
    fresh
    printf '%s\n' "$body" >"$seed/ingress-ports.nft"
    expect_rejected 'ingress-ports.nft does not pass the perimeter grammar'
done
long=$(printf 'a%.0s' {1..64})
for body in 'Node-A' 'node_a' '-node' 'node-' 'node.example.test' "$long" "$(printf 'node-a\nnode-b')" ''; do
    fresh
    printf '%s\n' "$body" >"$seed/hostname"
    expect_rejected 'hostname is not a single RFC 1123 host label'
done
fresh
head -c 65537 /dev/zero | tr '\0' ' ' >"$seed/node.json"
expect_rejected 'commissioning seed entry exceeds size limit'
fresh
head -c 16385 /dev/zero | tr '\0' '#' >"$seed/network/10-uplink.network"
expect_rejected 'commissioning seed entry exceeds size limit'
fresh
head -c 257 /dev/zero | tr '\0' 'a' >"$seed/hostname"
expect_rejected 'commissioning seed entry exceeds size limit'
printf '%s\n' 'Commissioning seed tests passed'
