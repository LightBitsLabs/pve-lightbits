#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026-present Lightbits Labs Ltd.
#
# Live end-to-end test for a storage whose lb_api_host is Lightbits ICM with
# at least two clusters attached (Tech Preview), run ON a Proxmox VE node that
# already has such a storage configured. ICM decides which cluster a new disk
# is created on, so the disks of one storage entry end up on different
# clusters. The test drives the real qemu-server flows and checks, for disks
# on two different clusters:
#
#   1. the storage is active,
#   2. two VMs get disks on two different clusters and both start,
#   3. every device link points at the namespace of the right cluster with
#      the volume's own UUID (never at another volume with the same NSID),
#   4. data written to the devices survives resize, live migration to a peer
#      node and back, and a full clone,
#   5. hot-add, snapshot and snapshot delete work,
#   6. snapshot rollback is refused up front, and the VM is neither stopped
#      nor left locked,
#   7. stopping the VMs of one cluster drops only that cluster's
#      discovery-client seed and NVMe connection,
#   8. offline migration and a cold start on the peer work,
#   9. destroying everything leaves no volume, link, seed or connection.
#
# This script contains no addresses or credentials: it works through the
# storage already configured on this node.
#
# Usage:
#   STORAGE=lb-icm VMID=9200 [PEER=<other-node>] ./t/e2e/icm_multicluster.sh
#
# VMID, VMID+1 and VMID+2 are used and must not exist. Without PEER (default:
# the first other node of the Proxmox cluster) the migration steps are skipped.
#
# The storage must be idle on this node (no active disk of another VM): the
# release checks expect its seed, links and connections to be the test's own.
# The test writes to the raw devices of the disks it creates, and only after
# their mapping has been verified.
#
# The script's own API requests (curl -k) do not verify the certificate,
# whatever lb_fingerprint / lb_ssl_verify / lb_ca_file the storage entry
# sets; like the other t/e2e scripts, it is meant for a lab network.

set -u
STORAGE="${STORAGE:-lb-storage}"
VMID="${VMID:-9200}"
VM2=$((VMID + 1)); VM3=$((VMID + 2))
POLL="${ICM_POLL_SECONDS:-35}"   # ICM refreshes its view of the clusters about every 30 s
LOCAL="$(hostname)"
PEER="${PEER-$(pvecm nodes 2>/dev/null | awk -v me="$LOCAL" '$1 ~ /^[0-9]+$/ && $3 != me {print $3; exit}')}"

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
note(){ echo "      $1"; }

scfg_val() {
    awk -v s="$1" -v k="$2" '
        /^[a-z]+: /   { in_blk = ($0 == "lightbits: " s) ; next }
        in_blk && $1 == k { sub(/^[ \t]*[^ \t]+[ \t]+/, ""); print; exit }' /etc/pve/storage.cfg
}
API_HOSTS="$(scfg_val "$STORAGE" lb_api_host)"
JWT="$(scfg_val "$STORAGE" lb_jwt)"
[ -n "$JWT" ] || JWT="$(head -n1 "/etc/pve/priv/storage/$STORAGE.pw" 2>/dev/null)"
PROJECT="$(scfg_val "$STORAGE" lb_project)"; PROJECT="${PROJECT:-default}"
[ -n "$API_HOSTS" ] && [ -n "$JWT" ] || { echo "ABORT: storage '$STORAGE' not in /etc/pve/storage.cfg" >&2; exit 1; }

api() {   # api <METHOD> <path>
    local h out code
    for h in ${API_HOSTS//,/ }; do
        out="$(curl -sk -m 20 -H "Authorization: Bearer $JWT" -X "$1" -w $'\n%{http_code}' "https://$h$2" 2>/dev/null)" || continue
        code="${out##*$'\n'}"
        case "$code" in 2*) printf '%s' "${out%$'\n'*}"; return 0 ;; 4*) return 1 ;; esac
    done
    return 1
}
jget() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

[ "$(api GET /api/v2/version | jget 'd.get("serviceType")' 2>/dev/null)" = ICM ] \
    || { echo "ABORT: lb_api_host of '$STORAGE' is not ICM; this test needs an ICM endpoint." >&2; exit 1; }
