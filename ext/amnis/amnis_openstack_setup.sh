#!/usr/bin/env bash
# Build the Amnis testbed (JPDC 2022, Sec. 5.1) inside CloudLab's OpenStack profile.
# Run as root on the OpenStack controller ("ctl") after the profile has finished:
#   sudo bash amnis_openstack_setup.sh
#
# Creates: flavors m1.medium/m1.xlarge/m1.2xlarge, Neutron QoS port policies,
# 20 VMs (amnis-master, amnis-mdc-1..5, amnis-sg-1..14) pinned to compute nodes,
# and an explicitly LAYERED network:
#   amnis-edge-1..5  : one network per micro DC, with its gateways (last-hop links)
#   amnis-backhaul   : the 5 micro DCs and the mega DC
#   micro DCs route between the two; gateways reach the mega DC only through them.
#   The existing flat network is kept as an unshaped management network (SSH only).
# Paper defaults: gateway<->micro DC 2 Mbit/s, 20 ms; micro DC<->mega DC 100 Mbit/s, 50 ms.
set -euo pipefail

# ------------------------------------------------------------------ settings
NET="${NET:-flat-lan-1-net}"            # existing flat network, used for management/SSH only
IMAGE_NAME="${IMAGE_NAME:-amnis-ubuntu-22.04}"
VM_DISK_GB="${VM_DISK_GB:-20}"          # root disk per VM (paper does not state it; m510 disk ~168 GB)
IMAGE_URL="${IMAGE_URL:-https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img}"
SG_KBPS="${SG_KBPS:-2000}"              # gateway port limit (each direction)
MDC_KBPS="${MDC_KBPS:-100000}"          # micro DC port limit
MEGA_KBPS="${MEGA_KBPS:-0}"             # mega DC port limit (0 = none; each MDC uplink is capped)
SG_RTT="${SG_RTT:-20}"                  # gateway <-> micro DC round trip (ms)
MDC_RTT="${MDC_RTT:-50}"                # micro DC <-> mega DC round trip (ms)
KEY=/root/.ssh/amnis_id
OUT=/root/amnis                         # host lists for the Amnis scripts

source /root/setup/admin-openrc.sh
mkdir -p "$OUT"
log() { echo "[$(date +%T)] $*"; }

# ------------------------------------------------------- 0. sanity checks
# Neutron QoS (port bandwidth limits) is off by default in CloudLab's OpenStack profile.
# Enable it: 'qos' service plugin + ML2 extension driver on the controller, and the
# 'qos' agent extension on every node's Open vSwitch / Linux bridge agent.
add_to_list() {   # file section key item  -> appends item to a comma list if missing
  local cur; cur=$(crudini --get "$1" "$2" "$3" 2>/dev/null || true)
  case ",$cur," in *",$4,"*) return;; esac
  crudini --set "$1" "$2" "$3" "${cur:+$cur,}$4"
}
enable_qos() {
  log "enabling Neutron QoS"
  add_to_list /etc/neutron/neutron.conf DEFAULT service_plugins qos
  ML2=/etc/neutron/plugins/ml2/ml2_conf.ini
  [ -f "$ML2" ] && add_to_list "$ML2" ml2 extension_drivers qos
  systemctl restart neutron-server
  NODES=$(sed -n 's/^\(COMPUTENODES\|NETWORKMANAGER\)="\{0,1\}\([^"]*\)"\{0,1\}$/\2/p' /root/setup/settings | xargs)
  for node in $(hostname -s) $NODES; do
    ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 "$node" bash -s <<'EOF' \
      && log "  qos agent extension enabled on $node" || log "  WARNING: could not configure $node"
for f in /etc/neutron/plugins/ml2/openvswitch_agent.ini /etc/neutron/plugins/ml2/linuxbridge_agent.ini; do
  [ -f "$f" ] || continue
  cur=$(crudini --get "$f" agent extensions 2>/dev/null || true)
  case ",$cur," in *",qos,"*) ;; *) crudini --set "$f" agent extensions "${cur:+$cur,}qos";; esac
