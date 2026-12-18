#!/usr/bin/env bash
# Tier 2 Real-World Integration Test: Multi-Distro ARM64 Shrink Verification
#
# Supports any distro registered in tests/lib/distros.sh (default: pios).
# Select via PISHRINK_DISTRO=<id> or positional argument ($1).
#
# Downloads (once, with SHA256-verified caching under $CACHE_DIR/<distro>/) the
# official arm64 image, expands it to simulate a real SD card dump, dirties and
# fragments blocks inside rootfs, runs PiShrink, verifies all integrity and
# distro-specific invariants, and optionally hands off the verified shrunk image
# to Tier 3 via PISHRINK_TIER2_OUTPUT_IMG.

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

SENTINEL_REL_PATH="etc/pishrink-test-sentinel"
SENTINEL_CONTENT="PiShrink Tier 2/3 Integration Test Sentinel
distro=${DISTRO_ID}
verify-partuuid=issue-255
verify-systemd-autoexpand=issue-339
"
EXPAND_MIB="${PISHRINK_TIER2_EXPAND_MIB:-1536}"
DIRTY_MIB="${PISHRINK_TIER2_DIRTY_MIB:-128}"

# Shared state across test phases
WORKDIR=""
WORK_IMG=""
ROOT_PARTNUM=""
BOOT_PARTNUM=""
ORIG_SIZE=0
ORIG_DISK_ID=""
ORIG_BOOT_SHA256=""
ORIG_BOOT_LABEL=""
ORIG_ROOT_LABEL=""
EXPANDED_SIZE=0
SENTINEL_SHA256=""
ORIG_RCLOCAL_SHA256=""
PISHRINK_LOG_FILE=""
SHRUNK_SIZE=0

require_root_and_tools() {
  if (( EUID != 0 )); then
    log_fail "Tier 2 must be run as root (for losetup, mount, and pishrink.sh)"
    return 1
  fi

  local missing=()
  local tool
  for tool in curl xz sha256sum parted sfdisk losetup blkid e2fsck resize2fs mount umount truncate dd od stat awk grep; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      missing+=("$tool")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    log_fail "Missing required tools for Tier 2: ${missing[*]}"
    return 1
  fi

  assert_file_exists "$PISHRINK_SH" "pishrink.sh exists at $PISHRINK_SH"
}

phase_acquire_image() {
  acquire_distro_image "$DISTRO_ID"
}

