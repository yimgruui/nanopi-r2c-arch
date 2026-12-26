# SPDX-License-Identifier: GPL-2.0-or-later
# Appliance tuning: USTC mirrors, archlinuxcn, full upgrade, the generic USB
# automounter and image slimming. ksmbd-tools is installed but left disabled.

APPLIANCE_USER="${APPLIANCE_USER:-alarm}"
APPLIANCE_UID="${APPLIANCE_UID:-1000}"
APPLIANCE_GID="${APPLIANCE_GID:-1000}"

configure_image_repos() {
    echo "    → Configuring pacman repos (USTC + archlinuxcn)..."

    set_chroot_resolver

    cat > mnt/etc/pacman.d/mirrorlist <<'EOF'
# Arch Linux ARM — USTC mirror
Server = https://mirrors.ustc.edu.cn/archlinuxarm/$arch/$repo
EOF

    # Keep ALARM's [aur] binary repository: it carries qt6-base-headless,
    # which qbittorrent-nox from [extra] needs (libQt6Core.so.6).

    if ! grep -q '^\[archlinuxcn\]' mnt/etc/pacman.conf; then
        # Bootstrap exception: the keyring package has to be fetched before its
        # key exists, so this repo starts unsigned (TOFU over HTTPS). It is
        # switched to SigLevel = Required right after archlinuxcn-keyring is
        # installed and the key is populated.
        cat >> mnt/etc/pacman.conf <<'EOF'

[archlinuxcn]
SigLevel = Never
Server = https://mirrors.ustc.edu.cn/archlinuxcn/$arch
EOF
    fi
}

install_archlinuxcn_keyring() {
    echo "    → Installing archlinuxcn keyring..."
    run_chroot_pacman -Sy
    run_chroot_pacman -S --needed archlinuxcn-keyring
    run_arch_chroot pacman-key --populate archlinuxcn

    # The keyring is installed; require signatures from now on.
    awk '
        /^\[archlinuxcn\]/ { print; print "SigLevel = Required DatabaseOptional"; next }
        /^SigLevel = Never$/ { next }
        { print }
    ' mnt/etc/pacman.conf > mnt/etc/pacman.conf.nanopi
    mv mnt/etc/pacman.conf.nanopi mnt/etc/pacman.conf
}

system_upgrade() {
    echo "    → Upgrading all packages to the latest versions..."
    run_chroot_pacman -Syu
    run_arch_chroot pacman-key --populate archlinuxarm >/dev/null 2>&1 || true
}

install_appliance_packages() {
    echo "    → Installing appliance packages (parted, exfatprogs, dosfstools, ntfs-3g, ntfsprogs, zsh, man-db, sudo)..."
    run_chroot_pacman -S --needed parted exfatprogs dosfstools ntfs-3g ntfsprogs \
        zsh zsh-syntax-highlighting zsh-autosuggestions zsh-completions man-db sudo

    # The appliance user may use sudo with its own password (the stock wheel
    # rule); this image deliberately does not enable NOPASSWD.
    run_arch_chroot usermod -aG wheel "$APPLIANCE_USER"
    if [ -f mnt/etc/sudoers ]; then
        sed -i -E 's/^#[[:space:]]*%wheel[[:space:]]+ALL=\(ALL:ALL\)[[:space:]]+ALL/%wheel ALL=(ALL:ALL) ALL/' mnt/etc/sudoers
    fi
}

build_aur_package() {
    local name="$1"
    local pkgdir="mnt/var/tmp/aur/$name"

    [ -d "$SCRIPT_DIR/packaging/$name" ] || {
        echo "Error: missing vendor packaging for $name" >&2
        exit 1
    }

    rm -rf "$pkgdir"
    install -d -m 0755 mnt/var/tmp/aur
    cp -a "$SCRIPT_DIR/packaging/$name" "$pkgdir"
    chown -R "${APPLIANCE_UID}:${APPLIANCE_GID}" mnt/var/tmp/aur

    run_arch_chroot test -d "/var/tmp/aur/$name" || {
        echo "Error: /var/tmp/aur/$name is not visible inside the chroot" >&2
        exit 1
    }

    echo "    → Building $name (aarch64 makepkg)..."
    run_arch_chroot su -s /bin/bash "$APPLIANCE_USER" -c \
        "export HOME=/home/$APPLIANCE_USER; cd /var/tmp/aur/$name && makepkg -f --nodeps --noconfirm"
}

