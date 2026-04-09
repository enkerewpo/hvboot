#!/bin/bash
# ┌──────────────────────────────────────────────────────────────────┐
# │  ssd_deploy_helper.sh — build deploy/ package from build output │
# │  Run after: ./make_world && ./make_loongarch64                  │
# └──────────────────────────────────────────────────────────────────┘

set -eo pipefail

RST='\033[0m'; BOLD='\033[1m'; DIM='\033[2m'
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'

die()  { echo -e "  ${RED}✗${RST} $*"; exit 1; }
ok()   { echo -e "  ${GREEN}✓${RST} $*"; }
info() { echo -e "  ${DIM}$*${RST}"; }
warn() { echo -e "  ${YELLOW}!${RST} $*"; }

term_width() { echo "${COLUMNS:-$(tput cols 2>/dev/null || echo 72)}"; }
ruler() { local w=$(term_width); printf '─%.0s' $(seq 1 $((w > 72 ? 72 : w))); }

# ── Spinner for heavy commands ───────────────────────────────────────
spin_chars='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'

run_step() {
    local desc="$1"; shift
    local step_start=$(date +%s)
    local logfile=$(mktemp)
    local pidfile=$(mktemp)

    # Spinner in background — watches logfile for progress
    (
        local idx=0
        while [ -f "$pidfile" ]; do
            local now=$(date +%s)
            local elapsed=$((now - step_start))
            local c="${spin_chars:$((idx % ${#spin_chars})):1}"
            idx=$((idx + 1))
            local tail=$(tail -1 "$logfile" 2>/dev/null | tr -d '\r' | tr -s '[:space:]' ' ')
            local w=$(term_width)
            local avail=$((w - 30))
            if [ -n "$tail" ] && [ "$avail" -gt 10 ]; then
                [ "${#tail}" -gt "$avail" ] && tail="${tail:0:$((avail-1))}…"
                printf "\r\033[K  ${CYAN}%s${RST} %ds %s ${DIM}%s${RST}" "$c" "$elapsed" "$desc" "$tail"
            else
                printf "\r\033[K  ${CYAN}%s${RST} %ds %s" "$c" "$elapsed" "$desc"
            fi
            sleep 0.08
        done
    ) &
    local spin_pid=$!

    # Run in subshell so set -e failures don't kill the main script
    local rc=0
    ( "$@" ) >> "$logfile" 2>&1 || rc=$?

    # Stop spinner
    rm -f "$pidfile"
    kill $spin_pid 2>/dev/null; wait $spin_pid 2>/dev/null

    local elapsed=$(( $(date +%s) - step_start ))
    if [ "$rc" -eq 0 ]; then
        printf "\r\033[K  ${GREEN}✓${RST} %ds %s\n" "$elapsed" "$desc"
    else
        printf "\r\033[K  ${RED}✗${RST} %ds %s\n" "$elapsed" "$desc"
        echo ""
        echo -e "  ${RED}${BOLD}error output:${RST}"
        tail -10 "$logfile" 2>/dev/null | while IFS= read -r l; do
            echo -e "  ${DIM}│${RST} $l"
        done
        echo ""
    fi
    rm -f "$logfile"
    return $rc
}

# ── Sudo upfront ─────────────────────────────────────────────────────
if ! sudo -n true 2>/dev/null; then
    echo -e "${YELLOW}⚡${RST} sudo required for deploy packaging"
    sudo -v || die "sudo auth failed"
fi

# ── Config ───────────────────────────────────────────────────────────
DEPLOY_OVERLAY_ROOT=DEPLOY_OVERLAY
TOOL_DIR=tool

[ -f ".config" ] || die ".config not found"

HVISOR_UEFI_IMAGE=./BOOTLOONGARCH64.EFI
HVISOR_SRC_DIR=$(grep "^CONFIG_HVISOR_SRC_DIR=" .config | cut -d'"' -f2)
HVISOR_LINUX_SRC=$(grep "^CONFIG_HVISOR_LA64_LINUX_DIR=" .config | cut -d'"' -f2)
BUILDROOT_DIR=$(grep "^CONFIG_BUILDROOT_DIR=" .config | cut -d'"' -f2)
HVISOR_TOOL_DIR=$(grep "^CONFIG_HVISOR_TOOL_DIR=" .config | cut -d'"' -f2)
OVERLAY_DIR="$BUILDROOT_DIR/rootfs_ramdisk_overlay"

[ -d "$HVISOR_LINUX_SRC" ] || die "HVISOR_LINUX_SRC not found: $HVISOR_LINUX_SRC"
[ -d "$BUILDROOT_DIR" ]    || die "BUILDROOT_DIR not found: $BUILDROOT_DIR"
[ -f "$HVISOR_UEFI_IMAGE" ] || die "HVISOR_UEFI_IMAGE not found: $HVISOR_UEFI_IMAGE"

