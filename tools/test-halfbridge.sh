#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (C) 2026 Razman Zaidi
# Test half-bridge mode (32-alphawrt-halfbridge) with OpenWrt's own netifd,
# odhcpd, dnsmasq and fw4, in three containers:
#
#   isp  isp0 --- wan0  box  lan1 --- wan0  router (and a laptop, a macvlan)
#   203.0.113.10        br-lan (lan2)       lan1 10.9.0.1
#
# router is a plain OpenWrt router: DHCP, and DHCPv6 with prefix delegation.
# Four groups run side by side, each with its own containers:
#   line     what the router gets on a /56 line, MTU, a login that is back
#            within seconds, the internet down and back
#   address  a new public address, a refused login, no router picked, leaving
#            the mode
#   prefix   /60, /62 and /64 lines, another MTU, a config of an older version
#   mode     IPv6 when the mode is turned on and off on a running box (/56, /60
#            and /64 lines), another port for the router
#
#   tools/test-halfbridge.sh [group...]   (needs docker; builds on openwrt/rootfs:x86-64)
#   PPPOE=1 tools/test-halfbridge.sh      a real PPPoE login (the kernel needs pppoe)
#   TREE=<dir>  test another checkout     KEEP=1  stop at the first
#                               failure and leave the containers
set -u
export MSYS_NO_PATHCONV=1
HERE=$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })
TREE=${TREE:-$HERE} PPPOE=${PPPOE:-}
SRC=package/luci-app-alphawrt/root SETUP=$TREE/package/alphawrt-ui/root/www/alphawrt/pages/setup.js
IMG=alphawrt-halfbridge-test
MAC=02:00:00:00:00:aa P1=198.51.100.77 P2=198.51.100.140 WEB=203.0.113.10 WEB6=2001:db8:f::1
WANDEV=wan0; [ -n "$PPPOE" ] && WANDEV=pppoe-wan

if [ -z "${GROUP:-}" ]; then
	docker build -q -t $IMG - >/dev/null <<'EOF' || exit 1
