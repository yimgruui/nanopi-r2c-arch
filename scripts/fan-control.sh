# SPDX-License-Identifier: GPL-2.0-or-later
# Fan speed control for the NanoPi R2 series.
#
# The image ships a small shell daemon (scripts/templates/fan-monitor) and its
# systemd unit; nothing is cross-compiled at build time.

# PWM controllers in rk3328.dtsi, in probe order.
FAN_PWM_NODES=(/pwm@ff1b0000 /pwm@ff1b0010 /pwm@ff1b0020 /pwm@ff1b0030)

verify_fan_pwm() {
    # The fan header on the NanoPi R2 family is wired to PWM2
    # (/pwm@ff1b0020). Do not patch the dtb (that broke boot on this image);
    # just report which controller is enabled, because the daemon resolves the
    # pwmchip index from /sys/class/pwm/pwmchip*/device/of_node at runtime.
    local dtb="$1" node status index=0 enabled=""

    for node in "${FAN_PWM_NODES[@]}"; do
        status=$(fdtget -t s "$dtb" "$node" status 2>/dev/null || echo "")
        if [ "$status" = "okay" ]; then
            enabled="${enabled}${enabled:+, }${node} (pwmchip${index})"
        fi
        index=$((index + 1))
    done

    if [ -n "$enabled" ]; then
        echo "    -> dtb enables ${enabled}; fan-monitor picks it at runtime"
    else
        echo "       Note: dtb enables no PWM controller; fan-monitor will no-op" >&2
        echo "             (the fan is optional and this does not affect boot)" >&2
    fi
}

install_fan_control() {
    echo "    -> Installing fan speed control (fan-monitor)..."

    verify_fan_pwm "mnt/boot/dtbs/$BOOT_DTB"

    install -Dm0755 "$TEMPLATES_DIR/fan-monitor" mnt/usr/local/bin/fan-monitor
    install -Dm0644 "$TEMPLATES_DIR/fan-monitor.service" \
        mnt/etc/systemd/system/fan-monitor.service

    mkdir -p mnt/etc/systemd/system/multi-user.target.wants
    ln -sf /etc/systemd/system/fan-monitor.service \
        mnt/etc/systemd/system/multi-user.target.wants/fan-monitor.service

    echo "       fan-monitor installed; fan-monitor.service enabled"
    echo "       Curve: 51C->5% 52C->10% 54C->20% 55C->30% 58C->50% 63C->70% 75C->100%"
}