phase_decompress_and_baseline() {
  WORKDIR="$(make_workdir "pishrink-tier2-${DISTRO_ID}")"
  WORK_IMG="$WORKDIR/${DISTRO_ID}-work.img"

  local avail_bytes
  avail_bytes="$(df -PB1 "$WORKDIR" | awk 'NR==2 {print $4}')"
  log_info "Workdir: $WORKDIR (available space: $(bytes_to_mib "$avail_bytes"))"

  log_info "Decompressing $DISTRO_IMG_XZ -> $WORK_IMG..."
  if ! xz -dc "$DISTRO_IMG_XZ" > "$WORK_IMG"; then
    log_fail "Failed to decompress $DISTRO_IMG_XZ"
    return 1
  fi

  assert_file_exists "$WORK_IMG" "Decompressed ${DISTRO_ID} image exists" || return 1

  ORIG_SIZE="$(stat -c %s "$WORK_IMG")"
  assert_gt "$ORIG_SIZE" 0 "Decompressed ${DISTRO_ID} image has non-zero size" || return 1

  ORIG_DISK_ID="$(get_disk_id "$WORK_IMG" || true)"
  assert_ne "" "$ORIG_DISK_ID" "Recorded original disk ID / PTUUID ($ORIG_DISK_ID)" || return 1

  ROOT_PARTNUM="$(detect_root_partnum "$WORK_IMG" || true)"
  assert_ne "" "$ROOT_PARTNUM" "Detected root partition number (p${ROOT_PARTNUM})" || return 1

  BOOT_PARTNUM="$(detect_boot_partnum "$WORK_IMG" "$ROOT_PARTNUM" || true)"

  local root_size boot_size=0
  root_size="$(get_part_size_bytes "$WORK_IMG" "$ROOT_PARTNUM" || echo 0)"
  assert_gt "$root_size" 0 "Root partition p${ROOT_PARTNUM} exists with positive size" || return 1

  ORIG_ROOT_LABEL="$(get_part_label "$WORK_IMG" "$ROOT_PARTNUM" || true)"

  if [[ -n "$BOOT_PARTNUM" ]]; then
    boot_size="$(get_part_size_bytes "$WORK_IMG" "$BOOT_PARTNUM" || echo 0)"
    assert_gt "$boot_size" 0 "Boot partition p${BOOT_PARTNUM} exists with positive size" || return 1
    ORIG_BOOT_SHA256="$(get_part_sha256 "$WORK_IMG" "$BOOT_PARTNUM" || true)"
    assert_ne "" "$ORIG_BOOT_SHA256" "Recorded original boot partition p${BOOT_PARTNUM} SHA256" || return 1
    ORIG_BOOT_LABEL="$(get_part_label "$WORK_IMG" "$BOOT_PARTNUM" || true)"
    log_info "Baseline (${DISTRO_ID}): orig_size=$(bytes_to_mib "$ORIG_SIZE"), disk_id=${ORIG_DISK_ID}, boot=p${BOOT_PARTNUM}($(bytes_to_mib "$boot_size"), label='${ORIG_BOOT_LABEL:-<none>}', sha256=${ORIG_BOOT_SHA256:0:16}...), root=p${ROOT_PARTNUM}($(bytes_to_mib "$root_size"), label='${ORIG_ROOT_LABEL:-<none>}')"
  else
    log_info "Baseline (${DISTRO_ID}): orig_size=$(bytes_to_mib "$ORIG_SIZE"), disk_id=${ORIG_DISK_ID}, single-partition root=p${ROOT_PARTNUM}($(bytes_to_mib "$root_size"), label='${ORIG_ROOT_LABEL:-<none>}')"
  fi
}