FROM openwrt/rootfs:x86-64
RUN mkdir -p /var/lock /var/run && apk update && apk add ip-full tcpdump-mini iputils-ping rp-pppoe-server
EOF
	[ $# -gt 0 ] || set -- line address prefix mode
	out=$(mktemp -d) rc=0
	for g; do GROUP=$g "$0" > "$out/$g" 2>&1 & done
	wait
	for g; do
		echo "== $g"; cat "$out/$g"
		tail -n 1 "$out/$g" | grep -qx "$g: PASS" || rc=1
	done
	rm -rf "$out"
	[ $rc = 0 ] && echo PASS || echo FAILED
	exit $rc
fi

N=alphawrt-hb-$GROUP${PPPOE:+-pppoe} fail=0
box() { docker exec $N-box "$@"; }
rtr() { docker exec $N-router "$@"; }
isp() { docker exec $N-isp "$@"; }
ok() { echo "PASS $1"; }
# the first failure keeps both logs, shown at the end: later steps push them out
logs() {
	local n
	for n in box router; do
		echo "--- $n, at the first failure"
		docker exec $N-$n sh -c 'ip -br a; ip r; ip r show table 138; ip -6 r; cat /tmp/dnsmasq*.d/alphawrt* /tmp/dhcp.leases 2>/dev/null
			ps w | grep "[d]nsmasq -C"
			logread | grep -v "using only\|kernel:\|: read \|compile time\|rfc9096\|Added device" | tail -n 90'
	done
}
bad() { [ $fail = 1 ] || LOGS=$(logs 2>&1); echo "FAIL $1"; fail=1; [ -z "${KEEP:-}" ] || { echo "containers left: $N-box $N-router $N-isp"; exit 1; }; }
# check <seconds> <what> <command...>: passes as soon as the command succeeds
check() {
	local end=$(( SECONDS + $1 )) what=$2
	shift 2
	until "$@" >/dev/null 2>&1; do
		[ $SECONDS -lt $end ] || { bad "$what"; return 1; }
		sleep 0.5
	done
	ok "$what"
}

cleanup() { docker rm -f $N-box $N-router $N-isp >/dev/null 2>&1; }
[ -n "${KEEP:-}" ] || trap cleanup EXIT
cleanup

# init starts once /go is there: the links and the config come first. The config
# is in RAM, for a busy disk. No kernel log for logd: every container's reads the
# same one, and the one that comes second hangs until the next kernel message,
# with everything that logs
for n in box router; do
	docker run -d --name $N-$n --hostname $n --privileged --network none -v "$TREE:/repo:ro" $IMG \
		sh -c 'cp -a /etc/config /etc/config.disk; mount -t tmpfs tmpfs /etc/config; cp -a /etc/config.disk/. /etc/config
			printf "#!/bin/sh\nmount --bind /dev/null /proc/kmsg\n" > /etc/rc.d/S11nokmsg; chmod +x /etc/rc.d/S11nokmsg; touch /ready
			until [ -e /go ]; do sleep 1; done; exec /sbin/init' >/dev/null || exit 1
	until docker exec $N-$n test -e /ready; do sleep 0.2; done
done
docker run -d --name $N-isp --hostname isp --privileged --network none $IMG sleep 3600 >/dev/null || exit 1
pid() { docker inspect -f '{{.State.Pid}}' $N-$1; }
docker run --rm --privileged --pid=host --network none $IMG sh -ec "
	ip link add lan1 type veth peer name wan0
	ip link set wan0 address $MAC
	ip link set lan1 netns $(pid box)
	ip link set wan0 netns $(pid router)
	ip link add wan0 type veth peer name isp0
	ip link set wan0 address 02:00:00:00:00:01
	ip link set wan0 netns $(pid box)
	ip link set isp0 netns $(pid isp)" || exit 1

# what Quick Setup writes: the values this test is about come from setup.js
opt() { sed -n "s/.*$1.*$2: '\([0-9a-z]*\)'.*/\1/p" "$SETUP" | head -n 1; }
ASSIGN=$(opt HB_PORT6 ip6assign) CLASS=$(sed -n "s/.*HB_PORT6.*ip6class: \[ \(.*\) \].*/\1/p" "$SETUP" | tr -d "',")
[ -n "$ASSIGN" ] || ASSIGN=$(opt "'halfbridge', 'interface', {" ip6assign)   # 0.7.0
PD_MIN=$(opt "'halfbridge', 'dhcp', {" dhcpv6_pd_min_len) LEASE=$(opt "'halfbridge', 'dhcp', {" leasetime)
LAN_ASSIGN=$(opt HB_LAN6 ip6assign) LAN_HINT=$(opt HB_LAN6 ip6hint)

docker exec -i $N-isp sh -s <<EOF
ip link set lo up
ip link set isp0 up
ip addr add $WEB/32 dev lo
ip addr add $WEB6/128 dev lo nodad
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
EOF
if [ -n "$PPPOE" ]; then
	docker exec -i $N-isp sh -s <<EOF
[ -e /dev/ppp ] || mknod /dev/ppp c 108 0
mkdir -p /etc/ppp/peers /var/run
printf 'require-chap\nlcp-echo-interval 5\nlcp-echo-failure 2\nmtu 1492\nmru 1492\n+ipv6\nipv6cp-use-ipaddr\nnoipdefault\nnodefaultroute\n' > /etc/ppp/pppoe-server-options
mkdir -p /etc/ppp/ip-up.d
printf '#!/bin/sh\nip -6 route replace 2001:db8:100::/48 dev \$1\n' > /etc/ppp/ip-up
printf '#!/bin/sh\nip -6 route replace 2001:db8:100::/48 dev \$1\n' > /etc/ppp/ipv6-up
chmod +x /etc/ppp/ip-up /etc/ppp/ipv6-up
EOF
else
	docker exec -i $N-isp sh -s <<EOF
ip addr add fe80::1/64 dev isp0 nodad
ip route add 198.51.100.0/24 dev isp0
for a in $P1 $P2 fe80::2; do ip neigh replace \$a lladdr 02:00:00:00:00:01 dev isp0 nud permanent; done
ip -6 route add 2001:db8:100::/48 via fe80::2 dev isp0
EOF
fi
# the provider answers logins with this address / no more
isp_on() { isp_pass pass; isp pppoe-server -k -I isp0 -L 10.64.0.1 -R "$1" -N 1 -O /etc/ppp/pppoe-server-options; }
isp_pass() { isp sh -c "echo '\"user\" * \"$1\" *' > /etc/ppp/chap-secrets"; }
isp_kill() { isp sh -c "for p in \$(pgrep -f \"$1\"); do [ \$p = \$\$ ] || kill \$p; done" 2>/dev/null; }

# wan_down, wan_up [new address], redial: down and back at once. wan_refused: the
# line drops, and the provider refuses every login until wan_up
wan_down() { if [ -n "$PPPOE" ]; then isp_kill pppoe-server; isp_kill pppd; else box ifdown wan; fi; }
wan_up() {
	if [ -n "$PPPOE" ]; then
		isp_on "${1:-$P1}"
	else
		box sh -c "uci set network.wan.proto=static; uci set network.wan.ipaddr=${1:-$P1}; uci commit network; ubus call network reload; ifup wan"
	fi
}
redial() { if [ -n "$PPPOE" ]; then isp_kill pppd; else box ifup wan; fi; }
wan_refused() {
	if [ -n "$PPPOE" ]; then
		isp_pass other; isp_kill pppd
	else
		box sh -c 'uci set network.wan.proto=refused; uci commit network; ubus call network reload'
	fi
}
[ -n "$PPPOE" ] && isp_on $P1

docker exec -i $N-box sh -s <<EOS || exit 1
set -e
ip link add lan2 type veth peer name c0
ip link add lan3 type veth peer name c3
ip link set c3 up
mkdir -p /usr/libexec/rpcd /etc/hotplug.d/iface
cp /repo/$SRC/etc/hotplug.d/iface/* /etc/hotplug.d/iface/
cp /repo/$SRC/usr/libexec/rpcd/alphawrt /usr/libexec/rpcd/
# as patches/0014: procd gives up on dnsmasq after a few restarts in an hour
sed -i 's/procd_set_param respawn$/procd_set_param respawn 3600 5 0/' /etc/init.d/dnsmasq
grep -q 'respawn 3600 5 0' /etc/init.d/dnsmasq
# a protocol whose login always fails, for wan_refused
cat > /lib/netifd/proto/refused.sh <<'EOF'
#!/bin/sh
. /lib/functions.sh
. ../netifd-proto.sh
init_proto "\$@"
proto_refused_init_config() { :; }
proto_refused_setup() { sleep 1; proto_notify_error "\$1" REFUSED; proto_setup_failed "\$1"; }
proto_refused_teardown() { :; }
add_protocol refused
EOF
chmod +x /lib/netifd/proto/refused.sh
cat > /etc/config/alphawrt <<EOF
config setup 'setup'
	option mode 'halfbridge'
	option port 'lan1'
	option hb_router '$([ $GROUP = address ] || echo $MAC)'
EOF
cat > /etc/config/system <<EOF
config system
	option hostname 'box'
EOF
cat > /etc/config/network <<EOF
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1'
	option netmask '255.0.0.0'
config device
	option name 'br-lan'
	option type 'bridge'
	option bridge_empty '1'
	list ports 'lan2'
config device
	option name 'wan0'
	option mtu '$([ -n "$PPPOE" ] && echo 1500 || echo 1492)'
config interface 'lan'
	option device 'br-lan'
	option proto 'static'
	option ipaddr '192.168.1.1'
	option netmask '255.255.255.0'
	option ip6assign '${LAN_ASSIGN:-60}'
	${LAN_HINT:+option ip6hint '$LAN_HINT'}
config interface 'wan'
	option device 'wan0'
	option proto '$([ -n "$PPPOE" ] && echo pppoe || echo static)'
	option username 'user'
	option password 'pass'
	option ipv6 '1'
	option ipaddr '$P1'
	option netmask '255.255.255.255'
config interface 'wan6'
	option device '@wan'
	option proto 'static'
	option ip6prefix '2001:db8:100::/56'
	option ip6addr 'fe80::2/64'
	option ip6gw 'fe80::1'
config interface 'halfbridge'
	option device 'lan1'
	option proto 'static'
	option ip6assign '$ASSIGN'
$(for c in $CLASS; do echo "	list ip6class '$c'"; done)
config globals 'globals'
	option ula_prefix 'fd12:3456:789a::/48'
EOF
[ -z "$PPPOE" ] || { uci delete network.wan.ipaddr; uci delete network.wan.netmask; }
uci commit network
cat >> /etc/config/dhcp <<EOF
config dhcp 'halfbridge'
	option interface 'halfbridge'
	option dhcpv4 'disabled'
	option dhcpv6 'server'
	option ra 'server'
	${PD_MIN:+option dhcpv6_pd_min_len '$PD_MIN'}
	${LEASE:+option leasetime '$LEASE'}
EOF
cat >> /etc/config/firewall <<EOF
config zone
	option name 'halfbridge'
	list network 'halfbridge'
	option input 'ACCEPT'
	option output 'ACCEPT'
	option forward 'REJECT'
config forwarding
	option src 'halfbridge'
	option dest 'wan'
config rule
	option name 'Allow-Halfbridge-Router'
	option src 'wan'
	option dest 'halfbridge'
	option target 'ACCEPT'
EOF
uci set firewall.@zone[1].masq=0
uci commit firewall
touch /go
EOS

docker exec -i $N-router sh -s <<EOS || exit 1
set -e
ip link add lan1 type veth peer name c0
ip link set c0 up
cat > /etc/config/system <<EOF
config system
	option hostname 'router'
EOF
cat > /etc/config/network <<EOF
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1'
	option netmask '255.0.0.0'
config interface 'lan'
	option device 'lan1'
	option proto 'static'
	option ipaddr '10.9.0.1'
	option netmask '255.255.255.0'
	option ip6assign '64'
config interface 'wan'
	option device 'wan0'
	option proto 'dhcp'
config interface 'wan6'
	option device 'wan0'
	option proto 'dhcpv6'
	option reqprefix '60'
EOF
# what the DHCP server sent, options the router didn't ask for too
mkdir -p /etc/udhcpc.user.d
echo 'env > /tmp/dhcp.env' > /etc/udhcpc.user.d/test
touch /go
EOS

# --- what the router sees
has_addr() { rtr ip -4 -o addr show dev wan0 | grep -q " $1/"; }
no_addr() { ! rtr ip -4 -o addr show dev wan0 | grep -q ' 198\.51\.100\.'; }
no_default() { ! rtr ip -4 route show default | grep -q . && ! rtr ip -6 route show default | grep -q .; }
online() { rtr ping -c1 -W1 $WEB; }
lan6() { rtr ip -6 -o addr show dev lan1 scope global -deprecated | awk '{ sub("/.*", "", $4); print $4; exit }'; }
online6() { local a; a=$(lan6); [ -n "$a" ] && rtr ping -6 -c1 -W1 -I "$a" $WEB6; }
wan6() { rtr ip -6 -o addr show dev wan0 scope global -deprecated | grep -q 2001:db8:100; }
# the size of the prefix the router was given for its own networks
jsonfilter_() { docker exec -i $N-router jsonfilter -e "$1"; }
pd() { rtr ifstatus wan6 | jsonfilter_ '@["ipv6-prefix"][0].mask'; }
pd_public() { [ -n "$(pd)" ] && ! rtr ifstatus wan6 | jsonfilter_ '@["ipv6-prefix"][*].address' | grep -qv '^2001:db8:100:'; }
pd_max() { local m; m=$(pd); [ -n "$m" ] && [ "$m" -le "$1" ]; }
dhcp_mtu() { rtr grep -qx "mtu=$1" /tmp/dhcp.env; }
# the MTU in the next RA on the port
ra_mtu() { rtr sh -c "timeout 6 tcpdump -c1 -vvni wan0 'icmp6 and ip6[40] == 134' 2>/dev/null & sleep 1; ping -6 -c1 -W1 ff02::2%wan0 >/dev/null; ifup wan6; wait" | grep -q "mtu option.*: *$1\$"; }
carrier() { rtr cat /sys/class/net/wan0/carrier_changes; }
# how long the router keeps its prefix without asking for it again
pd_lease() { local v; v=$(rtr ifstatus wan6 | jsonfilter_ '@["ipv6-prefix"][0].valid'); [ -n "$v" ] && [ "$v" -le "$1" ]; }
# IPv6 from the router's own WAN address: all it has on a /64 line
wan6_online() { wan6 && rtr ping -6 -c1 -W1 -I wan0 $WEB6; }
# a device on the box's own network, on lan2 (made after the boot, which mounts
# /tmp). c0 itself has to stay: its number is that of lan1's other end, and netifd
# takes it for lan1's parent, without which it can't bring lan1 up
home_dev() {
	box sh -c 'ip netns add home; ip link set c0 up; ip link add home0 link c0 type macvlan mode bridge; ip link set home0 netns home
		ip -n home link set lo up; ip -n home link set home0 up'
}
home6() { box ip netns exec home ping -6 -c1 -W1 $WEB6; }
# nothing of the mode on this port, IPv6 neither
port_off() {
	box sh -c "! ip -4 -o addr show dev $1 | grep . && ! ip -6 -o addr show dev $1 scope global | grep . \
		&& ! ip -6 route show dev $1 | grep ^2 && [ \$(cat /proc/sys/net/ipv4/conf/$1/proxy_arp) = 0 ]"
}
port_clean() { port_off lan1 && ! box ip rule | grep -q 0x8a && ! box nft list tables | grep -q alphawrt_hb; }
# what Quick Setup does on a running box: to combo mode, and back to half-bridge
leave() {
	box sh -c 'mkdir -p /tmp/hb; cp /etc/config/* /tmp/hb/
		uci set alphawrt.setup.mode=combo
		uci delete network.halfbridge; uci add_list network.@device[0].ports=lan1
		uci set network.lan.ip6assign=60; uci -q delete network.lan.ip6hint
		uci delete dhcp.halfbridge; uci set firewall.@zone[1].masq=1; uci commit
		reload_config; sleep 2; ACTION=ifdown INTERFACE=halfbridge sh /etc/hotplug.d/iface/32-alphawrt-halfbridge'
}
enter() {
	box sh -c 'cp /tmp/hb/alphawrt /tmp/hb/network /tmp/hb/dhcp /tmp/hb/firewall /etc/config/
		reload_config; sleep 2; ACTION=dhcp INTERFACE=halfbridge sh /etc/hotplug.d/iface/32-alphawrt-halfbridge'
}
all_up() {
	check 40 "$1: the router gets ${2:-$P1}" has_addr "${2:-$P1}"
	check 15 "$1: IPv4 works" online
	check 25 "$1: IPv6 works from the router's own network" online6
}
line_() {
	local n0 n1 t
	all_up "/56 line"
	home_dev
	check 5 "the router has a /60 or more for its networks ($(pd))" pd_max 60
	check 5 "only the provider's prefix, not the box's local one" pd_public
	check 5 "the router asks for them again within minutes, should it miss a port restart" pd_lease 600
	check 15 "the box's own network has IPv6 too" home6
	check 5 "DHCP gives MTU 1492, asked for or not" dhcp_mtu 1492
	check 20 "RA gives MTU 1492" ra_mtu 1492
	rtr ping -c1 -W1 -M do -s 1472 $WEB 2>&1 | grep -q 'mtu = 1492' && ok "a too big packet is answered with the MTU" || bad "no answer to a too big packet"

	n0=$(carrier); redial; sleep 14; n1=$(carrier)
	[ "$n0" = "$n1" ] && has_addr $P1 && ok "a login back within seconds: the router keeps its address and link" || bad "a short redial restarted the port ($n0 -> $n1)"
	all_up "after a short redial"

	# the 10 s of the first drop end in the second one
	n0=$(carrier) t=$SECONDS
	box ifdown wan; sleep 4; box ifup wan
	check 10 "back after 4 seconds" online
	while [ $(( SECONDS - t )) -lt 8 ]; do sleep 0.2; done
	box ifdown wan; sleep 4; box ifup wan; sleep 10; n1=$(carrier)
	[ "$n0" = "$n1" ] && has_addr $P1 && ok "two short drops: the router keeps its address and link" || bad "two short drops restarted the port ($n0 -> $n1)"
	all_up "after two short drops"

	wan_down
	check 25 "internet down: the router loses the public address" no_addr
	check 5 "internet down: no default route left on the router" no_default
	# a laptop on the same port still opens the box's page
	rtr sh -c 'ip netns add lap; ip link add lap0 link wan0 address 02:00:00:00:00:bb type macvlan mode bridge; ip link set lap0 netns lap
		ip -n lap link set lo up; ip -n lap link set lap0 up
		printf "#!/bin/sh\n[ \$1 = bound ] && ip addr add \$ip/\$mask dev \$interface\n" > /tmp/lap.sh; chmod +x /tmp/lap.sh'
	check 20 "internet down: a laptop on the port gets a management address" rtr ip netns exec lap udhcpc -i lap0 -n -q -t 3 -T 1 -s /tmp/lap.sh
	check 5 "internet down: the box answers it at 192.168.100.1" rtr ip netns exec lap ping -c1 -W1 192.168.100.1
	no_addr && ok "internet down: the router still has no public address" || bad "the router has a public address again"
	wan_up
	all_up "internet back"
	check 5 "the box answers its router at 192.168.100.1" rtr ping -c1 -W1 192.168.100.1
}
address_() {
	all_up "no router picked"
	wan_down
	check 25 "internet down: the router loses the public address" no_addr
	check 5 "internet down: no default route left on the router" no_default
	check 20 "internet down: the box answers at 192.168.100.1" rtr ping -c1 -W1 192.168.100.1
	wan_up
	all_up "internet back"
	wan_down; wan_up $P2
	all_up "new address" $P2

	# netifd keeps one waiting event per interface: while the scripts are busy with
	# another one, wan's "ifup-failed" takes the place of its "ifdown"
	box sh -c 'echo "[ \$INTERFACE != busy ] || sleep 8" > /etc/hotplug.d/iface/00-busy
		uci set network.busy=interface; uci set network.busy.proto=none; uci set network.busy.device=c3; uci commit network; ubus call network reload'
	wan_refused
	check 40 "login refused at once: the router loses the public address" no_addr
	wan_up $P2
	all_up "login accepted again" $P2

	leave
	check 10 "mode left: nothing of it on the port" port_clean
	check 25 "mode left: the box has the public address" box sh -c "ip -4 -o addr show dev $WANDEV | grep -q '$P2'"
	sleep 11
	port_clean && box sh -c "ip -4 -o addr show dev $WANDEV | grep -q '$P2'" && ok "mode left: it stays that way" || bad "half-bridge came back after leaving it"
}
set_prefix() { box sh -c "uci set network.wan6.ip6prefix=2001:db8:100::/$1; uci commit network; ubus call network reload"; }
prefix_() {
	all_up "/56 line"
	home_dev
	set_prefix 60
	check 40 "/60 line: the router gets a prefix of its own" pd_max 63
	check 25 "/60 line: IPv6 works from the router's own network" online6
	check 15 "/60 line: the box's own network has IPv6 too" home6
	set_prefix 62
	check 40 "/62 line: the router gets a prefix of its own" pd_max 64
	set_prefix 64
	check 40 "/64 line: the router gets the prefix" wan6
	check 5 "/64 line: the box's network doesn't take it" sh -c "! docker exec $N-box ip -6 -o addr show dev br-lan scope global -deprecated | grep -q 2001:db8:100"

	if [ -z "$PPPOE" ]; then
		box sh -c 'uci set network.@device[1].mtu=1480; uci commit network; ubus call network reload; sleep 1; ifup wan'
		check 15 "another WAN MTU: the box's port has it for DHCP" box grep -rq 'mtu,1480' /tmp/dnsmasq.cfg01411c.d
		check 30 "another WAN MTU: RA gives it" ra_mtu 1480
	fi

	# saved by 0.7.0: the first boot after the upgrade changes it
	box sh -c "uci set network.halfbridge.ip6assign=64; uci set network.lan.ip6assign=60; uci -q delete network.lan.ip6hint; uci commit network; uci -q delete dhcp.halfbridge.dhcpv6_pd_min_len; uci -q delete dhcp.halfbridge.leasetime; uci commit dhcp
		for f in /repo/$SRC/etc/uci-defaults/*halfbridge*; do sh \$f; done"
	[ "$(box uci -q get network.halfbridge.ip6assign)" = "$ASSIGN" ] && [ "$(box uci -q get network.halfbridge.ip6class)" = "${CLASS# }" ] \
		&& [ "$(box uci -q get dhcp.halfbridge.dhcpv6_pd_min_len)" = "$PD_MIN" ] && [ "$(box uci -q get dhcp.halfbridge.leasetime)" = "$LEASE" ] && [ "$(box uci -q get network.lan.ip6hint)" = "$LAN_HINT" ] && [ -n "$LAN_HINT" ] \
		&& ok "a config of 0.7.0 is brought up to date" || bad "a config of 0.7.0 stays as it was"
}
mode_() {
	local l
	all_up "/56 line"
	home_dev
	box sh -c 'uci set network.halfbridge.device=lan3; uci commit network; reload_config'
	check 10 "another port for the router: it is set up" box sh -c 'ip -4 -o addr show dev lan3 | grep -q 192.168.100.1/'
	check 10 "another port for the router: nothing left on the old one" port_off lan1
	box sh -c 'uci set network.halfbridge.device=lan1; uci commit network; reload_config'
	all_up "back on the first port"
	check 5 "back on the first port: nothing left on the other one" port_off lan3

	leave
	for l in 56 60 64; do
		# from a clean start: a prefix that gets smaller leaves an old address too
		set_prefix $l
		box sh -c 'ip -6 addr flush dev br-lan scope global; /etc/init.d/network restart'
		check 30 "/$l line, combo mode: the box's own network has IPv6" home6
		enter
		check 30 "/$l line, turned on: the router gets $P1" has_addr $P1
		if [ $l = 64 ]; then
			check 25 "/$l line, turned on: the router has IPv6" wan6_online
		else
			check 25 "/$l line, turned on: IPv6 works from the router's own network" online6
			check 15 "/$l line, turned on: the box's own network has IPv6" home6
		fi
		leave
		check 15 "/$l line, turned off: nothing of it on the port" port_clean
		check 25 "/$l line, turned off: the box's own network has IPv6" home6
		check 25 "/$l line, turned off: the router has IPv6" wan6_online
	done
}
# just the containers, to look around in: KEEP=1 tools/test-halfbridge.sh setup
setup_() { all_up setup; }
${GROUP}_
[ -z "${KEEP:-}" ] || echo "containers left: $N-box $N-router $N-isp"
[ $fail = 0 ] || echo "$LOGS"
[ $fail = 0 ] && echo "$GROUP: PASS" || echo "$GROUP: FAILED"
exit $fail