install_aur_packages() {
    local cache="$CACHE_DIR/aur-packages"
    local name=ksmbd-tools
    local pkgver="" pkgrel="1"

    echo "    → Installing ksmbd-tools (vendored AUR package)..."
    mkdir -p "$cache"
    rm -rf mnt/var/tmp/aur-pkgs
    install -d -m 0755 mnt/var/tmp/aur-pkgs

    # Bind the cache to the vendored PKGBUILD version: matching any
    # ksmbd-tools-* package would silently install a stale build after a
    # version/release bump without clearing the cache directory.  Single awk
    # processes (no sed|head pipe) keep this safe under pipefail.
    if [ -f "$SCRIPT_DIR/packaging/$name/PKGBUILD" ]; then
        pkgver=$(awk '/^pkgver=/{sub(/^pkgver=/,""); print; exit}' \
            "$SCRIPT_DIR/packaging/$name/PKGBUILD")
        pkgrel=$(awk '/^pkgrel=/{sub(/^pkgrel=/,""); print; exit}' \
            "$SCRIPT_DIR/packaging/$name/PKGBUILD")
    fi
    [ -n "$pkgrel" ] || pkgrel=1

    if [ -n "$pkgver" ] && compgen -G "$cache/${name}-${pkgver}-${pkgrel}-*.pkg.tar.*" >/dev/null; then
        echo "    → Using cached $name package (${pkgver}-${pkgrel})"
        cp "$cache/${name}-${pkgver}-${pkgrel}-"*.pkg.tar.* mnt/var/tmp/aur-pkgs/
    else
        run_chroot_pacman -S --needed base-devel git meson ninja intltool gettext

        build_aur_package "$name"
        cp mnt/var/tmp/aur/"$name"/*.pkg.tar.* "$cache"/
        cp mnt/var/tmp/aur/"$name"/*.pkg.tar.* mnt/var/tmp/aur-pkgs/

        # Drop the build toolchain again; runtime deps (glib2, libnl) stay.
        run_chroot_pacman -Rns --noconfirm base-devel >/dev/null 2>&1 || true
        run_chroot_pacman -Rns --noconfirm git meson ninja intltool >/dev/null 2>&1 || true
        rm -rf mnt/var/tmp/aur
    fi

    run_arch_chroot sh -c 'pacman -U --noconfirm /var/tmp/aur-pkgs/*.pkg.tar.*'
    rm -rf mnt/var/tmp/aur-pkgs

    # ksmbd-tools ships only a sample configuration; materialise it so that
    # enabling the service later does not fail on the missing file.
    if [ -f mnt/etc/ksmbd/ksmbd.conf.example ] && [ ! -e mnt/etc/ksmbd/ksmbd.conf ]; then
        install -m 0644 mnt/etc/ksmbd/ksmbd.conf.example mnt/etc/ksmbd/ksmbd.conf
    fi
}

configure_usb_mount() {
    echo "    → Installing generic USB automounter (any filesystem, any label)..."

    install -D -m 0755 "$TEMPLATES_DIR/usb-mount" mnt/usr/local/sbin/usb-mount
    install -D -m 0644 "$TEMPLATES_DIR/usb-mount.conf" mnt/etc/usb-mount.conf
    install -D -m 0644 "$TEMPLATES_DIR/usb-mount@.service" \
        mnt/etc/systemd/system/usb-mount@.service
    install -D -m 0644 "$TEMPLATES_DIR/90-usb-mount.rules" \
        mnt/etc/udev/rules.d/90-usb-mount.rules
    install -D -m 0644 "$TEMPLATES_DIR/ksmbd-usb-mount.conf" \
        mnt/etc/systemd/system/ksmbd.service.d/usb-mount.conf

    # Mounted files must belong to the appliance user, not to root.
    sed -i -E \
        "s/^OWNER_UID=.*/OWNER_UID=${APPLIANCE_UID}/; s/^OWNER_GID=.*/OWNER_GID=${APPLIANCE_GID}/" \
        mnt/etc/usb-mount.conf
}

configure_zsh() {
    echo "    → Installing zsh setup for $APPLIANCE_USER and root..."

    install -D -m 0644 "$TEMPLATES_DIR/zshrc" "mnt/home/$APPLIANCE_USER/.zshrc"
    install -D -m 0644 "$TEMPLATES_DIR/zshrc" mnt/root/.zshrc
    chown "$APPLIANCE_UID:$APPLIANCE_GID" "mnt/home/$APPLIANCE_USER/.zshrc"

    run_arch_chroot usermod -s /usr/bin/zsh "$APPLIANCE_USER"
    run_arch_chroot usermod -s /usr/bin/zsh root
}

