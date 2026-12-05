#!/bin/sh
set -eu

SUITE=trixie
MIRROR=http://deb.debian.org/debian

if [ "${1:-}" = "--ssh-key" ] && [ -n "${2:-}" ]; then
    SSH_KEY=$2
else
    echo "Usage: $0 --ssh-key <public-key>" >&2
    exit 1
fi

[ -d /sys/firmware/efi/efivars ] && USE_UEFI=1 || USE_UEFI=0

printf "Filesystem: 1) Btrfs  2) ext4 [1/2]: "
read -r FS_MODE
if [ "$FS_MODE" = "2" ]; then
    FSTYPE=ext4
    MOUNT_OPTS=noatime,errors=remount-ro
    FSCK_PASS=1
    HOST_FS_PKGS=e2fsprogs
    TARGET_FS_PKGS=e2fsprogs
else
    FSTYPE=btrfs
    MOUNT_OPTS=compress=zstd,noatime,space_cache=v2,discard=async
    FSCK_PASS=0
    HOST_FS_PKGS=btrfs-progs
    TARGET_FS_PKGS=btrfs-progs
fi

printf "Network: 1) DHCP  2) Static [1/2]: "
read -r NET_MODE
[ "$NET_MODE" = "2" ] && USE_STATIC=1 || USE_STATIC=0

printf "DNS: 1) Quad9  2) Google [1/2]: "
read -r DNS_MODE
if [ "$DNS_MODE" = "2" ]; then
    DNS4=8.8.8.8
    DNS6=2001:4860:4860::8888
else
    DNS4=9.9.9.9
    DNS6=2620:fe::fe
fi

printf "Swap: 1) zram  2) zswap (+95 MB) [1/2]: "
read -r SWAP_MODE
if [ "$SWAP_MODE" = "2" ]; then
    # The cloud kernel is built without zswap, so use the standard one.
    SWAP=zswap
    KERNEL_PKG=linux-image-amd64
    SWAP_PKGS=
    printf "Swap file size in MB [1024]: "
    read -r SWAP_MB
    case "${SWAP_MB:=1024}" in
        *[!0-9]*) echo "Invalid size: $SWAP_MB" >&2; exit 1 ;;
    esac
    # Strip leading zeros, or shell arithmetic reads e.g. 08 as octal and fails.
    SWAP_MB=${SWAP_MB#"${SWAP_MB%%[!0]*}"}
    [ -n "$SWAP_MB" ] || { echo "Invalid size: 0" >&2; exit 1; }
    SWAPFILE_SIZE="${SWAP_MB}M"
else
    SWAP=zram
    KERNEL_PKG=linux-image-cloud-amd64
    SWAP_PKGS=zram-tools
fi

# A zone name is a path under /usr/share/zoneinfo; never let it climb out.
valid_tz() {
    case "$1" in ""|/*|*..*|*[!A-Za-z0-9/_+-]*) return 1 ;; esac
}
# Guess from the public IP; a failed or odd answer falls back to UTC.
TZ_GUESS=$(curl -fsS --max-time 5 https://ipinfo.io/timezone 2>/dev/null || true)
valid_tz "$TZ_GUESS" || TZ_GUESS=UTC
printf "Timezone [%s]: " "$TZ_GUESS"
read -r TZ_NAME
TZ_NAME=${TZ_NAME:-$TZ_GUESS}
valid_tz "$TZ_NAME" || { echo "Invalid timezone: $TZ_NAME" >&2; exit 1; }

# A live system such as Finnix can fail to configure a package this script
# never uses (e.g. uuid-runtime). Carry on only if every tool it needs is there.
apt_install() {
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" && return 0
    [ "$FSTYPE" = btrfs ] && _mkfs=mkfs.btrfs || _mkfs=mkfs.ext4
    for _c in debootstrap parted wipefs blkid mkfs.fat zstd "$_mkfs"; do
        command -v "$_c" >/dev/null 2>&1 || {
            echo "apt-get failed and $_c is missing. Nothing was changed." >&2
            exit 1
        }
    done
    echo "Warning: apt-get reported errors, but every tool needed is installed; continuing." >&2
}

prepare_host() {
    [ "$FSTYPE" = btrfs ] && modprobe btrfs 2>/dev/null || true
    . /etc/os-release 2>/dev/null || true
    # Debian derivatives (e.g. Finnix, Linode's rescue system) are known by ID_LIKE.
    HOST_OS=${ID:-}
    case "$HOST_OS" in
        alpine|debian|ubuntu) ;;
        *) case " ${ID_LIKE:-} " in *" debian "*|*" ubuntu "*) HOST_OS=debian ;; esac ;;
    esac
    case "$HOST_OS" in
        alpine)
            apk add --no-cache util-linux debootstrap $HOST_FS_PKGS parted \
                e2fsprogs-extra zstd dosfstools ;;
        debian|ubuntu)
            apt-get update -q
            apt_install util-linux debootstrap $HOST_FS_PKGS parted e2fsprogs zstd dosfstools ;;
        *)
            echo "Unsupported host OS: ${ID:-unknown}" >&2; exit 1 ;;
    esac
    umount -R /mnt 2>/dev/null || true
}

detect_disk() {
    DISK=
    for d in vda sda; do
        if [ -b "/dev/$d" ]; then DISK="/dev/$d"; break; fi
    done
    [ -n "$DISK" ] || { echo "No disk found" >&2; exit 1; }
    if [ "$USE_UEFI" = 1 ]; then
        PART_EFI="${DISK}1"
        PART_ROOT="${DISK}2"
    else
        PART_ROOT="${DISK}1"
    fi
}

# Stop before the disk is wiped if the swap file can't fit next to the system.
check_swap_fits() {
    _sectors=$(cat "/sys/class/block/${DISK##*/}/size" 2>/dev/null || echo 0)
    _disk_mb=$((_sectors / 2048))
    if [ "$_disk_mb" -gt 0 ] && [ $((SWAP_MB + 1024)) -gt "$_disk_mb" ]; then
        echo "Swap file of ${SWAP_MB} MB doesn't fit on $DISK (${_disk_mb} MB; the system needs ~1024 MB)." >&2
        echo "Nothing was changed. Rerun with a smaller size." >&2
        exit 1
    fi
}