done
for svc in neutron-openvswitch-agent neutron-linuxbridge-agent; do
  systemctl is-enabled "$svc" >/dev/null 2>&1 && systemctl restart "$svc"
done
true
EOF
  done
  for _ in $(seq 1 30); do
    openstack extension list --network -f value -c Alias 2>/dev/null | grep -qx qos && { log "Neutron QoS is enabled"; return; }
    sleep 10
  done
  echo "Neutron QoS could not be enabled; see /var/log/neutron/neutron-server.log" >&2
  exit 1
}
openstack extension list --network -f value -c Alias | grep -qx qos || enable_qos
openstack network show "$NET" >/dev/null || { echo "network $NET not found" >&2; exit 1; }

mapfile -t HV < <(openstack compute service list --service nova-compute -f value -c Host | sort -V)
log "compute nodes: ${HV[*]}"
[ "${#HV[@]}" -ge 1 ] || { echo "no compute nodes" >&2; exit 1; }

# ------------------------------------------------------- 1. image, key, security group
if ! openstack image show "$IMAGE_NAME" >/dev/null 2>&1; then
  log "uploading $IMAGE_NAME"
  wget -q -O /tmp/amnis.img "$IMAGE_URL"
  openstack image create --disk-format qcow2 --container-format bare --public \
    --file /tmp/amnis.img "$IMAGE_NAME" >/dev/null
fi
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -f "$KEY"
openstack keypair show amnis-key >/dev/null 2>&1 || \
  openstack keypair create --public-key "$KEY.pub" amnis-key >/dev/null
SECGRP=$(openstack security group list --project "$OS_PROJECT_NAME" -f value -c ID -c Name | awk '$2=="default"{print $1; exit}')
for proto in icmp tcp udp; do
  openstack security group rule create --ingress --protocol $proto \
    --remote-ip 0.0.0.0/0 "$SECGRP" >/dev/null 2>&1 || true
done

# ------------------------------------------------------- 2. flavors (paper's sizes)
ensure_flavor() {   # name vcpus ram_mb disk_gb  -> prints the flavor name to use
  local n=$1 c=$2 r=$3 d=$4
  if openstack flavor show "$n" >/dev/null 2>&1; then
    fc=$(openstack flavor show "$n" -f value -c vcpus); fr=$(openstack flavor show "$n" -f value -c ram)
    fd=$(openstack flavor show "$n" -f value -c disk)
    if [ "$fc" = "$c" ] && [ "$fr" = "$r" ] && [ "$fd" = "$d" ]; then echo "$n"; return; fi
    n="amnis.$n"; openstack flavor show "$n" >/dev/null 2>&1 && { echo "$n"; return; }
  fi
  openstack flavor create --vcpus "$c" --ram "$r" --disk "$d" "$n" >/dev/null
  echo "$n"
}
F_SG=$(ensure_flavor m1.medium 2 4096 "$VM_DISK_GB")
F_MDC=$(ensure_flavor m1.xlarge 8 16384 "$VM_DISK_GB")
F_MEGA=$(ensure_flavor m1.2xlarge 16 32768 "$VM_DISK_GB")
log "flavors: $F_MEGA / $F_MDC / $F_SG"

# ------------------------------------------------------- 3. QoS port policies
ensure_policy() {   # name kbps
  local p=$1 k=$2 burst=$(( $2 * 8 / 10 ))
  openstack network qos policy show "$p" >/dev/null 2>&1 && return
  openstack network qos policy create "$p" >/dev/null
  for dir in --egress --ingress; do
    openstack network qos rule create --type bandwidth-limit --max-kbps "$k" \
      --max-burst-kbits "$burst" $dir "$p" >/dev/null
  done
}
ensure_policy bw-limiter-sg "$SG_KBPS"
ensure_policy bw-limiter-mdc "$MDC_KBPS"
[ "$MEGA_KBPS" -gt 0 ] && ensure_policy bw-limiter-megadc "$MEGA_KBPS"

