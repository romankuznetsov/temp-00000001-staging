#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Adds a qWDTT tunnel from a qwdtt:// or wdtt:// link, or points an existing one
# at a new link. Run it after install.sh, with the link or without it:
#
#   sh <(wget -O - https://raw.githubusercontent.com/code2fingers/qwdtt-openwrt/main/setup.sh)
#
# Reading the link is the client's job (-parse-link), so this and the LuCI
# import read it the same way. It carries the connection password, which goes
# to the client and to uci on stdin, never as an argument.

set -eu

RUN_DIR=/var/run/qwdtt

LINK=
MODE=
IFACE=
DEVICE_ID=
CONFIRM=1
BRING_UP=1
WAIT=300

msg()  { printf '\033[1;32m[qwdtt]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[qwdtt]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[qwdtt]\033[0m %s\n' "$*" >&2; exit 1; }
say()  { printf '%s\n' "$*" >&2; }

usage() {
	cat <<EOF
Usage: setup.sh [LINK] [-i IFACE] [-m raw|wg|wg-direct] [-d DEVICE_ID] [-y] [-n] [-h]

Sets a qWDTT tunnel up from a qwdtt:// or wdtt:// link: a new one, or one
already on the router. Asks for whatever the options below do not give. The
link's hashes are added to the ones the interface already has.

  LINK          the qwdtt:// or wdtt:// link; asked for when not given
  -i IFACE      reconfigure this qWDTT interface instead of choosing one
  -m MODE       for a new interface: raw (default), wg (WireGuard) or
                wg-direct (WireGuard without DTLS)
  -d DEVICE_ID  the tunnel's device ID, unique per tunnel
  -y            apply without asking for confirmation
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
	-y) CONFIRM=0 ;;
	-n) BRING_UP=0 ;;
	-h) usage ;;
	-*) warn "unknown option $1"; usage ;;
	*) [ -z "$LINK" ] || die "more than one link given"; LINK=$1 ;;
	esac
	shift
done

