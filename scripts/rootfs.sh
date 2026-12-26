# SPDX-License-Identifier: GPL-2.0-or-later
# Arch Linux ARM rootfs download, configuration, and first-boot resize.

get_arch_rootfs_md5() {
    if [ -n "${ARCH_ROOTFS_MD5:-}" ]; then
        echo "$ARCH_ROOTFS_MD5"
        return 0
    fi
    wget -qO- "$ARCH_MD5_URL" | awk '{print $1}'
}

verify_arch_rootfs_md5() {
    local tarball="$1" expected actual

    expected="${2:-$(get_arch_rootfs_md5)}"
    if [ -z "$expected" ]; then
        echo "Error: could not resolve Arch rootfs MD5 ($ARCH_MD5_URL)" >&2
        exit 1
    fi

    actual=$(md5sum "$tarball" | awk '{print $1}')
    if [ "$actual" != "$expected" ]; then
        echo "Error: tarball MD5 mismatch (expected $expected, got $actual)" >&2
        exit 1
    fi

    echo "    MD5 valid ($expected)"
}

has_matching_rootfs_tarball_md5() {
    local tarball="$1" expected actual

    [ -f "$tarball" ] || return 1

    expected="${2:-}"
    [ -n "$expected" ] || return 1

    actual=$(md5sum "$tarball" | awk '{print $1}')
    [ "$actual" = "$expected" ]
}

download_and_verify_rootfs() {
    echo "[7/10] Downloading Arch Linux ARM rootfs..."
    local tarball="$ROOTFS_CACHE/${ARCH_IMAGE}.tar.gz" expected
    local sig="$ROOTFS_CACHE/${ARCH_IMAGE}.tar.gz.sig"
    local keyring="$SCRIPT_DIR/vendor/alarmsigning.gpg"

    [ -f "$keyring" ] || {
        echo "Error: missing $keyring" >&2
        exit 1
    }

    expected=$(get_arch_rootfs_md5)
    if [ -z "$expected" ]; then
        echo "Error: could not resolve Arch rootfs MD5 ($ARCH_MD5_URL)" >&2
        exit 1
    fi

    if [ -f "$tarball" ] && [ -f "$sig" ] && has_matching_rootfs_tarball_md5 "$tarball" "$expected"; then
        echo "    → Using cached rootfs tarball ($(basename "$tarball"), MD5 $expected)"
    else
        echo "    → Fetching tarball and signature..."
        wget -N --show-progress -O "$tarball" "$ARCH_ROOTFS_URL"
        wget -N --show-progress -O "$sig" "$ARCH_ROOTFS_SIG_URL"
    fi

    echo "    → Verifying signature ($ARCH_SIGNING_KEY_FPR)..."
    if gpgv --keyring "$keyring" "$sig" "$tarball" >/dev/null 2>&1; then
        echo "    Signature valid"
    else
        echo "    Signature verification FAILED" >&2
        exit 1
    fi

    echo "    → Verifying MD5 against $ARCH_MD5_URL..."
    verify_arch_rootfs_md5 "$tarball" "$expected"
}

verify_stock_kernel_r2c() {
    # The NanoPi R2C's on-board WAN PHY is a Motorcomm YT8521S; it needs the
    # motorcomm PHY driver (CONFIG_MOTORCOMM_PHY, module or built-in). Without
    # it the WAN port will never link up — refuse to build such an image.
    local kver
    kver=$(get_chroot_latest_kver)
    [ -n "$kver" ] || {
        echo "Error: no kernel modules found in rootfs" >&2
        exit 1
    }

    if ls "mnt/usr/lib/modules/$kver"/kernel/drivers/net/phy/motorcomm.ko* >/dev/null 2>&1; then
        echo "    → Stock kernel has Motorcomm PHY driver (module: motorcomm.ko) — WAN OK"
        return 0
    fi

    if grep -qs 'drivers/net/phy/motorcomm' "mnt/usr/lib/modules/$kver/modules.builtin"; then
        echo "    → Stock kernel has Motorcomm PHY driver (built-in) — WAN OK"
        return 0
    fi

    echo "Error: stock linux-aarch64 kernel lacks the Motorcomm PHY driver (CONFIG_MOTORCOMM_PHY)." >&2
    echo "The NanoPi R2C WAN port (YT8521S PHY) will not work without it." >&2
    echo "Inspect the package:  tar -xOf linux-aarch64-*.pkg.tar.zst usr/lib/modules/*/modules.builtin | grep -i motorcomm" >&2
    echo "On a running board:   ls /sys/bus/mdio_bus/drivers/   (expect a YT8521 entry)" >&2
    exit 1
}

