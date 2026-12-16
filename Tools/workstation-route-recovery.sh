#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin

label=com.imstevelin.workstation-route-recovery
helper=/Library/PrivilegedHelperTools/$label
watcher=$helper.watcher
plist=/Library/LaunchDaemons/$label.plist

valid_ipv4() {
    printf '%s\n' "$1" | awk -F. '
        NR == 1 && NF == 4 {
            valid = 1
            for (i = 1; i <= 4; i++)
                if ($i !~ /^(0|[1-9][0-9]?[0-9]?)$/ || $i > 255) valid = 0
        }
        END { exit !(NR == 1 && valid) }
    '
}

valid_configuration() {
    printf '%s\n' "$interface" | grep -Exq 'en[0-9]+' &&
        printf '%s\n' "$hardware_address" | grep -Exq '([0-9a-f]{2}:){5}[0-9a-f]{2}' &&
        valid_ipv4 "$local_ip" && valid_ipv4 "$peer_ip" && valid_ipv4 "$gateway" &&
        [ "${local_ip%.*}" = "${peer_ip%.*}" ] && [ "${local_ip%.*}" = "${gateway%.*}" ] &&
        [ "$local_ip" != "$peer_ip" ] && [ "$local_ip" != "$gateway" ] && [ "$peer_ip" != "$gateway" ] &&
        [ "${local_ip##*.}" -gt 0 ] && [ "${local_ip##*.}" -lt 255 ] &&
        [ "${peer_ip##*.}" -gt 0 ] && [ "${peer_ip##*.}" -lt 255 ] &&
        [ "${gateway##*.}" -gt 0 ] && [ "${gateway##*.}" -lt 255 ]
}

interface_is_ready() {
    awk -v address="$local_ip" -v hardware="$hardware_address" '
        $1 == "ether" && $2 == hardware { correct_hardware = 1 }
        $1 == "inet" && $2 == address && $3 == "netmask" && $4 == "0xffffff00" { correct_ip = 1 }
        $1 == "status:" && $2 == "active" { active = 1 }
        END { exit !(correct_hardware && correct_ip && active) }
    '
}

route_needs_repair() {
    awk -v peer="$peer_ip" -v expected_gateway="$gateway" -v device="$interface" '
        $1 == "destination:" && $2 == peer { exact_peer = 1 }
        $1 == "gateway:" && $2 == expected_gateway { wrong_gateway = 1 }
        $1 == "interface:" && $2 == device { wired_scope = 1 }
        $1 == "flags:" {
            split($2, fields, /[<,>]/)
            for (i in fields) flags[fields[i]] = 1
        }
        END {
            exit !(exact_peer && wrong_gateway && wired_scope &&
                   flags["UP"] && flags["HOST"] && flags["GATEWAY"] &&
                   flags["WASCLONED"] && flags["IFSCOPE"] && flags["PROTO1"] && !flags["STATIC"])
        }
    '
}

repair_route() {
    /sbin/ifconfig "$interface" 2>/dev/null | interface_is_ready || return 0
    /sbin/route -n get -ifscope "$interface" "$peer_ip" 2>/dev/null | route_needs_repair || return 0
    if /sbin/route -n delete -host "$peer_ip" "$gateway" -ifscope "$interface"; then
        /usr/bin/logger -t "$label" "Removed stale gateway route to $peer_ip on $interface"
    fi
}

install_service() {
    if [ ! -d /Library/PrivilegedHelperTools ]; then
        /usr/bin/install -d -m 755 -o root -g wheel /Library/PrivilegedHelperTools
    fi
    helper_tmp=$(/usr/bin/mktemp "$helper.XXXXXXXX")
    watcher_tmp=$(/usr/bin/mktemp "$watcher.XXXXXXXX")
    plist_tmp=$(/usr/bin/mktemp "$plist.XXXXXXXX")
    trap '/bin/rm -f "$helper_tmp" "$watcher_tmp" "$plist_tmp"' EXIT
    /usr/bin/install -m 755 -o root -g wheel "$0" "$helper_tmp"
    /usr/bin/install -m 755 -o root -g wheel "$watcher_source" "$watcher_tmp"
    /usr/bin/codesign --verify --strict "$watcher_tmp"
    cat > "$plist_tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>$watcher</string>
        <string>$interface</string>
        <string>$hardware_address</string>
        <string>$local_ip</string>
        <string>$peer_ip</string>
        <string>$gateway</string>
    </array>
    <key>KeepAlive</key><true/>
    <key>ProcessType</key><string>Background</string>
</dict>
</plist>
EOF
    /usr/bin/plutil -lint "$plist_tmp"
    /usr/sbin/chown root:wheel "$plist_tmp"
    /bin/chmod 644 "$plist_tmp"
    /bin/launchctl bootout "system/$label" 2>/dev/null || true
    /bin/mv -f "$helper_tmp" "$helper"
    /bin/mv -f "$watcher_tmp" "$watcher"
    /bin/mv -f "$plist_tmp" "$plist"
    /bin/launchctl enable "system/$label"
    /bin/launchctl bootstrap system "$plist"
}

main() {
    if [ "$(/usr/bin/id -u)" -ne 0 ]; then
        printf '%s\n' 'Run this tool with administrator privileges.' >&2
        exit 1
    fi

    case "${1-}" in
        uninstall)
            [ "$#" -eq 1 ] || exit 2
            /bin/launchctl bootout "system/$label" 2>/dev/null || true
            /bin/rm -f "$plist" "$helper" "$watcher"
            return
            ;;
        install)
            [ "$#" -eq 7 ] || {
                printf '%s\n' 'Usage: workstation-route-recovery.sh install <en-interface> <adapter-mac> <mac-ip> <windows-ip> <gateway-ip> <compiled-watcher>' >&2
                exit 2
            }
            watcher_source=$7
            [ -f "$watcher_source" ] && [ -x "$watcher_source" ] || exit 2
            ;;
        repair) [ "$#" -eq 6 ] || exit 2 ;;
        *) exit 2 ;;
    esac
    interface=$2 hardware_address=$3 local_ip=$4 peer_ip=$5 gateway=$6
    if ! valid_configuration; then
        printf '%s\n' 'Use distinct IPv4 host addresses in the same /24 and the wired adapter hardware address.' >&2
        exit 2
    fi

    case "$1" in
        install)
            if ! /sbin/ifconfig "$interface" | interface_is_ready; then
                printf '%s\n' 'The configured adapter and IPv4 address must be active during installation.' >&2
                exit 1
            fi
            install_service
            ;;
        repair) repair_route ;;
    esac
}

main "$@"