detect_network() {
    ETH=$(ip -o link show | awk 'NR==2{gsub(/:$/,"",$2); print $2}')
    IPV4=$(ip -4 -o addr show dev "$ETH" | awk 'NR==1{print $4}')
    GW4=$(ip -4 route show default | awk '{print $3}')
    # Prefer a permanent IPv6; a "dynamic" one came from SLAAC/DHCPv6 in the rescue system.
    IPV6=$(ip -6 -o addr show dev "$ETH" scope global | awk '!/ dynamic /{print $4; exit}')
    [ -n "$IPV6" ] || IPV6=$(ip -6 -o addr show dev "$ETH" scope global | awk '{print $4; exit}')
    GW6=$(ip -6 route show default | awk '$2 == "via" {print $3; exit}')
}

settle() { udevadm settle 2>/dev/null || partprobe "$DISK" 2>/dev/null || true; }

make_root_fs() {
    if [ "$FSTYPE" = btrfs ]; then
        mkfs.btrfs -f -L root -M "$PART_ROOT"
        btrfs device scan --forget 2>/dev/null || true
        btrfs device scan 2>/dev/null || true
    else
        mkfs.ext4 -F -m 0 -i 8192 -L root "$PART_ROOT"
    fi
    settle
}

partition_and_mount() {
    wipefs -a "$DISK" 2>/dev/null || true
    [ "$FSTYPE" = btrfs ] && btrfs device scan --forget 2>/dev/null || true
    dd if=/dev/zero of="$DISK" bs=1M count=300 conv=fsync 2>/dev/null || true

    if [ "$USE_UEFI" = 1 ]; then
        parted -s "$DISK" mklabel gpt \
            mkpart ESP fat16 1MiB 9MiB set 1 esp on \
            mkpart primary "$FSTYPE" 9MiB 100%
        settle
        mkfs.fat -n ESP "$PART_EFI"
        make_root_fs
        mount -o "$MOUNT_OPTS" "$PART_ROOT" /mnt
        mkdir -p /mnt/boot/efi
        mount "$PART_EFI" /mnt/boot/efi
    else
        parted -s "$DISK" mklabel msdos mkpart primary "$FSTYPE" 1MiB 100% set 1 boot on
        settle
        make_root_fs
        mount -o "$MOUNT_OPTS" "$PART_ROOT" /mnt
    fi
}