rootfs_cpio_gz="$BUILDROOT_DIR/output/images/rootfs.cpio.gz"
[ -f "$rootfs_cpio_gz" ] || die "rootfs.cpio.gz not found at $rootfs_cpio_gz"

CHOSEN_ROOT=$(cat "$HVISOR_LINUX_SRC/chosen_root" 2>/dev/null || echo "unknown")
CHOSEN_NONROOT=$(cat "$HVISOR_LINUX_SRC/chosen_nonroot" 2>/dev/null || echo "unknown")

# Zone list from zones.json
ZONES_CONFIG="zones.json"
if [ -f "$ZONES_CONFIG" ]; then
    ZONE_NAMES=$(jq -r '.nonroot[].name' "$ZONES_CONFIG" 2>/dev/null)
else
    ZONE_NAMES="linux1 linux2 linux3"
    warn "zones.json not found, defaulting to: $ZONE_NAMES"
fi

# ── Header ───────────────────────────────────────────────────────────

echo ""
echo -e "${CYAN}$(ruler)${RST}"
echo -e "${CYAN}${BOLD}  deploy package builder${RST}"
echo -e "${DIM}  root: $CHOSEN_ROOT  •  nonroot: $CHOSEN_NONROOT${RST}"
echo -e "${CYAN}$(ruler)${RST}"
echo ""

# ── Clean & create structure ─────────────────────────────────────────

rm -rf deploy
mkdir -p deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/nonroot
mkdir -p deploy/$DEPLOY_OVERLAY_ROOT/etc
mkdir -p deploy/maintenance
ok "deploy/ directory created"

# ── EFI image ────────────────────────────────────────────────────────

cp "$HVISOR_UEFI_IMAGE" deploy/HVISOR_UEFI.EFI
ok "HVISOR_UEFI.EFI  ${DIM}($(ls -lh "$HVISOR_UEFI_IMAGE" | awk '{print $5}'))${RST}"

# ── Kernel modules ───────────────────────────────────────────────────

if [ -d "$HVISOR_LINUX_SRC/target/root/kernel_modules" ]; then
    cp -r "$HVISOR_LINUX_SRC/target/root/kernel_modules" "deploy/root_linux_kernel_modules_${CHOSEN_ROOT}"
    ok "root kernel modules  ${DIM}(${CHOSEN_ROOT})${RST}"
fi

# Use first zone's modules (all nonroot zones share the same kernel)
first_zone=$(echo "$ZONE_NAMES" | head -1)
if [ -d "$HVISOR_LINUX_SRC/target/nonroot-${first_zone}/kernel_modules" ]; then
    cp -r "$HVISOR_LINUX_SRC/target/nonroot-${first_zone}/kernel_modules" "deploy/nonroot_linux_kernel_modules_${CHOSEN_NONROOT}"
    ok "nonroot kernel modules  ${DIM}(${CHOSEN_NONROOT})${RST}"
fi

# ── Nonroot vmlinux binaries ─────────────────────────────────────────

for vmlinux in "$HVISOR_LINUX_SRC"/target/nonroot-linux*/vmlinux-linux*.bin; do
    [ -f "$vmlinux" ] || continue
    zone=$(basename "$(dirname "$vmlinux")" | sed 's/nonroot-//')
    cp "$vmlinux" "deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/nonroot/vmlinux-${zone}.bin"
    ok "vmlinux-${zone}.bin"
done

# ── Nonroot virtio-blk disk images ──────────────────────────────────

info "creating nonroot ext4 disk images..."

