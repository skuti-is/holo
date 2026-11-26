#!/usr/bin/env bash
#
# End-to-end acceptance test for kernel-table ingestion + table-direct
# verified via RIPng route redistribution.
#
# Topology (two network namespaces):
#
#   holo-a (ASBR) --veth-- holo-b
#     ts0 dummy, kernel table 52 carries the "Tailscale" routes
#
# Asserts:
#   a) routes in table 52 are ingested into tailscale-v6; the default
#      IPv6 RIB never contains them;
#   b) the route is advertised in RIPng updates (route-type external)
#      and installed in holo-b's IPv6 RIB via ietf-rip:ripng;
#   c) all kernel-table routes are advertised (this path has no
#      import-policy gate; filtering belongs to route policies on
#      the learned-route path, not redistribute-kernel);
#   d) deleting the route from table 52 poisons it and withdraws the
#      route on holo-b.
#
# Requires root (netns + netlink) and a built target/debug/holod.
#
set -euo pipefail
cd "$(dirname "$0")"
REPO=$(cd ../.. && pwd)

VENV=${HOLO_TEST_VENV:-$HOME/.hermes/cache/scratch/holovenv}
HOLOD=$REPO/target/debug/holod
NB=$REPO/tests/lib/nb.py
NS_A=holo-rip-a
NS_B=holo-rip-b
WORK=$(mktemp -d /tmp/holo-redistribute-kernel-rip.XXXXXX)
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
    rm -rf /tmp/holo-redistribute-kernel-rip-last
    mkdir -p /tmp/holo-redistribute-kernel-rip-last
    cp -r "$WORK/logs" /tmp/holo-redistribute-kernel-rip-last/ 2>/dev/null || true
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
    return 0
}
assert_absent() {
    local socket=$1 path=$2 pattern=$3 out
    sleep 1
    for _ in $(seq 100); do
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
ip netns exec $NS_A ip -6 addr add fd10:0:0:2::1/64 dev veth-a
ip netns exec $NS_A ip link add ts0 type dummy
ip netns exec $NS_A ip link set ts0 up
ip netns exec $NS_B ip link set lo up
ip netns exec $NS_B ip link set veth-b up
ip netns exec $NS_B ip -6 addr add fd10:0:0:2::2/64 dev veth-b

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
# second redistributed route: withdrawal/reconfiguration tests
ip netns exec $NS_A ip -6 route add fd00:beef::1/128 dev ts0 table 52

# --- Configuration --------------------------------------------------------------
nb commit "$SOCK_A" config-a.json
nb commit "$SOCK_B" config-b.json

RIB_A=/ietf-routing:routing/ribs/rib=name=tailscale-v6/routes/route
RIB_4A=/ietf-routing:routing/ribs/rib=name=ipv6/routes/route
RIB_4B=/ietf-routing:routing/ribs/rib=name=ipv6/routes/route
RIP_A=/ietf-routing:routing/control-plane-protocols/control-plane-protocol=type=ietf-rip:ripng,name=main/ietf-rip:rip/ipv6/routes
RIP_B=$RIP_A

# a) Ingestion on the ASBR; the default RIB never sees the routes.
#    Probe first: the link-local connected route must be present,
#    proving the queried default-RIB path is real (a wrong path returns
#    an empty tree and makes every absence check vacuous).
assert_contains "$SOCK_A" "$RIB_4A" "fd10:0:0:2::/64"
assert_contains "$SOCK_A" "$RIB_A" "fd7a:115c:a1e0::42/128"
assert_contains "$SOCK_A" "$RIB_A" "fd00:beef::1/128"
assert_absent "$SOCK_A" "$RIB_4A" "fd7a:115c:a1e0::42/128"
assert_absent "$SOCK_A" "$RIB_4A" "fd00:beef::1/128"

# b) Redistributed route advertised in RIPng and installed via RIPng.
assert_contains "$SOCK_A" "$RIP_A" "fd7a:115c:a1e0::42/128"
assert_contains "$SOCK_A" "$RIP_A" "external"
assert_contains "$SOCK_B" "$RIP_B" "fd7a:115c:a1e0::42/128"
assert_contains "$SOCK_B" "$RIB_4B" "fd7a:115c:a1e0::42/128"

# c) Both kernel-table routes are advertised (no policy gate on this
#    path: filtering belongs to the protocols that have import policy).
assert_contains "$SOCK_B" "$RIP_B" "fd00:beef::1/128"

# c2) Learned vs redistributed coexistence: B learns fd10:0:0:9::1/128
# as a connected route on lo9 and advertises it; A also gets it as a
# redistributed candidate from table 52. The learned route must win,
# must survive withdrawal of the candidate, and the candidate must be
# re-promoted when the learned route times out.
route_type_of() {
    nb get "$1" "$RIP_A" 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
def find(o):
    if isinstance(o, dict):
        if "route" in o and isinstance(o["route"], list):
            return o["route"]
        for v in o.values():
            r = find(v)
            if r is not None:
                return r
    elif isinstance(o, list):
        for v in o:
            r = find(v)
            if r is not None:
                return r
    return None
for r in find(d) or []:
    if r.get("ipv6-prefix") == sys.argv[1]:
        print(r.get("route-type", ""))
        break
' "$2"
}
assert_route_type() {
    local prefix=$1 want=$2 got
    for _ in $(seq 150); do
        got=$(route_type_of "$SOCK_A" "$prefix" || true)
        if [ "$got" = "$want" ]; then ok "$prefix route-type $want"; return 0; fi
        sleep 0.1
    done
    fail "$prefix route-type is '$got', want '$want' entry: $(nb get "$SOCK_A" "$RIP_A" 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin)
def find(o):
    if isinstance(o, dict):
        if "route" in o and isinstance(o["route"], list): return o["route"]
        for v in o.values():
            r=find(v)
            if r is not None: return r
    elif isinstance(o, list):
        for v in o:
            r=find(v)
            if r is not None: return r
for x in find(d) or []:
    if x.get("ipv6-prefix")==sys.argv[1]: print(json.dumps(x))
' "$prefix" 2>/dev/null)"
}
ip netns exec $NS_B ip link add lo9 type dummy
ip netns exec $NS_B ip link set lo9 up
ip netns exec $NS_B ip -6 addr add fd10:0:0:9::1/128 dev lo9
cat > "$WORK/b-lo9.json" <<'EOF'
{
  "ietf-interfaces:interfaces": {
    "interface": [
      { "name": "lo9", "type": "iana-if-type:softwareLoopback",
        "ietf-ip:ipv6": {} }
    ]
  },
  "ietf-routing:routing": {
    "control-plane-protocols": {
      "control-plane-protocol": [
        {
          "type": "ietf-rip:ripng",
          "name": "main",
          "ietf-rip:rip": {
            "interfaces": { "interface": [ { "interface": "lo9" } ] }
          }
        }
      ]
    }
  }
}
EOF
nb commit "$SOCK_B" "$WORK/b-lo9.json"
sleep 2
ip netns exec $NS_A ip -6 route add fd10:0:0:9::1/128 dev ts0 table 52
assert_contains "$SOCK_A" "$RIP_A" "fd10:0:0:9::1/128"
# learned (rip) wins over the redistributed candidate
assert_route_type "fd10:0:0:9::1/128" "rip"
# withdrawing the candidate leaves the learned route untouched
ip netns exec $NS_A ip -6 route del fd10:0:0:9::1/128 dev ts0 table 52
assert_route_type "fd10:0:0:9::1/128" "rip"
# re-adding the candidate: learned still wins
ip netns exec $NS_A ip -6 route add fd10:0:0:9::1/128 dev ts0 table 52
assert_contains "$SOCK_A" "$RIB_A" "fd10:0:0:9::1/128"
assert_route_type "fd10:0:0:9::1/128" "rip"
# let the live notification settle before the interface teardown, so
# the candidate is guaranteed present when the learned route is GC'd
sleep 1
# B's veth goes down: A's interface-stop invalidation drops the
# learned route (ifindex match), and the still-present redistributed
# candidate is re-promoted without waiting for any resend.
ip netns exec $NS_B ip link set veth-b down
assert_route_type "fd10:0:0:9::1/128" "external"
ip netns exec $NS_A ip -6 route del fd10:0:0:9::1/128 dev ts0 table 52

# d) Withdrawal: delete from table 52 -> poisoned -> route withdrawn.
ip netns exec $NS_A ip -6 route del fd7a:115c:a1e0::42/128 dev ts0 table 52
assert_absent "$SOCK_B" "$RIB_4B" "fd7a:115c:a1e0::42/128"
assert_absent "$SOCK_A" "$RIB_4A" "fd7a:115c:a1e0::42/128"

# e) Kernel main table was never touched by the leak.
if ip netns exec $NS_A ip -6 route show table main | grep -q "fd00:beef::1"; then
    fail "route appeared in kernel main table"
else
    ok "kernel main table untouched"
fi

# f) Dual-source ownership: the same prefix arrives from a holo static
#    route (northbound config, protocol STATIC) and from table 52. The
#    kernel route re-takes the tracked slot (last writer wins); the
#    later STATIC withdrawal must not tear down the KERNEL-owned
#    candidate (regression test for the process_redistribute_del
#    ownership guard; pre-fix: the STATIC deletion poisoned the prefix
#    even though the kernel route lived on).
# The coexistence scenario (c) took veth-b down to force learned-route
# GC and never restored it; bring the pair back up so the static
# route's nexthop is resolvable and advertisements reach holo-b again.
ip netns exec $NS_B ip link set veth-b up
sleep 2
python3 - <<EOF
import json
d = json.load(open("config-a.json"))
d["ietf-routing:routing"]["control-plane-protocols"]["control-plane-protocol"].append({
    "name": "main", "type": "ietf-routing:static",
    "ietf-routing:static-routes": {"ietf-ipv6-unicast-routing:ipv6": {"route": [{
        "destination-prefix": "fd00:feed::1/128",
        "next-hop": {"next-hop-address": "fd10:0:0:2::2"}}]}}})
json.dump(d, open("$WORK/static-feed.json", "w"))
EOF
nb commit "$SOCK_A" "$WORK/static-feed.json"
assert_contains "$SOCK_A" "$RIB_4B" "fd10:0:0:2::/64"
assert_contains "$SOCK_A" "$RIB_4B" "fd00:feed::1/128"
assert_contains "$SOCK_A" "$RIP_A" "fd00:feed::1/128"
assert_contains "$SOCK_B" "$RIP_B" "fd00:feed::1/128"
ip netns exec $NS_A ip -6 route add fd00:feed::1/128 dev ts0 table 52
assert_contains "$SOCK_A" "$RIB_A" "fd00:feed::1/128"
sleep 1
nb commit-replace "$SOCK_A" config-a.json
# REPLACE flaps the managed interface; let the instance restart and
# re-subscribe settle before the owner withdrawal, or the poison
# notification is dropped and holo-b can only age the route out.
sleep 3
assert_contains "$SOCK_B" "$RIP_B" "fd00:feed::1/128"
ip netns exec $NS_A ip -6 route del fd00:feed::1/128 dev ts0 table 52
# Assert on holo-b's RIB, not the RIP view: a poisoned entry legitimately
# lingers in the protocol state until the GC timeout (same as scenario d).
for _ in $(seq 75); do
    nb get "$SOCK_B" "$RIB_4B" 2>/dev/null | grep -q "fd00:feed::1/128" || break
    sleep 0.2
done
assert_absent "$SOCK_B" "$RIB_4B" "fd00:feed::1/128"

# g) Removing the redistribute-kernel entry poisons and withdraws the
#    route on the neighbor while ingestion continues.
assert_contains "$SOCK_B" "$RIP_B" "fd00:beef::1/128"
python3 - <<EOF
import json
d = json.load(open("config-a.json"))
for cpp in d["ietf-routing:routing"]["control-plane-protocols"]["control-plane-protocol"]:
    rip = cpp.get("ietf-rip:rip")
    if rip:
        rip.pop("holo-rip:redistribute-kernel", None)
json.dump(d, open("$WORK/config-no-redist.json", "w"))
EOF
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

# h) Negative test: a RIPng instance must not reference an IPv4
#    kernel-table RIB (YANG must-expression).
python3 - <<EOF
import json
d = json.load(open("config-a.json"))
ribs = d["ietf-routing:routing"]["ribs"]["rib"]
ribs.append({"name": "wrong-af", "address-family": "ietf-routing:ipv4",
             "default-rib": False, "holo-routing:kernel-table-id": 53})
for cpp in d["ietf-routing:routing"]["control-plane-protocols"]["control-plane-protocol"]:
    rip = cpp.get("ietf-rip:rip")
    if rip:
        rip["holo-rip:redistribute-kernel"] = [{"rib": "wrong-af"}]
json.dump(d, open("$WORK/bad-af.json", "w"))
EOF
if nb commit-replace "$SOCK_A" "$WORK/bad-af.json" > /dev/null 2>&1; then
    fail "RIPng referencing an IPv4 RIB: commit was accepted"
else
    ok "RIPng referencing an IPv4 RIB: commit rejected"
fi

# Negative test: a plain `redistribute kernel` entry and a RIB-scoped
# `redistribute-kernel` entry are mutually exclusive (route notifications
# carry no RIB identity, so deleting one mode could only over-flush the
# other's routes).
python3 - <<EOF
import json
d = json.load(open("config-a.json"))
for cpp in d["ietf-routing:routing"]["control-plane-protocols"]["control-plane-protocol"]:
    rip = cpp.get("ietf-rip:rip")
    if rip:
        rip["holo-rip:redistribute"] = [{"type": "holo-routing:kernel"}]
json.dump(d, open("$WORK/both-kernel.json", "w"))
EOF
if nb commit-replace "$SOCK_A" "$WORK/both-kernel.json" > /dev/null 2>&1; then
    fail "plain kernel + redistribute-kernel: commit was accepted"
else
    ok "plain kernel + redistribute-kernel: commit rejected"
fi

if [ "$FAILED" -eq 0 ]; then
    echo "PASS: redistribute-kernel-rip acceptance test"
else
    echo "FAILURES present"
    exit 1
fi
