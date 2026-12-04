#!/usr/bin/env bash
set -euo pipefail

NUM_INTERFACES="${NUM_INTERFACES:-10}"
NIC_MODEL="${NIC_MODEL:-e1000}"
MAC_PREFIX="${MAC_PREFIX:-52:54:00:00:00}"
QEMU_MEM="${QEMU_MEM:-512}"
QEMU_CPUS="${QEMU_CPUS:-2}"

mkdir -p /routeros

if [[ -n "${ROUTEROS_IMAGE:-}" ]]; then
    if [[ ! -e "/routeros/${ROUTEROS_IMAGE}" ]] && [[ -e "/routeros_source/${ROUTEROS_IMAGE}" ]]; then
        echo "Initializing /routeros from /routeros_source..."
        cp -a /routeros_source/. /routeros/
    fi
    DISK_TO_USE="/routeros/${ROUTEROS_IMAGE}"
else
    DISK_TO_USE="$(find /routeros -maxdepth 1 -type f \( -name '*.vdi' -o -name '*.img' -o -name '*.qcow2' \) | head -n 1 || true)"
    if [[ -z "$DISK_TO_USE" ]]; then
        echo "Initializing /routeros from /routeros_source..."
        cp -a /routeros_source/. /routeros/
        DISK_TO_USE="$(find /routeros -maxdepth 1 -type f \( -name '*.vdi' -o -name '*.img' -o -name '*.qcow2' \) | head -n 1 || true)"
    fi
fi

if [[ -z "${DISK_TO_USE:-}" ]] || [[ ! -f "$DISK_TO_USE" ]]; then
    echo "ERROR: RouterOS disk image not found at '${DISK_TO_USE:-<empty>}'" >&2
    exit 1
fi

cd /routeros

# Identify management uplink interface (keeps its IP for Docker host port forwarding)
UPLINK_IF="$(ip -4 route show default | awk '{print $5; exit}')"
echo "Management uplink interface: ${UPLINK_IF:-<none>}"

# Snapshot all non-lo, non-uplink eth* interfaces and their IPv4 addresses BEFORE flushing
declare -a EXTRA_IFACES=()
declare -A IFACE_IPS=()
declare -A USED_IFACES=()

while IFS= read -r ifname; do
    [[ -z "$ifname" ]] && continue
    [[ "$ifname" == "lo" ]] && continue
    [[ "$ifname" == "$UPLINK_IF" ]] && continue
    ip4="$(ip -o -4 addr show dev "$ifname" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)"
    EXTRA_IFACES+=("$ifname")
    IFACE_IPS["$ifname"]="$ip4"
done < <(ip -o link show | awk -F': ' '{print $2}' | sed 's/@.*//' | grep -E '^eth[0-9]+$' | sed 's/^eth//' | sort -n | sed 's/^/eth/')

NIC_OPTS=()

# ether1: QEMU SLIRP user-mode networking with hostfwd for management ports
MAC1="$(printf '%s:%02x' "$MAC_PREFIX" 1)"
QEMU_NIC_USER="user,id=net1,hostfwd=tcp::21-:21,hostfwd=tcp::22-:22,hostfwd=tcp::23-:23,hostfwd=tcp::80-:80,hostfwd=tcp::443-:443,hostfwd=tcp::1194-:1194,hostfwd=tcp::1701-:1701,hostfwd=tcp::1723-:1723,hostfwd=tcp::8291-:8291,hostfwd=tcp::8728-:8728,hostfwd=tcp::8729-:8729,hostfwd=udp::500-:500,hostfwd=udp::1812-:1812,hostfwd=udp::1813-:1813,hostfwd=udp::4500-:4500"
NIC_OPTS+=(-netdev "$QEMU_NIC_USER" -device "${NIC_MODEL},netdev=net1,mac=${MAC1}")
echo "ether1 -> slirp user-mode (uplink=${UPLINK_IF:-none}, mac=${MAC1})"

# ether2..etherN: dedicated Linux bridge + TAP device per interface
for ((i = 2; i <= NUM_INTERFACES; i++)); do
    mac="$(printf '%s:%02x' "$MAC_PREFIX" "$i")"
    br="qemubr${i}"
    tap="tap${i}"
    matched_dev=""

    # 1. Deterministic match by subnet 172.30.<i>.*
    for dev in "${EXTRA_IFACES[@]}"; do
        [[ -n "${USED_IFACES[$dev]:-}" ]] && continue
        if [[ "${IFACE_IPS[$dev]:-}" == 172.30."${i}".* ]]; then
            matched_dev="$dev"
            break
        fi
    done

    # 2. Fallback: next unmatched eth* interface in numeric order
    if [[ -z "$matched_dev" ]]; then
        for dev in "${EXTRA_IFACES[@]}"; do
            [[ -n "${USED_IFACES[$dev]:-}" ]] && continue
            matched_dev="$dev"
            break
        done
    fi

    # Idempotently clean up any stale tap/bridge
    ip link del "$tap" 2>/dev/null || true
    ip link del "$br" 2>/dev/null || true

    ip link add "$br" type bridge
    ip link set dev "$br" up

    if [[ -n "$matched_dev" ]]; then
        USED_IFACES["$matched_dev"]=1
        ip addr flush dev "$matched_dev"
        ip link set dev "$matched_dev" address "$mac"
        ip link set dev "$matched_dev" promisc on
        ip link set dev "$matched_dev" master "$br"
        ip link set dev "$matched_dev" up
    fi

    ip tuntap add dev "$tap" mode tap
    ip link set dev "$tap" master "$br"
    ip link set dev "$tap" up

    NIC_OPTS+=(-netdev "tap,id=net${i},ifname=${tap},script=no,downscript=no" -device "${NIC_MODEL},netdev=net${i},mac=${mac}")
    echo "ether${i} -> ${tap} <-> ${br} <-> ${matched_dev:-standalone} (mac ${mac})"
done

CPU_FEATURES="qemu64"
KVM_OPTS=""
if [[ -e /dev/kvm ]] && grep -q -E 'vmx|svm' /proc/cpuinfo; then
    echo "Enabling KVM"
    CPU_FEATURES="host,kvm=on"
    KVM_OPTS="-machine accel=kvm -enable-kvm"
else
    echo "KVM not available, running in emulation mode. This will be slow."
fi

echo "Starting RouterOS (${DISK_TO_USE}) with ${NUM_INTERFACES} interfaces (${NIC_MODEL})..."
exec qemu-system-x86_64 \
    -serial mon:stdio \
    -nographic \
    -m "$QEMU_MEM" \
    -smp "$QEMU_CPUS" \
    -cpu "$CPU_FEATURES" \
    $KVM_OPTS \
    "${NIC_OPTS[@]}" \
    -hda "$DISK_TO_USE" \
    "$@"