# Create template ext4 image from rootfs.cpio.gz
build_nonroot_disk() {
    local tmpdisk="deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/_.ext4"
    local tmpcpio="deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/rootfs.cpio"

    cp "$rootfs_cpio_gz" "deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/rootfs.cpio.gz"
    dd if=/dev/zero of="$tmpdisk" bs=1M count=256 status=none
    sudo mkfs.ext4 -q "$tmpdisk"
    sudo mkdir -p /mnt/deploy_tmp
    sudo mount -o loop "$tmpdisk" /mnt/deploy_tmp

    gunzip -c "deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/rootfs.cpio.gz" > "$tmpcpio"
    cd /mnt/deploy_tmp && sudo cpio -id --quiet < "$OLDPWD/$tmpcpio"
    cd "$OLDPWD"

    # Clean up guest rootfs
    sudo rm -rf /mnt/deploy_tmp/$TOOL_DIR /mnt/deploy_tmp/*.sh /mnt/deploy_tmp/nohup*
    echo "nonroot-dedsec" | sudo tee /mnt/deploy_tmp/etc/hostname > /dev/null
    sudo touch /mnt/deploy_tmp/this_is_virtio_blk_rootfs

    # Sync configs from overlay
    [ -f "$OVERLAY_DIR/etc/profile" ] && sudo cp "$OVERLAY_DIR/etc/profile" /mnt/deploy_tmp/etc/profile
    [ -f "$OVERLAY_DIR/etc/inittab_nonroot" ] && sudo cp "$OVERLAY_DIR/etc/inittab_nonroot" /mnt/deploy_tmp/etc/inittab

    # Copy nonroot kernel modules into the image
    local mod_src="deploy/nonroot_linux_kernel_modules_${CHOSEN_NONROOT}/lib/modules"
    if [ -d "$mod_src" ]; then
        sudo mkdir -p /mnt/deploy_tmp/lib/modules
        sudo cp -r "$mod_src"/. /mnt/deploy_tmp/lib/modules/
    fi

    sudo umount /mnt/deploy_tmp
    sudo rmdir /mnt/deploy_tmp 2>/dev/null || true

    # Duplicate template for each zone
    for zone in $ZONE_NAMES; do
        cp "$tmpdisk" "deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/${zone}-disk.ext4"
    done
    rm -f "$tmpdisk" "$tmpcpio"
}

_disk_start=$(date +%s)
printf "  ${CYAN}…${RST} nonroot disk images"
build_nonroot_disk
_disk_elapsed=$(( $(date +%s) - _disk_start ))
printf "\r\033[K  ${GREEN}✓${RST} %ds nonroot disk images\n" "$_disk_elapsed"

# ── Zone configs (.json) ─────────────────────────────────────────────

for zone in $ZONE_NAMES; do
    if [ -f "$OVERLAY_DIR/$TOOL_DIR/${zone}.json" ]; then
        cp "$OVERLAY_DIR/$TOOL_DIR/${zone}.json" "deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/${zone}.json"
        ok "${zone}.json"
    else
        warn "${zone}.json not found in overlay"
    fi
done

# ── Virtio config ────────────────────────────────────────────────────

if [ -f "$OVERLAY_DIR/$TOOL_DIR/virtio_cfg.json" ]; then
    cp "$OVERLAY_DIR/$TOOL_DIR/virtio_cfg.json" "deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/"
    ok "virtio_cfg.json"
else
    warn "virtio_cfg.json not found"
fi

# ── hvisor-tool binaries ─────────────────────────────────────────────

cp "$OVERLAY_DIR"/$TOOL_DIR/hvisor* "deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/" 2>/dev/null || true
ok "hvisor-tool binaries"

# ── Scripts & configs ────────────────────────────────────────────────

for f in install.sh daemon.sh start.sh pivot.sh eth_up.sh; do
    [ -f "$OVERLAY_DIR/$f" ] && cp "$OVERLAY_DIR/$f" "deploy/$DEPLOY_OVERLAY_ROOT/"
done
ok "scripts (install, daemon, start, pivot, ...)"

[ -f "$OVERLAY_DIR/etc/profile" ] && cp "$OVERLAY_DIR/etc/profile" "deploy/$DEPLOY_OVERLAY_ROOT/etc/"
[ -f "$OVERLAY_DIR/etc/inittab" ] && cp "$OVERLAY_DIR/etc/inittab" "deploy/$DEPLOY_OVERLAY_ROOT/etc/"
ok "etc/profile, etc/inittab"

# ── Test binaries (optional) ─────────────────────────────────────────

if [ -f "$OVERLAY_DIR/$TOOL_DIR/test.bin" ]; then
    cp "$OVERLAY_DIR/$TOOL_DIR/test.bin" "deploy/$DEPLOY_OVERLAY_ROOT/$TOOL_DIR/"
    ok "test.bin"
fi

# ── Maintenance scripts ──────────────────────────────────────────────

cp ./ssd_deploy* deploy/maintenance/ 2>/dev/null || true
ok "maintenance scripts"

# ── Summary ──────────────────────────────────────────────────────────

echo ""
echo -e "${CYAN}$(ruler)${RST}"
echo -e "${GREEN}${BOLD}  deploy package ready ✓${RST}"
echo ""

# Show actual directory tree
if command -v tree &>/dev/null; then
    tree -C --dirsfirst -L 3 deploy/ | sed 's/^/  /'
else
    # Fallback: simple find-based tree
    echo -e "  ${DIM}deploy/${RST}"
    find deploy/ -maxdepth 3 | sort | while IFS= read -r f; do
        [ "$f" = "deploy/" ] && continue
        # Calculate depth for indentation
        depth=$(echo "$f" | tr -cd '/' | wc -c)
        indent=""
        for ((i=1; i<depth; i++)); do indent="  │ $indent"; done
        name=$(basename "$f")
        if [ -d "$f" ]; then
            echo -e "  ${indent}├── ${WHITE}${name}/${RST}"
        else
            size=$(ls -lh "$f" 2>/dev/null | awk '{print $5}')
            echo -e "  ${indent}├── ${name} ${DIM}(${size})${RST}"
        fi
    done
fi

total_size=$(du -sh deploy 2>/dev/null | cut -f1)
echo ""
echo -e "  ${DIM}total: ${total_size}${RST}"
echo -e "${CYAN}$(ruler)${RST}"
echo ""