bootstrap_debian() {
    debootstrap --arch=amd64 --variant=minbase \
        --include=systemd,systemd-sysv,ca-certificates,curl,dbus,zstd \
        "$SUITE" /mnt "$MIRROR"
    for d in /dev /dev/pts /proc /sys /run; do mkdir -p "/mnt$d"; mount -B "$d" "/mnt$d"; done
    [ "$USE_UEFI" = 1 ] && mount --bind /sys/firmware/efi/efivars \
        /mnt/sys/firmware/efi/efivars || true
}

configure_apt() {
    mkdir -p /mnt/etc/dpkg/dpkg.cfg.d/ /mnt/etc/apt/apt.conf.d/
    cat > /mnt/etc/dpkg/dpkg.cfg.d/01_nodoc << 'EOF'
path-exclude=/usr/share/doc/*
path-exclude=/usr/share/man/*
path-exclude=/usr/share/locale/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/groff/*
path-exclude=/usr/share/lintian/*
path-include=/usr/share/locale/locale.alias
EOF
    cat > /mnt/etc/apt/apt.conf.d/99minimal << 'EOF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::GzipIndexes "true";
Acquire::CompressionTypes::Order:: "gz";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
Acquire::Languages "none";
EOF
    echo "deb $MIRROR $SUITE main" > /mnt/etc/apt/sources.list
}

install_packages() {
    echo 'debconf debconf/frontend select Noninteractive' | chroot /mnt debconf-set-selections
    if [ "$USE_UEFI" = 1 ]; then
        GRUB_PKGS="grub-efi-amd64-signed shim-signed efibootmgr"
    else
        GRUB_PKGS="grub-pc"
        echo "grub-pc grub-pc/install_devices string $DISK" | chroot /mnt debconf-set-selections
        echo 'grub-pc grub-pc/install_devices_empty boolean true' | chroot /mnt debconf-set-selections
    fi
    DEBIAN_FRONTEND=noninteractive chroot /mnt apt-get update -q
    DEBIAN_FRONTEND=noninteractive chroot /mnt apt-get install -y \
        iproute2 ca-certificates $TARGET_FS_PKGS nano curl nftables sudo \
        $KERNEL_PKG openssh-server cron $SWAP_PKGS iputils-ping \
        fuse3 zip unzip rsync 7zip systemd-timesyncd $GRUB_PKGS
}

# UUID is unique; -p skips a stale cache, LABEL covers busybox blkid.
fs_spec() {
    _dev=$1
    _label=$2
    _uuid=$(blkid -p -s UUID -o value "$_dev" 2>/dev/null || true)
    [ -n "$_uuid" ] || _uuid=$(blkid -s UUID -o value "$_dev" 2>/dev/null || true)
    if [ -n "$_uuid" ]; then
        printf "UUID=%s" "$_uuid"
    else
        echo "Note: no UUID for $_dev, using LABEL=$_label in fstab" >&2
        printf "LABEL=%s" "$_label"
    fi
}

configure_system() {
    ROOT_SPEC=$(fs_spec "$PART_ROOT" root)
    if [ "$USE_UEFI" = 1 ]; then
        EFI_SPEC=$(fs_spec "$PART_EFI" ESP)
        printf "%s\t/\t\t%s\t%s\t0 %s\n%s\t/boot/efi\tvfat\tdefaults,noatime\t0 2\n" \
            "$ROOT_SPEC" "$FSTYPE" "$MOUNT_OPTS" "$FSCK_PASS" "$EFI_SPEC" > /mnt/etc/fstab
    else
        printf "%s\t/\t%s\t%s\t0 %s\n" \
            "$ROOT_SPEC" "$FSTYPE" "$MOUNT_OPTS" "$FSCK_PASS" > /mnt/etc/fstab
    fi

    printf "nameserver %s\nnameserver %s\n" "$DNS4" "$DNS6" > /mnt/etc/resolv.conf
    echo "localhost" > /mnt/etc/hostname
    printf "127.0.0.1\tlocalhost\n::1\t\tlocalhost ip6-localhost ip6-loopback\n" > /mnt/etc/hosts
    # C.UTF-8 ships in libc-bin. LC_ALL overrides LANG/LC_* that SSH clients
    # forward (e.g. macOS LC_CTYPE=UTF-8), which would otherwise fall back to C.
    printf "LANG=C.UTF-8\nLC_ALL=C.UTF-8\n" | tee /mnt/etc/default/locale > /mnt/etc/environment

    mkdir -p /mnt/etc/sysctl.d/ /mnt/etc/systemd/journald.conf.d/
    cat >> /mnt/etc/sysctl.d/99-sysctl.conf << 'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
vm.swappiness=180
vm.watermark_boost_factor=0
vm.page-cluster=0
vm.extfrag_threshold=0
EOF
    printf "[Journal]\nSystemMaxUse=1M\nRuntimeMaxUse=1M\n" \
        > /mnt/etc/systemd/journald.conf.d/size.conf

    [ "$FSTYPE" = ext4 ] && chroot /mnt systemctl enable fstrim.timer || true
}

configure_ssh() {
    mkdir -p /mnt/root/.ssh/
    echo "$SSH_KEY" > /mnt/root/.ssh/authorized_keys
    chmod 700 /mnt/root/.ssh && chmod 600 /mnt/root/.ssh/authorized_keys
    mkdir -p /mnt/etc/ssh/sshd_config.d/
    cat > /mnt/etc/ssh/sshd_config.d/99-local.conf << 'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
EOF
    mkdir -p /mnt/etc/ssh/ssh_config.d/
    cat > /mnt/etc/ssh/ssh_config.d/99-local.conf << 'EOF'
Host *
    User root
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
    LogLevel ERROR
EOF
}

configure_network() {
    mkdir -p /mnt/etc/systemd/network
    if [ "$USE_STATIC" = 1 ]; then
        {
            printf "[Match]\nName=en*\n\n[Network]\n"
            [ -n "${IPV4:-}" ] && [ -n "${GW4:-}" ] && \
                printf "Address=%s\nGateway=%s\n" "$IPV4" "$GW4" || true
            [ -n "${IPV6:-}" ] && [ -n "${GW6:-}" ] && \
                printf "IPv6AcceptRA=no\nAddress=%s\n\n[Route]\nDestination=%s/128\nScope=link\n\n[Route]\nGateway=%s\nGatewayOnLink=yes\n" \
                    "$IPV6" "$GW6" "$GW6" || true
        } > /mnt/etc/systemd/network/20-wired.network
    else
        printf "[Match]\nName=en*\n\n[Network]\nDHCP=yes\nIPv6AcceptRA=yes\n" \
            > /mnt/etc/systemd/network/20-wired.network
    fi
    chroot /mnt systemctl enable systemd-networkd
}

configure_time() {
    # Legacy names (e.g. Asia/Calcutta) live in tzdata-legacy, which isn't installed.
    if [ -f "/mnt/usr/share/zoneinfo/$TZ_NAME" ]; then
        ln -sfn "/usr/share/zoneinfo/$TZ_NAME" /mnt/etc/localtime
    else
        echo "Unknown timezone $TZ_NAME, keeping UTC" >&2
    fi
    chroot /mnt systemctl enable systemd-timesyncd
}

cpu_count() {
    [ -r "$1" ] || { echo 0; return; }
    awk -F, '{ for (i = 1; i <= NF; i++) { n = split($i, r, "-"); c += (n == 2) ? r[2] - r[1] + 1 : 1 } } END { print c + 0 }' "$1"
}

limit_possible_cpus() {
    PRESENT=$(cpu_count /sys/devices/system/cpu/present)
    POSSIBLE=$(cpu_count /sys/devices/system/cpu/possible)
    if [ "$PRESENT" -ge 1 ] && [ "$POSSIBLE" -gt "$PRESENT" ]; then
        mkdir -p /mnt/etc/default/grub.d
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT nr_cpus=%s"\n' "$PRESENT" \
            > /mnt/etc/default/grub.d/90-nr-cpus.cfg
        echo "nr_cpus=$PRESENT: $POSSIBLE possible CPUs, $PRESENT present"
    fi
}

configure_bootloader() {
    limit_possible_cpus
    cat > /mnt/etc/default/grub << 'EOF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR="Debian"
GRUB_CMDLINE_LINUX_DEFAULT=""
GRUB_CMDLINE_LINUX="console=tty0 console=ttyS0,115200"
GRUB_TERMINAL="serial console"
GRUB_SERIAL_COMMAND="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"
EOF
    if [ "$USE_UEFI" = 1 ]; then
        chroot /mnt grub-install --target=x86_64-efi --efi-directory=/boot/efi \
            --bootloader-id=debian --recheck --no-floppy --removable
    else
        chroot /mnt grub-install "$DISK"
    fi
    chroot /mnt update-grub
    chroot /mnt update-initramfs -u -k all
}

configure_zram() {
    sed -i 's/^ALGO=lz4/ALGO=zstd/; s/^PERCENT=50/PERCENT=200/' /mnt/etc/default/zramswap
}

# zswap compresses pages in RAM and needs a real swap device behind it.
# Every page it holds reserves a slot there, so the file size caps how much it can hold.
configure_zswap() {
    # Backstop: the disk is already set up here, so skip the swap file rather than
    # fail and leave a system that won't boot.
    _free_mb=$(df -Pm /mnt | awk 'NR==2{print $4}')
    if [ $((SWAP_MB + 256)) -gt "${_free_mb:-0}" ]; then
        echo "Warning: only ${_free_mb} MB free, skipping the ${SWAP_MB} MB swap file and zswap." >&2
        return 0
    fi
    if [ "$FSTYPE" = btrfs ]; then
        chroot /mnt btrfs filesystem mkswapfile --size "$SWAPFILE_SIZE" /swapfile
    else
        fallocate -l "$SWAPFILE_SIZE" /mnt/swapfile
        chmod 600 /mnt/swapfile
        chroot /mnt mkswap /swapfile
    fi
    printf "/swapfile\tnone\tswap\tsw,pri=10\t0 0\n" >> /mnt/etc/fstab

    mkdir -p /mnt/etc/default/grub.d /mnt/etc/tmpfiles.d
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT zswap.enabled=1 zswap.zpool=zsmalloc zswap.max_pool_percent=25 zswap.shrinker_enabled=0"\n' \
        > /mnt/etc/default/grub.d/95-zswap.cfg
    # zstd is a module, so it isn't ready when zswap starts at boot; switch to it once it is.
    printf "w /sys/module/zswap/parameters/compressor - - - - zstd\n" \
        > /mnt/etc/tmpfiles.d/zswap-compressor.conf
}

configure_swap() {
    if [ "$SWAP" = zswap ]; then configure_zswap; else configure_zram; fi
}

cleanup() {
    chroot /mnt passwd -l root
    DEBIAN_FRONTEND=noninteractive chroot /mnt apt-get clean
    for d in locale doc man info; do rm -rf "/mnt/usr/share/$d"/*; done
    rm -rf /mnt/var/lib/apt/lists/*
    [ "$USE_UEFI" = 1 ] && umount /mnt/sys/firmware/efi/efivars 2>/dev/null || true
    umount -R /mnt 2>/dev/null || true
    sync
}

prepare_host
detect_disk
[ "$SWAP" = zswap ] && check_swap_fits || true
[ "$USE_STATIC" = 1 ] && detect_network || true
partition_and_mount
bootstrap_debian
configure_apt
install_packages
configure_system
configure_ssh
configure_network
configure_time
configure_swap
configure_bootloader
cleanup
reboot