phase_simulate_sd_card_dump() {
  local expand_bytes=$((EXPAND_MIB * 1024 * 1024))
  local expected_expanded_size=$((ORIG_SIZE + expand_bytes))

  log_info "Expanding $WORK_IMG by +${EXPAND_MIB} MiB to simulate a real SD card dump..."
  if ! truncate -s "+${EXPAND_MIB}M" "$WORK_IMG"; then
    log_fail "Failed to expand $WORK_IMG with truncate"
    return 1
  fi

  EXPANDED_SIZE="$(stat -c %s "$WORK_IMG")"
  assert_eq "$expected_expanded_size" "$EXPANDED_SIZE" "Image expanded by +${EXPAND_MIB} MiB ($(bytes_to_mib "$EXPANDED_SIZE"))" || return 1

  log_info "Growing root partition p${ROOT_PARTNUM} to 100% of expanded image..."
  # Use sfdisk so our test harness preserves original MBR bootcode and disk ID untouched
  # before pishrink.sh runs (GNU parted rewrites disk ID when MBR byte 0 is 0x00).
  if ! echo ', +' | sfdisk --no-reread -N "$ROOT_PARTNUM" "$WORK_IMG" >/dev/null; then
    log_warn "sfdisk resize failed; falling back to parted resizepart"
    if ! parted -s "$WORK_IMG" resizepart "$ROOT_PARTNUM" 100%; then
      log_fail "Failed to grow root partition p${ROOT_PARTNUM} to 100%"
      return 1
    fi
  fi

  local root_loop=""
  root_loop="$(attach_part_loop "$WORK_IMG" "$ROOT_PARTNUM")" || {
    log_fail "Failed to attach loop device for expanded root partition p${ROOT_PARTNUM}"
    return 1
  }

  local fsck_rc=0
  e2fsck -pf "$root_loop" || fsck_rc=$?
  if (( fsck_rc >= 4 )); then
    detach_loop "$root_loop"
    log_fail "e2fsck -pf failed on expanded root partition p${ROOT_PARTNUM} (rc=$fsck_rc)"
    return 1
  fi

  log_info "Running resize2fs to fill expanded root partition p${ROOT_PARTNUM}..."
  if ! resize2fs "$root_loop"; then
    detach_loop "$root_loop"
    log_fail "resize2fs failed when expanding root partition p${ROOT_PARTNUM}"
    return 1
  fi

  local mnt_root="$WORKDIR/mnt-root-rw"
  mkdir -p "$mnt_root"
  if ! mount "$root_loop" "$mnt_root"; then
    detach_loop "$root_loop"
    log_fail "Failed to mount expanded root partition p${ROOT_PARTNUM} read-write"
    return 1
  fi
  register_mount "$mnt_root"

  # Dirty/fragment ~128 MiB of blocks first, then write sentinel, then remove dummy file
  # so PiShrink exercises both free-space zeroing and ext4 block relocation.
  local dirty_file="$mnt_root/var/tmp/pishrink-dirty-${DIRTY_MIB}m.bin"
  mkdir -p "$mnt_root/var/tmp"
  log_info "Writing ${DIRTY_MIB} MiB non-zero dummy file to dirty/fragment rootfs blocks..."
  if ! dd if=/dev/urandom of="$dirty_file" bs=1M count="$DIRTY_MIB" status=none; then
    unmount_dir "$mnt_root"
    detach_loop "$root_loop"
    log_fail "Failed to write ${DIRTY_MIB} MiB dirty file inside rootfs"
    return 1
  fi
  sync

  log_info "Writing sentinel file /$SENTINEL_REL_PATH..."
  printf '%s' "$SENTINEL_CONTENT" > "$mnt_root/$SENTINEL_REL_PATH"
  SENTINEL_SHA256="$(sha256sum "$mnt_root/$SENTINEL_REL_PATH" | awk '{print $1}')"
  sync

  log_info "Deleting ${DIRTY_MIB} MiB dummy file to leave dirty free blocks..."
  rm -f "$dirty_file"

  # Simulate an already-booted SD card dump for distros that ship a one-time
  # pre-local-fs resize unit in their fresh download image (which removes itself
  # after first flash on a real board). Keeping it enabled would expand the disk
  # before pishrink-expand.service even runs in Tier 3.
  if [[ "$DISTRO_ID" == "dietpi" ]]; then
    local dietpi_resize_link="$mnt_root/etc/systemd/system/local-fs.target.wants/dietpi-fs_partition_resize.service"
    if [[ -L "$dietpi_resize_link" || -f "$dietpi_resize_link" ]]; then
      log_info "Disabling DietPi initial-flash resize unit (simulating already-booted SD card dump)"
      rm -f "$dietpi_resize_link"
    fi
  fi
  # For non-systemd distros that exercise pishrink.sh's legacy /etc/rc.local
  # auto-expand branch, record the original /etc/rc.local SHA256 for backup verification.
  if [[ "$(get_distro_autoexpand_mode "$DISTRO_ID")" == "rc.local" ]]; then
    if [[ -f "$mnt_root/etc/rc.local" ]]; then
      ORIG_RCLOCAL_SHA256="$(sha256sum "$mnt_root/etc/rc.local" | awk '{print $1}')"
      log_info "Recorded original /etc/rc.local SHA256 (${ORIG_RCLOCAL_SHA256:0:16}...)"
    else
      unmount_dir "$mnt_root"
      detach_loop "$root_loop"
      log_fail "Expected /etc/rc.local to exist in ${DISTRO_ID} rootfs before shrink"
      return 1
    fi
  fi
  sync

  if ! umount "$mnt_root"; then
    detach_loop "$root_loop"
    log_fail "Failed to unmount expanded root partition p${ROOT_PARTNUM}"
    return 1
  fi
  unregister_mount "$mnt_root"
  detach_loop "$root_loop"

  assert_ne "" "$SENTINEL_SHA256" "Prepared expanded ${DISTRO_ID} SD card image with sentinel (SHA256=${SENTINEL_SHA256:0:16}...)"
}

phase_run_pishrink() {
  PISHRINK_LOG_FILE="$WORKDIR/pishrink-run.log"
  local pishrink_rc=0

  log_info "Running: $PISHRINK_SH -n $WORK_IMG"
  (
    cd "$WORKDIR" || exit 1
    "$PISHRINK_SH" -n "$WORK_IMG"
  ) 2>&1 | tee "$PISHRINK_LOG_FILE"
  pishrink_rc="${PIPESTATUS[0]}"

  if [[ -n "${PISHRINK_TEST_LOGDIR:-}" ]]; then
    mkdir -p "$PISHRINK_TEST_LOGDIR" 2>/dev/null || true
    cp -f "$PISHRINK_LOG_FILE" "$PISHRINK_TEST_LOGDIR/tier2-${DISTRO_ID}-pishrink.log" 2>/dev/null || true
  fi

  assert_eq 0 "$pishrink_rc" "pishrink.sh -n exited with code 0 (${DISTRO_ID})"
}