slim_rootfs() {
    if [ "$SHOULD_SKIP_SLIM" = "1" ]; then
        echo "    → Skipping firmware slim (SHOULD_SKIP_SLIM=1)"
        return 0
    fi

    echo "    → Slimming firmware packages..."
    local -a fw_pkgs=(linux-firmware-whence linux-firmware-realtek)
    local has_slimmed_firmware=0 should_regenerate_initramfs=0

    set_chroot_resolver

    if ! run_chroot_pacman -Sy; then
        echo "       Warning: pacman -Sy failed; leaving full linux-firmware"
        return 0
    fi

    if ! run_chroot_pacman -Sw "${fw_pkgs[@]}"; then
        echo "       Warning: prefetch failed; leaving full linux-firmware"
        return 0
    fi

    disable_chroot_pacman_hooks
    if ! run_chroot_pacman_no_hooks -Rns linux-firmware; then
        enable_chroot_pacman_hooks
        echo "       Warning: could not remove linux-firmware meta"
        return 0
    fi

    should_regenerate_initramfs=1

    if run_chroot_pacman_no_hooks -S "${fw_pkgs[@]}"; then
        has_slimmed_firmware=1
    else
        echo "       Warning: slim install failed; restoring linux-firmware"
        run_chroot_pacman_no_hooks -S linux-firmware || true
    fi
    enable_chroot_pacman_hooks

    if [ "$should_regenerate_initramfs" -eq 1 ]; then
        run_chroot_mkinitcpio
    fi

    run_chroot_pacman -Scc --noconfirm 2>/dev/null || run_chroot_pacman -Scc --noconfirm

    # pacman does not read /etc/pacman.conf.d; include a real options file so
    # the firmware slim-down survives future `pacman -Syu` on the device.
    install -d -m 0755 mnt/etc/pacman.d
    cat > mnt/etc/pacman.d/nanopi-r2c-slim.conf <<'EOF'
# Keep heavy GPU/WiFi firmware packages off this router image.
IgnorePkg = linux-firmware linux-firmware-nvidia linux-firmware-amdgpu linux-firmware-radeon linux-firmware-intel linux-firmware-mediatek linux-firmware-broadcom linux-firmware-atheros linux-firmware-cirrus
EOF
    pacman_conf_add_include "/etc/pacman.d/nanopi-r2c-slim.conf"

    if [ "$has_slimmed_firmware" -eq 1 ]; then
        echo "       firmware slim OK (realtek + whence)"
    fi
}

verify_boot_files() {
    echo "    → Verifying boot files..."

    local missing=()
    local f

    for f in boot/Image boot/initramfs-linux.img boot/boot.scr \
             "boot/dtbs/$BOOT_DTB"; do
        [ -f "mnt/$f" ] || missing+=("$f")
    done

    if [ -d mnt/boot/extlinux ]; then
        echo "Error: mnt/boot/extlinux must not exist" >&2
        exit 1
    fi

    if [ "${#missing[@]}" -gt 0 ]; then
        echo "Error: missing boot files: ${missing[*]}" >&2
        exit 1
    fi

    echo "       boot files OK"
}

