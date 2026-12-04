#!/usr/bin/env bash
#
# End-to-end acceptance test for kernel-table ingestion with direct
# (RIB-scoped) redistribution into OSPFv3 AS-external LSAs.
#
# Topology (two network namespaces):
#
#   holo-a (ASBR, router-id 10.0.0.1) --veth-- holo-b (10.0.0.2)
#     ts0 dummy, kernel table 52 carries the "Tailscale" routes
#
# Asserts:
#   a) routes in table 52 are ingested into tailscale-v6;
#   b) the default IPv6 RIB never contains them (no leaking: the
#      maintainer invariant that routes in the default RIB are
#      installed routes);
#   c) they are originated as OSPFv3 AS-external LSAs, flooded to
#      holo-b, and installed in holo-b's IPv6 RIB;
#   d) deleting a route from table 52 flushes its LSA and withdraws
#      the route on holo-b, leaving the other intact.
#
# Requires root (netns + netlink) and a built target/debug/holod.
#
set -euo pipefail
cd "$(dirname "$0")"
REPO=$(cd ../.. && pwd)

VENV=${HOLO_TEST_VENV:-$HOME/.hermes/cache/scratch/holovenv}
HOLOD=$REPO/target/debug/holod
NB=$REPO/tests/lib/nb.py
NS_A=holo-a
NS_B=holo-b
WORK=$(mktemp -d /tmp/holo-redistribute-kernel-ospf.XXXXXX)
GEN=$WORK/gen
SOCK_A=$WORK/a/holod.sock
SOCK_B=$WORK/b/holod.sock
PIDS=()
FAILED=0

fail() { echo "FAIL: $*"; FAILED=1; }
ok()   { echo "ok:   $*"; }

