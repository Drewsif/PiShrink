#!/usr/bin/env bash
# Tier 3 End-to-End Boot Test: Headless QEMU aarch64 First-Boot Auto-Expand
#
# Takes a shrunk arm64 distro image (from Tier 2 handoff via
# PISHRINK_TIER2_OUTPUT_IMG, or by running Tier 2 automatically when invoked
# standalone), simulates flashing it onto a larger disk (+1024 MiB), boots it
# headless in qemu-system-aarch64 (-M virt, virtio-blk /dev/vda), and verifies
# that PiShrink's auto-expand payload (pishrink-expand.service on systemd
# distros or /etc/rc.local -> /usr/local/sbin/pishrink-expand.sh on non-systemd
# distros such as Void Linux/runit) expands both the partition and ext4 rootfs
# live on first boot and cleans itself up afterward.
#
# Select distro via PISHRINK_DISTRO=<id> or positional argument ($1); default: pios.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/distros.sh
source "$SCRIPT_DIR/lib/distros.sh"

DISTRO_ID="${1:-${PISHRINK_DISTRO:-pios}}"
DISTRO_ID="$(printf '%s' "$DISTRO_ID" | tr '[:upper:]' '[:lower:]')"
if ! is_valid_distro "$DISTRO_ID"; then
  log_fail "Unknown distro '$DISTRO_ID'. Supported: ${DISTRO_LIST[*]}"
  exit 2
fi
DISTRO_NAME="$(get_distro_name "$DISTRO_ID")"
AUTOEXPAND_MODE="$(get_distro_autoexpand_mode "$DISTRO_ID")"

EXPAND_MIB="${PISHRINK_TIER3_EXPAND_MIB:-1024}"
QEMU_TIMEOUT="${PISHRINK_QEMU_TIMEOUT:-300}"
DEBIAN_MIRROR="${PISHRINK_DEBIAN_MIRROR:-https://deb.debian.org/debian}"
DEBIAN_SUITE="${PISHRINK_DEBIAN_SUITE:-trixie}"
INITRD_SCHEMA="1"

SENTINEL_REL_PATH="etc/pishrink-test-sentinel"
POWEROFF_MARKER="PISHRINK_TEST_POWEROFF_TRIGGERED"

# Shared state across test phases
WORKDIR=""
BOOT_IMG=""
ROOT_PARTNUM=""
QEMU_KERNEL=""
QEMU_INITRD=""
SERIAL_LOG=""
BOOT_ELAPSED=0

PRE_IMG_SIZE=0
EXPANDED_IMG_SIZE=0
PRE_DISK_ID=""
PRE_ROOT_LABEL=""
PRE_ROOT_SIZE_BYTES=0
PRE_ROOT_BLOCKS=0
PRE_ROOT_BLOCK_SIZE=4096
PRE_OS_RELEASE_SHA256=""
PRE_SENTINEL_SHA256=""

# Parse a Debian Packages stream (uncompressed on stdin) and print
# Field values for the requested package: VERSION|FILENAME|SHA256|DEPENDS
parse_debian_pkg_info() {
  local pkg_name="$1"
  awk -v pkg="$pkg_name" '
    /^Package:[[:space:]]*/ {
      val = $0
      sub(/^Package:[[:space:]]*/, "", val)
      in_pkg = (val == pkg)
      if (in_pkg) { ver = ""; fname = ""; sha = ""; deps = "" }
      next
    }
    in_pkg && /^Version:[[:space:]]*/ {
      ver = $0; sub(/^Version:[[:space:]]*/, "", ver); next
    }
    in_pkg && /^Filename:[[:space:]]*/ {
      fname = $0; sub(/^Filename:[[:space:]]*/, "", fname); next
    }
    in_pkg && /^SHA256:[[:space:]]*/ {
      sha = $0; sub(/^SHA256:[[:space:]]*/, "", sha); next
    }
    in_pkg && /^Depends:[[:space:]]*/ {
      deps = $0; sub(/^Depends:[[:space:]]*/, "", deps); next
    }
    in_pkg && /^[[:space:]]*$/ {
      printf "%s|%s|%s|%s\n", ver, fname, sha, deps
      exit 0
    }
    END {
      if (in_pkg && fname != "") {
        printf "%s|%s|%s|%s\n", ver, fname, sha, deps
      }
    }
  '
}

phase_prerequisites() {
  if (( EUID != 0 )); then
    log_fail "Tier 3 must be run as root (for losetup, mount, and image inspection)"
    return 1
  fi

  local missing=()
  local tool
  for tool in qemu-system-aarch64 timeout parted losetup mount umount tune2fs e2fsck \
              truncate sha256sum stat awk grep curl dpkg-deb cpio gzip xz zstd find dd; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      missing+=("$tool")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    log_fail "Missing required tools for Tier 3: ${missing[*]}"
    return 1
  fi

  WORKDIR="$(make_workdir "pishrink-tier3-${DISTRO_ID}")"
  local avail_bytes
  avail_bytes="$(df -PB1 "$WORKDIR" | awk 'NR==2 {print $4}')"
  log_info "Workdir: $WORKDIR (available space: $(bytes_to_mib "$avail_bytes"))"
  log_pass "Tier 3 prerequisites and tools available ($(qemu-system-aarch64 --version | head -n 1))"
}

phase_prepare_input_image() {
  BOOT_IMG="$WORKDIR/${DISTRO_ID}-boot-test.img"

  if [[ -n "${PISHRINK_TIER2_OUTPUT_IMG:-}" && -f "$PISHRINK_TIER2_OUTPUT_IMG" ]]; then
    log_info "Using Tier 2 handoff image (${DISTRO_ID}): $PISHRINK_TIER2_OUTPUT_IMG"
    if [[ "${PISHRINK_TIER2_HANDOFF_MOVE:-0}" == "1" ]]; then
      if ! mv -f "$PISHRINK_TIER2_OUTPUT_IMG" "$BOOT_IMG"; then
        log_fail "Failed to move Tier 2 handoff image into workdir"
        return 1
      fi
      assert_file_exists "$BOOT_IMG" "Moved Tier 2 shrunk ${DISTRO_ID} image to $BOOT_IMG" || return 1
    else
      if ! cp --reflink=auto --sparse=always "$PISHRINK_TIER2_OUTPUT_IMG" "$BOOT_IMG"; then
        log_fail "Failed to copy Tier 2 output image into workdir"
        return 1
      fi
      assert_file_exists "$BOOT_IMG" "Copied Tier 2 shrunk ${DISTRO_ID} image to $BOOT_IMG" || return 1
    fi
    return 0
  fi

  log_info "No pre-built Tier 2 image provided; invoking Tier 2 to produce shrunk ${DISTRO_ID} image..."
  local t2_out="$WORKDIR/${DISTRO_ID}-shrunk.img"
  local t2_rc=0
  local nested_verbose="$TEST_VERBOSE"
  if (( nested_verbose == 0 )); then
    nested_verbose=1
  fi
  env -u PISHRINK_SESSION_DIR -u PISHRINK_SESSION_GROUP \
    PISHRINK_TEST_VERBOSE="$nested_verbose" \
    PISHRINK_DISTRO="$DISTRO_ID" \
    PISHRINK_TIER2_OUTPUT_IMG="$t2_out" \
    bash "$REPO_ROOT/tests/tier2_distros.sh" || t2_rc=$?
  assert_eq 0 "$t2_rc" "Standalone Tier 2 invocation succeeded (${DISTRO_ID})" || return 1
  assert_file_exists "$t2_out" "Tier 2 produced shrunk ${DISTRO_ID} image at $t2_out" || return 1

  if ! mv -f "$t2_out" "$BOOT_IMG"; then
    log_fail "Failed to move Tier 2 output image to $BOOT_IMG"
    return 1
  fi
  log_pass "Prepared shrunk ${DISTRO_ID} image for QEMU boot ($BOOT_IMG)"
}