install_led_service() {
    echo "    → Installing GPIO LED service..."
    install -D -m 0755 "$TEMPLATES_DIR/nanopi-r2c-leds.sh" \
        mnt/usr/local/sbin/nanopi-r2c-leds.sh
    install -D -m 0644 "$TEMPLATES_DIR/nanopi-r2c-leds.service" \
        mnt/etc/systemd/system/nanopi-r2c-leds.service

    mkdir -p mnt/etc/systemd/system/multi-user.target.wants
    ln -sf /etc/systemd/system/nanopi-r2c-leds.service \
        mnt/etc/systemd/system/multi-user.target.wants/nanopi-r2c-leds.service
}

configure_timezone_and_locale() {
    echo "    → Configuring timezone ($IMAGE_TIMEZONE) and locale ($IMAGE_LOCALE)..."

    if [ ! -f "mnt/usr/share/zoneinfo/$IMAGE_TIMEZONE" ]; then
        echo "Error: unknown IMAGE_TIMEZONE: $IMAGE_TIMEZONE" >&2
        exit 1
    fi

    case "$IMAGE_LOCALE" in
        en_US.UTF-8 | zh_CN.UTF-8) ;;
        *)
            echo "Error: unsupported IMAGE_LOCALE: $IMAGE_LOCALE (supported: en_US.UTF-8, zh_CN.UTF-8)" >&2
            exit 1
            ;;
    esac

    ln -sf "/usr/share/zoneinfo/$IMAGE_TIMEZONE" mnt/etc/localtime
    echo "$IMAGE_TIMEZONE" > mnt/etc/timezone

    # Enable the configured locale plus Simplified Chinese, so a user can
    # switch with localectl without regenerating the image. Traditional
    # Chinese is intentionally not generated: this is a mainland appliance
    # image and each extra locale enlarges locale-archive.
    if [ -f mnt/etc/locale.gen ]; then
        local loc
        for loc in "$IMAGE_LOCALE" zh_CN.UTF-8; do
            case "$loc" in
                en_US.UTF-8) sed -i 's/^#\s*en_US\.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' mnt/etc/locale.gen ;;
                zh_CN.UTF-8) sed -i 's/^#\s*zh_CN\.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' mnt/etc/locale.gen ;;
            esac
        done
    fi
    echo "LANG=$IMAGE_LOCALE" > mnt/etc/locale.conf
}

configure_sshd_hardening() {
    local cfg="mnt/etc/ssh/sshd_config"
    local dropin="mnt/etc/ssh/sshd_config.d/10-nanopi-r2c.conf"
    local tmp

    case "$IMAGE_SSH_PASSWORD_AUTH" in
        yes | no) ;;
        *)
            echo "Error: IMAGE_SSH_PASSWORD_AUTH must be yes or no" >&2
            exit 1
            ;;
    esac

    if [ ! -f "$cfg" ]; then
        echo "    → sshd not installed; skipping SSH hardening"
        return 0
    fi

    echo "    → Configuring sshd (password authentication: $IMAGE_SSH_PASSWORD_AUTH)..."

    install -d -m 0755 mnt/etc/ssh/sshd_config.d
    {
        echo "# Managed by nanopi-r2c-arch (scripts/rootfs.sh)."
        echo "# Included from the top of sshd_config so these values take effect."
        if [ "$IMAGE_SSH_PASSWORD_AUTH" = "yes" ]; then
            # Password login is the default; root included, since the image is
            # meant for a trusted LAN and has no shipped public keys.
            echo "PermitRootLogin yes"
            echo "PasswordAuthentication yes"
            echo "KbdInteractiveAuthentication yes"
        else
            echo "PermitRootLogin prohibit-password"
            echo "PasswordAuthentication no"
            echo "KbdInteractiveAuthentication no"
        fi
    } > "$dropin"

    # sshd uses the first value it sees, so the Include line must stay at the
    # top. Add it only when ALARM's sshd_config does not already have it.
    if ! grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' "$cfg"; then
        tmp="$(mktemp)"
        { echo "Include /etc/ssh/sshd_config.d/*.conf"; echo; cat "$cfg"; } > "$tmp"
        mv "$tmp" "$cfg"
    fi

    # Only validate when host keys exist; a keyless image still boots and
    # sshdgenkeys creates them on first start.
    if run_arch_chroot test -f /etc/ssh/ssh_host_ed25519_key; then
        if ! run_arch_chroot sshd -t; then
            echo "Error: sshd rejected the generated configuration" >&2
            exit 1
        fi
    fi
}

