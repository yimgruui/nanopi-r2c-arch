#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Compact dynamic login summary for the NanoPi R2C image.  This file is
# sourced by /etc/profile.d; it must stay silent for non-interactive shells
# and must not leak helper variables into the login shell.

case $- in
    *i*) ;;
    *) return 0 ;;
esac

# ssh host command, scp and sftp do not source /etc/profile, but be defensive:
# redirected or dumb output should not carry status information either.
[ -t 0 ] && [ -t 1 ] || return 0

# Some shells source /etc/profile more than once (for example zsh's sh
# emulation followed by the native login shell).
[ "${NANOPI_R2C_LOGIN_SHOWN:-0}" = "1" ] && return 0
NANOPI_R2C_LOGIN_SHOWN=1

_nanopi_r2c_login() {
    local release_file state_file proc_root sys_root
    local image_kernel ssh_password_auth key value
    local running_kernel up_seconds up_rest uptime_text
    local load1 load_rest rootfs rootfs_pct
    local system_parts kernel_line mismatch
    local c_label c_warn c_reset
    local net_entries entry iface addr
    local iface_dev iface_driver wan_ip lan_ip network_parts network_line with_temp
    local zone temp_raw temp_c
    local defaults account hash marker first_login

    release_file=${NANOPI_R2C_RELEASE_FILE:-/etc/nanopi-r2c-image-release}
    state_file=${NANOPI_R2C_PASSWORD_STATE:-/run/nanopi-r2c/default-passwords}
    proc_root=${NANOPI_R2C_PROC_ROOT:-/proc}
    sys_root=${NANOPI_R2C_SYS_ROOT:-/sys}

    # ANSI only, matching the zsh prompt palette; NO_COLOR and dumb terminals
    # get plain text.
    if [ -z "${NO_COLOR+x}" ] && [ "${TERM:-dumb}" != "dumb" ]; then
        c_label=$(printf '\033[1;36m')
        c_warn=$(printf '\033[1;33m')
        c_reset=$(printf '\033[0m')
    else
        c_label=''
        c_warn=''
        c_reset=''
    fi

    image_kernel=''
    ssh_password_auth=''
    if [ -r "$release_file" ]; then
        while IFS='=' read -r key value; do
            case "$key" in
                kernel) image_kernel=$value ;;
                ssh_password_auth) ssh_password_auth=$value ;;
            esac
        done < "$release_file"
    fi

    running_kernel=$(uname -r 2>/dev/null) || running_kernel=unknown
    [ -n "$running_kernel" ] || running_kernel=unknown

    up_seconds=''
    if read -r up_seconds up_rest < "$proc_root/uptime" 2>/dev/null; then
        up_seconds=${up_seconds%%.*}
        case "$up_seconds" in
            '' | *[!0-9]*) up_seconds='' ;;
        esac
    fi

    uptime_text=''
    if [ -n "$up_seconds" ]; then
        local up_days up_hours up_mins
        up_days=$((up_seconds / 86400))
        up_hours=$(((up_seconds % 86400) / 3600))
        up_mins=$(((up_seconds % 3600) / 60))
        if [ "$up_days" -gt 0 ]; then
            uptime_text="${up_days}d ${up_hours}h"
        elif [ "$up_hours" -gt 0 ]; then
            uptime_text="${up_hours}h ${up_mins}m"
        else
            uptime_text="${up_mins}m"
        fi
    fi

    load1=''
    if read -r load1 load_rest < "$proc_root/loadavg" 2>/dev/null; then
        case "$load1" in
            '' | *[!0-9.]*) load1='' ;;
        esac
    fi

    rootfs=''
    rootfs_pct=$(df -P / 2>/dev/null | awk 'NR == 2 { print $5 }') || rootfs_pct=''
    rootfs=${rootfs_pct%\%}
    case "$rootfs" in
        '' | *[!0-9]*) rootfs='' ;;
    esac

    system_parts=''
    if [ -n "$uptime_text" ]; then
        system_parts="up $uptime_text"
    fi
    if [ -n "$load1" ]; then
        system_parts="${system_parts:+$system_parts · }load $load1"
    fi
    if [ -n "$rootfs" ]; then
        system_parts="${system_parts:+$system_parts · }rootfs ${rootfs}%"
    fi

    mismatch=0
    if [ -n "$image_kernel" ] && [ "$image_kernel" != unknown ] &&
        [ "$image_kernel" != "$running_kernel" ]; then
        mismatch=1
    fi

    kernel_line=$running_kernel
    if [ "$mismatch" = 0 ]; then
        # Keep "Kernel " plus the status inside 80 columns.  Drop low-value
        # fields (rootfs, then load, then uptime) on a narrow terminal.
        while [ -n "$system_parts" ]; do
            kernel_line="${running_kernel} · ${system_parts}"
            [ "${#kernel_line}" -le 72 ] && break
            case "$system_parts" in
                *" · rootfs "*) system_parts=${system_parts%%" · rootfs "*} ;;
                *" · load "*) system_parts=${system_parts%%" · load "*} ;;
                *" · up "*) system_parts=${system_parts%%" · up "*} ;;
                *) system_parts='' ;;
            esac
        done
        [ -n "$system_parts" ] || kernel_line=$running_kernel
        printf '%sKernel%s %s\n' "$c_label" "$c_reset" "$kernel_line"
    else
        printf '%sKernel%s %s %s(image built with %s)%s\n' \
            "$c_label" "$c_reset" "$running_kernel" "$c_warn" "$image_kernel" "$c_reset"
        [ -z "$system_parts" ] ||
            printf '%sSystem%s %s\n' "$c_label" "$c_reset" "$system_parts"
    fi

    wan_ip=''
    lan_ip=''
    if command -v ip >/dev/null 2>&1; then
        net_entries=$(ip -4 -o addr show scope global 2>/dev/null |
            awk '$3 == "inet" { sub(/\/.*/, "", $4); print $2, $4 }') || net_entries=''
        while IFS= read -r entry; do
            iface=${entry%% *}
            addr=${entry#* }
            [ -n "$iface" ] && [ -n "$addr" ] || continue
            iface_dev=$(readlink -f "$sys_root/class/net/$iface/device" 2>/dev/null || true)
            iface_driver=$(readlink -f "$sys_root/class/net/$iface/device/driver" 2>/dev/null || true)
            iface_driver=${iface_driver##*/}
            if [ -z "$wan_ip" ] && [ -n "$iface_dev" ]; then
                case "$iface_dev" in
                    *ff540000.ethernet*)
                        wan_ip=$addr
                        continue
                        ;;
                esac
            fi
            if [ -z "$lan_ip" ] && [ "$iface_driver" = r8152 ]; then
                lan_ip=$addr
            fi
        done <<EOF
$net_entries
EOF
    fi

    network_parts=''
    if [ -n "$lan_ip" ]; then
        network_parts="LAN $lan_ip"
    fi
    if [ -n "$wan_ip" ]; then
        network_parts="${network_parts:+$network_parts · }WAN $wan_ip"
    fi

    temp_c=''
    for zone in "$sys_root"/class/thermal/thermal_zone*/temp; do
        [ -r "$zone" ] || continue
        read -r temp_raw < "$zone" 2>/dev/null || continue
        case "$temp_raw" in
            '' | *[!0-9]*) continue ;;
        esac
        temp_c=$((temp_raw / 1000))
        break
    done

    if [ -n "$network_parts" ]; then
        network_line=$network_parts
        if [ -n "$temp_c" ]; then
            with_temp="$network_parts · CPU ${temp_c}°C"
            if [ "${#with_temp}" -le 72 ]; then
                network_line=$with_temp
            fi
        fi
        printf '%sNetwork%s %s\n' "$c_label" "$c_reset" "$network_line"
    elif [ -n "$temp_c" ]; then
        printf '%sSystem%s CPU %s°C\n' "$c_label" "$c_reset" "$temp_c"
    fi

    defaults=''
    if [ -r "$state_file" ]; then
        while IFS= read -r account; do
            [ -n "$account" ] || continue
            defaults="${defaults:+$defaults, }$account"
        done < "$state_file"
    fi
    if [ -n "$defaults" ]; then
        printf "%sSecurity%s %sdefault passwords still active for %s — run 'passwd'%s\n" \
            "$c_label" "$c_reset" "$c_warn" "$defaults" "$c_reset"
    fi

    marker=''
    first_login=0
    if [ -n "${HOME:-}" ]; then
        marker="$HOME/.local/state/nanopi-r2c/onboarding-seen"
        [ -e "$marker" ] || first_login=1
    else
        first_login=1
    fi
    if [ "$first_login" = 1 ]; then
        printf '%sFirst login%s\n' "$c_label" "$c_reset"
        case "$ssh_password_auth" in
            yes) printf '  • SSH password authentication is enabled (image default)\n' ;;
            no) printf '  • SSH password authentication is disabled (image default; key-only)\n' ;;
        esac
        printf '  • USB volumes mount under /run/media/<label>\n'
        if [ -n "$marker" ] && mkdir -p "${marker%/*}" 2>/dev/null; then
            : > "$marker" 2>/dev/null || true
        fi
    fi

    printf '%sDocs%s https://github.com/yimgruui/nanopi-r2c-arch\n' \
        "$c_label" "$c_reset"
}

_nanopi_r2c_login
unset -f _nanopi_r2c_login