extract_kernel_module() {
  local mod_tree="$1"
  local mod_name="$2"
  local dest_dir="$3"
  local found=""
  local out_ko="$dest_dir/${mod_name}.ko"

  found="$(find "$mod_tree" -type f \( \
    -name "${mod_name}.ko" -o \
    -name "${mod_name}.ko.xz" -o \
    -name "${mod_name}.ko.zst" -o \
    -name "${mod_name}.ko.gz" \
  \) 2>/dev/null | head -n 1 || true)"

  if [[ -z "$found" ]]; then
    return 1
  fi

  local rc=0
  case "$found" in
    *.ko)
      cp -f "$found" "$out_ko" || rc=$?
      ;;
    *.ko.xz)
      xz -dc "$found" > "$out_ko" || rc=$?
      ;;
    *.ko.zst)
      zstd -dc "$found" > "$out_ko" || rc=$?
      ;;
    *.ko.gz)
      gzip -dc "$found" > "$out_ko" || rc=$?
      ;;
    *)
      return 1
      ;;
  esac

  if (( rc != 0 )) || [[ ! -s "$out_ko" ]]; then
    rm -f -- "$out_ko"
    return 1
  fi
  return 0
}

phase_acquire_qemu_kernel() {
  # Support explicit overrides via environment variables
  if [[ -n "${PISHRINK_QEMU_KERNEL:-}" || -n "${PISHRINK_QEMU_INITRD:-}" ]]; then
    if [[ -z "${PISHRINK_QEMU_KERNEL:-}" || -z "${PISHRINK_QEMU_INITRD:-}" ]]; then
      log_fail "Both PISHRINK_QEMU_KERNEL and PISHRINK_QEMU_INITRD must be set when using overrides"
      return 1
    fi
    assert_file_exists "$PISHRINK_QEMU_KERNEL" "Custom QEMU kernel exists ($PISHRINK_QEMU_KERNEL)" || return 1
    assert_file_exists "$PISHRINK_QEMU_INITRD" "Custom QEMU initrd exists ($PISHRINK_QEMU_INITRD)" || return 1
    QEMU_KERNEL="$PISHRINK_QEMU_KERNEL"
    QEMU_INITRD="$PISHRINK_QEMU_INITRD"
    log_pass "Using user-supplied QEMU kernel and initrd"
    return 0
  fi

  local qemu_cache="$CACHE_DIR/qemu-arm64"
  local cached_kernel="$qemu_cache/vmlinuz"
  local cached_initrd="$qemu_cache/initrd.img"
  local cached_sums="$qemu_cache/checksums.sha256"
  local cached_meta="$qemu_cache/metadata.txt"

  mkdir -p "$qemu_cache"

  # Check warm cache first (verified via SHA256 + schema version)
  if [[ -f "$cached_kernel" && -s "$cached_kernel" && \
        -f "$cached_initrd" && -s "$cached_initrd" && \
        -f "$cached_sums" && -f "$cached_meta" ]] && \
     grep -Fxq "INITRD_SCHEMA=${INITRD_SCHEMA}" "$cached_meta" && \
     (cd "$qemu_cache" && sha256sum -c checksums.sha256 >/dev/null 2>&1); then
    local meta_kernel
    meta_kernel="$(awk -F= '/^KERNEL_PKG=/ {print $2; exit}' "$cached_meta" || true)"
    QEMU_KERNEL="$cached_kernel"
    QEMU_INITRD="$cached_initrd"
    log_pass "QEMU arm64 kernel + initrd cache hit ($qemu_cache, ${meta_kernel:-cached})"
    return 0
  fi

  log_info "Building & caching QEMU arm64 kernel + initrd from Debian ($DEBIAN_SUITE) into $qemu_cache..."
  local build_dir="$WORKDIR/qemu-kernel-build"
  mkdir -p "$build_dir"

  local packages_xz="$build_dir/Packages.xz"
  local packages_txt="$build_dir/Packages"
  local suite_used="$DEBIAN_SUITE"
  local pkg_url="$DEBIAN_MIRROR/dists/${suite_used}/main/binary-arm64/Packages.xz"

  log_info "Fetching Debian arm64 package index: $pkg_url"
  if ! curl -fsSL --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 3 -o "$packages_xz" "$pkg_url"; then
    if [[ "$suite_used" != "stable" ]]; then
      suite_used="stable"
      pkg_url="$DEBIAN_MIRROR/dists/${suite_used}/main/binary-arm64/Packages.xz"
      log_warn "Falling back to Debian 'stable' arm64 package index: $pkg_url"
      if ! curl -fsSL --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 3 -o "$packages_xz" "$pkg_url"; then
        log_fail "Failed to download Debian arm64 Packages.xz from $DEBIAN_MIRROR"
        return 1
      fi
    else
      log_fail "Failed to download Debian arm64 Packages.xz from $pkg_url"
      return 1
    fi
  fi

  if ! xz -dc "$packages_xz" > "$packages_txt"; then
    log_fail "Failed to decompress Debian arm64 Packages.xz"
    return 1
  fi

  # 1. Resolve linux-image-cloud-arm64 meta-package -> concrete kernel package
  local meta_info meta_deps kernel_pkg
  meta_info="$(parse_debian_pkg_info "linux-image-cloud-arm64" < "$packages_txt")"
  meta_deps="$(awk -F'|' '{print $4}' <<< "$meta_info")"
  kernel_pkg="$(grep -oE 'linux-image-[0-9][^ ,()]+' <<< "$meta_deps" | head -n 1 || true)"
  if [[ -z "$kernel_pkg" ]]; then
    log_fail "Could not resolve concrete linux-image-*-cloud-arm64 package from Depends: '$meta_deps'"
    return 1
  fi

  local kern_info kern_ver kern_fname kern_sha
  kern_info="$(parse_debian_pkg_info "$kernel_pkg" < "$packages_txt")"
  IFS='|' read -r kern_ver kern_fname kern_sha _ <<< "$kern_info"
  if [[ -z "$kern_fname" || ! "$kern_sha" =~ ^[0-9a-f]{64}$ ]]; then
    log_fail "Failed to parse metadata for $kernel_pkg (info='$kern_info')"
    return 1
  fi

  # 2. Resolve busybox-static arm64 package (provides static /bin/busybox for initrd)
  local bb_info bb_ver bb_fname bb_sha
  bb_info="$(parse_debian_pkg_info "busybox-static" < "$packages_txt")"
  IFS='|' read -r bb_ver bb_fname bb_sha _ <<< "$bb_info"
  if [[ -z "$bb_fname" || ! "$bb_sha" =~ ^[0-9a-f]{64}$ ]]; then
    log_fail "Failed to parse metadata for busybox-static (info='$bb_info')"
    return 1
  fi

  log_info "Resolved kernel: $kernel_pkg ($kern_ver)"
  log_info "Resolved initrd busybox: busybox-static ($bb_ver)"

  local kern_deb="$build_dir/kernel.deb"
  local bb_deb="$build_dir/busybox-static.deb"

  log_info "Downloading $kern_fname..."
  if ! curl -fsSL --connect-timeout 20 --speed-limit 50000 --speed-time 60 --retry 3 --retry-delay 5 -o "$kern_deb" "$DEBIAN_MIRROR/$kern_fname"; then
    log_fail "Failed to download kernel package $DEBIAN_MIRROR/$kern_fname"
    return 1
  fi
  local actual_kern_sha
  actual_kern_sha="$(sha256sum "$kern_deb" | awk '{print $1}')"
  assert_eq "$kern_sha" "$actual_kern_sha" "Debian arm64 kernel .deb SHA256 verified" || return 1

  log_info "Downloading $bb_fname..."
  if ! curl -fsSL --connect-timeout 20 --speed-limit 50000 --speed-time 60 --retry 3 --retry-delay 5 -o "$bb_deb" "$DEBIAN_MIRROR/$bb_fname"; then
    log_fail "Failed to download busybox-static package $DEBIAN_MIRROR/$bb_fname"
    return 1
  fi
  local actual_bb_sha
  actual_bb_sha="$(sha256sum "$bb_deb" | awk '{print $1}')"
  assert_eq "$bb_sha" "$actual_bb_sha" "Debian arm64 busybox-static .deb SHA256 verified" || return 1

  local kern_extract="$build_dir/kern-root"
  local bb_extract="$build_dir/bb-root"
  mkdir -p "$kern_extract" "$bb_extract"

  if ! dpkg-deb -x "$kern_deb" "$kern_extract"; then
    log_fail "Failed to extract $kern_deb"
    return 1
  fi
  if ! dpkg-deb -x "$bb_deb" "$bb_extract"; then
    log_fail "Failed to extract $bb_deb"
    return 1
  fi

  local extracted_vmlinuz=""
  extracted_vmlinuz="$(find "$kern_extract/boot" -maxdepth 1 -type f -name 'vmlinuz-*' | head -n 1 || true)"
  if [[ -z "$extracted_vmlinuz" || ! -s "$extracted_vmlinuz" ]]; then
    log_fail "Could not locate boot/vmlinuz-* inside extracted $kernel_pkg"
    return 1
  fi

  local extracted_config=""
  extracted_config="$(find "$kern_extract/boot" -maxdepth 1 -type f -name 'config-*' | head -n 1 || true)"

  local mod_tree=""
  if [[ -d "$kern_extract/usr/lib/modules" ]]; then
    mod_tree="$kern_extract/usr/lib/modules"
  elif [[ -d "$kern_extract/lib/modules" ]]; then
    mod_tree="$kern_extract/lib/modules"
  fi

  local extracted_busybox=""
  for cand in "$bb_extract/usr/bin/busybox" "$bb_extract/bin/busybox"; do
    if [[ -f "$cand" ]]; then
      extracted_busybox="$cand"
      break
    fi
  done
  if [[ -z "$extracted_busybox" ]]; then
    log_fail "Could not locate busybox binary inside busybox-static package"
    return 1
  fi

  # Assemble minimal deterministic arm64 initrd capable of loading virtio_blk,
  # vfat/nls (for Pi OS /boot/firmware fstab entry), autofs4, and switching root to systemd.
  local initrd_root="$build_dir/initrd-root"
  mkdir -p "$initrd_root"/{bin,sbin,usr/bin,usr/sbin,dev,proc,sys,newroot,modules}
  cp -f "$extracted_busybox" "$initrd_root/bin/busybox"
  chmod 755 "$initrd_root/bin/busybox"

  local applet
  for applet in sh ash mount umount insmod switch_root sleep mkdir cat echo ls rm ln grep sed awk tr sync poweroff halt; do
    ln -sf busybox "$initrd_root/bin/$applet"
  done
  ln -sf /bin/busybox "$initrd_root/sbin/switch_root"
  ln -sf /bin/busybox "$initrd_root/sbin/insmod"
  ln -sf /bin/busybox "$initrd_root/sbin/poweroff"

  local loaded_mods=()
  if [[ -n "$mod_tree" ]]; then
    local mod
    for mod in \
      virtio virtio_ring virtio_pci_legacy_dev virtio_pci_modern_dev virtio_pci virtio_mmio virtio_blk \
      crc16 mbcache jbd2 ext4 \
      fat vfat nls_ascii nls_cp437 nls_utf8 nls_iso8859-1 \
      autofs4; do
      if extract_kernel_module "$mod_tree" "$mod" "$initrd_root/modules"; then
        loaded_mods+=("$mod")
      fi
    done
  fi
  log_info "Bundled uncompressed kernel modules into initrd: ${loaded_mods[*]:-(all built-in)}"

  # Verify virtio_pci, virtio_blk, and ext4 are either built-in or bundled in initrd
  local req_mod cfg_key
  for req_mod in virtio_pci virtio_blk ext4; do
    case "$req_mod" in
      virtio_pci) cfg_key="CONFIG_VIRTIO_PCI=y" ;;
      virtio_blk) cfg_key="CONFIG_VIRTIO_BLK=y" ;;
      ext4)       cfg_key="CONFIG_EXT4_FS=y" ;;
    esac
    if [[ -s "$initrd_root/modules/${req_mod}.ko" ]] || \
       { [[ -n "$extracted_config" ]] && grep -Fxq "$cfg_key" "$extracted_config"; }; then
      :
    else
      log_fail "Required driver '$req_mod' is neither built-in ($cfg_key) nor bundled in initrd"
      return 1
    fi
  done

  cat <<'EOFINIT' > "$initrd_root/init"