_rootfs_has_cmd() {
  local mnt="$1"
  local cmd="$2"
  [[ -x "$mnt/usr/sbin/$cmd" || -x "$mnt/sbin/$cmd" || -x "$mnt/usr/bin/$cmd" || -x "$mnt/bin/$cmd" ]]
}

phase_verify_shrunk_image() {
  SHRUNK_SIZE="$(stat -c %s "$WORK_IMG")"
  local bytes_saved=$((EXPANDED_SIZE - SHRUNK_SIZE))
  log_info "Sizes (${DISTRO_ID}): orig=$(bytes_to_mib "$ORIG_SIZE"), expanded=$(bytes_to_mib "$EXPANDED_SIZE"), shrunk=$(bytes_to_mib "$SHRUNK_SIZE"), saved=$(bytes_to_mib "$bytes_saved")"

  # 1. Significant size reduction: at least 1 GiB smaller than expanded image,
  #    and back close to original pre-shrunk official image size (+512 MiB slack max
  #    to allow for ext4 metadata/inode-table growth + PiShrink's 5000-block buffer).
  local min_expected_savings=$((1024 * 1024 * 1024))
  local max_allowed_shrunk=$((EXPANDED_SIZE - min_expected_savings))
  assert_lt "$SHRUNK_SIZE" "$max_allowed_shrunk" "Shrunk ${DISTRO_ID} image is at least 1 GiB smaller than expanded image"

  local orig_plus_slack=$((ORIG_SIZE + 512 * 1024 * 1024))
  assert_lt "$SHRUNK_SIZE" "$orig_plus_slack" "Shrunk ${DISTRO_ID} image is back close to original pre-shrunk image size"

  # 2. Valid partition table & no trailing unpartitioned space
  local parted_rc=0
  parted -ms "$WORK_IMG" unit B print >/dev/null 2>&1 || parted_rc=$?
  assert_eq 0 "$parted_rc" "parted -ms reports valid partition table (${DISTRO_ID})"

  if has_no_trailing_free_space "$WORK_IMG"; then
    log_pass "No trailing unpartitioned free space at end of ${DISTRO_ID} image"
  else
    log_fail "Unexpected trailing unpartitioned free space at end of ${DISTRO_ID} image"
  fi

  # 3. Disk ID / PTUUID preserved (issue #255)
  local shrunk_disk_id=""
  shrunk_disk_id="$(get_disk_id "$WORK_IMG" || true)"
  assert_eq "$ORIG_DISK_ID" "$shrunk_disk_id" "Disk ID / PTUUID preserved across shrink (${DISTRO_ID}, issue #255)"

  # 4. Boot partition (when present) byte-for-byte identical
  if [[ -n "$BOOT_PARTNUM" ]]; then
    local shrunk_boot_sha256=""
    shrunk_boot_sha256="$(get_part_sha256 "$WORK_IMG" "$BOOT_PARTNUM" || true)"
    assert_eq "$ORIG_BOOT_SHA256" "$shrunk_boot_sha256" "Boot partition p${BOOT_PARTNUM} byte-for-byte SHA256 unchanged (${DISTRO_ID})"
    if [[ -n "$ORIG_BOOT_LABEL" ]]; then
      local shrunk_boot_label=""
      shrunk_boot_label="$(get_part_label "$WORK_IMG" "$BOOT_PARTNUM" || true)"
      assert_eq "$ORIG_BOOT_LABEL" "$shrunk_boot_label" "Boot partition filesystem label preserved ('${ORIG_BOOT_LABEL}')"
    fi
  fi

  # 5. Root partition passes e2fsck -fn cleanly
  local e2fsck_rc=0
  check_ext_fs "$WORK_IMG" "$ROOT_PARTNUM" || e2fsck_rc=$?
  assert_eq 0 "$e2fsck_rc" "Root partition p${ROOT_PARTNUM} passes e2fsck -fn with exit code 0 (${DISTRO_ID})"

  # 6. Root partition filesystem label preserved (important for LABEL=writable / LABEL=armbi_root)
  if [[ -n "$ORIG_ROOT_LABEL" ]]; then
    local shrunk_root_label=""
    shrunk_root_label="$(get_part_label "$WORK_IMG" "$ROOT_PARTNUM" || true)"
    assert_eq "$ORIG_ROOT_LABEL" "$shrunk_root_label" "Root partition filesystem label preserved ('${ORIG_ROOT_LABEL}')"
  fi

  # 7. Mount boot partition read-only (when present) and run distro-aware boot checks
  if [[ -n "$BOOT_PARTNUM" ]]; then
    local boot_loop="" mnt_boot="$WORKDIR/mnt-boot-ro"
    mkdir -p "$mnt_boot"
    boot_loop="$(attach_part_loop "$WORK_IMG" "$BOOT_PARTNUM")" || {
      log_fail "Failed to attach loop device for boot partition p${BOOT_PARTNUM}"
      return 1
    }
    if ! mount -o ro "$boot_loop" "$mnt_boot"; then
      detach_loop "$boot_loop"
      log_fail "Failed to mount boot partition p${BOOT_PARTNUM} read-only"
      return 1
    fi
    register_mount "$mnt_boot"

    case "$DISTRO_ID" in
      pios)
        assert_file_exists "$mnt_boot/config.txt" "Pi OS boot partition contains config.txt"
        assert_file_exists "$mnt_boot/cmdline.txt" "Pi OS boot partition contains cmdline.txt"
        if [[ -f "$mnt_boot/cmdline.txt" ]]; then
          local cmdline_content partuuid_token partuuid_val partuuid_disk
          cmdline_content="$(cat "$mnt_boot/cmdline.txt")"
          assert_contains "$cmdline_content" "root=PARTUUID=" "Pi OS cmdline.txt specifies root=PARTUUID="
          partuuid_token="$(grep -oE 'root=PARTUUID=[^[:space:]]+' "$mnt_boot/cmdline.txt" | head -n 1 || true)"
          partuuid_val="${partuuid_token#root=PARTUUID=}"
          partuuid_disk="$(printf '%s' "${partuuid_val%-*}" | tr '[:upper:]' '[:lower:]')"
          assert_eq "$shrunk_disk_id" "$partuuid_disk" "Pi OS cmdline.txt root=PARTUUID prefix matches shrunk disk ID ($shrunk_disk_id)"
        fi
        ;;
      ubuntu)
        assert_file_exists "$mnt_boot/config.txt" "Ubuntu boot partition contains config.txt"
        assert_file_exists "$mnt_boot/cmdline.txt" "Ubuntu boot partition contains cmdline.txt"
        if [[ -f "$mnt_boot/cmdline.txt" ]]; then
          local cmdline_content
          cmdline_content="$(cat "$mnt_boot/cmdline.txt")"
          assert_contains "$cmdline_content" "root=LABEL=writable" "Ubuntu cmdline.txt specifies root=LABEL=writable"
        fi
        ;;
      dietpi)
        assert_file_exists "$mnt_boot/cmdline.txt" "DietPi boot partition contains cmdline.txt"
        if [[ -f "$mnt_boot/cmdline.txt" ]]; then
          local cmdline_content partuuid_token partuuid_val partuuid_disk
          cmdline_content="$(cat "$mnt_boot/cmdline.txt")"
          assert_contains "$cmdline_content" "root=PARTUUID=" "DietPi cmdline.txt specifies root=PARTUUID="
          partuuid_token="$(grep -oE 'root=PARTUUID=[^[:space:]]+' "$mnt_boot/cmdline.txt" | head -n 1 || true)"
          partuuid_val="${partuuid_token#root=PARTUUID=}"
          partuuid_disk="$(printf '%s' "${partuuid_val%-*}" | tr '[:upper:]' '[:lower:]')"
          assert_eq "$shrunk_disk_id" "$partuuid_disk" "DietPi cmdline.txt root=PARTUUID prefix matches shrunk disk ID ($shrunk_disk_id)"
        fi
        ;;
      armbian)
        assert_file_exists "$mnt_boot/cmdline.txt" "Armbian boot partition contains cmdline.txt"
        if [[ -f "$mnt_boot/cmdline.txt" ]]; then
          local cmdline_content
          cmdline_content="$(cat "$mnt_boot/cmdline.txt")"
          assert_contains "$cmdline_content" "root=LABEL=armbi_root" "Armbian cmdline.txt specifies root=LABEL=armbi_root"
        fi
        ;;
      void)
        assert_file_exists "$mnt_boot/cmdline.txt" "Void Linux boot partition contains cmdline.txt"
        if [[ -f "$mnt_boot/cmdline.txt" ]]; then
          local cmdline_content partuuid_token partuuid_val partuuid_disk
          cmdline_content="$(cat "$mnt_boot/cmdline.txt")"
          assert_contains "$cmdline_content" "root=PARTUUID=" "Void Linux cmdline.txt specifies root=PARTUUID="
          partuuid_token="$(grep -oE 'root=PARTUUID=[^[:space:]]+' "$mnt_boot/cmdline.txt" | head -n 1 || true)"
          partuuid_val="${partuuid_token#root=PARTUUID=}"
          partuuid_disk="$(printf '%s' "${partuuid_val%-*}" | tr '[:upper:]' '[:lower:]')"
          assert_eq "$shrunk_disk_id" "$partuuid_disk" "Void Linux cmdline.txt root=PARTUUID prefix matches shrunk disk ID ($shrunk_disk_id)"
        fi
        ;;
    esac

    unmount_dir "$mnt_boot"
    detach_loop "$boot_loop"
  fi

  # 8. Mount root partition read-only: verify rootfs, fstab, sentinel, zero-file cleanup, systemd auto-expand
  local root_loop="" mnt_root="$WORKDIR/mnt-root-ro"
  mkdir -p "$mnt_root"
  root_loop="$(attach_part_loop "$WORK_IMG" "$ROOT_PARTNUM")" || {
    log_fail "Failed to attach loop device for root partition p${ROOT_PARTNUM}"
    return 1
  }
  if ! mount -o ro "$root_loop" "$mnt_root"; then
    detach_loop "$root_loop"
    log_fail "Failed to mount root partition p${ROOT_PARTNUM} read-only"
    return 1
  fi
  register_mount "$mnt_root"

  assert_file_exists "$mnt_root/etc/os-release" "Root partition contains /etc/os-release (${DISTRO_ID})"
  if [[ -f "$mnt_root/etc/os-release" ]]; then
    local pretty_name
    pretty_name="$(awk -F= '/^PRETTY_NAME=/ {gsub(/"/, "", $2); print $2; exit}' "$mnt_root/etc/os-release" || true)"
    [[ -n "$pretty_name" ]] && log_info "Verified OS image: $pretty_name"
  fi

  assert_file_exists "$mnt_root/etc/fstab" "Root partition contains /etc/fstab (${DISTRO_ID})"
  if [[ "$DISTRO_ID" == "ubuntu" && -f "$mnt_root/etc/fstab" ]]; then
    assert_contains "$(cat "$mnt_root/etc/fstab")" "LABEL=writable" "Ubuntu /etc/fstab mounts root via LABEL=writable"
    if ! _rootfs_has_cmd "$mnt_root" "raspi-config"; then
      log_pass "Ubuntu rootfs has no raspi-config (verifies non-Pi-OS systemd path)"
    fi
  elif [[ "$DISTRO_ID" == "dietpi" ]]; then
    if ! _rootfs_has_cmd "$mnt_root" "growpart" && ! _rootfs_has_cmd "$mnt_root" "raspi-config"; then
      log_pass "DietPi rootfs has neither growpart nor raspi-config (Tier 3 exercises sfdisk/parted fallback)"
    else
      log_warn "DietPi unexpectedly has growpart or raspi-config installed"
    fi
  elif [[ "$DISTRO_ID" == "armbian" ]]; then
    if ! _rootfs_has_cmd "$mnt_root" "growpart"; then
      log_pass "Armbian rootfs has no growpart (Tier 3 exercises sfdisk/parted fallback)"
    fi
  fi

  assert_file_exists "$mnt_root/$SENTINEL_REL_PATH" "Sentinel file /$SENTINEL_REL_PATH exists after shrink (${DISTRO_ID})"
  if [[ -f "$mnt_root/$SENTINEL_REL_PATH" ]]; then
    local actual_sentinel_sha
    actual_sentinel_sha="$(sha256sum "$mnt_root/$SENTINEL_REL_PATH" | awk '{print $1}')"
    assert_eq "$SENTINEL_SHA256" "$actual_sentinel_sha" "Sentinel file SHA256 intact after shrink (${DISTRO_ID})"
  fi

  assert_file_not_exists "$mnt_root/PiShrink_zero_file" "Temporary PiShrink_zero_file was removed (${DISTRO_ID})"

  local autoexpand_mode
  autoexpand_mode="$(get_distro_autoexpand_mode "$DISTRO_ID")"
  if [[ "$autoexpand_mode" == "rc.local" ]]; then
    # Verify legacy /etc/rc.local fallback branch ran cleanly (no systemd unit created)
    local pishrink_log_text=""
    [[ -f "$PISHRINK_LOG_FILE" ]] && pishrink_log_text="$(cat "$PISHRINK_LOG_FILE")"
    assert_contains "$pishrink_log_text" "Systemd not detected in image, falling back to legacy /etc/rc.local autoexpand" \
      "pishrink.sh logged legacy /etc/rc.local fallback (${DISTRO_ID})"

    assert_file_exists "$mnt_root/etc/rc.local.bak" "Legacy auto-expand backed up original /etc/rc.local to /etc/rc.local.bak (${DISTRO_ID})"
    if [[ -f "$mnt_root/etc/rc.local.bak" ]]; then
      local bak_sha
      bak_sha="$(sha256sum "$mnt_root/etc/rc.local.bak" | awk '{print $1}')"
      assert_eq "$ORIG_RCLOCAL_SHA256" "$bak_sha" "/etc/rc.local.bak matches original /etc/rc.local SHA256 (${DISTRO_ID})"
    fi

    assert_file_exists "$mnt_root/etc/rc.local" "Legacy auto-expand created new /etc/rc.local (${DISTRO_ID})"
    if [[ -f "$mnt_root/etc/rc.local" ]]; then
      if [[ -x "$mnt_root/etc/rc.local" ]]; then
        log_pass "New /etc/rc.local is executable (${DISTRO_ID})"
      else
        log_fail "New /etc/rc.local is not executable (${DISTRO_ID})"
      fi
      assert_contains "$(cat "$mnt_root/etc/rc.local")" "## PiShrink https://github.com/Drewsif/PiShrink ##" \
        "New /etc/rc.local contains PiShrink auto-expand marker (${DISTRO_ID})"
      if sh -n "$mnt_root/etc/rc.local"; then
        log_pass "New /etc/rc.local passes sh -n syntax check (${DISTRO_ID})"
      else
        log_fail "New /etc/rc.local failed sh -n syntax check (${DISTRO_ID})"
      fi
      if bash -n "$mnt_root/etc/rc.local"; then
        log_pass "New /etc/rc.local passes bash -n syntax check (${DISTRO_ID})"
      else
        log_fail "New /etc/rc.local failed bash -n syntax check (${DISTRO_ID})"
      fi
    fi

    assert_file_exists "$mnt_root/usr/local/sbin/pishrink-expand.sh" \
      "Unified /usr/local/sbin/pishrink-expand.sh installed on non-systemd distro (${DISTRO_ID})"
    if [[ -f "$mnt_root/usr/local/sbin/pishrink-expand.sh" ]]; then
      if [[ -x "$mnt_root/usr/local/sbin/pishrink-expand.sh" ]]; then
        log_pass "/usr/local/sbin/pishrink-expand.sh is executable (${DISTRO_ID})"
      else
        log_fail "/usr/local/sbin/pishrink-expand.sh is not executable (${DISTRO_ID})"
      fi
      if bash -n "$mnt_root/usr/local/sbin/pishrink-expand.sh"; then
        log_pass "/usr/local/sbin/pishrink-expand.sh passes bash -n syntax check (${DISTRO_ID})"
      else
        log_fail "/usr/local/sbin/pishrink-expand.sh failed bash -n syntax check (${DISTRO_ID})"
      fi
    fi

    assert_file_not_exists "$mnt_root/etc/systemd/system/pishrink-expand.service" \
      "No systemd pishrink-expand.service created on non-systemd distro (${DISTRO_ID})"
    assert_file_not_exists "$mnt_root/etc/systemd/system/sysinit.target.wants/pishrink-expand.service" \
      "No systemd sysinit.target.wants symlink created on non-systemd distro (${DISTRO_ID})"
  else
    if verify_systemd_autoexpand "$mnt_root"; then
      log_pass "Systemd auto-expand payload installed and valid (${DISTRO_ID}, issue #339)"
    else
      log_fail "Systemd auto-expand payload verification failed (${DISTRO_ID}, issue #339)"
    fi
  fi

  unmount_dir "$mnt_root"
  detach_loop "$root_loop"
}