configure_image_identity() {
    local kver commit build_date account current_hash

    kver=$(get_chroot_latest_kver 2>/dev/null || true)
    commit=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
    if [ -n "${SOURCE_DATE_EPOCH:-}" ]; then
        build_date=$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y-%m-%dT%H:%M:%SZ)
    else
        build_date=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    fi

    cat > mnt/etc/nanopi-r2c-image-release <<EOF
NanoPi R2C Arch Linux ARM image
kernel_variant=${KERNEL_VARIANT}
kernel=${kver:-unknown}
rootfs_md5=${ARCH_ROOTFS_MD5:-unknown}
built=${build_date}
builder=${commit}
ssh_password_auth=${IMAGE_SSH_PASSWORD_AUTH}
EOF

    cat > mnt/etc/motd <<EOF

NanoPi R2C · Arch Linux ARM · image ${build_date} @ ${commit}
EOF

    # Keep the build-time password hashes root-only.  The login summary must
    # never read /etc/shadow; a small systemd check compares these hashes and
    # publishes only account names in /run.
    install -d -m 0755 mnt/etc/nanopi-r2c
    install -m 0600 /dev/null mnt/etc/nanopi-r2c/default-password-hashes
    for account in root "$APPLIANCE_USER"; do
        current_hash=$(awk -F: -v user="$account" '$1 == user { print $2; exit }' mnt/etc/shadow)
        if [ -z "$current_hash" ]; then
            echo "Error: no shadow entry for $account; cannot record default password state" >&2
            exit 1
        fi
        printf '%s %s\n' "$account" "$current_hash" >> mnt/etc/nanopi-r2c/default-password-hashes
    done
}

install_login_summary() {
    echo "    → Installing login summary and default-password check..."

    install -D -m 0644 "$TEMPLATES_DIR/login-info.sh" \
        mnt/etc/profile.d/99-nanopi-r2c-login.sh
    install -D -m 0755 "$TEMPLATES_DIR/check-default-passwords" \
        mnt/usr/libexec/nanopi-r2c/check-default-passwords
    install -D -m 0644 "$TEMPLATES_DIR/nanopi-r2c-password-check.service" \
        mnt/etc/systemd/system/nanopi-r2c-password-check.service
    install -D -m 0644 "$TEMPLATES_DIR/nanopi-r2c-password-check.path" \
        mnt/etc/systemd/system/nanopi-r2c-password-check.path

    mkdir -p mnt/etc/systemd/system/multi-user.target.wants
    ln -sf /etc/systemd/system/nanopi-r2c-password-check.service \
        mnt/etc/systemd/system/multi-user.target.wants/nanopi-r2c-password-check.service
    ln -sf /etc/systemd/system/nanopi-r2c-password-check.path \
        mnt/etc/systemd/system/multi-user.target.wants/nanopi-r2c-password-check.path
}

