#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Adds a qWDTT tunnel from a qwdtt:// or wdtt:// link, or points an existing one
# at a new link. Run it after install.sh:
#
#   sh <(wget -O - https://raw.githubusercontent.com/code2fingers/qwdtt-openwrt/main/setup.sh)
#
# The link carries the connection password, so it is asked for rather than
# taken as an argument, which would show in the process list and the shell
# history. Reading the link is the client's job (-parse-link), so this and the
# LuCI import read it the same way.

set -eu

RUN_DIR=/var/run/qwdtt

MODE=
IFACE=
DEVICE_ID=
BRING_UP=1
WAIT=300

msg()  { printf '\033[1;32m[qwdtt]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[qwdtt]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[qwdtt]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
	cat <<EOF
Usage: setup.sh [-i IFACE] [-m raw|wg|wg-direct] [-d DEVICE_ID] [-n] [-h]

Asks for a qwdtt:// or wdtt:// link and sets a tunnel up from it. The
link's hashes are added to the ones the interface already has.

  -i IFACE      reconfigure this qWDTT interface instead of adding a new
                one; settings the link does not carry are kept
  -m MODE       raw (default), wg (WireGuard) or wg-direct (WireGuard
                without DTLS); a link does not say which, the server does
  -d DEVICE_ID  the tunnel's device ID, unique per tunnel; asked for when a
                new tunnel is added without it
  -n            write the settings, but do not bring anything up
  -h            show this help

Run as root on the router:
  sh <(wget -O - https://raw.githubusercontent.com/code2fingers/qwdtt-openwrt/main/setup.sh)
EOF
	exit 0
}

while [ $# -gt 0 ]; do
	case "$1" in
	-i) [ $# -ge 2 ] || die "-i needs an interface name"; IFACE=$2; shift ;;
	-m) [ $# -ge 2 ] || die "-m needs raw, wg or wg-direct"; MODE=$2; shift ;;
	-d) [ $# -ge 2 ] || die "-d needs a device ID"; DEVICE_ID=$2; shift ;;
	-n) BRING_UP=0 ;;
	-h) usage ;;
	*) warn "unknown option $1"; usage ;;
	esac
	shift
done

[ "$(id -u)" = 0 ] || die "run this as root."
command -v qwdtt-client >/dev/null 2>&1 ||
	die "qwdtt-client is not installed: run install.sh first."
case "${MODE:-raw}" in
raw|wg|wg-direct) ;;
*) die "-m takes raw, wg or wg-direct, not $MODE" ;;
esac

mode_of() { # mode_of IFACE -> raw | wg | wg-direct
	if [ "$(uci -q get "network.$1.mode")" != wireguard ]; then
		echo raw
	elif [ "$(uci -q get "network.$1.no_dtls")" = 1 ]; then
		echo wg-direct
	else
		echo wg
	fi
}

if [ -n "$IFACE" ]; then
	[ "$(uci -q get "network.$IFACE.proto")" = qwdtt ] ||
		die "network.$IFACE is not a qWDTT interface."
	current=$(mode_of "$IFACE")
	[ -n "$MODE" ] || MODE=$current
	# Between RAW and WireGuard what sits beside the interface changes too:
	# its LAN rule, or the WireGuard interface that rides on it.
	case "$MODE:$current" in
	raw:raw|wg*:wg*) ;;
	*) die "$IFACE is in $current mode: change the mode in LuCI, or add a new tunnel." ;;
	esac
	NEW=0
else
	MODE=${MODE:-raw}
	n=0
	while uci -q get "network.qwdtt$n" >/dev/null; do n=$((n + 1)); done
	IFACE=qwdtt$n
	NEW=1
fi

[ -t 0 ] && printf 'qwdtt:// or wdtt:// link: ' >&2
read -r LINK || true
[ -n "${LINK:-}" ] || die "no link given."

# Not invented here: the server ties a password to the device IDs that use it,
# so the operator chooses one, unique per tunnel.
if [ "$NEW" = 1 ] && [ -z "$DEVICE_ID" ]; then
	[ -t 0 ] && printf 'Device ID for %s: ' "$IFACE" >&2
	read -r DEVICE_ID || true
	[ -n "$DEVICE_ID" ] || die "a new tunnel needs a device ID: give one with -d."