configure_default_editor() {
    echo "    → Setting vim as the default editor..."

    install -d -m 0755 mnt/etc/profile.d
    cat > mnt/etc/profile.d/editor.sh <<'EOF'
export EDITOR=vim
export VISUAL=vim
EOF

    touch mnt/etc/environment
    local kv
    for kv in "EDITOR=vim" "VISUAL=vim"; do
        grep -qx "$kv" mnt/etc/environment || printf '%s\n' "$kv" >> mnt/etc/environment
    done

    # visudo / sudoedit use the sudo 'editor' Defaults rather than $EDITOR.
    if [ -f mnt/etc/sudoers ]; then
        grep -q '^Defaults editor=' mnt/etc/sudoers \
            || echo 'Defaults editor=/usr/bin/vim' >> mnt/etc/sudoers
        run_arch_chroot visudo -c >/dev/null
    fi
}

prune_packages() {
    local -a remove=(nano netctl dhcpcd net-tools cloud-utils)
    local -a installed=()
    local p

    for p in "${remove[@]}"; do
        if run_arch_chroot pacman -Q "$p" >/dev/null 2>&1; then
            installed+=("$p")
        fi
    done

    if [ "${#installed[@]}" -gt 0 ]; then
        echo "    → Removing unused packages: ${installed[*]}"
        run_chroot_pacman -Rns "${installed[@]}"
    fi

    run_chroot_pacman -Scc
}