install_network_config() {
    echo "    → Configuring DHCP on both Ethernet ports (systemd-networkd)..."

    install -d -m 0755 mnt/etc/systemd/network

    cat > mnt/etc/systemd/network/10-wan.network <<'EOF'
# WAN: RK3328 GMAC with the Motorcomm YT8521S PHY (NanoPi R2C).
# Match the devicetree path rather than Driver=: udev exposes the stmmac
# driver as "st_gmac", so Driver=rk_gmac-dwmac never matched and the generic
# rootfs en.network file silently took over.
[Match]
Path=platform-ff540000.ethernet

[Network]
DHCP=yes
IPv6AcceptRA=yes
# Keep the ALARM rootfs default: avoid DNSSEC validation failures on local
# resolvers that do not support it.
DNSSEC=no

[DHCP]
# Keep /etc/hostname authoritative; networkd otherwise tries to apply the
# DHCP-supplied hostname and logs "Could not set hostname: Access denied".
UseHostname=no
EOF

    cat > mnt/etc/systemd/network/20-lan.network <<'EOF'
# LAN: RTL8153 USB Ethernet controller (r8152).
[Match]
Driver=r8152

[Network]
DHCP=yes
IPv6AcceptRA=yes
DNSSEC=no

[DHCP]
UseHostname=no
EOF

    # The ALARM rootfs ships generic en.network/eth.network files. end0 also
    # carries the enx* alternative name, so Name=en* would match it and shadow
    # the files above; drop the unowned files (pacman -Qkk is unaffected).
    rm -f mnt/etc/systemd/network/en.network mnt/etc/systemd/network/eth.network

    # The R2C is often used with only one port plugged in. The stock
    # wait-online unit requires every managed link to be online, so an idle
    # port makes it time out and leaves the system in the "degraded" state;
    # wait for any link instead and succeed as soon as one port is up.
    install -d -m 0755 \
        mnt/etc/systemd/system/systemd-networkd-wait-online.service.d
    cat > mnt/etc/systemd/system/systemd-networkd-wait-online.service.d/10-nanopi-r2c-any.conf <<'EOF'
# Both Ethernet ports are managed by systemd-networkd, but an unplugged port
# is not a boot failure. Succeed when at least one link is online.
[Service]
ExecStart=
ExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any
EOF

    run_arch_chroot systemctl enable systemd-networkd.service systemd-resolved.service

    # These would race systemd-networkd for the same links.
    run_arch_chroot systemctl disable dhcpcd.service NetworkManager.service >/dev/null 2>&1 || true
}

configure_zram() {
    echo "    → Installing and configuring zram (zram-generator)..."

    # 1. 安装 zram-generator
    set_chroot_resolver
    if ! run_chroot_pacman -Sy; then
        echo "       Error: pacman -Sy failed, cannot install zram-generator" >&2
        return 1
    fi
    if ! run_chroot_pacman -S --needed --noconfirm zram-generator; then
        echo "       Error: zram-generator install failed" >&2
        return 1
    fi

    # 2. 写入 zram 配置：lz4 算法，大小为内存一半（1GB 设备即 512MiB）
    cat > mnt/etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = ram / 2
compression-algorithm = lz4
swap-priority = 100
EOF

    # 3. 调整 swappiness，让内核更积极地使用 zram 交换
    install -d -m 0755 mnt/etc/sysctl.d
    cat > mnt/etc/sysctl.d/99-zram-swappiness.conf <<'EOF'
vm.swappiness = 100
EOF

    echo "       zram configured (lz4, ram/2, swap-priority=100, swappiness=100)"
}

configure_journald_limits() {
    echo "    → Capping the journal at 50 MiB..."

    # journald defaults to 10% of the root filesystem (~720 MiB here) and
    # SystemKeepFree=15%. On an SD-card appliance that is far more write
    # traffic than the logs are worth, so cap the journal explicitly.
    install -d -m 0755 mnt/etc/systemd/journald.conf.d
    cat > mnt/etc/systemd/journald.conf.d/10-nanopi-r2c-size.conf <<'EOF'
# Bound journal size (default is 10% of the root filesystem) to limit SD
# card writes. File size is kept small so the journal rotates evenly.
[Journal]
SystemMaxUse=50M
SystemMaxFileSize=16M
RuntimeMaxUse=32M
EOF

    # /usr/lib/tmpfiles.d/systemd.conf gives the journal directory to the
    # systemd-journal group after boot, but pacman's package metadata expects
    # root:root, so `pacman -Qkk` reports a GID mismatch. A later-sorting
    # tmpfiles line (processed after systemd.conf) keeps the directory owned by
    # root; journald runs as root and the adm/wheel ACLs are untouched.
    install -d -m 0755 mnt/etc/tmpfiles.d
    cat > mnt/etc/tmpfiles.d/zz-nanopi-r2c-journal.conf <<'EOF'
# Keep /var/log/journal owned by root:root to match the systemd package
# metadata and keep `pacman -Qkk` clean.
z /var/log/journal 2755 root root
EOF
}