fi
if [ -n "$DEVICE_ID" ]; then
	for t in $(uci show network | sed -n "s/^network\.\([^.]*\)\.proto='qwdtt'$/\1/p"); do
		[ "$t" = "$IFACE" ] || [ "$(uci -q get "network.$t.device_id")" != "$DEVICE_ID" ] ||
			die "device ID $DEVICE_ID is already used by $t: the server would disconnect the two in turn."
	done
fi

case "$MODE" in
raw) set -- -mode rawtun ;;
wg) set -- -mode vpn ;;
wg-direct) set -- -mode vpn -notls ;;
esac
if ! json=$(printf '%s\n' "$LINK" | qwdtt-client -parse-link "$@" 2>&1); then
	case "$json" in
	*parse-link*) die "this qwdtt-client cannot read links: upgrade it with install.sh." ;;
	esac
	die "$json"
fi
LINK=

# Secrets reach jsonfilter and uci on stdin: as an argument they would show in
# the process list for as long as either runs.
get() { printf '%s' "$json" | jsonfilter -i /dev/stdin -e "@.$1" 2>/dev/null || true; }
uci_secret() { # uci_secret OPTION VALUE
	printf "set %s='%s'\n" "$1" "$(printf '%s' "$2" | sed "s/'/'\\\\''/g")" | uci batch
}
host=$(get peer_host)
port=$(get peer_port)
lport=$(get listen_port)
pass=$(get password)
hashes=$(get 'hashes[*]')
for w in $(get 'warnings[*]'); do
	[ "$w" != admin_port ] ||
		warn "the link names port 56002, which the app's admin screen puts there for its admin API: using the default port instead."
done
[ -n "$hashes" ] || [ "$NEW" = 0 ] ||
	die "the link carries no VK call hash, and a new tunnel needs one."

# The lowest table no interface uses, from where the client's own default sat.
free_table() {
	used=" $(uci show network | sed -n "s/^network\.[^.]*\.ip4table='\([0-9]*\)'$/\1/p" | tr '\n' ' ') "
	t=51820
	while case "$used" in *" $t "*) true ;; *) false ;; esac; do t=$((t + 1)); done
	echo $t
}

# Below every existing rule, as LuCI does, so a tunnel added later is asked
# first; never 10000, where netifd puts rules of its own.
free_priority() {
	low=$(uci show network | sed -n "s/^network\.[^.]*\.priority='\([0-9]*\)'$/\1/p" | sort -n | head -n 1)
	p=$(( ${low:-10000} - 1 ))
	[ "$p" != 10000 ] || p=9999
	echo $p
}

add_rule() { # add_rule NAME TABLE
	uci set "network.$1=rule"
	uci set "network.$1.in=lan"
	uci set "network.$1.lookup=$2"
	uci set "network.$1.priority=$(free_priority)"
}

port_owner() { # port_owner PORT -> the qWDTT interface other than IFACE using it
	for s in $(uci show network | sed -n "s/^network\.\([^.]*\)\.proto='qwdtt'$/\1/p"); do
		[ "$s" != "$IFACE" ] || continue
		[ "$(uci -q get "network.$s.mode")" = wireguard ] || continue
		[ "$(uci -q get "network.$s.listen_port" || echo 9000)" != "$1" ] || { echo "$s"; return; }
	done
}

s=network.$IFACE
uci set "$s=interface"
uci set "$s.proto=qwdtt"
uci set "$s.peer_host=$host"
if [ -n "$port" ]; then uci set "$s.peer_port=$port"; else uci -q delete "$s.peer_port" || true; fi
uci_secret "$s.password" "$pass"
pass=

existing=" $(uci -q get "$s.hash" || true) "
for h in $hashes; do
	case "$existing" in *" $h "*) continue ;; esac
	uci add_list "$s.hash=$h"
done

[ -z "$DEVICE_ID" ] || uci set "$s.device_id=$DEVICE_ID"

case "$MODE" in
raw)
	if [ "$NEW" = 1 ]; then
		table=$(free_table)
		uci set "$s.ip4table=$table"
		add_rule "${IFACE}_rule" "$table"
	fi
	;;
wg|wg-direct)
	uci set "$s.mode=wireguard"
	if [ "$MODE" = wg-direct ]; then uci set "$s.no_dtls=1"; else uci -q delete "$s.no_dtls" || true; fi
	# The local endpoint stays where it is on an existing tunnel: the
	# WireGuard interface already points at it.
	if [ "$NEW" = 1 ]; then
		lp=${lport:-9000}
		while [ -n "$(port_owner "$lp")" ]; do lp=$((lp + 1)); done
		uci set "$s.listen_port=$lp"
	fi
	;;
