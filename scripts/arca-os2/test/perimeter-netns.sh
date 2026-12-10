#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Exercise the Layer 1 perimeter in throwaway network namespaces; needs root, nft, ip and python3.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
lib=$repo/os2/mkosi.extra/usr/lib/arca-os2
[[ $(id -u) == 0 ]] || { echo 'perimeter-netns.sh needs root' >&2; exit 1; }
tmp=$(mktemp -d)
host=arca-perimeter-host.$$
peer=arca-perimeter-peer.$$
cleanup() {
    ip netns pids "$host" 2>/dev/null | xargs -r kill 2>/dev/null || :
    ip netns del "$host" 2>/dev/null || :
    ip netns del "$peer" 2>/dev/null || :
    python3 -c 'import shutil, sys; shutil.rmtree(sys.argv[1])' "$tmp"
}
trap cleanup EXIT
fail() { printf 'perimeter: %s\n' "$*" >&2; exit 1; }
in_host() { nsenter --net="/run/netns/$host" "$@"; }
in_peer() { nsenter --net="/run/netns/$peer" "$@"; }

ip netns add "$host"
ip netns add "$peer"
ip link add wan0 netns "$host" type veth peer name wan0 netns "$peer"
ip link add fab0 netns "$host" type veth peer name fab0 netns "$peer"
in_host ip addr add 192.0.2.1/24 dev wan0
in_host ip addr add 2001:db8::1/64 dev wan0 nodad
in_host ip addr add 198.51.100.1/24 dev fab0
in_peer ip addr add 192.0.2.2/24 dev wan0
in_peer ip addr add 192.0.2.3/24 dev wan0
in_peer ip addr add 2001:db8::2/64 dev wan0 nodad
in_peer ip addr add 198.51.100.2/24 dev fab0
for ns in "$host" "$peer"; do
    for link in lo wan0 fab0; do
        nsenter --net="/run/netns/$ns" ip link set "$link" up
    done
done

# The loader reads fixture paths so the test never touches the running host's /etc.
sed -e "s|/usr/lib/arca-os2/nftables/perimeter.nft|$lib/nftables/perimeter.nft|" \
    -e "s|/etc/arca-os/ingress-ports.nft|$tmp/ingress-ports.nft|" "$lib/perimeter" >"$tmp/perimeter"
in_host sh "$tmp/perimeter" start | grep -Fq 'perimeter is closed' || fail 'closed start'

cat >"$tmp/server.py" <<'PY'
import socket, sys, threading
def serve(port):
    s = socket.socket(socket.AF_INET6)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("::", port)); s.listen(1024)
    while True:
        s.accept()[0].close()
for port in map(int, sys.argv[1:]):
    threading.Thread(target=serve, args=(port,), daemon=True).start()
threading.Event().wait()
PY
cat >"$tmp/probe.py" <<'PY'
import socket, sys
src, dst, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
s = socket.socket(socket.AF_INET6 if ":" in dst else socket.AF_INET)
s.settimeout(1)
s.bind((src, 0))
try:
    s.connect((dst, port)); print("open")
except ConnectionRefusedError:
    print("refused")
except OSError:
    print("filtered")
PY
in_host python3 "$tmp/server.py" 22 443 7000 7445 8080 &
for _ in $(seq 50); do
    in_host python3 -c 'import socket; socket.create_connection(("127.0.0.1", 8080), 1)' 2>/dev/null && break
    in_host python3 -c 'import time; time.sleep(0.1)'
done
expect() {
    local want=$1 src=$2 dst=$3 port=$4 got
    got=$(in_peer python3 "$tmp/probe.py" "$src" "$dst" "$port")
    [[ $got == "$want" ]] || fail "$src -> $dst:$port is $got, expected $want"
}
counter() {
    in_host nft -j list chain inet arca_perimeter input | python3 -c '
import json, sys
rules = [item["rule"] for item in json.load(sys.stdin)["nftables"] if "rule" in item]
print(sum(e["counter"]["packets"] for r in rules if r.get("comment") == sys.argv[1] for e in r["expr"] if "counter" in e))' "$1"
}