extract_and_configure() {
    local tarball="$ROOTFS_CACHE/${ARCH_IMAGE}.tar.gz"
    local boot_cmd="$TEMPLATES_DIR/boot.cmd"

    if [ ! -f "$boot_cmd" ]; then
        echo "Error: missing template: $boot_cmd" >&2
        exit 1
    fi

    echo "[8/10] Extracting and configuring rootfs..."

    if mountpoint -q mnt 2>/dev/null; then
        unmount_chroot_root
    fi
    rm -rf mnt
    mkdir -p mnt

    echo "    → Extracting rootfs..."
    bsdtar -xpf "$tarball" -C mnt

    mount_chroot_root
    ensure_cross_chroot_binfmt

    configure_timezone_and_locale

    echo "$ROOTFS_HOSTNAME" > mnt/etc/hostname

    if [ -f mnt/etc/hosts ]; then
        sed -i '/^127\.0\.0\.1[[:space:]]/d' mnt/etc/hosts
        printf '127.0.0.1\t%s.localdomain\t%s\n' "$ROOTFS_HOSTNAME" "$ROOTFS_HOSTNAME" >> mnt/etc/hosts
    fi

    setup_chroot_build_opts
    run_arch_chroot pacman-key --init
    run_arch_chroot pacman-key --populate archlinuxarm

    configure_image_repos
    install_archlinuxcn_keyring
    system_upgrade

    # 生成已启用的 UTF-8 locale
    if [ -f mnt/etc/locale.gen ]; then
        run_arch_chroot locale-gen
    fi

    install_network_config

    configure_kernel_variant

    if [ "$KERNEL_VARIANT" = "minimal" ]; then
        run_chroot_mkinitcpio
    fi
    install_fan_control

    # 安装并配置 zram，确保在 slim 清理之前完成
    configure_zram

    install_appliance_packages
    install_aur_packages
    configure_usb_mount
    configure_zsh
    configure_default_editor
    configure_sshd_hardening
    configure_journald_limits
    configure_image_identity
    install_login_summary
    prune_packages

    slim_rootfs
    strip_image
    verify_appliance_stack

    verify_initramfs_boot_support

    echo "    → Installing boot.scr..."
    install -D -m 0644 "$boot_cmd" mnt/boot/boot.cmd
    "$UBOOT_BUILD_DIR/tools/mkimage" -C none -A arm -T script \
        -d mnt/boot/boot.cmd mnt/boot/boot.scr

    rm -rf mnt/boot/extlinux

    install_led_service
    verify_boot_files
}

add_resize_service() {
    local img="$OUTPUT_DIR/$IMAGE_NAME"

    if [ "$SHOULD_ENABLE_RESIZE" = "1" ]; then
        echo "[9/10] Adding first-boot resize service..."
        install -D -m 0755 "$TEMPLATES_DIR/resize-rootfs.sh" mnt/usr/local/sbin/resize-rootfs.sh
        install -D -m 0644 "$TEMPLATES_DIR/resize-rootfs.service" \
            mnt/etc/systemd/system/resize-rootfs.service

        mkdir -p mnt/etc/systemd/system/multi-user.target.wants
        ln -sf /etc/systemd/system/resize-rootfs.service \
           mnt/etc/systemd/system/multi-user.target.wants/resize-rootfs.service

        # parted is installed by install_appliance_packages(); no cloud-utils.
    else
        echo "[9/10] Skipping resize service"
    fi

    # Build-time copy only; do not ship the CI/host resolver config on the SD image.
    finalize_image_resolver

    # Drop the build-only pacman options; the slim Include stays.
    finalize_image_pacman

    unmount_chroot_root
    write_dir_to_image_partition "$img" mnt
    rm -rf mnt
}
