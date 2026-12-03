# SPDX-License-Identifier: GPL-2.0-or-later
# Optional linux-nanopi-r2c-minimal image variant (self-hosted kernel repo).

# Public pacman repo served by GitHub Pages from nanopi-r2c-kernel-arch.
R2C_KERNEL_REPO_URL="${R2C_KERNEL_REPO_URL:-https://yimgruui.github.io/nanopi-r2c-kernel-arch/aarch64}"
R2C_KERNEL_KEY_URL="${R2C_KERNEL_KEY_URL:-${R2C_KERNEL_REPO_URL}/nanopi-r2c-kernel-arch.pub}"
R2C_KERNEL_KEY_FPR="${R2C_KERNEL_KEY_FPR:-}"
R2C_KERNEL_PKGVER="${R2C_KERNEL_PKGVER:-}"
# GitHub repository that publishes the matching source tarball. Override for
# forks; keep it in sync with the pacman repo above.
R2C_KERNEL_REPO_WEB="${R2C_KERNEL_REPO_WEB:-https://github.com/yimgruui/nanopi-r2c-kernel-arch}"

trust_r2c_kernel_key() {
    local key
    local expected="${R2C_KERNEL_KEY_FPR//[[:space:]]/}"
    local actual

    if [ -z "$expected" ]; then
        echo "Error: R2C_KERNEL_KEY_FPR is not set." >&2
        echo "Get it from your kernel repo release asset:" >&2
        echo "  gpg --show-keys --with-colons nanopi-r2c-kernel-arch.pub | awk -F: '/^fpr:/ {print \$10; exit}'" >&2
        exit 1
    fi

    # mktemp: a fixed /tmp path is a symlink target for other local users when
    # this build runs as root on a shared host.
    key=$(mktemp --suffix=.pub) || {
        echo "Error: cannot create a temporary key file" >&2
        exit 1
    }
    if ! wget -q -O "$key" "$R2C_KERNEL_KEY_URL"; then
        rm -f "$key"
        echo "Error: could not download $R2C_KERNEL_KEY_URL" >&2
        exit 1
    fi
    actual=$(gpg --show-keys --with-colons "$key" 2>/dev/null | awk -F: '/^fpr:/ {print $10; exit}')
    if [ "$actual" != "$expected" ]; then
        rm -f "$key"
        echo "Error: R2C kernel key fingerprint mismatch (expected $expected, got ${actual:-none})" >&2
        exit 1
    fi

    if ! install -D -m 0644 "$key" mnt/usr/share/nanopi-r2c-kernel-arch/key.pub; then
        rm -f "$key"
        echo "Error: cannot install the kernel repo key" >&2
        exit 1
    fi
    rm -f "$key"
    run_arch_chroot pacman-key --add /usr/share/nanopi-r2c-kernel-arch/key.pub
    run_arch_chroot pacman-key --lsign-key "$expected"
}

add_r2c_kernel_repo() {
    if grep -q '^\[nanopi-r2c-kernel-arch\]' mnt/etc/pacman.conf; then
        return 0
    fi

    cat >> mnt/etc/pacman.conf <<EOF

[nanopi-r2c-kernel-arch]
SigLevel = Required
Server = ${R2C_KERNEL_REPO_URL}
EOF
}

is_stock_kernel_installed() {
    [ -n "$(find mnt/var/lib/pacman/local -mindepth 1 -maxdepth 1 -type d \
        -name 'linux-aarch64-[0-9]*' -print -quit)" ]
}

remove_stock_kernel_artifacts() {
    rm -f mnt/var/cache/pacman/pkg/linux-aarch64-*
    find mnt/usr/lib/modules -mindepth 1 -maxdepth 1 -type d \
        -name '*-aarch64-ARCH' -exec rm -rf {} +
}

remove_stock_kernel() {
    if ! is_stock_kernel_installed; then
        remove_stock_kernel_artifacts
        return 0
    fi

    echo "    → Removing stock linux-aarch64..."
    disable_chroot_pacman_hooks

    if ! run_chroot_pacman_no_hooks -Rdd linux-aarch64; then
        enable_chroot_pacman_hooks
        return 1
    fi

    enable_chroot_pacman_hooks
    remove_stock_kernel_artifacts
}