# ------------------------------------------------------- 4. layered networks
# IP plan:  edge j    10.20.j.0/24   (MDC j = 10.20.j.254, its gateways = 10.20.j.<i>)
#           backhaul  10.20.100.0/24 (master = 10.20.100.1, MDC j = 10.20.100.<10+j>)
# Gateways 1-3 -> MDC 1, 4-6 -> MDC 2, 7-9 -> MDC 3, 10-12 -> MDC 4, 13-14 -> MDC 5.
parent_of() { local i=$1; [ "$i" -le 12 ] && echo $(( (i - 1) / 3 + 1 )) || echo 5; }

ensure_net() {   # name cidr
  openstack network show "$1" >/dev/null 2>&1 || openstack network create "$1" >/dev/null
  openstack subnet show "$1-subnet" >/dev/null 2>&1 || \
    openstack subnet create --network "$1" --subnet-range "$2" --gateway none \
      --no-dhcp "$1-subnet" >/dev/null
}
for j in 1 2 3 4 5; do ensure_net amnis-edge-$j 10.20.$j.0/24; done
ensure_net amnis-backhaul 10.20.100.0/24
log "networks: amnis-edge-1..5, amnis-backhaul (+ $NET for management)"

# ------------------------------------------------------- 5. VM table and placement
declare -A FLAVOR HOST TIER
NAMES=(amnis-master)
FLAVOR[amnis-master]=$F_MEGA; TIER[amnis-master]=mega
for j in 1 2 3 4 5; do n=amnis-mdc-$j; NAMES+=($n); FLAVOR[$n]=$F_MDC; TIER[$n]=mdc; done
for i in $(seq 1 14); do n=amnis-sg-$i; NAMES+=($n); FLAVOR[$n]=$F_SG; TIER[$n]=sg; done