in_host python3 "$tmp/probe.py" 127.0.0.1 127.0.0.1 22 | grep -qx open || fail 'loopback must stay open'
expect filtered 192.0.2.2 192.0.2.1 443
in_peer ping -c 1 -W 2 192.0.2.1 >/dev/null || fail 'ICMP echo'
in_peer ping -6 -c 1 -W 2 2001:db8::1 >/dev/null || fail 'IPv6 neighbor discovery and echo'

cat >"$tmp/ingress-ports.nft" <<'NFT'
# Declared by Arca.
add element inet arca_perimeter ingress_tcp { 22, 443 }
add element inet arca_perimeter fabric_ifaces { "fab0" }
add element inet arca_perimeter fabric_tcp { 22, 7000-7999 }
NFT
in_host sh "$tmp/perimeter" reload >/dev/null
expect open 192.0.2.2 192.0.2.1 443
expect open 2001:db8::2 2001:db8::1 443
expect filtered 192.0.2.2 192.0.2.1 22
expect filtered 192.0.2.2 192.0.2.1 7445
expect filtered 192.0.2.2 192.0.2.1 8080
expect filtered 192.0.2.2 192.0.2.1 7000
expect open 198.51.100.2 198.51.100.1 7000
expect filtered 198.51.100.2 198.51.100.1 22
expect filtered 198.51.100.2 198.51.100.1 7445

printf 'flush ruleset\n' >"$tmp/ingress-ports.nft"
if in_host sh "$tmp/perimeter" reload 2>/dev/null; then
    fail 'a declaration with arbitrary rules was accepted'
fi
expect open 192.0.2.2 192.0.2.1 443
mv "$tmp/ingress-ports.nft" "$tmp/removed.nft"
in_host sh "$tmp/perimeter" reload | grep -Fq 'perimeter is closed' || fail 'removed declaration'
expect filtered 192.0.2.2 192.0.2.1 443
expect filtered 198.51.100.2 198.51.100.1 7000
printf '%s\n' 'add element inet arca_perimeter ingress_tcp { 443 }' >"$tmp/ingress-ports.nft"
in_host sh "$tmp/perimeter" reload >/dev/null
expect open 192.0.2.2 192.0.2.1 443

in_peer python3 - <<'PY'
import socket, struct
def csum(data):
    data += b"\0" * (len(data) % 2)
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    total = (total >> 16) + (total & 0xFFFF)
    return ~(total + (total >> 16)) & 0xFFFF
src, dst = socket.inet_aton("192.0.2.2"), socket.inet_aton("192.0.2.1")
tcp = struct.pack("!HHIIBBHHH", 40000, 443, 1, 0, 5 << 4, 0x03, 1024, 0, 0)
tcp = tcp[:16] + struct.pack("!H", csum(src + dst + struct.pack("!BBH", 0, 6, len(tcp)) + tcp)) + tcp[18:]
s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_TCP)
for _ in range(3):
    s.sendto(tcp, ("192.0.2.1", 0))
PY
[[ $(counter invalid) -ge 1 ]] || fail 'SYN+FIN was not dropped as invalid'

in_peer python3 - <<'PY'
import socket
for _ in range(400):
    s = socket.socket()
    s.setblocking(False)
    s.bind(("192.0.2.3", 0))
    try:
        s.connect(("192.0.2.1", 443))
    except BlockingIOError:
        pass
PY
in_host nft list set inet arca_perimeter banned_v4 | grep -Fq 192.0.2.3 || fail 'SYN burst source was not banned'
expect filtered 192.0.2.3 192.0.2.1 443

for port in $(seq 9000 9040); do
    in_peer python3 -c 'import socket, sys; s = socket.socket(); s.setblocking(False); s.bind(("192.0.2.2", 0))
try: s.connect(("192.0.2.1", int(sys.argv[1])))
except BlockingIOError: pass' "$port"
done
in_host nft list set inet arca_perimeter banned_v4 | grep -Fq 192.0.2.2 || fail 'port scanner was not banned'
expect filtered 192.0.2.2 192.0.2.1 443
[[ $(counter banned) -ge 1 ]] || fail 'banned source was not counted'
printf '%s\n' 'Perimeter namespace test passed'
