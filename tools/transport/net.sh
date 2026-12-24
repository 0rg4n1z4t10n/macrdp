#!/bin/bash
# A network of a given quality between a Mac and itself, with macOS's own
# dummynet, for one port (TCP and UDP). Needs sudo.
#
#   tools/transport/net.sh setup PORT
#   tools/transport/net.sh use NAME     (see below; also "list")
#   tools/transport/net.sh off
set -euo pipefail
state=/tmp/macrdp-net
vary() { # runs in the background until the next use or off
	[ -f $state.pid ] && kill "$(cat $state.pid)" 2> /dev/null || true
	rm -f $state.pid
	[ $# = 0 ] && return
	("$@") > /dev/null 2>&1 &
	echo $! > $state.pid
}
pipes() { # bandwidth, delay each way (ms), loss each way, queue
	sudo dnctl pipe 1 config bw "$1" delay "$2" plr "$3" queue "${4:-512Kbytes}"
	sudo dnctl pipe 2 config bw "$1" delay "$2" plr "$3" queue "${4:-512Kbytes}"
}
jitter() { while :; do pipes 300Mbit/s $((RANDOM % 8 + 1)) 0.002; sleep 0.0$((RANDOM % 4 + 1)); done; }
blackouts() { while :; do pipes 300Mbit/s 2 0; sleep 1.5; pipes 300Mbit/s 2 1; sleep 0.1; done; }
bursts() { while :; do pipes 300Mbit/s 2 0; sleep 0.4; pipes 300Mbit/s 2 0.5; sleep 0.01; done; }
names="clean loss0.1 loss1 loss3 bursts blackouts jitter narrow"
case ${1:-} in
setup)
	port=$2
	sudo ifconfig lo0 mtu 1500
	sudo sysctl -w net.inet.tcp.log.enable=0 > /dev/null 2>&1 || true
	pipes 1000Mbit/s 0 0
	printf '%s\n' "dummynet out quick on lo0 proto { tcp udp } from any port $port to any pipe 1" \
		"dummynet out quick on lo0 proto { tcp udp } from any to any port $port pipe 2" "pass all" | sudo pfctl -f - 2>&1 | tail -3
	sudo pfctl -E 2>&1 | tail -1
	sudo pfctl -s dummynet 2> /dev/null || true
	;;
use)
	vary
	case $2 in
	clean) pipes 1000Mbit/s 1 0 ;;
	loss*) pipes 300Mbit/s 2 "$(echo "${2#loss} / 100" | bc -l)" ;;
	bursts) vary bursts ;;
	blackouts) vary blackouts ;;
	jitter) vary jitter ;;
	narrow) pipes 30Mbit/s 5 0.001 100Kbytes ;;
	*) echo "no such network: $2" >&2; exit 2 ;;
	esac
	;;
list) echo "$names" ;;
off)
	vary
	sudo pfctl -d 2> /dev/null || true
	sudo dnctl -q flush || true
	;;
*) echo "usage: net.sh setup PORT | use NAME | list | off" >&2; exit 2 ;;
esac