esac

uci commit network
msg "$IFACE: $MODE tunnel to $host$([ -n "$port" ] && echo ":$port"), device ID $(uci get "$s.device_id"), $(uci get "$s.hash" | wc -w) hash(es)"

if [ "$BRING_UP" = 0 ]; then
	msg "written, not started (-n). Start it with: /etc/init.d/network reload; ifup $IFACE"
	[ "$MODE" = raw ] || msg "then run this again with -i $IFACE to set up its WireGuard interface."
	exit 0
fi

# A committed section is news to netifd until it reloads: ifup on a new one
# answers "Interface not found".
/etc/init.d/network reload

if [ "$MODE" = raw ]; then
	ifup "$IFACE"
	msg "started. Watch it with: logread -f -e $IFACE"
	exit 0
fi

# ---- WireGuard: the interface that carries the traffic ----------------------
# The relay only forwards; the server issues the WireGuard config once the
# relay has connected, and the client writes it to $RUN_DIR/$IFACE.wg. A
# restart clears the old one, so the file that appears is this server's.
ifdown "$IFACE" 2>/dev/null || true
rm -f "$RUN_DIR/$IFACE.wg"
ifup "$IFACE"
msg "waiting up to ${WAIT}s for the server's WireGuard config ..."
i=0
while [ ! -s "$RUN_DIR/$IFACE.wg" ]; do
	[ $i -lt "$WAIT" ] || die "no WireGuard config after ${WAIT}s: check logread -e $IFACE, then run this again with -i $IFACE."
	sleep 5
	i=$((i + 5))
done

conf=$RUN_DIR/$IFACE.wg
key=$(sed -n 's/^PrivateKey *= *//p' "$conf")
addrs=$(sed -n 's/^Address *= *//p' "$conf" | tr ',' ' ')
pub=$(sed -n 's/^PublicKey *= *//p' "$conf")
psk=$(sed -n 's/^PresharedKey *= *//p' "$conf")
[ -n "$key" ] && [ -n "$addrs" ] && [ -n "$pub" ] ||
	die "$conf is not a WireGuard config this can read."

c=${IFACE}_wg
lp=$(uci -q get "$s.listen_port" || echo 9000)
if [ -z "$(uci -q get "network.$c")" ]; then
	other=$(uci show network | sed -n "s/^network\.\([^.]*\)\.endpoint_port='$lp'$/\1/p" | head -n 1)
	[ -z "$other" ] ||
		die "network.$other already points a WireGuard peer at port $lp: update its keys from $conf by hand."
	carrier_new=1
else
	carrier_new=0
fi

uci set "network.$c=interface"
uci set "network.$c.proto=wireguard"
uci_secret "network.$c.private_key" "$key"
uci -q delete "network.$c.addresses" || true
for a in $addrs; do uci add_list "network.$c.addresses=$a"; done

p=${c}_peer
uci set "network.$p=wireguard_$c"
uci set "network.$p.public_key=$pub"
if [ -n "$psk" ]; then uci_secret "network.$p.preshared_key" "$psk"; else uci -q delete "network.$p.preshared_key" || true; fi
uci set "network.$p.endpoint_host=127.0.0.1"
uci set "network.$p.endpoint_port=$lp"

if [ "$carrier_new" = 1 ]; then
	table=$(free_table)
	uci set "network.$c.mtu=1280"
	uci set "network.$c.ip4table=$table"
	uci set "network.$p.persistent_keepalive=25"
	uci add_list "network.$p.allowed_ips=0.0.0.0/0"
	uci set "network.$p.route_allowed_ips=1"
	add_rule "${c}_rule" "$table"

	uci set "firewall.${c}_nat=nat"
	uci set "firewall.${c}_nat.name=$c-masq"
	uci set "firewall.${c}_nat.family=ipv4"
	uci set "firewall.${c}_nat.src=qwdtt"
	uci set "firewall.${c}_nat.device=$c"
	uci set "firewall.${c}_nat.target=MASQUERADE"
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1 || true
fi
uci commit network
/etc/init.d/network reload
ifup "$c"
msg "$c: WireGuard interface $([ "$carrier_new" = 1 ] && echo added || echo updated), routing the LAN through $IFACE."
msg "watch it with: logread -f -e $IFACE"
