#!/usr/bin/env bash
# DigitalOcean traditional Droplet, static IPv4 on eth0 + eth1, systemd-networkd.
set -euo pipefail
export LC_ALL=C
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077

PUB=eth0
PRIV=eth1
NAME=50-cloud-init.yaml
CONFIG=/etc/netplan/$NAME
OVERLAY=/run/netplan/$NAME
STATE=/var/lib/nat-netplan-policy
LOCK=/run/lock/nat-netplan-policy.lock
UNIT=nat-netplan-policy-rollback
TABLE=100
DEST_PRIO=10000
SOURCE_PRIO=10100
METADATA=169.254.169.254
TRIAL=300

usage() {
    cat <<'HELP'
Usage: sudo bash nat-netplan.sh COMMAND [NAT_ROUTING_IP]
  check [NAT_ROUTING_IP]   Validate and display candidate without applying
  enable [NAT_ROUTING_IP]  Apply a 5-minute trial; automatically reverts if unconfirmed
  confirm                  Keep the trial configuration across reboots
  disable                  Restore the original configuration
  status                   Show state, live IPv4 routes and policy rules
  test                     Print the outbound public IPv4 address
  help                     Show usage

Use same-VPC private SSH or the Recovery Console to run enable. During
the trial, open a fresh public SSH session and verify NAT egress and
private reachability. Run confirm only after those checks pass. Leave
the trial unconfirmed to test rollback. Don't reboot during the trial.

Omit NAT_ROUTING_IP only if the desired NAT gateway is the VPC default.
To pin a specific NAT gateway, pass its Routing table IP, not its public IP.
Supports the original single-file static Ubuntu Droplet layout. Refuses
custom IPv4 defaults, static routes, extra YAML files and conflicting
routing rules rather than guessing how to migrate them.
HELP
}
say() { printf '%s\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
valid_ip() {
    local a b c d v
    [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    for v in "$a" "$b" "$c" "$d"; do
        [[ $v == 0 || $v != 0* ]] && (( 10#$v <= 255 )) || return 1
    done
}
absent() { [[ $1 == null || $1 == '~' || $1 == '[]' || $1 == '{}' || -z $1 ]]; }
get() { netplan get --root-dir "$stage" "$1"; }
live_route() { ip -4 route get "$@"; }
atomic_copy() {
    local tmp
    tmp=$(mktemp "${2%/*}/.nat-netplan.XXXXXX") || return 1
    if ! install -o root -g root -m 0600 -- "$1" "$tmp" || ! mv -fT -- "$tmp" "$2"; then
        rm -f -- "$tmp"
        return 1
    fi
}
snapshot() {
    local root f
    [[ -f $CONFIG && ! -L $CONFIG && ! -e $OVERLAY && ! -L $OVERLAY ]] ||
        die "Expected a regular $CONFIG and no runtime file at $OVERLAY."
    for root in lib etc run; do
        mkdir -p "$stage/$root/netplan"
        for f in "/$root/netplan/"*.yaml; do
            [[ -e $f || -L $f ]] || continue
            [[ $f == "$CONFIG" ]] || die "Additional Netplan file: $f. Review manually."
            cp -p -- "$f" "$stage/etc/netplan/$NAME"
        done
    done
}
# Count only ordinary IPv4 defaults and an optional metadata route.
# Any other YAML field or destination is deliberately rejected.
check_old_routes() {
    awk -v gw="$oldgw" -v gateway4="$1" -v metadata="$METADATA/32" '
        function finish() {
            if (!n) return
            if (n != 2 || via != gw) bad=1
            if (to == "default" || to == "0.0.0.0/0") defaults++
            else if (to == metadata) metas++
            else bad=1
            n=0; to=""; via=""
        }
        /^[[:space:]]*$/ {next}
        /^- / {finish(); sub(/^- /, "")}
        {gsub(/^[[:space:]]+|[[:space:]]+$/, ""); gsub(/["\047]/, "")}
        /^to: [^ ]+$/ {to=$2; n++; next}
        /^via: [^ ]+$/ {via=$2; n++; next}
        {bad=1}
        END {finish(); if (bad || defaults + gateway4 != 1 || metas > 1) exit 1}
    '
}
build() {
    local gw_arg=$1 routes gw4 gateway_count=0 v line p ipaddr generator
    local -a defaults pub_ips pub_links priv_links
    stage=$(mktemp -d)
    trap 'rm -rf -- "$stage"' EXIT
    snapshot
    line=$(get network.renderer)
    absent "$line" || [[ $line == networkd ]] || die "Only systemd-networkd is supported."
    for p in "$PUB" "$PRIV"; do
        for v in dhcp4 dhcp6; do
            line=$(get "ethernets.$p.$v")
            [[ $line != true ]] || die "$p uses DHCP."
        done
        for v in renderer routing-policy; do
            line=$(get "ethernets.$p.$v")
            absent "$line" || [[ $v == renderer && $line == networkd ]] ||
                die "Unsupported $v on $p."
        done
    done
    mapfile -t defaults < <(ip -4 route show table main default)
    [[ ${#defaults[@]} == 1 ]] || die "Expected exactly one live IPv4 default route."
    read -r -a line <<< "${defaults[0]}"
    [[ ${line[0]:-} == default && ${line[1]:-} == via && ${line[3]:-} == dev && ${line[4]:-} == "$PUB" ]] ||
        die "The live main default does not use $PUB. Restore your original setup first."
    oldgw=${line[2]}
    valid_ip "$oldgw" || die "Invalid public gateway."
    gw4=$(get "ethernets.$PUB.gateway4")
    if ! absent "$gw4"; then
        [[ $gw4 == "$oldgw" ]] || die "Configured gateway4 differs from the live gateway."
        gateway_count=1
    fi
    routes=$(get "ethernets.$PUB.routes")
    if absent "$routes"; then routes=; fi
    check_old_routes "$gateway_count" <<< "$routes" ||
        die "Public route list isn't the supported default/metadata layout."
    for v in routes gateway4; do
        line=$(get "ethernets.$PRIV.$v")
        absent "$line" || die "$PRIV already has a static $v setting."
    done
    [[ -z $(ip -4 route show table "$TABLE" 2>/dev/null || true) ]] || die "Routing table $TABLE is already in use."
    [[ $(ip -4 rule show) == $'0:\tfrom all lookup local\n32766:\tfrom all lookup main\n32767:\tfrom all lookup default' ]] ||
        die "Existing IPv4 routing rules detected; review manually."

    natgw=$gw_arg
    if [[ -z $natgw ]]; then
        natgw=$(curl --noproxy '*' -fsS --max-time 5 "http://$METADATA/metadata/v1/interfaces/private/0/ipv4/gateway") ||
            die "Couldn't read the VPC gateway. Supply the NAT gateway's Routing table IP instead."
    fi
    valid_ip "$natgw" && [[ $natgw != "$oldgw" && $natgw != "$METADATA" ]] || die "Invalid NAT next hop."
    line=$(live_route "$natgw")
    [[ " ${line%%$'\n'*} " == *" dev $PRIV "* && " ${line%%$'\n'*} " != *" via "* ]] ||
        die "NAT next hop $natgw isn't directly reachable on $PRIV."

    mapfile -t pub_ips < <(ip -o -4 addr show dev "$PUB" scope global | awk '{print $4}')
    mapfile -t pub_links < <(ip -4 route show table main dev "$PUB" scope link | awk '{print $1}')
    mapfile -t priv_links < <(ip -4 route show table main dev "$PRIV" scope link | awk '{print $1}')
    (( ${#pub_ips[@]} && ${#pub_links[@]} && ${#priv_links[@]} )) ||
        die "Couldn't identify IPv4 addresses and connected networks on both NICs."
    (( ${#pub_ips[@]} <= 100 && ${#priv_links[@]} <= 99 )) || die "Too many addresses or private networks."

    local public_routes="[{to: $METADATA/32, via: $oldgw}"
    local public_rules="["
    local private_rules="[{to: $METADATA/32, table: 254, priority: $DEST_PRIO}"
    for p in "${pub_links[@]}"; do
        [[ $p == */* ]] && valid_ip "${p%/*}" && [[ ${p#*/} =~ ^[0-9]{1,2}$ ]] || die "Unexpected public prefix: $p."
        public_routes+=", {to: $p, scope: link, table: $TABLE}"
    done
    public_routes+=", {to: 0.0.0.0/0, via: $oldgw, table: $TABLE}]"
    for p in "${priv_links[@]}"; do
        [[ $p == */* ]] && valid_ip "${p%/*}" && [[ ${p#*/} =~ ^[0-9]{1,2}$ ]] || die "Unexpected private prefix: $p."
        private_rules+=", {to: $p, table: 254, priority: $((++DEST_PRIO))}"
    done
    private_rules+="]"
    for p in "${pub_ips[@]}"; do
        ipaddr=${p%/*}; valid_ip "$ipaddr" || die "Unexpected public interface address."
        [[ $public_rules == '[' ]] || public_rules+=", "
        public_rules+="{from: $ipaddr/32, table: $TABLE, priority: $((SOURCE_PRIO++))}"
    done
    public_rules+="]"
    pub_probe_src=${pub_ips[0]%/*}

    local -a set_args=(--root-dir "$stage" --origin-hint 50-cloud-init)
    if (( gateway_count )); then
        netplan set "${set_args[@]}" "ethernets.$PUB.gateway4=null"
    fi
    if [[ -n $routes ]]; then
        netplan set "${set_args[@]}" "ethernets.$PUB.routes=null"
    fi
    netplan set "${set_args[@]}" "ethernets.$PUB.routes=$public_routes"
    netplan set "${set_args[@]}" "ethernets.$PUB.routing-policy=$public_rules"
    netplan set "${set_args[@]}" "ethernets.$PRIV.routes=[{to: 0.0.0.0/0, via: $natgw}]"
    netplan set "${set_args[@]}" "ethernets.$PRIV.routing-policy=$private_rules"
    # Call the generator directly so validation doesn't reload the live systemd/udev.
    for generator in /usr/libexec/netplan/generate /lib/netplan/generate; do
        [[ ! -x $generator ]] || break
    done
    [[ -x $generator ]] || die "Cannot locate the Netplan generator."
    "$generator" --root-dir "$stage"
    candidate=$stage/etc/netplan/$NAME
    say "Candidate validated with netplan generate. Public replies: $PUB via $oldgw; new IPv4 egress: $PRIV via $natgw."
}
cancel_timer() { systemctl stop "$UNIT.timer" >/dev/null 2>&1 || true; }
rm_state() {
    rm -f -- "$STATE/pending" "$STATE/original" "$STATE/candidate" "$STATE/rollback.sh"
    rmdir -- "$STATE"
}
rollback() {
    [[ -f $STATE/pending ]] || return 0
    if [[ -e $OVERLAY || -L $OVERLAY ]]; then
        cmp -s "$OVERLAY" "$STATE/candidate" || die "Runtime Netplan file changed externally; leaving it alone."
        rm -- "$OVERLAY"
    fi
    if cmp -s "$CONFIG" "$STATE/candidate"; then
        atomic_copy "$STATE/original" "$CONFIG"
    else
        cmp -s "$CONFIG" "$STATE/original" || die "Persistent config changed externally; manual recovery required."
    fi
    timeout 60 netplan apply || die "Reapply failed. Original YAML retained at $STATE/original; use the console."
    cancel_timer
    rm_state
    say "Trial rolled back."
}

cmd=${1:-help}
case "$cmd" in
    help|-h|--help) usage; exit 0 ;;
    test)
        (( $# == 1 )) || die "Unexpected arguments."
        command -v curl >/dev/null || die "Missing curl."
        public_ip=$(curl -4 --noproxy '*' -fsS --max-time 10 https://api.ipify.org)
        printf 'Outbound public IPv4 address: %s\n' "$public_ip"
        say "Compare this address with your NAT gateway's public IP in the DigitalOcean control panel."
        exit 0
        ;;
    check|enable) (( $# <= 2 )) || die "Expected at most one NAT routing IP." ;;
    confirm|disable|status|_rollback) (( $# == 1 )) || die "Unexpected arguments." ;;
    *) die "Unknown command: $cmd (see --help)." ;;
esac
(( EUID == 0 )) || die "Run as root."
for bin in netplan ip flock timeout; do command -v "$bin" >/dev/null || die "Missing $bin."; done
exec 9>"$LOCK"
flock -w 90 9 || die "Another routing operation still holds the lock."

case "$cmd" in
    check)
        [[ ! -e $STATE ]] || die "A managed configuration or recovery backup exists at $STATE."
        build "${2:-}"
        cat "$candidate"
        ;;
    enable)
        [[ ! -e $STATE ]] || die "A managed configuration or recovery backup exists at $STATE."
        [[ -t 0 ]] || die "Run interactively from private SSH or the Recovery Console."
        say "Start the trial only from private SSH or a working Recovery Console."
        read -r -p 'Type trial to continue: ' answer
        [[ $answer == trial ]] || die "Cancelled."
        build "${2:-}"
        mkdir -p /run/netplan
        mkdir -m 0700 -- "$STATE"
        install -m 0600 -- "$CONFIG" "$STATE/original"
        install -m 0600 -- "$candidate" "$STATE/candidate"
        install -m 0700 -- "${BASH_SOURCE[0]}" "$STATE/rollback.sh"
        touch "$STATE/pending"
        if ! systemd-run --unit="$UNIT" --on-active="${TRIAL}s" --timer-property=AccuracySec=1s \
                /bin/bash "$STATE/rollback.sh" _rollback; then
            cancel_timer
            rm_state
            die "Could not arm the independent rollback timer; no routes changed."
        fi
        if ! atomic_copy "$STATE/candidate" "$OVERLAY" ||
           ! timeout 45 netplan apply; then
            rollback
            die "Apply failed."
        fi
        # Allow networkd to install policy rules before probing routes.
        sleep 5
        local_check=$(live_route 1.1.1.1 || true)
        public_check=$(live_route 1.1.1.1 from "$pub_probe_src" || true)
        if [[ " ${local_check%%$'\n'*} " != *" via $natgw dev $PRIV "* ||
              " ${public_check%%$'\n'*} " != *" via $oldgw dev $PUB "* ]]; then
            rollback
            die "Live route probes did not match the intended split."
        fi
        say "Trial active. From a fresh public SSH session, verify access and NAT egress before running confirm."
        say "Run status for rules and timer. If unconfirmed, rollback is scheduled 5 minutes after the trial was armed."
        ;;
    confirm)
        [[ -f $STATE/pending && -f $OVERLAY ]] || die "No live trial to confirm."
        systemctl is-active --quiet "$UNIT.timer" || die "Rollback timer has elapsed or is inactive."
        cmp -s "$OVERLAY" "$STATE/candidate" && cmp -s "$CONFIG" "$STATE/original" ||
            die "Configuration changed externally; not confirming."
        atomic_copy "$STATE/candidate" "$CONFIG"
        rm -- "$OVERLAY"
        rm -- "$STATE/pending"
        cancel_timer
        say "Policy routing persisted. Use disable to restore the original."
        ;;
    disable)
        [[ -f $STATE/original ]] || die "No backup for this script."
        if [[ -f $STATE/pending ]]; then
            rollback
        else
            [[ ! -e $OVERLAY && ! -L $OVERLAY ]] || die "Unexpected runtime Netplan file; restore manually."
            if cmp -s "$CONFIG" "$STATE/candidate"; then
                atomic_copy "$STATE/original" "$CONFIG"
            else
                cmp -s "$CONFIG" "$STATE/original" || die "Persistent config changed externally; leaving it alone."
            fi
            timeout 60 netplan apply || die "Restore apply failed. Backup retained at $STATE/original."
            rm_state
            say "Original configuration restored."
        fi
        ;;
    status)
        if [[ -f $STATE/pending ]]; then
            say "State: pending trial or interrupted rollback."
            systemctl list-timers "$UNIT.timer" --all --no-pager || true
        elif [[ -f $STATE/original ]]; then
            say "State: managed; original configuration backed up."
        else
            say "State: not managed by this script."
        fi
        ip -4 route show table main
        ip -4 route show table "$TABLE" 2>/dev/null || true
        ip -4 rule show
        ;;
    _rollback) rollback ;;
esac