CLUSTERS_JSON="$(api GET /api/v2/clusters)"
NCONN="$(printf '%s' "$CLUSTERS_JSON" | jget 'sum(1 for c in d["clusters"] if c["clusterConnectionStatus"]["accessConnectionStatus"]=="Connected")')"
[ "${NCONN:-0}" -ge 2 ] || { echo "ABORT: ICM has $NCONN connected cluster(s); this test needs two." >&2; exit 1; }
for v in $VMID $VM2 $VM3; do
    qm config "$v" >/dev/null 2>&1 && { echo "ABORT: VMID $v already exists." >&2; exit 1; }
done
[ -z "$(ls "/dev/lightbits/$STORAGE/" 2>/dev/null)" ] \
    || { echo "ABORT: storage '$STORAGE' has active disks on this node; this test needs it idle." >&2; exit 1; }

cluster_nqn() { printf '%s' "$CLUSTERS_JSON" | jget "[c['subsystemNqn'] for c in d['clusters'] if c['id']=='$1'][0]"; }
vol_cluster() { api GET "/api/v2/volumes/$1?projectName=$PROJECT" | jget 'd.get("clusterId","")'; }
vol_size()    { api GET "/api/v2/volumes/$1?projectName=$PROJECT" | jget 'd.get("size","")'; }
disk_uuid()   {   # UUID at the end of the volume name (the storage id may hold one too)
    qm config "$1" 2>/dev/null | awk -v k="$2:" '$1==k { v=$2; sub(/,.*$/, "", v); sub(/^[^:]*:/, "", v)
        if (match(v, /[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/)) print substr(v, RSTART, RLENGTH) }'
}
vm_disks()    { qm config "$1" 2>/dev/null | awk -v s="$STORAGE:vm-" '$1 ~ /^scsi[0-9]+:$/ && index($2, s)==1 { sub(":", "", $1); print $1 }'; }
link_of()     { echo "/dev/lightbits/$STORAGE/$1"; }
SEED="/etc/discovery-client/discovery.d/lightbits-$STORAGE.conf"
seed_nqns()   { [ -f "$SEED" ] && grep -o -- '-n [^ ]*' "$SEED" | awk '{print $2}' | sort -u; }
connected_nqns() { cat /sys/class/nvme/nvme*/subsysnqn 2>/dev/null | sort -u; }
other_links_on() {   # links of OTHER storages mapping the NQN
    local l n
    for l in /dev/lightbits/*/*; do
        [ -L "$l" ] || continue
        case "$l" in "/dev/lightbits/$STORAGE/"*) continue ;; esac
        n="$(basename "$(readlink -f "$l")")"
        [ "$(cat "/sys/block/$n/device/subsysnqn" 2>/dev/null)" = "$1" ] && return 0
    done
    return 1
}

# Shell text that checks one volume's mapping; run locally or on the peer.
map_check_cmd() {   # <uuid> <expected nqn>
    cat <<EOS
l=/dev/lightbits/$STORAGE/$1
[ -b "\$l" ] || { echo "no block device at \$l"; exit 1; }
n=\$(basename "\$(readlink -f "\$l")")
u=\$(cat /sys/block/\$n/uuid 2>/dev/null); q=\$(cat /sys/block/\$n/device/subsysnqn 2>/dev/null)
[ "\$u" = "$1" ] || { echo "\$l -> \$n has uuid \$u"; exit 1; }
[ "\$q" = "$2" ] || { echo "\$l -> \$n is in subsystem \$q, expected $2"; exit 1; }
EOS
}
on() {   # on <node> ; script on stdin
    if [ "$1" = "$LOCAL" ]; then bash -s; else ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$1" bash -s; fi
}
check_map() {   # <node> <uuid> <label>
    local nqn out
    nqn="$(cluster_nqn "$(vol_cluster "$2")")"
    if out="$(map_check_cmd "$2" "$nqn" | on "$1" 2>&1)"; then ok "$3"; else bad "$3: $out"; fi
}
# Prints the checksum of the first 4 MiB, or nothing (and fails) if the read fails or is short.
md5_cmd() {
    cat <<EOS
set -o pipefail
t=\$(mktemp) || exit 1
dd if=/dev/lightbits/$STORAGE/$1 of=\$t bs=1M count=4 iflag=direct 2>/dev/null && [ "\$(stat -c %s \$t)" = 4194304 ] && md5sum < \$t | cut -d' ' -f1
r=\$?; rm -f \$t; exit \$r
EOS
}
dev_md5() { md5_cmd "$2" | on "$1"; }

VMS_CREATED=""
cleanup() {
    for v in $VMS_CREATED; do
        for n in "$LOCAL" $PEER; do
            echo "qm stop $v --skiplock 1 >/dev/null 2>&1; qm destroy $v --purge 1 --skiplock 1 >/dev/null 2>&1" | on "$n" >/dev/null 2>&1
        done
    done
}
trap cleanup EXIT

echo "== 1. storage status =="
if pvesm status 2>/dev/null | awk -v s="$STORAGE" '$1==s && $3=="active"{f=1} END{exit !f}'; then
    ok "storage '$STORAGE' is active"
else bad "storage '$STORAGE' is not active"; fi

echo "== 2. disks on two clusters =="
qm create "$VMID" --name lb-icm-e2e-a --memory 256 --scsihw virtio-scsi-single --scsi0 "$STORAGE:1" >/dev/null || { echo "ABORT: qm create failed" >&2; exit 1; }
VMS_CREATED="$VMID"
U1="$(disk_uuid "$VMID" scsi0)"; C1="$(vol_cluster "$U1")"
note "VM $VMID scsi0 = $U1 on cluster $C1"
sleep "$POLL"
qm create "$VM2" --name lb-icm-e2e-b --memory 256 --scsihw virtio-scsi-single --scsi0 "$STORAGE:1" >/dev/null || { echo "ABORT: qm create failed" >&2; exit 1; }
VMS_CREATED="$VMID $VM2"
K2=scsi0; U2="$(disk_uuid "$VM2" scsi0)"; C2="$(vol_cluster "$U2")"
for i in 1 2 3 4 5 6; do
    [ -n "$C2" ] && [ "$C2" != "$C1" ] && break
    sleep "$POLL"
    qm set "$VM2" --scsi$i "$STORAGE:1" >/dev/null || break
    K2="scsi$i"; U2="$(disk_uuid "$VM2" "$K2")"; C2="$(vol_cluster "$U2")"
done
note "VM $VM2 $K2 = $U2 on cluster $C2"
if [ -n "$C1" ] && [ -n "$C2" ] && [ "$C1" != "$C2" ]; then ok "ICM placed disks of one storage on two clusters"
else echo "ABORT: could not get disks on two clusters" >&2; exit 1; fi
N1="$(cluster_nqn "$C1")"; N2="$(cluster_nqn "$C2")"

echo "== 3. start, device mapping =="
if qm start "$VMID" >/dev/null 2>&1 && qm start "$VM2" >/dev/null 2>&1; then ok "both VMs start"; else bad "a VM did not start"; fi
check_map "$LOCAL" "$U1" "VM $VMID disk maps to its own volume on cluster 1"
check_map "$LOCAL" "$U2" "VM $VM2 disk maps to its own volume on cluster 2"
for k in $(vm_disks "$VM2"); do
    [ "$k" = "$K2" ] && continue
    check_map "$LOCAL" "$(disk_uuid "$VM2" "$k")" "VM $VM2 $k maps to its own volume"
done
if [ "$(seed_nqns | tr '\n' ' ')" = "$(printf '%s\n%s\n' "$N1" "$N2" | sort -u | tr '\n' ' ')" ]; then
    ok "discovery-client seed lists both clusters"
else bad "discovery-client seed lists: $(seed_nqns | tr '\n' ' ')"; fi

echo "== 4. data =="
# Raw writes follow: never write through a link that is not proven to be the test's own disk.
for u in "$U1" "$U2"; do
    map_check_cmd "$u" "$(cluster_nqn "$(vol_cluster "$u")")" | on "$LOCAL" >/dev/null 2>&1 \
        || { echo "ABORT: mapping of $u not verified; not writing to its device." >&2; exit 1; }
done
for u in "$U1" "$U2"; do
    dd if=/dev/urandom of="$(link_of "$u")" bs=1M count=4 oflag=direct 2>/dev/null \
        || { echo "ABORT: could not write to the device of $u." >&2; exit 1; }
done
M1="$(dev_md5 "$LOCAL" "$U1")"; M2="$(dev_md5 "$LOCAL" "$U2")"
if [ -n "$M1" ] && [ -n "$M2" ] && [ "$M1" != "$M2" ]; then ok "distinct data written to both disks"; else bad "could not write distinct data"; fi

echo "== 5. online resize =="
for pair in "$VMID scsi0 $U1" "$VM2 $K2 $U2"; do
    set -- $pair
    if qm resize "$1" "$2" +1G >/dev/null 2>&1; then
        want="$(vol_size "$3")"; got=""
        for _ in $(seq 1 15); do got="$(blockdev --getsize64 "$(link_of "$3")" 2>/dev/null)"; [ "$got" = "$want" ] && break; sleep 1; done
        if [ "$want" = 2147483648 ] && [ "$got" = "$want" ]; then ok "VM $1 $2 resized online to 2 GiB on the device"
        else bad "VM $1 $2 resize: volume $want, device $got"; fi
    else bad "qm resize $1 $2 failed"; fi
done
[ "$(dev_md5 "$LOCAL" "$U1")" = "$M1" ] && [ "$(dev_md5 "$LOCAL" "$U2")" = "$M2" ] && ok "data intact after resize" || bad "data changed after resize"

echo "== 6. hot-add =="
if qm set "$VMID" --scsi7 "$STORAGE:1" >/dev/null 2>&1; then
    UH="$(disk_uuid "$VMID" scsi7)"
    check_map "$LOCAL" "$UH" "hot-added disk maps to its own volume (cluster $(vol_cluster "$UH"))"
else bad "hot-add failed"; fi

echo "== 7. snapshots =="
if qm snapshot "$VMID" e2esnap >/dev/null 2>&1 && qm snapshot "$VM2" e2esnap >/dev/null 2>&1; then ok "snapshot of both VMs"; else bad "snapshot failed"; fi
RB="$(qm rollback "$VM2" e2esnap 2>&1)"; RBRC=$?
if [ $RBRC -ne 0 ] && echo "$RB" | grep -q "not available when lb_api_host is Lightbits ICM"; then ok "rollback is refused with a clear message"
else bad "rollback: rc=$RBRC, output: $RB"; fi
if qm status "$VM2" | grep -q running && ! qm config "$VM2" | grep -q '^lock:'; then ok "refused rollback left the VM running and unlocked"
else bad "after refused rollback: $(qm status "$VM2"), $(qm config "$VM2" | grep '^lock:')"; fi
if qm delsnapshot "$VMID" e2esnap >/dev/null 2>&1 && qm delsnapshot "$VM2" e2esnap >/dev/null 2>&1; then ok "snapshot delete on both VMs"; else bad "snapshot delete failed"; fi

if [ -n "$PEER" ]; then
    echo "== 8. live migration to $PEER and back =="
    if qm migrate "$VMID" "$PEER" --online >/dev/null 2>&1 && qm migrate "$VM2" "$PEER" --online >/dev/null 2>&1; then ok "live migration of both VMs to $PEER"; else bad "live migration to $PEER failed"; fi
    check_map "$PEER" "$U1" "on $PEER: VM $VMID disk maps to its own volume"
    check_map "$PEER" "$U2" "on $PEER: VM $VM2 disk maps to its own volume"
    [ "$(dev_md5 "$PEER" "$U1")" = "$M1" ] && [ "$(dev_md5 "$PEER" "$U2")" = "$M2" ] && ok "data intact on $PEER" || bad "data differs on $PEER"
    if [ -z "$(ls "/dev/lightbits/$STORAGE/" 2>/dev/null)" ] && [ ! -f "$SEED" ]; then ok "source node released links and discovery-client seed"
    else bad "source node still has: $(ls "/dev/lightbits/$STORAGE/" 2>/dev/null | tr '\n' ' ') seed=$([ -f "$SEED" ] && echo present)"; fi
    for n in "$N1" "$N2"; do
        other_links_on "$n" && continue
        connected_nqns | grep -qx "$n" && bad "source node still connected to $n" || ok "source node disconnected from ${n##*:}"
    done
    if echo "qm migrate $VMID $LOCAL --online >/dev/null 2>&1 && qm migrate $VM2 $LOCAL --online >/dev/null 2>&1" | on "$PEER"; then ok "live migration back"; else bad "live migration back failed"; fi
    check_map "$LOCAL" "$U1" "back home: VM $VMID disk maps to its own volume"
    check_map "$LOCAL" "$U2" "back home: VM $VM2 disk maps to its own volume"
    [ "$(dev_md5 "$LOCAL" "$U1")" = "$M1" ] && [ "$(dev_md5 "$LOCAL" "$U2")" = "$M2" ] && ok "data intact after the round trip" || bad "data differs after the round trip"
else
    echo "== 8. live migration: SKIPPED (no PEER) =="
fi

echo "== 9. full clone of a running VM =="
VMS_CREATED="$VMID $VM2 $VM3"   # before the clone, so an interrupted clone is cleaned up too
if qm clone "$VM2" "$VM3" --full 1 --storage "$STORAGE" --name lb-icm-e2e-clone >/dev/null 2>&1; then
    UC="$(disk_uuid "$VM3" "$K2")"
    if qm start "$VM3" >/dev/null 2>&1; then ok "clone starts"; else bad "clone did not start"; fi
    check_map "$LOCAL" "$UC" "clone disk maps to its own volume (cluster $(vol_cluster "$UC"))"
    [ "$(dev_md5 "$LOCAL" "$UC")" = "$M2" ] && ok "clone carries the source data" || bad "clone data differs from the source"
else bad "full clone failed"; fi

echo "== 10. per-cluster release =="
qm stop "$VM2" >/dev/null 2>&1; qm stop "$VM3" >/dev/null 2>&1
want=""; for k in $(vm_disks "$VMID"); do want="$want$(cluster_nqn "$(vol_cluster "$(disk_uuid "$VMID" "$k")")")"$'\n'; done
want="$(printf '%s' "$want" | sort -u | tr '\n' ' ')"
if [ "$(seed_nqns | tr '\n' ' ')" = "$want" ]; then ok "seed lists exactly the clusters still in use"
else bad "seed lists '$(seed_nqns | tr '\n' ' ')', in use '$want'"; fi
for n in "$N1" "$N2"; do
    case " $want" in *" $n "*) connected_nqns | grep -qx "$n" && ok "still connected to the cluster in use (${n##*:})" || bad "lost the connection to $n" ;;
    *) other_links_on "$n" || { connected_nqns | grep -qx "$n" && bad "still connected to unused $n" || ok "disconnected from the cluster no longer in use (${n##*:})"; } ;; esac
done
qm status "$VMID" | grep -q running && ok "the remaining VM keeps running" || bad "the remaining VM stopped"

if [ -n "$PEER" ]; then
    echo "== 11. offline migration, cold start on $PEER =="
    qm stop "$VMID" >/dev/null 2>&1
    if qm migrate "$VM2" "$PEER" >/dev/null 2>&1 && echo "qm start $VM2 >/dev/null 2>&1" | on "$PEER"; then ok "offline migration and cold start on $PEER"
    else bad "offline migration or cold start on $PEER failed"; fi
    check_map "$PEER" "$U2" "on $PEER after cold start: disk maps to its own volume"
    [ "$(dev_md5 "$PEER" "$U2")" = "$M2" ] && ok "data intact after cold start on $PEER" || bad "data differs after cold start on $PEER"
    echo "qm stop $VM2 >/dev/null 2>&1; qm migrate $VM2 $LOCAL >/dev/null 2>&1" | on "$PEER" || bad "could not bring VM $VM2 back"
fi

echo "== 12. destroy =="
keep=""   # a VM that could not be destroyed stays registered for the exit cleanup
for v in $VMS_CREATED; do
    qm config "$v" >/dev/null 2>&1 || continue   # never created (clone failed)
    qm stop "$v" >/dev/null 2>&1
    qm destroy "$v" --purge 1 >/dev/null 2>&1 || { bad "qm destroy $v failed"; keep="$keep $v"; }
done
VMS_CREATED="$keep"
left="?"; listed=0
for _ in $(seq 1 12); do
    if vols="$(api GET "/api/v2/volumes?projectName=$PROJECT")" \
        && left="$(printf '%s' "$vols" | jget "' '.join(v['name'] for v in d['volumes'] if v['name'].startswith(('vm-$VMID-','vm-$VM2-','vm-$VM3-')) and v.get('state') not in ('Deleting','Deleted'))" 2>/dev/null)"; then
        listed=1; [ -z "$left" ] && break
    else listed=0; fi
    sleep 5
done
if [ "$listed" -ne 1 ]; then bad "could not list the volumes through ICM"
elif [ -z "$left" ]; then ok "no volume left on either cluster"
else bad "volumes left: $left"; fi
[ -z "$(ls "/dev/lightbits/$STORAGE/" 2>/dev/null)" ] && ok "no device link left" || bad "links left: $(ls "/dev/lightbits/$STORAGE/" | tr '\n' ' ')"
[ ! -f "$SEED" ] && ok "discovery-client seed removed" || bad "seed still present: $(cat "$SEED")"
for n in "$N1" "$N2"; do
    other_links_on "$n" && continue
    connected_nqns | grep -qx "$n" && bad "still connected to $n" || ok "disconnected from ${n##*:}"
done

echo
echo "== RESULT: $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