NH=${#HV[@]}
HOST[amnis-master]=${HV[0]}
for j in 1 2 3 4 5; do HOST[amnis-mdc-$j]=${HV[$(( j % NH ))]}; done
if [ "$NH" -ge 7 ]; then SG_POOL=("${HV[@]:6}"); else SG_POOL=("${HV[@]}"); fi
for i in $(seq 1 14); do HOST[amnis-sg-$i]=${SG_POOL[$(( (i - 1) % ${#SG_POOL[@]} ))]}; done
[ "$NH" -ge 9 ] || log "WARNING: only $NH compute nodes; the paper used 9 (plus the controller)"

# ------------------------------------------------------- 5b. resource check
# Every compute node must hold its planned VMs without over-commit:
# vCPUs <= hardware threads, RAM <= physical RAM minus HOST_RESERVED_MB,
# VM disks (VM_DISK_GB each) <= free space in /var/lib/nova/instances.
HOST_RESERVED_MB="${HOST_RESERVED_MB:-4096}"
declare -A NEED_CPU NEED_RAM NEED_DISK
for n in "${NAMES[@]}"; do
  case ${TIER[$n]} in mega) c=16; r=32768;; mdc) c=8; r=16384;; *) c=2; r=4096;; esac
  h=${HOST[$n]}
  NEED_CPU[$h]=$(( ${NEED_CPU[$h]:-0} + c )); NEED_RAM[$h]=$(( ${NEED_RAM[$h]:-0} + r ))
  NEED_DISK[$h]=$(( ${NEED_DISK[$h]:-0} + VM_DISK_GB ))
done
log "capacity check (needed / available on each compute node):"
short=0
for h in $(printf "%s\n" "${!NEED_CPU[@]}" | sort -V); do
  cpus=$(ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 "$h" nproc 2>/dev/null || true)
  ram=$(ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 "$h" "free -m | awk '/^Mem:/{print \$2}'" 2>/dev/null || true)
  # free space where Nova keeps instance disks (falls back to / if the directory is missing)
  disk=$(ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 "$h" \
    "d=/var/lib/nova/instances; [ -d \$d ] || d=/; df -BG --output=avail \$d | tail -1 | tr -dc 0-9" 2>/dev/null || true)
  disk=${disk:-99999}   # unreadable: do not block on disk
  if [ -z "$cpus" ] || [ -z "$ram" ]; then
    log "  $h: needs ${NEED_CPU[$h]} vCPU / $(( ${NEED_RAM[$h]} / 1024 )) GB -- could not read capacity, skipping"
    continue
  fi
  avail_ram=$(( ram - HOST_RESERVED_MB ))
  status=OK
  if [ "${NEED_CPU[$h]}" -gt "$cpus" ] || [ "${NEED_RAM[$h]}" -gt "$avail_ram" ] || \
     [ "${NEED_DISK[$h]}" -gt "$disk" ]; then status=TOO-SMALL; short=1; fi
  log "  $h: ${NEED_CPU[$h]}/$cpus vCPU, $(( ${NEED_RAM[$h]} / 1024 ))/$(( avail_ram / 1024 )) GB RAM, ${NEED_DISK[$h]}/$disk GB disk  $status"
done
if [ "$short" = 1 ] && [ "${FORCE:-0}" != 1 ]; then
  echo "Some compute nodes are too small for their VMs; nothing was created." >&2
  echo "Use more or larger compute nodes, or rerun with FORCE=1 to try anyway." >&2
  exit 1
fi

# Quotas: 20 VMs, 84 vCPU, 168 GB, ~45 ports, 6 networks are above OpenStack defaults.
openstack quota set --instances 100 --cores 1000 --ram 1048576 --ports 500 \
  --networks 50 --subnets 50 "$OS_PROJECT_NAME" >/dev/null 2>&1 \
  && log "quotas raised for project $OS_PROJECT_NAME" \
  || log "WARNING: could not raise quotas; VM creation may fail if they are too low"

# Data ports: "name|network|ip|qos-policy|forwarding(0/1)|one-way-delay-ms"
# Each real link is shaped once: the gateway port carries the 2 Mbit/s last hop
# (both directions); the MDC backhaul port carries its own 100 Mbit/s uplink.
HALF_SG=$(( SG_RTT / 2 )); HALF_MDC=$(( MDC_RTT / 2 ))
MEGA_POL=""; [ "$MEGA_KBPS" -gt 0 ] && MEGA_POL=bw-limiter-megadc
declare -A DPORTS
DPORTS[amnis-master]="amnis-master-bh|amnis-backhaul|10.20.100.1|$MEGA_POL|0|$HALF_MDC"
for j in 1 2 3 4 5; do
  DPORTS[amnis-mdc-$j]="amnis-mdc-$j-edge|amnis-edge-$j|10.20.$j.254||1|$HALF_SG"
  DPORTS[amnis-mdc-$j]+=" amnis-mdc-$j-bh|amnis-backhaul|10.20.100.$(( 10 + j ))|bw-limiter-mdc|1|$HALF_MDC"
done
for i in $(seq 1 14); do
  j=$(parent_of $i)
  DPORTS[amnis-sg-$i]="amnis-sg-$i-edge|amnis-edge-$j|10.20.$j.$i|bw-limiter-sg|0|$HALF_SG"
done

# ------------------------------------------------------- 6. ports + VMs
mkport() {   # name network ip qos forwarding -> prints port id
  local args=(--network "$2" --fixed-ip "subnet=$2-subnet,ip-address=$3")
  [ -n "$4" ] && args+=(--qos-policy "$4")
  [ "$5" = 1 ] && args+=(--allowed-address ip-address=10.20.0.0/16)   # MDCs forward others' packets
  openstack port show "$1" -f value -c id 2>/dev/null || openstack port create "${args[@]}" -f value -c id "$1"
}
for n in "${NAMES[@]}"; do
  if openstack server show "$n" >/dev/null 2>&1; then log "$n exists, skipping"; continue; fi
  # management port: plain DHCP address on the flat network, no shaping
  openstack port show "$n-mgmt" >/dev/null 2>&1 || openstack port create --network "$NET" "$n-mgmt" >/dev/null
  nics=(--nic "port-id=$(openstack port show "$n-mgmt" -f value -c id)")
  for spec in ${DPORTS[$n]}; do
    IFS='|' read -r pn pnet pip ppol pfwd pdel <<< "$spec"
    nics+=(--nic "port-id=$(mkport "$pn" "$pnet" "$pip" "$ppol" "$pfwd")")
  done
  cat > /tmp/ud-$n.yaml <<EOF
#cloud-config
hostname: $n
preserve_hostname: false
disable_root: false
EOF
  log "creating $n (${FLAVOR[$n]}) on ${HOST[$n]}: ${DPORTS[$n]}"
  openstack server create --flavor "${FLAVOR[$n]}" --image "$IMAGE_NAME" \
    --key-name amnis-key "${nics[@]}" --availability-zone "nova:${HOST[$n]}" \
    --user-data /tmp/ud-$n.yaml "$n" >/dev/null
done

log "waiting for all VMs to become ACTIVE"
for n in "${NAMES[@]}"; do
  for _ in $(seq 1 120); do
    s=$(openstack server show "$n" -f value -c status)
    [ "$s" = ACTIVE ] && break
    [ "$s" = ERROR ] && { echo "$n is in ERROR state" >&2; exit 1; }
    sleep 10
  done
done

# ------------------------------------------------------- 7. host lists
port_ip() { openstack port show "$1" -f json -c fixed_ips |
            python3 -c 'import json,sys; print(json.load(sys.stdin)["fixed_ips"][0]["ip_address"])'; }
declare -A MGMT
for n in "${NAMES[@]}"; do MGMT[$n]=$(port_ip "$n-mgmt"); done
CIDR=$(openstack subnet show "$(openstack subnet list --network "$NET" -f value -c ID | head -1)" -f value -c cidr)
CTL_IP=$(python3 - "$CIDR" <<'EOF'
import ipaddress, subprocess, sys
net = ipaddress.ip_network(sys.argv[1])
for line in subprocess.check_output(["ip", "-o", "-4", "addr"]).decode().splitlines():
    addr = ipaddress.ip_interface(line.split()[3]).ip
    if addr in net: print(addr); break
EOF
)
printf "%s\n" "${NAMES[@]}" > "$OUT/hostnames"
echo amnis-master > "$OUT/master"
printf "amnis-mdc-%d\n" 1 2 3 4 5 > "$OUT/mdcs"
printf "amnis-sg-%d\n" $(seq 1 14) > "$OUT/sgs"
grep -v amnis-master "$OUT/hostnames" > "$OUT/slaves"
: > "$OUT/parents"; for i in $(seq 1 14); do echo "amnis-sg-$i amnis-mdc-$(parent_of $i)" >> "$OUT/parents"; done
# controller reaches VMs by name over the management network
{ for n in "${NAMES[@]}"; do echo "${MGMT[$n]} $n"; done; } > "$OUT/hosts-mgmt"
sed -i '/ amnis-/d' /etc/hosts; cat "$OUT/hosts-mgmt" >> /etc/hosts

# Per-VM /etc/hosts: names resolve to DATA addresses, so Storm traffic follows the layers.
# A gateway sees its own MDC on the edge address and every other node on its backhaul/edge address.
hosts_for() {   # vm-name
  local me=$1 myparent=""
  [ "${TIER[$me]}" = sg ] && myparent=amnis-mdc-$(parent_of "${me#amnis-sg-}")
  [ -n "$CTL_IP" ] && echo "$CTL_IP ctl"
  echo "10.20.100.1 amnis-master"
  for j in 1 2 3 4 5; do
    if [ "amnis-mdc-$j" = "$myparent" ]; then echo "10.20.$j.254 amnis-mdc-$j"
    else echo "10.20.100.$(( 10 + j )) amnis-mdc-$j"; fi
  done
  for i in $(seq 1 14); do echo "10.20.$(parent_of $i).$i amnis-sg-$i"; done
}

# ------------------------------------------------------- 8. in-VM network config (persistent)
# Writes /usr/local/sbin/amnis-net.sh + a systemd unit on each VM: addresses, routes,
# forwarding on MDCs, and one netem delay per link interface (delays add up per hop).
vm_script() {   # vm-name
  local n=$1
  echo '#!/bin/bash'
  echo 'dev_of() { ip -o link | grep -i "link/ether $1" | awk -F": " "{print \$2}" | cut -d@ -f1; }'
  echo 'sysctl -qw net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.default.rp_filter=2'
  [ "${TIER[$n]}" = mdc ] && echo 'sysctl -qw net.ipv4.ip_forward=1'
  for spec in ${DPORTS[$n]}; do
    IFS='|' read -r pn pnet pip ppol pfwd pdel <<< "$spec"
    mac=$(openstack port show "$pn" -f value -c mac_address)
    echo "D=\$(dev_of $mac); ip link set \$D up; ip addr replace $pip/24 dev \$D"
    echo "sysctl -qw net.ipv4.conf.\$D.rp_filter=2"
    echo "tc qdisc replace dev \$D root netem delay ${pdel}ms limit 10000"
    if [ "${TIER[$n]}" = sg ]; then
      echo "ip route replace 10.20.0.0/16 via 10.20.$(parent_of "${n#amnis-sg-}").254 dev \$D"
    fi
    if [ "${TIER[$n]}" = mega ]; then
      for j in 1 2 3 4 5; do echo "ip route replace 10.20.$j.0/24 via 10.20.100.$(( 10 + j )) dev \$D"; done
    fi
    if [ "${TIER[$n]}" = mdc ] && [ "$pnet" = amnis-backhaul ]; then
      me=${n#amnis-mdc-}
      for j in 1 2 3 4 5; do [ "$j" = "$me" ] && continue
        echo "ip route replace 10.20.$j.0/24 via 10.20.100.$(( 10 + j )) dev \$D"; done
    fi
  done
}
UNIT='[Unit]
Description=Amnis layered network
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/amnis-net.sh
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target'

SSH="ssh -i $KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5"
for n in "${NAMES[@]}"; do
  ip=${MGMT[$n]}
  for _ in $(seq 1 60); do $SSH root@"$ip" true 2>/dev/null && break; sleep 5; done
  vm_script "$n" | $SSH root@"$ip" "cat > /usr/local/sbin/amnis-net.sh && chmod +x /usr/local/sbin/amnis-net.sh"
  echo "$UNIT" | $SSH root@"$ip" "cat > /etc/systemd/system/amnis-net.service"
  hosts_for "$n" | $SSH root@"$ip" "sed -i '/ amnis-\| ctl\$/d' /etc/hosts && cat >> /etc/hosts"
  $SSH root@"$ip" "systemctl daemon-reload && systemctl enable --now amnis-net.service" \
    && log "$n: layered network configured"
done

log "done. Host lists in $OUT (hostnames, master, mdcs, sgs, slaves, parents, hosts-mgmt)."
log "check RTTs (expected): sg-1 -> mdc-1 ~$SG_RTT ms, sg-1 -> master ~$(( SG_RTT + MDC_RTT )) ms"
log "  $SSH root@${MGMT[amnis-sg-1]} 'ping -c3 amnis-mdc-1; ping -c3 amnis-master; tracepath -n amnis-master'"