phase_handoff_to_tier3() {
  if [[ -z "${PISHRINK_TIER2_OUTPUT_IMG:-}" ]]; then
    return 0
  fi

  if ! distro_supports_tier3 "$DISTRO_ID"; then
    log_info "Skipping Tier 3 image handoff for ${DISTRO_ID} (Tier 3 QEMU boot disabled for ${DISTRO_ID})"
    return 0
  fi

  if (( FAIL_COUNT > 0 )); then
    log_warn "Skipping Tier 3 handoff for ${DISTRO_ID} because Tier 2 recorded $FAIL_COUNT failure(s)"
    return 1
  fi

  local out_dir
  out_dir="$(dirname "$PISHRINK_TIER2_OUTPUT_IMG")"
  mkdir -p "$out_dir"

  log_info "Saving verified shrunk ${DISTRO_ID} image for Tier 3 -> $PISHRINK_TIER2_OUTPUT_IMG"
  if mv -f "$WORK_IMG" "$PISHRINK_TIER2_OUTPUT_IMG"; then
    log_pass "Handed off verified shrunk ${DISTRO_ID} image to $PISHRINK_TIER2_OUTPUT_IMG (sentinel: /$SENTINEL_REL_PATH)"
  else
    log_fail "Failed to save verified shrunk ${DISTRO_ID} image to $PISHRINK_TIER2_OUTPUT_IMG"
    return 1
  fi
}