cat >&2 <<'EOF'
====================================================================
        __      _____  _____ _____
  __ _  \ \    / /   \|_   _|_   _|
 / _` |  \ \/\/ /| |) | | |   | |
 \__, |   \_/\_/ |___/  |_|   |_|    tunnel setup for OpenWrt
    |_|                              from a qwdtt:// or wdtt:// link
====================================================================
EOF

[ "$(id -u)" = 0 ] || die "run this as root."
command -v qwdtt-client >/dev/null 2>&1 ||
	die "qwdtt-client is not installed: run install.sh first."
case "${MODE:-raw}" in
raw|wg|wg-direct) ;;
*) die "-m takes raw, wg or wg-direct, not $MODE" ;;
esac

ask() { # ask PROMPT -> the answer; stops the script when input has ended
	printf '%s ' "$1" >&2
	read -r answer || [ -n "$answer" ] || die "no answer: the input has ended."
	printf '%s' "$answer"
}

tunnels() { uci show network | sed -n "s/^network\.\([^.]*\)\.proto='qwdtt'$/\1/p"; }

mode_of() { # mode_of IFACE -> raw | wg | wg-direct
	if [ "$(uci -q get "network.$1.mode")" != wireguard ]; then
		echo raw
	elif [ "$(uci -q get "network.$1.no_dtls")" = 1 ]; then
		echo wg-direct
	else
		echo wg
	fi
}

label() { # label MODE -> how the mode reads in LuCI
	case "$1" in
	raw) echo RAW ;;
	wg) echo WireGuard ;;
	wg-direct) echo "WireGuard without DTLS" ;;
	esac
}

parse_link() { # parse_link MODE -> the link's settings as JSON, or why not
	case "$1" in
	raw) set -- -mode rawtun ;;
	wg) set -- -mode vpn ;;
	wg-direct) set -- -mode vpn -notls ;;
	esac
	printf '%s\n' "$LINK" | qwdtt-client -parse-link "$@" 2>&1
}

unreadable() { # unreadable REASON
	case "$1" in
	*parse-link*) die "this qwdtt-client cannot read links: upgrade it with install.sh." ;;
	esac
	warn "not a link this can read: $1"
}

# ---- 1. the link -------------------------------------------------------------
if [ -n "$LINK" ]; then
	warn "tip: next time run it without the link and paste it when asked - a link on the command line stays in the shell history."
	json=$(parse_link raw) || { unreadable "$json"; exit 1; }
else
	say ""
	say "Paste the qwdtt:// or wdtt:// link of your qWDTT server, as the server's"
	say "bot or the qWDTT app shares it. It carries the connection password."
	while :; do
		LINK=$(ask "Link:")
		[ -n "$LINK" ] || die "no link given."
		json=$(parse_link raw) && break
		unreadable "$json"
	done
fi

# ---- 2. which interface -----------------------------------------------------
if [ -n "$IFACE" ]; then
	[ "$(uci -q get "network.$IFACE.proto")" = qwdtt ] ||
		die "network.$IFACE is not a qWDTT interface."
	NEW=0
else
	n=0
	while uci -q get "network.qwdtt$n" >/dev/null; do n=$((n + 1)); done
	IFACE=qwdtt$n
	NEW=1

	list=$(tunnels)
	if [ -n "$list" ]; then
		say ""
		say "qWDTT interfaces on this router:"
		i=0
		for t in $list; do
			i=$((i + 1))
			printf '  %d) %-10s %-22s server %-18s device ID %-16s %s hash(es)\n' "$i" "$t" \
				"$(label "$(mode_of "$t")")" "$(uci -q get "network.$t.peer_host" || echo -)" \
				"$(uci -q get "network.$t.device_id" || echo -)" \
				"$(uci -q get "network.$t.hash" | wc -w)" >&2
		done
		say "  $((i + 1))) add a new interface, $IFACE"
		while :; do
			pick=$(ask "Reconfigure one of them, or add a new one? [$((i + 1))]:")
			[ -n "$pick" ] || pick=$((i + 1))
			case "$pick" in *[!0-9]*) pick=0 ;; esac
			if [ "$pick" -ge 1 ] && [ "$pick" -le "$i" ]; then
				IFACE=$(echo "$list" | sed -n "${pick}p")
				NEW=0
				break
			fi
			[ "$pick" = $((i + 1)) ] && break
			warn "type a number from 1 to $((i + 1))."
		done
	fi
fi

# ---- 3. mode ------------------------------------------------------------------
# An interface keeps its mode: between RAW and WireGuard what sits beside it
# changes too, its LAN rule or the WireGuard interface that rides on it.
if [ "$NEW" = 0 ]; then
	current=$(mode_of "$IFACE")
	[ -z "$MODE" ] || [ "$MODE" = "$current" ] ||
		die "$IFACE is in $(label "$current") mode: change the mode in LuCI, or add a new interface."
	MODE=$current
elif [ -z "$MODE" ]; then
	say ""
	say "Mode - the link does not say which; the server decides what it accepts:"
	say "  1) RAW                    the tunnel carries the LAN's traffic itself (default)"
	say "  2) WireGuard              relays a WireGuard interface to the server, over DTLS"
	say "  3) WireGuard without DTLS the same, to a server with a -listen-direct listener"
	while :; do
		case "$(ask "Mode [1]:")" in
		''|1) MODE=raw; break ;;
		2) MODE=wg; break ;;
		3) MODE=wg-direct; break ;;
		*) warn "type 1, 2 or 3." ;;
		esac
	done
fi

# ---- 4. device ID ---------------------------------------------------------------
# Not invented here: the server ties a password to the device IDs that use it,
# so the operator chooses one, unique per tunnel.
used_by() { # used_by ID -> the other qWDTT interface with this device ID
	for t in $(tunnels); do
		[ "$t" != "$IFACE" ] || continue
		[ "$(uci -q get "network.$t.device_id")" != "$1" ] || { echo "$t"; return; }
	done
}

if [ -n "$DEVICE_ID" ]; then
	other=$(used_by "$DEVICE_ID")
	[ -z "$other" ] || die "device ID $DEVICE_ID is already used by $other."
else
	current=$(uci -q get "network.$IFACE.device_id" || true)
	say ""
	say "Device ID - how the server tells this tunnel apart. Unique per tunnel:"
	say "two tunnels with one ID are disconnected by the server in turn."
	while :; do
		if [ -n "$current" ]; then
			DEVICE_ID=$(ask "Device ID [$current]:")
			[ -n "$DEVICE_ID" ] || DEVICE_ID=$current
		else
			DEVICE_ID=$(ask "Device ID (e.g. home-router):")
			[ -n "$DEVICE_ID" ] || { warn "a device ID is needed."; continue; }
		fi
		other=$(used_by "$DEVICE_ID")
		[ -z "$other" ] && break
		warn "$other already uses $DEVICE_ID."
	done
fi

# ---- 5. what the link sets, and confirmation -------------------------------------
json=$(parse_link "$MODE") || { unreadable "$json"; exit 1; }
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
[ -n "$hashes" ] || [ "$NEW" = 0 ] ||
	die "the link carries no VK call hash, and a new tunnel needs one."

existing=" $(uci -q get "network.$IFACE.hash" || true) "
added=0
for h in $hashes; do
	case "$existing" in *" $h "*) ;; *) added=$((added + 1)) ;; esac
done

say ""
say "About to apply:"
say "  interface  $IFACE $([ "$NEW" = 1 ] && echo "(new)" || echo "(reconfigured)")"
say "  mode       $(label "$MODE")"
say "  server     $host, port ${port:-default ($([ "$MODE" = raw ] && echo 56003 || echo 56000))}"
say "  device ID  $DEVICE_ID"
say "  hashes     $added new from the link, $(( $(echo "$existing" | wc -w) + added )) in all"
for w in $(get 'warnings[*]'); do
	[ "$w" != admin_port ] ||
		warn "the link names port 56002, which the app's admin screen puts there for its admin API: the default port is used instead."
done
if [ "$CONFIRM" = 1 ]; then
	case "$(ask "Apply? [Y/n]:")" in
	''|y|Y|yes|Yes) ;;
	*) msg "nothing changed."; exit 0 ;;
	esac
fi

# ---- 6. apply -------------------------------------------------------------------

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
	for t in $(tunnels); do
		[ "$t" != "$IFACE" ] || continue
		[ "$(uci -q get "network.$t.mode")" = wireguard ] || continue
		[ "$(uci -q get "network.$t.listen_port" || echo 9000)" != "$1" ] || { echo "$t"; return; }
	done
}

s=network.$IFACE
uci set "$s=interface"
uci set "$s.proto=qwdtt"
uci set "$s.peer_host=$host"
if [ -n "$port" ]; then uci set "$s.peer_port=$port"; else uci -q delete "$s.peer_port" || true; fi
uci_secret "$s.password" "$pass"
pass=
for h in $hashes; do
	case "$existing" in *" $h "*) continue ;; esac
	uci add_list "$s.hash=$h"
done
uci set "$s.device_id=$DEVICE_ID"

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
msg "$IFACE written."

if [ "$BRING_UP" = 0 ]; then
	msg "not started (-n). Start it with: /etc/init.d/network reload; ifup $IFACE"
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