#!/bin/sh
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev

# Load virtio block, ext4, vfat/nls (for /boot/firmware), and autofs4 modules if present
for mod in \
  virtio virtio_ring virtio_pci_legacy_dev virtio_pci_modern_dev virtio_pci virtio_mmio virtio_blk \
  crc16 mbcache jbd2 ext4 \
  fat vfat nls_ascii nls_cp437 nls_utf8 nls_iso8859-1 \
  autofs4; do
  if [ -f "/modules/${mod}.ko" ]; then
    insmod "/modules/${mod}.ko" 2>/dev/null || true
  fi
done

ROOT=""
ROOTFSTYPE="ext4"
INIT="/sbin/init"
for arg in $(cat /proc/cmdline); do
  case "$arg" in
    root=*) ROOT="${arg#root=}" ;;
    rootfstype=*) ROOTFSTYPE="${arg#rootfstype=}" ;;
    init=*) INIT="${arg#init=}" ;;
  esac
done

echo "initrd: waiting for root device ${ROOT}..."
i=0
while [ ! -b "$ROOT" ] && [ "$i" -lt 150 ]; do
  sleep 0.2
  i=$((i + 1))
done

if [ ! -b "$ROOT" ]; then
  echo "initrd: ERROR: root block device '${ROOT}' did not appear" >&2
  ls -la /dev/vd* 2>/dev/null || true
  sync
  poweroff -f