strip_image() {
    echo "    → Clearing the pacman package cache..."

    # Do not remove files owned by packages here. Deleting docs, man pages,
    # locales, Image.gz or DTBs makes `pacman -Qkk` report thousands of
    # "altered file" warnings, which defeats integrity checking on the
    # appliance. The image keeps its man pages (man-db + index) and the
    # generated en_US/zh_CN locales; only the download cache, which is not
    # tracked by the package database, is cleared.
    rm -rf mnt/var/cache/pacman/pkg/*

    # Rebuild the man index after every package change (ksmbd-tools arrives
    # from the AUR after man-db), so `man foo` works offline on first boot.
    # mandb exits non-zero on warnings; verify_appliance_stack() checks that
    # the resulting index exists.
    if ! run_arch_chroot mandb -q; then
        echo "    Warning: mandb reported problems; the verify step checks the index" >&2
    fi
}

verify_appliance_stack() {
    echo "    → Verifying appliance stack..."

    local failures=0

    if [ -x mnt/usr/local/sbin/usb-mount ] &&
        [ -f mnt/etc/udev/rules.d/90-usb-mount.rules ] &&
        [ -f mnt/etc/systemd/system/usb-mount@.service ] &&
        [ -f mnt/etc/systemd/system/ksmbd.service.d/usb-mount.conf ]; then
        echo "       usb automount: OK (udev + systemd, no setuid helper)"
    else
        echo "       usb automount: FAIL (helper, udev rule, unit or ksmbd drop-in missing)" >&2
        failures=1
    fi

    if run_arch_chroot test -x /usr/bin/mkntfs; then
        echo "       ntfs tools: OK (ntfs-3g + ntfsprogs)"
    else
        echo "       ntfs tools: FAIL (mkntfs missing)" >&2
        failures=1
    fi

    if run_arch_chroot bash -n /usr/local/sbin/usb-mount; then
        echo "       usb automount helper: OK (syntax)"
    else
        echo "       usb automount helper: FAIL (syntax)" >&2
        failures=1
    fi

    if run_arch_chroot udevadm verify /etc/udev/rules.d/90-usb-mount.rules >/dev/null 2>&1; then
        echo "       usb automount udev rule: OK (syntax)"
    else
        echo "       usb automount udev rule: FAIL (syntax)" >&2
        failures=1
    fi

    if grep -q 'usb-mount@%k.service' mnt/etc/udev/rules.d/90-usb-mount.rules; then
        echo "       usb automount rule: OK (hotplug -> usb-mount@.service)"
    else
        echo "       usb automount rule: FAIL (missing SYSTEMD_WANTS/RUN)" >&2
        failures=1
    fi

    if [ ! -e mnt/usr/bin/udevil ] && [ ! -e mnt/usr/bin/devmon ]; then
        echo "       udevil: OK (not installed)"
    else
        echo "       udevil: FAIL (udevil/devmon still installed)" >&2
        failures=1
    fi

    if grep -q '^\[aur\]' mnt/etc/pacman.conf; then
        echo "       pacman [aur]: OK (qt6-base-headless available)"
    else
        echo "       pacman [aur]: FAIL (ALARM [aur] repo was removed)" >&2
        failures=1
    fi

    if [ -x mnt/usr/bin/zsh ] &&
        [ -f mnt/usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh ] &&
        [ -f mnt/usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh ] &&
        [ -n "$(ls -A mnt/usr/share/zsh/site-functions 2>/dev/null)" ] &&
        [ -f "mnt/home/$APPLIANCE_USER/.zshrc" ] && [ -f mnt/root/.zshrc ]; then
        echo "       zsh: OK (highlighting + autosuggestions + completions, alarm and root)"
    else
        echo "       zsh: FAIL (packages, plugins, completions or .zshrc missing)" >&2
        failures=1
    fi

    if grep -qE "^${APPLIANCE_USER}:.*:/usr/bin/zsh$" mnt/etc/passwd &&
        grep -qE '^root:.*:/usr/bin/zsh$' mnt/etc/passwd; then
        echo "       zsh login shells: OK (alarm, root)"
    else
        echo "       zsh login shells: FAIL (alarm/root still use another shell)" >&2
        failures=1
    fi

    if run_arch_chroot zsh -n /root/.zshrc; then
        echo "       zsh rc: OK (syntax)"
    else
        echo "       zsh rc: FAIL (syntax)" >&2
        failures=1
    fi

    # /usr/bin/ksmbd.mountd is an absolute symlink into /usr/lib/ksmbd-tools;
    # test it inside the chroot, not against the build host's root.
    if run_arch_chroot test -x /usr/bin/ksmbd.mountd; then
        echo "       ksmbd: OK (tools installed)"
    else
        echo "       ksmbd: FAIL (ksmbd.mountd missing)" >&2
        failures=1
    fi

    if [ -e mnt/etc/systemd/system/multi-user.target.wants/ksmbd.service ]; then
        echo "       ksmbd service: FAIL (enabled at boot; must be manual)" >&2
        failures=1
    else
        echo "       ksmbd service: OK (disabled, manual start)"
    fi

    if [ -f mnt/etc/ksmbd/ksmbd.conf ]; then
        echo "       ksmbd config: OK (ksmbd.conf present)"
    else
        echo "       ksmbd config: FAIL (ksmbd.conf missing)" >&2
        failures=1
    fi

    if [ -x mnt/usr/bin/man ] && [ -s mnt/var/cache/man/index.db ]; then
        echo "       man pages: OK (man-db + prebuilt index)"
    else
        echo "       man pages: FAIL (man-db or its index missing)" >&2
        failures=1
    fi

    if grep -qx 'SystemMaxUse=50M' \
        mnt/etc/systemd/journald.conf.d/10-nanopi-r2c-size.conf 2>/dev/null; then
        echo "       journald: OK (50M cap)"
    else
        echo "       journald: FAIL (size cap drop-in missing)" >&2
        failures=1
    fi

    if grep -qx 'z /var/log/journal 2755 root root' \
        mnt/etc/tmpfiles.d/zz-nanopi-r2c-journal.conf 2>/dev/null; then
        echo "       journal dir: OK (root:root, pacman -Qkk clean)"
    else
        echo "       journal dir: FAIL (tmpfiles ownership override missing)" >&2
        failures=1
    fi

    if [ ! -e mnt/etc/systemd/network/en.network ] &&
        [ ! -e mnt/etc/systemd/network/eth.network ]; then
        echo "       networkd base files: OK (generic en*/eth* removed)"
    else
        echo "       networkd base files: FAIL (rootfs en/eth files still present)" >&2
        failures=1
    fi

    if grep -qx 'Path=platform-ff540000.ethernet' \
        mnt/etc/systemd/network/10-wan.network 2>/dev/null; then
        echo "       wan match: OK (devicetree path)"
    else
        echo "       wan match: FAIL (10-wan.network does not match by DT path)" >&2
        failures=1
    fi

    if grep -q '^zh_TW\.UTF-8' mnt/etc/locale.gen 2>/dev/null; then
        echo "       locale: FAIL (zh_TW.UTF-8 still enabled)" >&2
        failures=1
    else
        echo "       locale: OK (en_US + zh_CN only)"
    fi

    if grep -qE "^wheel:.*[[:space:],:]${APPLIANCE_USER}(,|$)" mnt/etc/group; then
        echo "       wheel group: OK"
    else
        echo "       wheel group: FAIL ($APPLIANCE_USER missing)" >&2
        failures=1
    fi

    if [ -x mnt/usr/bin/vim ] && [ ! -e mnt/usr/bin/nano ] && grep -qx 'EDITOR=vim' mnt/etc/environment; then
        echo "       editor: OK (vim default, nano absent)"
    else
        echo "       editor: FAIL (vim missing, nano present, or EDITOR unset)" >&2
        failures=1
    fi

    if grep -qx 'MOUNT_ROOT=/run/media' mnt/etc/usb-mount.conf; then
        echo "       usb automount root: OK (/run/media, tmpfs — no stale mountpoints)"
    else
        echo "       usb automount root: FAIL (expected MOUNT_ROOT=/run/media)" >&2
        failures=1
    fi

    local sshd_ok=0
    if [ -f mnt/etc/ssh/sshd_config.d/10-nanopi-r2c.conf ] &&
        grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' mnt/etc/ssh/sshd_config; then
        case "$IMAGE_SSH_PASSWORD_AUTH" in
            yes)
                grep -qx 'PermitRootLogin yes' mnt/etc/ssh/sshd_config.d/10-nanopi-r2c.conf &&
                    grep -qx 'PasswordAuthentication yes' mnt/etc/ssh/sshd_config.d/10-nanopi-r2c.conf &&
                    sshd_ok=1
                ;;
            no)
                grep -qx 'PermitRootLogin prohibit-password' mnt/etc/ssh/sshd_config.d/10-nanopi-r2c.conf &&
                    grep -qx 'PasswordAuthentication no' mnt/etc/ssh/sshd_config.d/10-nanopi-r2c.conf &&
                    sshd_ok=1
                ;;
        esac
    fi
    if [ "$sshd_ok" -eq 1 ]; then
        echo "       sshd: OK (drop-in included; password auth: $IMAGE_SSH_PASSWORD_AUTH)"
    else
        echo "       sshd: FAIL (drop-in, Include line, or auth policy mismatch)" >&2
        failures=1
    fi

    if [ -f mnt/etc/nanopi-r2c-image-release ] &&
        grep -q '^kernel_variant=' mnt/etc/nanopi-r2c-image-release &&
        grep -qx "ssh_password_auth=${IMAGE_SSH_PASSWORD_AUTH}" mnt/etc/nanopi-r2c-image-release &&
        grep -q '^NanoPi R2C' mnt/etc/motd &&
        grep -q 'image ' mnt/etc/motd &&
        ! grep -q 'Default accounts' mnt/etc/motd; then
        echo "       image identity: OK (release stamp + compact /etc/motd)"
    else
        echo "       image identity: FAIL (release stamp, password-auth field or compact motd missing)" >&2
        failures=1
    fi

    if [ -f mnt/etc/profile.d/99-nanopi-r2c-login.sh ] &&
        [ "$(stat -c '%a' mnt/etc/nanopi-r2c/default-password-hashes 2>/dev/null)" = "600" ] &&
        grep -q '^root ' mnt/etc/nanopi-r2c/default-password-hashes &&
        grep -q "^${APPLIANCE_USER} " mnt/etc/nanopi-r2c/default-password-hashes &&
        ! grep -q '/etc/shadow' mnt/etc/profile.d/99-nanopi-r2c-login.sh &&
        run_arch_chroot sh -n /etc/profile.d/99-nanopi-r2c-login.sh &&
        run_arch_chroot bash -n /etc/profile.d/99-nanopi-r2c-login.sh &&
        run_arch_chroot zsh -n /etc/profile.d/99-nanopi-r2c-login.sh; then
        echo "       login summary: OK (profile.d, sh/bash/zsh syntax, root-only hashes)"
    else
        echo "       login summary: FAIL (script, hash state, syntax or permission problem)" >&2
        failures=1
    fi

    if [ -x mnt/usr/libexec/nanopi-r2c/check-default-passwords ] &&
        run_arch_chroot sh -n /usr/libexec/nanopi-r2c/check-default-passwords &&
        [ -f mnt/etc/systemd/system/nanopi-r2c-password-check.service ] &&
        [ -f mnt/etc/systemd/system/nanopi-r2c-password-check.path ] &&
        grep -qx 'PathChanged=/etc/shadow' mnt/etc/systemd/system/nanopi-r2c-password-check.path &&
        [ -L mnt/etc/systemd/system/multi-user.target.wants/nanopi-r2c-password-check.service ] &&
        [ -L mnt/etc/systemd/system/multi-user.target.wants/nanopi-r2c-password-check.path ]; then
        echo "       default-password check: OK (helper + service + path unit)"
    else
        echo "       default-password check: FAIL (helper, unit, path watch or enablement missing)" >&2
        failures=1
    fi

    if [ -x mnt/usr/bin/nft ]; then
        echo "       nft: OK (available; this image ships no router/firewall rules)"
    else
        echo "       nft: FAIL (nft missing)" >&2
        failures=1
    fi

    [ "$failures" -eq 0 ] || {
        echo "Error: appliance stack verification failed" >&2
        exit 1
    }
}