cleanup() {
    for pid in "${PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
    ip netns del $NS_A 2>/dev/null || true
    ip netns del $NS_B 2>/dev/null || true
    # veth halves still in the root netns if setup failed between
    # `ip link add` and the `link set ... netns` moves.
    ip link del veth-a 2>/dev/null || true
    ip link del veth-b 2>/dev/null || true
    rm -rf /tmp/holo-redistribute-kernel-ospf-last
    mkdir -p /tmp/holo-redistribute-kernel-ospf-last
    cp -r "$WORK/logs" /tmp/holo-redistribute-kernel-ospf-last/ 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

nb() { "$VENV/bin/python" "$NB" "$@"; }

assert_contains() {
    local socket=$1 path=$2 pattern=$3 out
    for _ in $(seq 150); do
        out=$(nb get "$socket" "$path" 2>/dev/null || true)
        if grep -q -- "$pattern" <<<"$out"; then ok "$path contains $pattern"; return 0; fi
        sleep 0.1
    done
    fail "$path never contained $pattern (last: ${out:0:400})"
}
assert_absent() {
    local socket=$1 path=$2 pattern=$3 out
    sleep 1
    for _ in $(seq 50); do
        out=$(nb get "$socket" "$path" 2>/dev/null || true)
        if grep -q -- "$pattern" <<<"$out"; then fail "$path unexpectedly contains $pattern"; return 0; fi
        sleep 0.1
    done
    ok "$path does not contain $pattern"
}

# --- Toolchain --------------------------------------------------------------
[ -x "$HOLOD" ] || { echo "build holod first: cargo build -p holo-daemon"; exit 1; }
[ -x "$VENV/bin/python" ] || { echo "missing venv $VENV"; exit 1; }
mkdir -p "$GEN" "$WORK/a" "$WORK/b" "$WORK/logs"
chown holo:holoadm "$WORK" "$WORK/a" "$WORK/b" "$WORK/logs"
"$VENV/bin/python" -m grpc_tools.protoc -I "$REPO/proto" \
    --python_out="$GEN" --grpc_python_out="$GEN" "$REPO/proto/holo.proto"
export HOLO_GEN=$GEN

# --- Namespaces ---------------------------------------------------------------
ip netns add $NS_A
ip netns add $NS_B
ip link add veth-a type veth peer name veth-b
ip link set veth-a netns $NS_A
ip link set veth-b netns $NS_B
ip netns exec $NS_A ip link set lo up
ip netns exec $NS_A ip link set veth-a up
ip netns exec $NS_A ip -6 addr add fd10:0:0:1::1/64 dev veth-a
ip netns exec $NS_A ip link add ts0 type dummy
ip netns exec $NS_A ip link set ts0 up
ip netns exec $NS_B ip link set lo up
ip netns exec $NS_B ip link set veth-b up
ip netns exec $NS_B ip -6 addr add fd10:0:0:1::2/64 dev veth-b

# --- Daemon instances ---------------------------------------------------------
for inst in a b; do
    cat > "$WORK/$inst.toml" <<EOF
user = "holo"
group = "holoadm"
state_dir = "$WORK/$inst"

[logging.journald]
enabled = false

[logging.file]
enabled = true
dir = "$WORK/logs"
name = "$inst.log"
rotation = "never"
style = "compact"

[logging.stdout]
enabled = false
EOF
done
ip netns exec $NS_A "$HOLOD" -c "$WORK/a.toml" & PIDS+=($!)
ip netns exec $NS_B "$HOLOD" -c "$WORK/b.toml" & PIDS+=($!)
for sock in "$SOCK_A" "$SOCK_B"; do
    for _ in $(seq 50); do [ -S "$sock" ] && break; sleep 0.2; done
    [ -S "$sock" ] || { echo "holod did not create $sock"; exit 1; }
done

# --- Inject the "Tailscale" routes into kernel table 52 -------------------------
# (before the config commit, so the redistribute dump-on-subscribe is
# exercised, not just the live-notify path)
ip netns exec $NS_A ip -6 route add fd7a:115c:a1e0::42/128 dev ts0 table 52
ip netns exec $NS_A ip -6 route add fd00:beef::1/128 dev ts0 table 52

# --- Configuration --------------------------------------------------------------
nb commit "$SOCK_A" config-a.json
nb commit "$SOCK_B" config-b.json

RIB_A=/ietf-routing:routing/ribs/rib=name=tailscale-v6/routes/route
RIB_4A=/ietf-routing:routing/ribs/rib=name=ipv6/routes/route
RIB_4B=/ietf-routing:routing/ribs/rib=name=ipv6/routes/route
LSDB_B=/ietf-routing:routing/control-plane-protocols/control-plane-protocol=type=ietf-ospf:ospfv3,name=main/ietf-ospf:ospf/database

# a) Ingestion into the kernel-table RIB on the ASBR.
assert_contains "$SOCK_A" "$RIB_A" "fd7a:115c:a1e0::42/128"
assert_contains "$SOCK_A" "$RIB_A" "fd00:beef::1/128"

# b) The default RIB never contains the redistributed routes.
#    Probe first: the link-local connected route must be present,
#    proving the queried default-RIB path is real (a wrong path returns
#    an empty tree and makes every absence check vacuous).
assert_contains "$SOCK_A" "$RIB_4A" "fd10:0:0:1::/64"
assert_absent "$SOCK_A" "$RIB_4A" "fd7a:115c:a1e0::42/128"
assert_absent "$SOCK_A" "$RIB_4A" "fd00:beef::1/128"

# c) AS-external LSAs flooded to holo-b and installed via SPF.
assert_contains "$SOCK_B" "$LSDB_B" "fd7a:115c:a1e0::42/128"
assert_contains "$SOCK_B" "$LSDB_B" "fd00:beef::1/128"
assert_contains "$SOCK_B" "$RIB_4B" "fd7a:115c:a1e0::42/128"

# d) Withdrawal: delete from table 52 -> maxage LSA flooded -> route
#    withdrawn on holo-b, sibling route intact. (The maxage LSA itself
#    lingers in the LSDB for RemoveInterval, per RFC 2328, so only the
#    RIB is asserted.)
ip netns exec $NS_A ip -6 route del fd7a:115c:a1e0::42/128 dev ts0 table 52
assert_absent "$SOCK_B" "$RIB_4B" "fd7a:115c:a1e0::42/128"
assert_contains "$SOCK_B" "$RIB_4B" "fd00:beef::1/128"

# e) Kernel main table was never touched.
if ip netns exec $NS_A ip -6 route show table main | grep -q "fd00:beef::1"; then
    fail "route appeared in kernel main table"
else
    ok "kernel main table untouched"
fi

# f) Dual-source ownership (OSPFv3): the same prefix arrives from
#    table 52 and from a holo static route (northbound config,
#    protocol STATIC, distance 1). The kernel route (added first,
#    distance 0) keeps the external LSA; the STATIC withdrawal must not
#    tear it down (regression test for the redistribute_del owner check).
python3 - <<EOF
import json
d = json.load(open("config-a.json"))
d["ietf-routing:routing"]["control-plane-protocols"]["control-plane-protocol"].append({
    "name": "main", "type": "ietf-routing:static",
    "ietf-routing:static-routes": {"ietf-ipv6-unicast-routing:ipv6": {"route": [{
        "destination-prefix": "fd00:feed::1/128",
        "next-hop": {"next-hop-address": "fd10:0:0:1::2"}}]}}})
json.dump(d, open("$WORK/static-feed.json", "w"))
EOF
ip netns exec $NS_A ip -6 route add fd00:feed::1/128 dev ts0 table 52
assert_contains "$SOCK_A" "$RIB_A" "fd00:feed::1/128"
assert_contains "$SOCK_B" "$RIB_4B" "fd00:feed::1/128"
nb commit "$SOCK_A" "$WORK/static-feed.json"
assert_contains "$SOCK_A" "$RIB_4B" "fd00:feed::1/128"
sleep 1
nb commit-replace "$SOCK_A" config-a.json
sleep 1
assert_contains "$SOCK_B" "$RIB_4B" "fd00:feed::1/128"
ip netns exec $NS_A ip -6 route del fd00:feed::1/128 dev ts0 table 52
for _ in $(seq 50); do
    nb get "$SOCK_B" "$RIB_4B" 2>/dev/null | grep -q "fd00:feed::1/128" || break
    sleep 0.2
done
assert_absent "$SOCK_B" "$RIB_4B" "fd00:feed::1/128"

# g) Removing the redistribute-kernel entry flushes the external LSA
#    while ingestion continues. (fd7a:115c:a1e0::42/128 was deleted in
#    (d); fd00:beef::1/128 is still in table 52 and still advertised.)
python3 - <<EOF
import json
d = json.load(open("config-a.json"))
for cpp in d["ietf-routing:routing"]["control-plane-protocols"]["control-plane-protocol"]:
    ospf = cpp.get("ietf-ospf:ospf")
    if ospf:
        ospf.pop("holo-ospf:redistribute-kernel", None)
json.dump(d, open("$WORK/config-no-redist.json", "w"))
EOF
assert_contains "$SOCK_B" "$RIB_4B" "fd00:beef::1/128"
nb commit-replace "$SOCK_A" "$WORK/config-no-redist.json" > /dev/null
assert_absent "$SOCK_B" "$RIB_4B" "fd00:beef::1/128"
assert_contains "$SOCK_A" "$RIB_A" "fd00:beef::1/128"

# f2) Removing kernel-table-id unbinds the RIB: the watch stops and the
#     custom RIB empties (redistribute-kernel was already removed in (f),
#     as the leafref must requires a bound RIB).
python3 - <<EOF
import json
d = json.load(open("$WORK/config-no-redist.json"))
for rib in d["ietf-routing:routing"]["ribs"]["rib"]:
    rib.pop("holo-routing:kernel-table-id", None)
json.dump(d, open("$WORK/config-no-kernel.json", "w"))
EOF
nb commit-replace "$SOCK_A" "$WORK/config-no-kernel.json" > /dev/null
assert_absent "$SOCK_A" "$RIB_A" "fd00:beef::1/128"

# h) Negative test: an OSPFv3 instance must not reference an IPv4
#    kernel-table RIB (YANG must-expression).
python3 - <<EOF
import json
d = json.load(open("config-a.json"))
ribs = d["ietf-routing:routing"]["ribs"]["rib"]
ribs.append({"name": "wrong-af", "address-family": "ietf-routing:ipv4",
             "default-rib": False, "holo-routing:kernel-table-id": 53})
for cpp in d["ietf-routing:routing"]["control-plane-protocols"]["control-plane-protocol"]:
    ospf = cpp.get("ietf-ospf:ospf")
    if ospf:
        ospf["holo-ospf:redistribute-kernel"] = [{"rib": "wrong-af"}]
json.dump(d, open("$WORK/bad-af.json", "w"))
EOF
if nb commit-replace "$SOCK_A" "$WORK/bad-af.json" > /dev/null 2>&1; then
    fail "OSPFv3 referencing an IPv4 RIB: commit was accepted"
else
    ok "OSPFv3 referencing an IPv4 RIB: commit rejected"
fi

# i) Negative test: a plain `redistribute kernel` entry and a
#    RIB-scoped `redistribute-kernel` entry are mutually exclusive
#    (route notifications carry no RIB identity, so deleting one mode
#    could only over-flush the other's routes).
python3 - <<EOF
import json
d = json.load(open("config-a.json"))
for cpp in d["ietf-routing:routing"]["control-plane-protocols"]["control-plane-protocol"]:
    ospf = cpp.get("ietf-ospf:ospf")
    if ospf:
        ospf["holo-ospf:redistribute"] = [{"type": "holo-routing:kernel"}]
json.dump(d, open("$WORK/both-kernel.json", "w"))
EOF
if nb commit-replace "$SOCK_A" "$WORK/both-kernel.json" > /dev/null 2>&1; then
    fail "plain kernel + redistribute-kernel: commit was accepted"
else
    ok "plain kernel + redistribute-kernel: commit rejected"
fi

if [ "$FAILED" -eq 0 ]; then
    echo "PASS: redistribute-kernel-ospf acceptance test"
else
    echo "FAILURES present"
    exit 1
fi