fi

mkdir -p /newroot
if ! mount -t "$ROOTFSTYPE" -o rw "$ROOT" /newroot; then
  echo "initrd: ERROR: failed to mount ${ROOT} (type ${ROOTFSTYPE})" >&2
  sync
  poweroff -f
fi

mount --move /dev /newroot/dev 2>/dev/null || umount /dev 2>/dev/null || true
umount /proc 2>/dev/null || true
umount /sys 2>/dev/null || true

echo "initrd: switching root to ${ROOT} (${INIT})"
exec switch_root /newroot "$INIT"
echo "initrd: ERROR: switch_root failed" >&2
sync
poweroff -f
EOFINIT
  chmod 755 "$initrd_root/init"

  local tmp_kernel="$qemu_cache/.vmlinuz.tmp.$$"
  local tmp_initrd="$qemu_cache/.initrd.img.tmp.$$"
  register_tmp "$tmp_kernel"
  register_tmp "$tmp_initrd"

  cp -f "$extracted_vmlinuz" "$tmp_kernel"
  if ! (cd "$initrd_root" && find . -print0 | LC_ALL=C sort -z | cpio --null -o --format=newc --owner=0:0 2>/dev/null | gzip -9 > "$tmp_initrd"); then
    log_fail "Failed to pack initrd cpio archive"
    return 1
  fi

  mv -f "$tmp_kernel" "$cached_kernel"
  mv -f "$tmp_initrd" "$cached_initrd"

  (
    cd "$qemu_cache" || exit 1
    sha256sum vmlinuz initrd.img > checksums.sha256
  )

  cat <<EOFMETA > "$cached_meta"
INITRD_SCHEMA=${INITRD_SCHEMA}
DEBIAN_SUITE=${suite_used}
KERNEL_PKG=${kernel_pkg}
KERNEL_VER=${kern_ver}
BUSYBOX_VER=${bb_ver}
EOFMETA

  assert_file_exists "$cached_kernel" "Cached QEMU arm64 kernel exists" || return 1
  assert_file_exists "$cached_initrd" "Cached QEMU arm64 initrd exists" || return 1

  if ! (cd "$qemu_cache" && sha256sum -c checksums.sha256 >/dev/null 2>&1); then
    log_fail "Cached QEMU arm64 kernel/initrd failed checksum verification"
    return 1
  fi

  QEMU_KERNEL="$cached_kernel"
  QEMU_INITRD="$cached_initrd"
  log_pass "Built & cached QEMU arm64 kernel ($kernel_pkg) + initrd ($(bytes_to_mib "$(stat -c %s "$cached_initrd")"))"
}