main() {
  log_info "Starting Tier 2 [${DISTRO_ID}]: ${DISTRO_NAME}"

  if ! run_test "Prerequisites & environment (${DISTRO_ID})" require_root_and_tools; then
    print_summary "Tier 2 (${DISTRO_ID}: ${DISTRO_NAME})"
    exit 1
  fi

  if ! run_test "Acquire & cache official ${DISTRO_ID} image" phase_acquire_image; then
    print_summary "Tier 2 (${DISTRO_ID}: ${DISTRO_NAME})"
    exit 1
  fi

  if ! run_test "Decompress ${DISTRO_ID} image & record baseline metrics" phase_decompress_and_baseline; then
    print_summary "Tier 2 (${DISTRO_ID}: ${DISTRO_NAME})"
    exit 1
  fi

  if ! run_test "Simulate SD card dump (+${EXPAND_MIB} MiB & dirty ${DIRTY_MIB} MiB)" phase_simulate_sd_card_dump; then
    print_summary "Tier 2 (${DISTRO_ID}: ${DISTRO_NAME})"
    exit 1
  fi

  if ! run_test "Shrink expanded ${DISTRO_ID} image with pishrink.sh -n" phase_run_pishrink; then
    print_summary "Tier 2 (${DISTRO_ID}: ${DISTRO_NAME})"
    exit 1
  fi

  run_test "Verify shrunk ${DISTRO_ID} image integrity & auto-expand" phase_verify_shrunk_image || true

  if [[ -n "${PISHRINK_TIER2_OUTPUT_IMG:-}" ]]; then
    run_test "Handoff verified shrunk ${DISTRO_ID} image to Tier 3" phase_handoff_to_tier3 || true
  fi

  print_summary "Tier 2 (${DISTRO_ID}: ${DISTRO_NAME})"
}

main "$@"