verify_minimal_kernel() {
    local kver unexpected

    if is_stock_kernel_installed; then
        echo "Error: linux-aarch64 is still installed after minimal kernel install" >&2
        return 1
    fi

    run_arch_chroot pacman -Q linux-nanopi-r2c-minimal >/dev/null
    kver=$(get_chroot_latest_kver)

    case "$kver" in
        *-nanopi-r2c-minimal) ;;
        *)
            echo "Error: expected minimal kernel modules, got: ${kver:-none}" >&2
            return 1
            ;;
    esac

    unexpected=$(find mnt/usr/lib/modules -mindepth 1 -maxdepth 1 -type d \
        ! -name '*-nanopi-r2c-minimal' -printf '%f\n' 2>/dev/null)

    if [ -n "$unexpected" ]; then
        echo "Error: unexpected kernel module directory after minimal install: $unexpected" >&2
        return 1
    fi

    # The image's generic automounter promises more than ext4/VFAT/exFAT;
    # refuse to build a minimal image with a kernel that lacks these modules.
    local fs missing=()
    for fs in ntfs3 btrfs xfs f2fs; do
        if ! find mnt/usr/lib/modules -path "*/kernel/fs/$fs/*.ko*" -print -quit | grep -q .; then
            missing+=("$fs")
        fi
    done
    for fs in nls_cp936 nls_cp950; do
        if ! find mnt/usr/lib/modules -path "*/kernel/fs/nls/$fs.ko*" -print -quit | grep -q .; then
            missing+=("$fs")
        fi
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        echo "Error: minimal kernel is missing USB-media filesystem modules: ${missing[*]}" >&2
        echo "       Update linux-nanopi-r2c-minimal or pin R2C_KERNEL_PKGVER." >&2
        return 1
    fi
}

write_minimal_kernel_source_info() {
    local package version tag source_archive repo source_url

    package="$(run_arch_chroot pacman -Q linux-nanopi-r2c-minimal)"
    version="${package#linux-nanopi-r2c-minimal }"
    tag="linux-nanopi-r2c-minimal-${version}"
    # makepkg --allsource produces <tag>.src.tar.gz (build-kernel.yml uploads
    # *.src.tar.gz); the old "-source.tar.zst" suffix never existed.
    source_archive="${tag}.src.tar.gz"
    repo="${R2C_KERNEL_REPO_WEB}"
    source_url="${repo}/releases/download/${tag}/${source_archive}"

    if command -v curl >/dev/null 2>&1 &&
        ! curl -fsIL --max-time 30 "$source_url" >/dev/null 2>&1; then
        echo "    Warning: kernel source asset is not reachable: $source_url" >&2
        echo "             (the release may still be uploading; check the URL)" >&2
    fi

    cat > "$OUTPUT_DIR/SOURCE_INFO_R2C_KERNEL.txt" <<EOF
NanoPi R2C minimal kernel source — nanopi-r2c-arch images
=========================================================

The minimal-kernel SD card image contains ${package}.

The package is distributed by the nanopi-r2c-kernel-arch pacman repository:

  ${R2C_KERNEL_REPO_URL}

Corresponding source is published with the matching kernel package release:

  ${repo}/releases/tag/${tag}
  ${source_url}

That release also includes the merged kernel config (config.merged), the
repository public key and SHA256SUMS signed by the package key.
EOF
}

install_minimal_kernel() {
    local -a pkg=(linux-nanopi-r2c-minimal)
    [ -z "$R2C_KERNEL_PKGVER" ] || pkg=(linux-nanopi-r2c-minimal="$R2C_KERNEL_PKGVER")

    echo "    → Installing linux-nanopi-r2c-minimal from nanopi-r2c-kernel-arch..."
    set_chroot_resolver
    trust_r2c_kernel_key
    add_r2c_kernel_repo

    run_chroot_pacman -Sy
    remove_stock_kernel
    run_chroot_pacman_no_hooks -S "${pkg[@]}"

    verify_minimal_kernel
    write_minimal_kernel_source_info
}

configure_kernel_variant() {
    case "$KERNEL_VARIANT" in
        stock)
            echo "    → Kernel variant: stock linux-aarch64"
            verify_stock_kernel_r2c
            ;;
        minimal)
            install_minimal_kernel
            ;;
    esac
}