get_ext4_block_metrics() {
  local img="$1"
  local partnum="$2"
  local dev out blocks bsize
  dev="$(attach_part_loop "$img" "$partnum")" || return 1
  out="$(tune2fs -l "$dev" 2>/dev/null)" || {
    detach_loop "$dev"
    return 1
  }
  detach_loop "$dev"
  blocks="$(awk -F: '/^Block count:/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' <<< "$out")"
  bsize="$(awk -F: '/^Block size:/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' <<< "$out")"
  if [[ ! "$blocks" =~ ^[0-9]+$ || ! "$bsize" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  echo "${blocks}:${bsize}"
}

phase_prepare_boot_image() {
  # 1. Detect root partition & record pre-boot baseline metrics BEFORE expanding the raw image
  PRE_IMG_SIZE="$(stat -c %s "$BOOT_IMG")"
  assert_gt "$PRE_IMG_SIZE" 0 "Pre-boot ${DISTRO_ID} image size recorded ($(bytes_to_mib "$PRE_IMG_SIZE"))" || return 1

  PRE_DISK_ID="$(get_disk_id "$BOOT_IMG" || true)"
  assert_ne "" "$PRE_DISK_ID" "Pre-boot disk ID recorded ($PRE_DISK_ID)" || return 1

  ROOT_PARTNUM="$(detect_root_partnum "$BOOT_IMG" || true)"
  assert_ne "" "$ROOT_PARTNUM" "Detected root partition number (p${ROOT_PARTNUM} -> /dev/vda${ROOT_PARTNUM})" || return 1

  PRE_ROOT_LABEL="$(get_part_label "$BOOT_IMG" "$ROOT_PARTNUM" || true)"

  PRE_ROOT_SIZE_BYTES="$(get_part_size_bytes "$BOOT_IMG" "$ROOT_PARTNUM" || echo 0)"
  assert_gt "$PRE_ROOT_SIZE_BYTES" 0 "Pre-boot root partition p${ROOT_PARTNUM} size recorded ($(bytes_to_mib "$PRE_ROOT_SIZE_BYTES"))" || return 1

  local block_metrics=""
  block_metrics="$(get_ext4_block_metrics "$BOOT_IMG" "$ROOT_PARTNUM" || true)"
  if [[ -z "$block_metrics" ]]; then
    log_fail "Failed to read pre-boot ext4 block count via tune2fs -l on p${ROOT_PARTNUM}"
    return 1
  fi
  PRE_ROOT_BLOCKS="${block_metrics%%:*}"
  PRE_ROOT_BLOCK_SIZE="${block_metrics##*:}"
  assert_gt "$PRE_ROOT_BLOCKS" 0 "Pre-boot ext4 block count recorded (${PRE_ROOT_BLOCKS} x ${PRE_ROOT_BLOCK_SIZE}B)" || return 1

  # 2. Mount root partition read-write briefly: verify pre-boot sentinel + auto-expand payload,
  #    and inject a temporary one-shot poweroff hook ordered strictly AFTER auto-expand.
  local root_loop="" mnt_root="$WORKDIR/mnt-root-pre"
  mkdir -p "$mnt_root"
  root_loop="$(attach_part_loop "$BOOT_IMG" "$ROOT_PARTNUM")" || {
    log_fail "Failed to attach loop device for pre-boot root partition p${ROOT_PARTNUM}"
    return 1
  }
  if ! mount "$root_loop" "$mnt_root"; then
    detach_loop "$root_loop"
    log_fail "Failed to mount pre-boot root partition p${ROOT_PARTNUM} read-write"
    return 1
  fi
  register_mount "$mnt_root"

  if [[ "$AUTOEXPAND_MODE" == "rc.local" ]]; then
    local rclocal_ok=true
    if [[ ! -f "$mnt_root/etc/rc.local" || ! -x "$mnt_root/etc/rc.local" ]] || \
       ! grep -q "## PiShrink https://github.com/Drewsif/PiShrink ##" "$mnt_root/etc/rc.local" 2>/dev/null; then
      log_warn "Pre-boot /etc/rc.local missing, not executable, or missing PiShrink marker"
      rclocal_ok=false
    fi
    if [[ ! -f "$mnt_root/etc/rc.local.bak" ]]; then
      log_warn "Pre-boot /etc/rc.local.bak missing"
      rclocal_ok=false
    fi
    if [[ ! -f "$mnt_root/usr/local/sbin/pishrink-expand.sh" || ! -x "$mnt_root/usr/local/sbin/pishrink-expand.sh" ]] || \
       ! bash -n "$mnt_root/usr/local/sbin/pishrink-expand.sh"; then
      log_warn "Pre-boot /usr/local/sbin/pishrink-expand.sh missing, not executable, or invalid"
      rclocal_ok=false
    fi
    if [[ -e "$mnt_root/etc/systemd/system/pishrink-expand.service" || \
          -L "$mnt_root/etc/systemd/system/sysinit.target.wants/pishrink-expand.service" ]]; then
      log_warn "Unexpected systemd auto-expand unit present on rc.local distro"
      rclocal_ok=false
    fi
    if [[ "$rclocal_ok" == true ]]; then
      log_pass "Pre-boot rc.local + pishrink-expand.sh auto-expand payload verified before QEMU boot (${DISTRO_ID})"
    else
      unmount_dir "$mnt_root"
      detach_loop "$root_loop"
      log_fail "Pre-boot ${DISTRO_ID} image does not contain valid rc.local -> pishrink-expand.sh payload"
      return 1
    fi
  else
    if verify_systemd_autoexpand "$mnt_root"; then
      log_pass "Pre-boot systemd auto-expand payload verified before QEMU boot (${DISTRO_ID})"
    else
      unmount_dir "$mnt_root"
      detach_loop "$root_loop"
      log_fail "Pre-boot ${DISTRO_ID} image does not contain valid pishrink-expand.service payload"
      return 1
    fi
  fi

  if [[ -f "$mnt_root/etc/os-release" ]]; then
    PRE_OS_RELEASE_SHA256="$(sha256sum "$mnt_root/etc/os-release" | awk '{print $1}')"
    log_pass "Pre-boot /etc/os-release SHA256 recorded (${PRE_OS_RELEASE_SHA256:0:16}...)"
  else
    unmount_dir "$mnt_root"
    detach_loop "$root_loop"
    log_fail "Pre-boot /etc/os-release is missing"
    return 1
  fi

  if [[ -f "$mnt_root/$SENTINEL_REL_PATH" ]]; then
    PRE_SENTINEL_SHA256="$(sha256sum "$mnt_root/$SENTINEL_REL_PATH" | awk '{print $1}')"
    log_pass "Pre-boot sentinel SHA256 recorded (${PRE_SENTINEL_SHA256:0:16}...)"
  else
    unmount_dir "$mnt_root"
    detach_loop "$root_loop"
    log_fail "Pre-boot sentinel file /$SENTINEL_REL_PATH is missing"
    return 1
  fi

  if [[ "$AUTOEXPAND_MODE" == "rc.local" ]]; then
    # Void Linux ships /etc/runit/core-services/10-resize-root.sh (Stage 1) controlled by
    # /etc/default/growpart (checks [ -n "$ENABLE_ROOT_GROWPART" ]). Clear it so Stage 1
    # does not preempt PiShrink's Stage 2 /etc/rc.local -> /usr/local/sbin/pishrink-expand.sh.
    if [[ -f "$mnt_root/etc/default/growpart" ]]; then
      log_info "Disabling distro Stage 1 growpart (/etc/default/growpart) so PiShrink /etc/rc.local performs expansion"
      sed -i 's/^[[:space:]]*ENABLE_ROOT_GROWPART=.*/ENABLE_ROOT_GROWPART=""/' "$mnt_root/etc/default/growpart"
    fi

    # Inject temporary poweroff hook into /etc/rc.local.bak while saving the pristine original
    # to /etc/rc.local.pishrink-test-orig. After pishrink-expand.sh finishes, cleanup_autoexpand
    # moves /etc/rc.local.bak -> /etc/rc.local and the wrapper invokes it; the hook runs the
    # original rc.local, restores /etc/rc.local from .pishrink-test-orig, logs metrics, and powers off.
    cp -p "$mnt_root/etc/rc.local.bak" "$mnt_root/etc/rc.local.pishrink-test-orig"
    cat <<'EOFRCLOCALHOOK' > "$mnt_root/etc/rc.local.bak"
#!/bin/sh
# PiShrink Tier 3 temporary test poweroff hook
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
if [ -x /etc/rc.local.pishrink-test-orig ]; then
  /etc/rc.local.pishrink-test-orig || true
elif [ -r /etc/rc.local.pishrink-test-orig ]; then
  ( . /etc/rc.local.pishrink-test-orig ) || true
fi
if [ -f /etc/rc.local.pishrink-test-orig ]; then
  mv -f /etc/rc.local.pishrink-test-orig /etc/rc.local
fi
echo "PISHRINK_TEST_POWEROFF_TRIGGERED"
echo "=== df -h / ==="
df -h / || true
echo "=== lsblk ==="
lsblk || true
sync
if command -v poweroff >/dev/null 2>&1; then
  poweroff || true
  sleep 5
fi
remount_ok=0
for attempt in 1 2 3 4 5; do
  sync
  if mount -o remount,ro / 2>/dev/null; then
    remount_ok=1
    break
  fi
  sleep 1
done
if [ "$remount_ok" -ne 1 ]; then
  echo "pishrink-test-poweroff: WARN: mount -o remount,ro / failed after 5 attempts" >&2
fi
sync
poweroff -f || halt -p -f || true
EOFRCLOCALHOOK
    chmod 755 "$mnt_root/etc/rc.local.bak"
    sync

    if ! umount "$mnt_root"; then
      detach_loop "$root_loop"
      log_fail "Failed to unmount pre-boot root partition p${ROOT_PARTNUM}"
      return 1
    fi
    unregister_mount "$mnt_root"
    detach_loop "$root_loop"
    log_pass "Injected temporary rc.local.bak poweroff hook (runs after pishrink-expand.sh restores /etc/rc.local)"
  else
    mkdir -p "$mnt_root/usr/local/sbin" "$mnt_root/etc/systemd/system/sysinit.target.wants"

    cat <<'EOFPOWEROFFSH' > "$mnt_root/usr/local/sbin/pishrink-test-poweroff.sh"
#!/usr/bin/env bash
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
echo "PISHRINK_TEST_POWEROFF_TRIGGERED"
echo "=== df -h / ==="
df -h / || true
echo "=== lsblk ==="
lsblk || true
rm -f /etc/systemd/system/sysinit.target.wants/pishrink-test-poweroff.service
rm -f /etc/systemd/system/pishrink-test-poweroff.service
rm -f /usr/local/sbin/pishrink-test-poweroff.sh
sync
systemctl --no-block poweroff || poweroff -f
EOFPOWEROFFSH
    chmod 755 "$mnt_root/usr/local/sbin/pishrink-test-poweroff.sh"

    cat <<'EOFPOWEROFFUNIT' > "$mnt_root/etc/systemd/system/pishrink-test-poweroff.service"
[Unit]
Description=PiShrink Tier 3 Test Poweroff Hook
DefaultDependencies=no
After=local-fs.target systemd-remount-fs.service pishrink-expand.service
Wants=pishrink-expand.service
Before=sysinit.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/pishrink-test-poweroff.sh
TimeoutStartSec=60
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=sysinit.target
EOFPOWEROFFUNIT
    chmod 644 "$mnt_root/etc/systemd/system/pishrink-test-poweroff.service"

    ln -sf /etc/systemd/system/pishrink-test-poweroff.service \
      "$mnt_root/etc/systemd/system/sysinit.target.wants/pishrink-test-poweroff.service"
    sync

    if ! umount "$mnt_root"; then
      detach_loop "$root_loop"
      log_fail "Failed to unmount pre-boot root partition p${ROOT_PARTNUM}"
      return 1
    fi
    unregister_mount "$mnt_root"
    detach_loop "$root_loop"
    log_pass "Injected temporary pishrink-test-poweroff.service (After=pishrink-expand.service)"
  fi

  # 3. Simulate flashing shrunk image onto a larger disk (+1024 MiB)
  local expand_bytes=$((EXPAND_MIB * 1024 * 1024))
  local expected_size=$((PRE_IMG_SIZE + expand_bytes))
  log_info "Simulating larger target disk: expanding $BOOT_IMG by +${EXPAND_MIB} MiB..."
  if ! truncate -s "+${EXPAND_MIB}M" "$BOOT_IMG"; then
    log_fail "truncate -s +${EXPAND_MIB}M failed on $BOOT_IMG"
    return 1
  fi

  EXPANDED_IMG_SIZE="$(stat -c %s "$BOOT_IMG")"
  assert_eq "$expected_size" "$EXPANDED_IMG_SIZE" \
    "Boot image expanded by +${EXPAND_MIB} MiB ($(bytes_to_mib "$PRE_IMG_SIZE") -> $(bytes_to_mib "$EXPANDED_IMG_SIZE"))" || return 1
}

phase_qemu_boot() {
  SERIAL_LOG="$WORKDIR/tier3-${DISTRO_ID}-qemu-serial.log"
  : > "$SERIAL_LOG"

  local start_fail_count="$FAIL_COUNT"
  local root_dev="/dev/vda${ROOT_PARTNUM}"
  local kernel_append="root=${root_dev} rootfstype=ext4 rw console=ttyAMA0"
  if [[ "$AUTOEXPAND_MODE" == "systemd" ]]; then
    kernel_append="${kernel_append} systemd.show_status=true"
  fi

  log_info "Booting shrunk ${DISTRO_ID} (${DISTRO_NAME}) headless in qemu-system-aarch64 (root=${root_dev}, timeout=${QEMU_TIMEOUT}s)..."
  local boot_start="$SECONDS"
  local qemu_rc=0

  timeout --foreground --kill-after=15 "$QEMU_TIMEOUT" \
    qemu-system-aarch64 \
      -M virt \
      -cpu cortex-a53 \
      -smp 2 \
      -m 1024 \
      -nographic \
      -monitor none \
      -nic none \
      -no-reboot \
      -kernel "$QEMU_KERNEL" \
      -initrd "$QEMU_INITRD" \
      -drive "file=$BOOT_IMG,format=raw,if=virtio" \
      -append "$kernel_append" \
      </dev/null >"$SERIAL_LOG" 2>&1 || qemu_rc=$?

  BOOT_ELAPSED=$((SECONDS - boot_start))

  # Always preserve serial log to PISHRINK_TEST_LOGDIR if configured (even on failure)
  if [[ -n "${PISHRINK_TEST_LOGDIR:-}" ]]; then
    mkdir -p "$PISHRINK_TEST_LOGDIR" 2>/dev/null || true
    cp -f "$SERIAL_LOG" "$PISHRINK_TEST_LOGDIR/tier3-${DISTRO_ID}-qemu-serial.log" 2>/dev/null || true
  fi

  log_info "QEMU (${DISTRO_ID}) exited with code $qemu_rc after ${BOOT_ELAPSED}s (serial log: $(stat -c %s "$SERIAL_LOG" 2>/dev/null || echo 0) bytes)"

  assert_eq 0 "$qemu_rc" "QEMU arm64 (${DISTRO_ID}) booted and powered off cleanly within ${QEMU_TIMEOUT}s (${BOOT_ELAPSED}s)"

  local serial_content=""
  serial_content="$(cat "$SERIAL_LOG" 2>/dev/null || true)"

  # Surface pishrink-expand and poweroff log lines for visibility
  local key_lines=""
  key_lines="$(grep -E '(pishrink-expand:|PISHRINK_TEST_POWEROFF_TRIGGERED)' "$SERIAL_LOG" || true)"
  if [[ -n "$key_lines" ]]; then
    log_info "Key boot log lines (${DISTRO_ID}):"
    while IFS= read -r line; do
      echo "  | $line"
    done <<< "$key_lines"
  fi

  assert_contains "$serial_content" "pishrink-expand: Root filesystem expansion succeeded on ${root_dev}." \
    "Serial log confirms live root filesystem expansion succeeded on ${root_dev} (${DISTRO_ID})"
  assert_contains "$serial_content" "$POWEROFF_MARKER" \
    "Serial log confirms test poweroff hook ran after auto-expand (${DISTRO_ID})"

  # Verify the expected partition-resize tool path ran live inside the guest
  local resize_mode
  resize_mode="$(get_distro_expected_resize_mode "$DISTRO_ID")"
  if [[ "$resize_mode" == "growpart" ]]; then
    assert_contains "$serial_content" "pishrink-expand: growpart expanded ${root_dev}" \
      "Serial log confirms growpart expanded ${root_dev} (${DISTRO_ID})"
  elif [[ "$resize_mode" == "fallback" ]]; then
    if [[ "$serial_content" == *"pishrink-expand: sfdisk expanded ${root_dev}"* ]]; then
      log_pass "Serial log confirms non-growpart fallback path ran: sfdisk expanded ${root_dev} (${DISTRO_ID})"
    elif [[ "$serial_content" == *"pishrink-expand: parted expanded ${root_dev}"* ]]; then
      log_pass "Serial log confirms non-growpart fallback path ran: parted expanded ${root_dev} (${DISTRO_ID})"
    else
      log_fail "Expected sfdisk/parted fallback expansion message for ${root_dev} in ${DISTRO_ID} serial log"
    fi
  fi

  if (( qemu_rc != 0 || FAIL_COUNT > start_fail_count )); then
    log_warn "Last 80 lines of QEMU serial log ($SERIAL_LOG):"
    tail -n 80 "$SERIAL_LOG" >&2 || true
  fi
}

phase_verify_post_boot() {
  # 1. Root partition size grew by ~1024 MiB (> pre + 900 MiB)
  local post_root_size_bytes=0
  post_root_size_bytes="$(get_part_size_bytes "$BOOT_IMG" "$ROOT_PARTNUM" || echo 0)"
  local min_growth_bytes=$(( (EXPAND_MIB - 124) * 1024 * 1024 ))
  if (( min_growth_bytes < 1 )); then
    min_growth_bytes=$(( (EXPAND_MIB * 80 / 100) * 1024 * 1024 ))
  fi
  local min_expected_root_bytes=$((PRE_ROOT_SIZE_BYTES + min_growth_bytes))
  local root_growth_bytes=$((post_root_size_bytes - PRE_ROOT_SIZE_BYTES))

  log_info "Root partition p${ROOT_PARTNUM} (${DISTRO_ID}) size: pre=$(bytes_to_mib "$PRE_ROOT_SIZE_BYTES"), post=$(bytes_to_mib "$post_root_size_bytes"), growth=+$(bytes_to_mib "$root_growth_bytes")"
  assert_gt "$post_root_size_bytes" "$min_expected_root_bytes" \
    "Post-boot root partition p${ROOT_PARTNUM} grew by ~${EXPAND_MIB} MiB (${DISTRO_ID})"

  # 2. Trailing unpartitioned space is minimal (<= 1 MiB / 2048 sectors)
  local post_img_size=0 post_root_end_bytes=0 trailing_bytes=0
  post_img_size="$(stat -c %s "$BOOT_IMG")"
  post_root_end_bytes="$(get_part_end_bytes "$BOOT_IMG" "$ROOT_PARTNUM" || echo 0)"
  trailing_bytes=$((post_img_size - post_root_end_bytes - 1))
  if (( trailing_bytes < 0 )); then
    trailing_bytes=0
  fi
  if has_no_trailing_free_space "$BOOT_IMG" || (( trailing_bytes <= 1048576 )); then
    log_pass "Trailing unpartitioned space is minimal (${trailing_bytes} bytes <= 1 MiB, ${DISTRO_ID})"
  else
    log_fail "Unexpected trailing unpartitioned space after expansion (${trailing_bytes} bytes > 1 MiB, ${DISTRO_ID})"
  fi

  # 3. Post-boot ext4 block count (tune2fs -l) grew correspondingly
  local post_block_metrics="" post_root_blocks=0 post_root_bsize=4096
  post_block_metrics="$(get_ext4_block_metrics "$BOOT_IMG" "$ROOT_PARTNUM" || true)"
  if [[ -n "$post_block_metrics" ]]; then
    post_root_blocks="${post_block_metrics%%:*}"
    post_root_bsize="${post_block_metrics##*:}"
  fi
  local min_block_growth=$((min_growth_bytes / post_root_bsize))
  local min_expected_blocks=$((PRE_ROOT_BLOCKS + min_block_growth))
  local block_growth=$((post_root_blocks - PRE_ROOT_BLOCKS))
  log_info "ext4 block count (${post_root_bsize}B blocks, ${DISTRO_ID}): pre=${PRE_ROOT_BLOCKS}, post=${post_root_blocks}, growth=+${block_growth}"
  assert_gt "$post_root_blocks" "$min_expected_blocks" \
    "Post-boot ext4 block count grew correspondingly (+${block_growth} blocks, ${DISTRO_ID})"

  # 4. e2fsck -fn passes with exit code 0 on expanded root partition
  local e2fsck_rc=0
  check_ext_fs "$BOOT_IMG" "$ROOT_PARTNUM" || e2fsck_rc=$?
  if (( e2fsck_rc != 0 )); then
    log_warn "e2fsck -fn diagnostic output (${DISTRO_ID}):"
    local diag_loop=""
    diag_loop="$(attach_part_loop "$BOOT_IMG" "$ROOT_PARTNUM" || true)"
    if [[ -n "$diag_loop" ]]; then
      e2fsck -fn "$diag_loop" >&2 || true
      detach_loop "$diag_loop"
    fi
  fi
  assert_eq 0 "$e2fsck_rc" "Expanded root partition p${ROOT_PARTNUM} passes e2fsck -fn with exit code 0 (${DISTRO_ID})"

  # 5. Disk ID / PARTUUID preserved across boot & expansion (issue #255)
  local post_disk_id=""
  post_disk_id="$(get_disk_id "$BOOT_IMG" || true)"
  assert_eq "$PRE_DISK_ID" "$post_disk_id" \
    "Disk ID / PARTUUID preserved after live expansion (${DISTRO_ID}, issue #255)"

  # 5b. Root filesystem label preserved across live expansion (when present)
  if [[ -n "$PRE_ROOT_LABEL" ]]; then
    local post_root_label=""
    post_root_label="$(get_part_label "$BOOT_IMG" "$ROOT_PARTNUM" || true)"
    assert_eq "$PRE_ROOT_LABEL" "$post_root_label" \
      "Root filesystem label preserved after live expansion ('${PRE_ROOT_LABEL}', ${DISTRO_ID})"
  fi

  # 6. Mount root partition read-only and verify cleanup_autoexpand + sentinel integrity
  local root_loop="" mnt_root="$WORKDIR/mnt-root-post-ro"
  mkdir -p "$mnt_root"
  root_loop="$(attach_part_loop "$BOOT_IMG" "$ROOT_PARTNUM")" || {
    log_fail "Failed to attach loop device for post-boot root partition p${ROOT_PARTNUM} verification"
    return 1
  }
  if ! mount -o ro "$root_loop" "$mnt_root"; then
    detach_loop "$root_loop"
    log_fail "Failed to mount expanded root partition p${ROOT_PARTNUM} read-only"
    return 1
  fi
  register_mount "$mnt_root"

  assert_file_not_exists "$mnt_root/usr/local/sbin/pishrink-expand.sh" \
    "cleanup_autoexpand removed /usr/local/sbin/pishrink-expand.sh (${DISTRO_ID})"

  if [[ "$AUTOEXPAND_MODE" == "rc.local" ]]; then
    assert_file_not_exists "$mnt_root/etc/rc.local.bak" \
      "cleanup_autoexpand removed /etc/rc.local.bak (${DISTRO_ID})"
    assert_file_not_exists "$mnt_root/etc/rc.local.pishrink-test-orig" \
      "Test hook cleaned up /etc/rc.local.pishrink-test-orig (${DISTRO_ID})"
    assert_file_exists "$mnt_root/etc/rc.local" \
      "Post-boot /etc/rc.local restored (${DISTRO_ID})"
    if [[ -f "$mnt_root/etc/rc.local" ]]; then
      if grep -q "## PiShrink https://github.com/Drewsif/PiShrink ##" "$mnt_root/etc/rc.local" 2>/dev/null; then
        log_fail "Post-boot /etc/rc.local still contains PiShrink auto-expand marker (${DISTRO_ID})"
      else
        log_pass "Post-boot /etc/rc.local no longer contains PiShrink auto-expand marker (${DISTRO_ID})"
      fi
    fi
    assert_file_not_exists "$mnt_root/etc/systemd/system/pishrink-expand.service" \
      "No systemd pishrink-expand.service present post-boot (${DISTRO_ID})"
    assert_file_not_exists "$mnt_root/etc/systemd/system/sysinit.target.wants/pishrink-expand.service" \
      "No systemd sysinit.target.wants symlink present post-boot (${DISTRO_ID})"
  else
    assert_file_not_exists "$mnt_root/etc/systemd/system/pishrink-expand.service" \
      "cleanup_autoexpand removed /etc/systemd/system/pishrink-expand.service (${DISTRO_ID})"
    assert_file_not_exists "$mnt_root/etc/systemd/system/sysinit.target.wants/pishrink-expand.service" \
      "cleanup_autoexpand removed sysinit.target.wants/pishrink-expand.service symlink (${DISTRO_ID})"
  fi

  assert_file_exists "$mnt_root/etc/os-release" "Post-boot rootfs contains /etc/os-release (${DISTRO_ID})"
  if [[ -f "$mnt_root/etc/os-release" ]]; then
    local post_os_release_sha=""
    post_os_release_sha="$(sha256sum "$mnt_root/etc/os-release" | awk '{print $1}')"
    assert_eq "$PRE_OS_RELEASE_SHA256" "$post_os_release_sha" \
      "/etc/os-release SHA256 matches pre-boot value (${DISTRO_ID})"
  fi

  assert_file_exists "$mnt_root/$SENTINEL_REL_PATH" "Post-boot rootfs contains /$SENTINEL_REL_PATH (${DISTRO_ID})"

  if [[ -f "$mnt_root/$SENTINEL_REL_PATH" ]]; then
    local post_sentinel_sha=""
    post_sentinel_sha="$(sha256sum "$mnt_root/$SENTINEL_REL_PATH" | awk '{print $1}')"
    assert_eq "$PRE_SENTINEL_SHA256" "$post_sentinel_sha" \
      "Sentinel file /$SENTINEL_REL_PATH SHA256 matches pre-boot value (${DISTRO_ID})"
  fi

  unmount_dir "$mnt_root"
  detach_loop "$root_loop"
}

_phase_skip_unsupported_tier3() {
  log_skip "Tier 3 QEMU arm64 boot skipped for '${DISTRO_ID}': Tier 3 not supported for this distro"
}

main() {
  log_info "Starting Tier 3 [${DISTRO_ID}]: Headless QEMU aarch64 First-Boot Auto-Expand (${DISTRO_NAME})"

  if ! distro_supports_tier3 "$DISTRO_ID"; then
    run_test "Tier 3 QEMU arm64 boot (${DISTRO_ID})" _phase_skip_unsupported_tier3 || true
    print_summary "Tier 3 (${DISTRO_ID}: QEMU arm64 Boot)"
    exit 0
  fi

  if ! run_test "Prerequisites & tools (${DISTRO_ID})" phase_prerequisites; then
    print_summary "Tier 3 (${DISTRO_ID}: QEMU arm64 Boot)"
    exit 1
  fi

  if ! run_test "Prepare shrunk ${DISTRO_ID} image for boot" phase_prepare_input_image; then
    print_summary "Tier 3 (${DISTRO_ID}: QEMU arm64 Boot)"
    exit 1
  fi

  if ! run_test "Acquire & cache QEMU arm64 kernel + initrd" phase_acquire_qemu_kernel; then
    print_summary "Tier 3 (${DISTRO_ID}: QEMU arm64 Boot)"
    exit 1
  fi

  if ! run_test "Record baseline, inject poweroff hook & expand raw disk (+${EXPAND_MIB} MiB)" phase_prepare_boot_image; then
    print_summary "Tier 3 (${DISTRO_ID}: QEMU arm64 Boot)"
    exit 1
  fi

  run_test "Boot shrunk ${DISTRO_ID} image headless in qemu-system-aarch64" phase_qemu_boot || true
  run_test "Verify post-boot expansion, fsck, PARTUUID & auto-expand cleanup (${DISTRO_ID})" phase_verify_post_boot || true

  print_summary "Tier 3 (${DISTRO_ID}: QEMU arm64 Boot)"
}

main "$@"
