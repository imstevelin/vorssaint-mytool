#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
definitions=$(sed '$d' "$root/Tools/workstation-route-recovery.sh")
eval "$definitions"

interface=en5 hardware_address=00:11:22:33:44:55
local_ip=192.0.2.10 peer_ip=192.0.2.20 gateway=192.0.2.1
valid_configuration
peer_ip=192.0.3.20
if valid_configuration; then exit 1; fi
peer_ip=192.0.2.20

active_adapter='ether 00:11:22:33:44:55
inet 192.0.2.10 netmask 0xffffff00 broadcast 192.0.2.255
status: active'
printf '%s\n' "$active_adapter" | interface_is_ready
if printf '%s\n' "$active_adapter" | sed 's/status: active/status: inactive/' | interface_is_ready; then exit 1; fi
if printf '%s\n' "$active_adapter" | sed 's/192.0.2.10 /192.0.2.11 /' | interface_is_ready; then exit 1; fi
if printf '%s\n' "$active_adapter" | sed 's/44:55/44:56/' | interface_is_ready; then exit 1; fi

stale_route='destination: 192.0.2.20
gateway: 192.0.2.1
interface: en5
flags: <UP,GATEWAY,HOST,DONE,PROTO1,WASCLONED,IFSCOPE,IFREF,GLOBAL>'
printf '%s\n' "$stale_route" | route_needs_repair
if printf '%s\n' "$stale_route" | sed '/gateway:/d' | route_needs_repair; then exit 1; fi
if printf '%s\n' "$stale_route" | sed 's/192.0.2.20/192.0.2.21/' | route_needs_repair; then exit 1; fi
if printf '%s\n' "$stale_route" | sed 's/en5/en0/' | route_needs_repair; then exit 1; fi
if printf '%s\n' "$stale_route" | sed 's/192.0.2.1$/192.0.2.2/' | route_needs_repair; then exit 1; fi
if printf '%s\n' "$stale_route" | sed 's/WASCLONED/STATIC/' | route_needs_repair; then exit 1; fi
if printf '%s\n' "$stale_route" | sed 's/PROTO1/LLINFO/' | route_needs_repair; then exit 1; fi
printf '%s\n' 'WORKSTATION ROUTE RECOVERY TESTS OK'
