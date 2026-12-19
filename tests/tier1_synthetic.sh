#!/usr/bin/env bash
# Tier 1: Fast lint and synthetic disk image test suite for PiShrink.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

WORKDIR="$(make_workdir "pishrink-tier1")"
SENTINEL_CONTENT="pishrink-tier1-sentinel-v1-deterministic-payload"
SENTINEL_SHA256="$(printf '%s\n' "$SENTINEL_CONTENT" | sha256sum | awk '{print $1}')"
RCLOCAL_ORIG_CONTENT=$'#!/bin/sh -e\n# Original rc.local for PiShrink test\necho "original rc.local"\nexit 0\n'
RCLOCAL_ORIG_SHA256="$(printf '%s' "$RCLOCAL_ORIG_CONTENT" | sha256sum | awk '{print $1}')"

# Template paths created once for fast sparse copies across tests
BASE_2PART_SYSTEMD_IMG=""
BASE_1PART_FAST_IMG=""

# ---------------------------------------------------------------------------
# Helpers for building and inspecting synthetic images (always under /tmp)
# ---------------------------------------------------------------------------

populate_ext4_root() {
  local img="$1"
  local partnum="$2"
  local variant="$3" # systemd | rclocal | rclocal-with-systemd-dirs | minimal

  local loop mnt
  loop="$(attach_part_loop "$img" "$partnum")" || return 1
  mkfs.ext4 -q -F -b 4096 "$loop" || { detach_loop "$loop"; return 1; }

  mnt="$(mktemp -d "$WORKDIR/mnt.XXXXXX")"
  register_mount "$mnt"
  mount "$loop" "$mnt" || { unmount_dir "$mnt"; detach_loop "$loop"; return 1; }

  mkdir -p "$mnt/etc" "$mnt/var" "$mnt/usr/local/sbin"
  printf '%s\n' "$SENTINEL_CONTENT" > "$mnt/etc/pishrink-test-sentinel"

  # Write a deterministic ~4 MiB non-zero payload so resize2fs relocates real data
  dd if=/dev/zero bs=1M count=4 status=none | tr '\0' 'P' > "$mnt/var/test-payload.bin"
  # Write and remove an ~8 MiB file to dirty free blocks for zeroing verification
  dd if=/dev/zero bs=1M count=8 status=none | tr '\0' 'Z' > "$mnt/var/dirty-temp.bin"
  sync
  rm -f "$mnt/var/dirty-temp.bin"

  case "$variant" in
    systemd)
      mkdir -p "$mnt/etc/systemd/system" "$mnt/etc/systemd/system/sysinit.target.wants" "$mnt/usr/lib/systemd"
      printf '#!/bin/sh\nexit 0\n' > "$mnt/usr/lib/systemd/systemd"
      chmod 755 "$mnt/usr/lib/systemd/systemd"
      printf 'PRETTY_NAME="PiShrink Synthetic Test OS"\n' > "$mnt/etc/os-release"
      ;;
    rclocal)
      printf '%s' "$RCLOCAL_ORIG_CONTENT" > "$mnt/etc/rc.local"
      chmod 755 "$mnt/etc/rc.local"
      ;;
    rclocal-with-systemd-dirs)
      mkdir -p "$mnt/etc/systemd/system" "$mnt/usr/lib/systemd/system"
      printf '[Unit]\nDescription=Dummy local unit on non-systemd distro\n' > "$mnt/etc/systemd/system/dummy.service"
      printf '[Unit]\nDescription=Dummy package unit on non-systemd distro\n' > "$mnt/usr/lib/systemd/system/dummy.service"
      printf '%s' "$RCLOCAL_ORIG_CONTENT" > "$mnt/etc/rc.local"
      chmod 755 "$mnt/etc/rc.local"
      ;;
    minimal)
      printf 'pishrink-minimal\n' > "$mnt/etc/hostname"
      ;;
    *)
      log_warn "Unknown rootfs variant: $variant"
      unmount_dir "$mnt"
      detach_loop "$loop"
      return 1
      ;;
  esac

  sync
  unmount_dir "$mnt"
  detach_loop "$loop"
}

populate_fat32_boot() {
  local img="$1"
  local partnum="$2"
  local disk_id
  disk_id="$(get_disk_id "$img")" || return 1

  local loop mnt
  loop="$(attach_part_loop "$img" "$partnum")" || return 1
  mkfs.vfat -F 32 -n BOOT "$loop" >/dev/null || { detach_loop "$loop"; return 1; }

  mnt="$(mktemp -d "$WORKDIR/bootmnt.XXXXXX")"
  register_mount "$mnt"
  mount "$loop" "$mnt" || { unmount_dir "$mnt"; detach_loop "$loop"; return 1; }

  printf 'arm_64bit=1\n' > "$mnt/config.txt"
  printf 'console=serial0,115200 root=PARTUUID=%s-02 rootfstype=ext4 rootwait\n' "$disk_id" > "$mnt/cmdline.txt"

  sync
  unmount_dir "$mnt"
  detach_loop "$loop"
}

# Creates a 112 MiB MBR image: p1=36MiB FAT32 boot, p2=~75MiB ext4 root.
create_2part_mbr_img() {
  local img="$1"
  local variant="${2:-systemd}"
  local size_mb="${3:-112}"

  rm -f "$img"
  truncate -s "${size_mb}M" "$img"
  parted -s "$img" mklabel msdos
  parted -s "$img" mkpart primary fat32 1MiB 37MiB
  parted -s "$img" mkpart primary ext4 37MiB 100%

  populate_fat32_boot "$img" 1
  populate_ext4_root "$img" 2 "$variant"
}

# Creates an 80 MiB single-partition MBR image: p1=ext4 root only.
create_1part_mbr_img() {
  local img="$1"
  local size_mb="${2:-80}"

  rm -f "$img"
  truncate -s "${size_mb}M" "$img"
  parted -s "$img" mklabel msdos
  parted -s "$img" mkpart primary ext4 1MiB 100%

  populate_ext4_root "$img" 1 "systemd"
}

# Creates a 120 MiB MBR image: p1=primary FAT32, p2=extended, p5=logical ext4.
create_logical_mbr_img() {
  local img="$1"
  local size_mb="${2:-120}"

  rm -f "$img"
  truncate -s "${size_mb}M" "$img"
  parted -s "$img" mklabel msdos
  parted -s "$img" mkpart primary fat32 1MiB 37MiB
  parted -s "$img" mkpart extended 37MiB 100%
  parted -s "$img" mkpart logical ext4 38MiB 100%

  populate_fat32_boot "$img" 1
  populate_ext4_root "$img" 5 "systemd"
}

ensure_base_2part_template() {
  if [[ -z "$BASE_2PART_SYSTEMD_IMG" || ! -f "$BASE_2PART_SYSTEMD_IMG" ]]; then
    BASE_2PART_SYSTEMD_IMG="$WORKDIR/template-2part-systemd.img"
    log_info "Creating reusable 2-partition systemd template image..."
    create_2part_mbr_img "$BASE_2PART_SYSTEMD_IMG" "systemd" 112
  fi
}

clone_2part_template() {
  local dest="$1"
  ensure_base_2part_template
  cp --sparse=always "$BASE_2PART_SYSTEMD_IMG" "$dest"
}

# Small reusable 24 MiB 1-partition ext4 template for fast CLI/compression/combo tests.
ensure_fast_1part_template() {
  if [[ -z "$BASE_1PART_FAST_IMG" || ! -f "$BASE_1PART_FAST_IMG" ]]; then
    BASE_1PART_FAST_IMG="$WORKDIR/template-1part-fast.img"
    log_info "Creating reusable small 1-partition ext4 template image..."
    rm -f "$BASE_1PART_FAST_IMG"
    truncate -s 24M "$BASE_1PART_FAST_IMG"
    parted -s "$BASE_1PART_FAST_IMG" mklabel msdos
    parted -s "$BASE_1PART_FAST_IMG" mkpart primary ext4 1MiB 100%

    local loop mnt
    loop="$(attach_part_loop "$BASE_1PART_FAST_IMG" 1)" || return 1
    mkfs.ext4 -q -F -b 4096 "$loop" || { detach_loop "$loop"; return 1; }

    mnt="$(mktemp -d "$WORKDIR/fastmnt.XXXXXX")"
    register_mount "$mnt"
    mount "$loop" "$mnt" || { unmount_dir "$mnt"; detach_loop "$loop"; return 1; }

    mkdir -p "$mnt/etc" "$mnt/var"
    printf '%s\n' "$SENTINEL_CONTENT" > "$mnt/etc/pishrink-test-sentinel"
    dd if=/dev/zero bs=1M count=1 status=none | tr '\0' 'F' > "$mnt/var/fast-payload.bin"
    sync

    unmount_dir "$mnt"
    detach_loop "$loop"
  fi
}

clone_fast_1part_template() {
  local dest="$1"
  ensure_fast_1part_template
  cp --sparse=always "$BASE_1PART_FAST_IMG" "$dest"
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="${3:-assert_not_contains}"
  if [[ "$haystack" != *"$needle"* ]]; then
    log_pass "$msg"
    return 0
  else
    log_fail "$msg (did not expect output to contain: '$needle')"
    return 1
  fi
}

# Mounts ext4 partition <partnum> read-only, verifies sentinel SHA256 and
# absence of PiShrink_zero_file, and optionally runs a callback function on $mnt.
verify_ext4_contents() {
  local img="$1"
  local partnum="$2"
  local label="$3"
  local callback="${4:-}"

  local loop mnt
  loop="$(attach_part_loop "$img" "$partnum")" || {
    log_fail "$label: failed to attach loop for partition $partnum"
    return 1
  }
  mnt="$(mktemp -d "$WORKDIR/verify.XXXXXX")"
  register_mount "$mnt"

  if ! mount -o ro "$loop" "$mnt"; then
    log_fail "$label: failed to mount partition $partnum read-only"
    unmount_dir "$mnt"
    detach_loop "$loop"
    return 1
  fi

  if [[ -f "$mnt/etc/pishrink-test-sentinel" ]]; then
    local actual_sha
    actual_sha="$(sha256sum "$mnt/etc/pishrink-test-sentinel" | awk '{print $1}')"
    assert_eq "$SENTINEL_SHA256" "$actual_sha" "$label: sentinel SHA256 intact"
  else
    log_fail "$label: missing /etc/pishrink-test-sentinel"
  fi

  assert_file_not_exists "$mnt/PiShrink_zero_file" "$label: PiShrink_zero_file removed"

  if [[ -n "$callback" ]]; then
    "$callback" "$mnt" "$label"
  fi

  unmount_dir "$mnt"
  detach_loop "$loop"
}

_cb_verify_systemd() {
  local mnt="$1"
  local label="$2"
  if verify_systemd_autoexpand "$mnt"; then
    log_pass "$label: systemd auto-expand payload verified"
  else
    log_fail "$label: systemd auto-expand payload verification failed"
  fi
}

_cb_verify_no_systemd() {
  local mnt="$1"
  local label="$2"
  assert_file_not_exists "$mnt/etc/systemd/system/pishrink-expand.service" "$label: pishrink-expand.service not installed"
  assert_file_not_exists "$mnt/etc/systemd/system/sysinit.target.wants/pishrink-expand.service" "$label: pishrink-expand.service symlink not installed"
  assert_file_not_exists "$mnt/usr/local/sbin/pishrink-expand.sh" "$label: pishrink-expand.sh not installed"
}

_cb_verify_rclocal() {
  local mnt="$1"
  local label="$2"
  assert_file_exists "$mnt/etc/rc.local.bak" "$label: /etc/rc.local.bak backup created"
  if [[ -f "$mnt/etc/rc.local.bak" ]]; then
    local bak_sha
    bak_sha="$(sha256sum "$mnt/etc/rc.local.bak" | awk '{print $1}')"
    assert_eq "$RCLOCAL_ORIG_SHA256" "$bak_sha" "$label: /etc/rc.local.bak preserves original content"
  fi
  assert_file_exists "$mnt/etc/rc.local" "$label: new /etc/rc.local installed"
  if [[ -x "$mnt/etc/rc.local" ]]; then
    log_pass "$label: /etc/rc.local is executable"
  else
    log_fail "$label: /etc/rc.local is not executable"
  fi
  local rc_content=""
  rc_content="$(cat "$mnt/etc/rc.local" 2>/dev/null || true)"
  assert_contains "$rc_content" "## PiShrink https://github.com/Drewsif/PiShrink ##" "$label: /etc/rc.local contains PiShrink header"
  if [[ -f "$mnt/etc/rc.local" ]]; then
    if sh -n "$mnt/etc/rc.local"; then
      log_pass "$label: /etc/rc.local passes sh -n syntax check"
    else
      log_fail "$label: /etc/rc.local failed sh -n syntax check"
    fi
    if bash -n "$mnt/etc/rc.local"; then
      log_pass "$label: /etc/rc.local passes bash -n syntax check"
    else
      log_fail "$label: /etc/rc.local failed bash -n syntax check"
    fi
  fi
  assert_file_exists "$mnt/usr/local/sbin/pishrink-expand.sh" "$label: unified /usr/local/sbin/pishrink-expand.sh installed"
  if [[ -f "$mnt/usr/local/sbin/pishrink-expand.sh" ]]; then
    if [[ -x "$mnt/usr/local/sbin/pishrink-expand.sh" ]]; then
      log_pass "$label: /usr/local/sbin/pishrink-expand.sh is executable"
    else
      log_fail "$label: /usr/local/sbin/pishrink-expand.sh is not executable"
    fi
    if bash -n "$mnt/usr/local/sbin/pishrink-expand.sh"; then
      log_pass "$label: /usr/local/sbin/pishrink-expand.sh passes bash -n syntax check"
    else
      log_fail "$label: /usr/local/sbin/pishrink-expand.sh failed bash -n syntax check"
    fi
  fi
  assert_file_not_exists "$mnt/etc/systemd/system/pishrink-expand.service" "$label: pishrink-expand.service not installed"
  assert_file_not_exists "$mnt/etc/systemd/system/sysinit.target.wants/pishrink-expand.service" "$label: pishrink-expand.service symlink not installed"
}

_cb_verify_rclocal_rolled_back() {
  local mnt="$1"
  local label="$2"
  assert_file_not_exists "$mnt/etc/rc.local.bak" "$label: /etc/rc.local.bak removed after rollback"
  assert_file_exists "$mnt/etc/rc.local" "$label: original /etc/rc.local restored"
  if [[ -f "$mnt/etc/rc.local" ]]; then
    local actual_sha
    actual_sha="$(sha256sum "$mnt/etc/rc.local" | awk '{print $1}')"
    assert_eq "$RCLOCAL_ORIG_SHA256" "$actual_sha" "$label: restored /etc/rc.local matches original SHA256"
  fi
  _cb_verify_no_systemd "$mnt" "$label"
}

_cb_verify_rclocal_untouched() {
  local mnt="$1"
  local label="$2"
  assert_file_not_exists "$mnt/etc/rc.local.bak" "$label: /etc/rc.local.bak not created"
  assert_file_exists "$mnt/etc/rc.local" "$label: original /etc/rc.local still present"
  if [[ -f "$mnt/etc/rc.local" ]]; then
    local actual_sha
    actual_sha="$(sha256sum "$mnt/etc/rc.local" | awk '{print $1}')"
    assert_eq "$RCLOCAL_ORIG_SHA256" "$actual_sha" "$label: /etc/rc.local SHA256 untouched"
  fi
  _cb_verify_no_systemd "$mnt" "$label"
}

# ---------------------------------------------------------------------------
# 1. Lint tests
# ---------------------------------------------------------------------------

test_lint_pishrink_syntax() {
  if bash -n "$PISHRINK_SH"; then
    log_pass "bash -n passed on pishrink.sh"
  else
    log_fail "bash -n failed on pishrink.sh"
  fi
}

test_lint_no_crlf() {
  if LC_ALL=C grep -q $'\r' "$PISHRINK_SH"; then
    log_fail "pishrink.sh contains CRLF line endings (issue #347)"
  else
    log_pass "pishrink.sh has clean LF line endings (no CR bytes)"
  fi
}

test_lint_embedded_expand_script() {
  local extracted="$WORKDIR/extracted-pishrink-expand.sh"
  awk "/<<'EOFEXPAND'/{flag=1; next} /^EOFEXPAND$/{flag=0} flag" "$PISHRINK_SH" > "$extracted"
  if [[ ! -s "$extracted" ]]; then
    log_fail "Failed to extract embedded pishrink-expand.sh from pishrink.sh"
    return 1
  fi
  if bash -n "$extracted"; then
    log_pass "bash -n passed on extracted embedded pishrink-expand.sh"
  else
    log_fail "bash -n failed on extracted embedded pishrink-expand.sh"
  fi
}

# ---------------------------------------------------------------------------
# 2. Standard 2-partition MBR tests (in-place, idempotency, copy mode)
# ---------------------------------------------------------------------------

SHRUNK_2PART_IMG=""

test_2part_inplace_shrink() {
  local img="$WORKDIR/2part-inplace.img"
  clone_2part_template "$img"

  local orig_size orig_disk_id orig_p1_sha
  orig_size="$(stat -c %s "$img")"
  orig_disk_id="$(get_disk_id "$img")"
  orig_p1_sha="$(get_part_sha256 "$img" 1)"

  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "2-part in-place shrink exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  local new_size new_disk_id new_p1_sha
  new_size="$(stat -c %s "$img")"
  new_disk_id="$(get_disk_id "$img")"
  new_p1_sha="$(get_part_sha256 "$img" 1)"

  # Original is 112 MiB (36 MiB boot + ~75 MiB root with ~4 MiB data); should shrink by >25 MiB
  assert_lt "$new_size" "$((orig_size - 25 * 1024 * 1024))" "2-part image shrank significantly"
  assert_eq "$orig_p1_sha" "$new_p1_sha" "p1 FAT32 boot partition byte-for-byte SHA256 unchanged"
  assert_eq "$orig_disk_id" "$new_disk_id" "MBR disk ID / PARTUUID preserved (issue #255)"

  if has_no_trailing_free_space "$img"; then
    log_pass "no trailing unpartitioned space after truncation"
  else
    log_fail "unexpected trailing unpartitioned space remains in image"
  fi

  if check_ext_fs "$img" 2; then
    log_pass "e2fsck -fn passed on shrunk p2"
  else
    log_fail "e2fsck -fn failed on shrunk p2"
  fi

  verify_ext4_contents "$img" 2 "2-part in-place" "_cb_verify_systemd"
  SHRUNK_2PART_IMG="$img"
}

test_2part_idempotency() {
  local img="$WORKDIR/2part-idempotent.img"
  if [[ -n "$SHRUNK_2PART_IMG" && -f "$SHRUNK_2PART_IMG" ]]; then
    cp --sparse=always "$SHRUNK_2PART_IMG" "$img"
  else
    clone_2part_template "$img"
    "$PISHRINK_SH" -n "$img" >/dev/null 2>&1 || true
  fi

  # First immediate re-run with -n (tests re-running on already-shrunk image with autoexpand present)
  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "re-running pishrink.sh -n on already-shrunk image exits 0"
  if check_ext_fs "$img" 2; then
    log_pass "e2fsck -fn passed after idempotent re-run"
  else
    log_fail "e2fsck -fn failed after idempotent re-run"
  fi
  verify_ext4_contents "$img" 2 "idempotency re-run" "_cb_verify_systemd"

  # Prepare an image already at exact resize2fs -P minimum size so we deterministically
  # exercise the "Filesystem already shrunk to smallest size" branch in pishrink.sh.
  # Run with -s because a 0-free-block filesystem cannot rewrite autoexpand files.
  local min_img="$WORKDIR/2part-minsize.img"
  cp --sparse=always "$img" "$min_img"
  local loop cur_blocks min_blocks i
  loop="$(attach_part_loop "$min_img" 2)"
  for i in 1 2 3 4 5; do
    e2fsck -pf "$loop" >/dev/null 2>&1 || true
    cur_blocks="$(tune2fs -l "$loop" | awk -F: '/^Block count:/ {gsub(/ /, "", $2); print $2}')"
    min_blocks="$(resize2fs -P "$loop" 2>/dev/null | awk -F: '{gsub(/ /, "", $2); print $2}')"
    if [[ -n "$cur_blocks" && "$cur_blocks" == "$min_blocks" ]]; then
      break
    fi
    resize2fs "$loop" "$min_blocks" >/dev/null 2>&1 || true
  done
  detach_loop "$loop"

  rc=0
  out="$("$PISHRINK_SH" -n -s "$min_img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "pishrink.sh -n -s on minsize-shrunk image exits 0"
  assert_contains "$out" "Filesystem already shrunk to smallest size" \
    "reached 'Filesystem already shrunk to smallest size' code path"

  if check_ext_fs "$min_img" 2; then
    log_pass "e2fsck -fn passed after already-shrunk path"
  else
    log_fail "e2fsck -fn failed after already-shrunk path"
  fi

  verify_ext4_contents "$min_img" 2 "idempotency minsize" "_cb_verify_systemd"
}

test_2part_copy_mode() {
  local src="$WORKDIR/copy-src.img"
  local dst="$WORKDIR/copy-dst.img"
  clone_2part_template "$src"

  local src_size_before src_sha_before orig_disk_id orig_p1_sha
  src_size_before="$(stat -c %s "$src")"
  src_sha_before="$(sha256sum "$src" | awk '{print $1}')"
  orig_disk_id="$(get_disk_id "$src")"
  orig_p1_sha="$(get_part_sha256 "$src" 1)"

  local out rc=0
  out="$("$PISHRINK_SH" -n "$src" "$dst" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "copy mode pishrink.sh -n src dst exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  local src_size_after src_sha_after
  src_size_after="$(stat -c %s "$src")"
  src_sha_after="$(sha256sum "$src" | awk '{print $1}')"
  assert_eq "$src_size_before" "$src_size_after" "copy mode leaves src size unchanged"
  assert_eq "$src_sha_before" "$src_sha_after" "copy mode leaves src SHA256 unchanged"

  assert_file_exists "$dst" "copy mode creates dst image"
  local dst_size dst_disk_id dst_p1_sha
  dst_size="$(stat -c %s "$dst")"
  dst_disk_id="$(get_disk_id "$dst")"
  dst_p1_sha="$(get_part_sha256 "$dst" 1)"

  assert_lt "$dst_size" "$((src_size_before - 25 * 1024 * 1024))" "copy mode dst image shrank significantly"
  assert_eq "$orig_disk_id" "$dst_disk_id" "copy mode preserves MBR disk ID"
  assert_eq "$orig_p1_sha" "$dst_p1_sha" "copy mode preserves p1 SHA256"

  if check_ext_fs "$dst" 2; then
    log_pass "copy mode dst p2 passes e2fsck -fn"
  else
    log_fail "copy mode dst p2 failed e2fsck -fn"
  fi
  verify_ext4_contents "$dst" 2 "copy mode dst" "_cb_verify_systemd"
}

test_zero_bootcode_mbr_disk_id() {
  local img="$WORKDIR/zero-bootcode-mbr.img"
  rm -f "$img"
  truncate -s 112M "$img"

  # Build an MBR image with zeroed bootcode (bytes 0..439 = 0x00) and explicit disk ID
  # 0xdeadbeef via sfdisk. GNU parted regenerates the 4-byte disk signature when bootcode
  # is zeroed, so pishrink.sh must preserve it (issue #255).
  sfdisk --no-reread "$img" >/dev/null <<'EOF'
label: dos
label-id: 0xdeadbeef
unit: sectors

start=2048, size=73728, type=c
start=75776, type=83
EOF

  populate_fat32_boot "$img" 1
  populate_ext4_root "$img" 2 "systemd"

  local colon_img="$WORKDIR/zero:bootcode:mbr.img"
  cp --sparse=always "$img" "$colon_img"

  local mbr_byte0 orig_disk_id orig_p1_sha
  mbr_byte0="$(dd if="$img" bs=1 count=1 status=none | od -An -tx1 | tr -d '[:space:]')"
  orig_disk_id="$(get_disk_id "$img")"
  orig_p1_sha="$(get_part_sha256 "$img" 1)"
  assert_eq "00" "$mbr_byte0" "sfdisk synthetic MBR has zeroed bootcode byte 0"
  assert_eq "deadbeef" "$orig_disk_id" "sfdisk synthetic MBR has initial disk ID deadbeef"

  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "zeroed-bootcode MBR shrink exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  local new_disk_id new_p1_sha
  new_disk_id="$(get_disk_id "$img")"
  new_p1_sha="$(get_part_sha256 "$img" 1)"
  assert_eq "deadbeef" "$new_disk_id" "zeroed-bootcode MBR preserves exact disk ID deadbeef across shrink (issue #255)"
  assert_eq "$orig_p1_sha" "$new_p1_sha" "zeroed-bootcode MBR preserves p1 FAT32 SHA256"

  if check_ext_fs "$img" 2; then
    log_pass "zeroed-bootcode MBR p2 passes e2fsck -fn"
  else
    log_fail "zeroed-bootcode MBR p2 failed e2fsck -fn"
  fi
  verify_ext4_contents "$img" 2 "zeroed-bootcode MBR" "_cb_verify_systemd"

  # Regression test: MBR image path containing ':' (parted -ms escapes ':' as '\:')
  local colon_out colon_rc=0 colon_disk_id
  colon_out="$("$PISHRINK_SH" -n "$colon_img" 2>&1)" || colon_rc=$?
  assert_eq "0" "$colon_rc" "colon-in-filename MBR shrink exits 0"
  if (( colon_rc != 0 )); then
    echo "$colon_out" >&2
    return 1
  fi
  colon_disk_id="$(get_disk_id "$colon_img")"
  assert_eq "deadbeef" "$colon_disk_id" "colon-in-filename MBR preserves exact disk ID deadbeef across shrink"
}

_PROTECTED_REGULAR_FILE="/proc/sys/fs/protected_regular"
_PROTECTED_REGULAR_ORIG=""
_PROTECTED_REGULAR_TOGGLED=0

_restore_protected_regular() {
  if (( ${_PROTECTED_REGULAR_TOGGLED:-0} == 1 )) && [[ -n "${_PROTECTED_REGULAR_ORIG:-}" ]]; then
    { printf '%s\n' "$_PROTECTED_REGULAR_ORIG" > "$_PROTECTED_REGULAR_FILE"; } 2>/dev/null || true
    _PROTECTED_REGULAR_TOGGLED=0
  fi
  unregister_cleanup_hook "_restore_protected_regular"
}

test_sticky_dir_nonroot_image() {
  # Regression test for GitHub issue #336:
  # Under Linux fs.protected_regular=1 or 2 (default on Debian/Ubuntu/systemd),
  # opening an existing non-root-owned file inside a sticky world-writable
  # directory (such as /tmp) with O_CREAT fails with EACCES even as root.
  # Both `truncate -s` (without -c) and `dd conv=notrunc` (without nocreat)
  # pass O_CREAT and fail unless `-c` and `nocreat` are used.
  local sticky_dir="$WORKDIR/sticky-tmp"
  mkdir -p "$sticky_dir"
  chown 0:0 "$sticky_dir"
  chmod 1777 "$sticky_dir"

  _PROTECTED_REGULAR_ORIG=""
  _PROTECTED_REGULAR_TOGGLED=0
  local prot_file="$_PROTECTED_REGULAR_FILE"
  local cur_prot=""
  if [[ -r "$prot_file" ]]; then
    _PROTECTED_REGULAR_ORIG="$(cat "$prot_file" 2>/dev/null || true)"
    cur_prot="$_PROTECTED_REGULAR_ORIG"
    if [[ "$cur_prot" == "0" && -w "$prot_file" ]]; then
      if { printf '2\n' > "$prot_file"; } 2>/dev/null; then
        _PROTECTED_REGULAR_TOGGLED=1
        register_cleanup_hook "_restore_protected_regular"
        trap '_restore_protected_regular; trap - RETURN' RETURN
        cur_prot="$(cat "$prot_file" 2>/dev/null || true)"
      fi
    fi
  fi

  # When fs.protected_regular >= 1 is active, prove the kernel actively enforces
  # O_CREAT EACCES on a non-root file in our sticky 1777 directory so this test
  # cannot pass vacuously.
  if [[ "$cur_prot" == "1" || "$cur_prot" == "2" ]]; then
    local probe="$sticky_dir/protected-regular-probe"
    printf '0123456789' > "$probe"
    chown 1234:5678 "$probe"
    local probe_trunc_rc=0 probe_dd_rc=0
    truncate -s 4 "$probe" >/dev/null 2>&1 || probe_trunc_rc=$?
    assert_ne "0" "$probe_trunc_rc" \
      "sticky dir probe: unguarded truncate -s fails under fs.protected_regular=$cur_prot"
    printf 'X' | dd of="$probe" bs=1 count=1 conv=notrunc >/dev/null 2>&1 || probe_dd_rc=$?
    assert_ne "0" "$probe_dd_rc" \
      "sticky dir probe: unguarded dd conv=notrunc fails under fs.protected_regular=$cur_prot"
    rm -f "$probe"
  else
    log_warn "fs.protected_regular is '${cur_prot:-unavailable}' and could not be enabled; running sticky-dir non-root shrink checks without O_CREAT enforcement probe"
  fi

  # 1. In-place shrink of a non-root-owned zeroed-bootcode MBR image in sticky 1777 dir.
  #    Exercises both `dd of="$img" ... conv=notrunc,nocreat` (MBR disk ID restore)
  #    and `truncate -c -s "$endresult" "$img"`.
  local img="$sticky_dir/nonroot-inplace.img"
  clone_fast_1part_template "$img"
  dd if=/dev/zero of="$img" bs=1 count=440 conv=notrunc status=none
  printf '\xbe\xba\xfe\xca' | dd of="$img" bs=1 seek=440 count=4 conv=notrunc status=none
  chown 1234:5678 "$img"

  local orig_size orig_disk_id
  orig_size="$(stat -c %s "$img")"
  orig_disk_id="$(get_disk_id "$img")"
  assert_eq "cafebabe" "$orig_disk_id" "sticky dir in-place: initial MBR disk ID is cafebabe"

  local out rc=0
  out="$("$PISHRINK_SH" -n -s "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "sticky dir in-place shrink of non-root-owned image exits 0 (issue #336)"
  if (( rc != 0 )); then
    echo "$out" >&2
  else
    assert_contains "$out" "Restoring MBR disk signature" \
      "sticky dir in-place: exercised MBR disk signature restoration (dd conv=notrunc,nocreat)"

    local new_size new_disk_id new_owner
    new_size="$(stat -c %s "$img")"
    new_disk_id="$(get_disk_id "$img")"
    new_owner="$(stat -c %u:%g "$img")"

    assert_lt "$new_size" "$orig_size" "sticky dir in-place: image file shrank"
    assert_eq "cafebabe" "$new_disk_id" "sticky dir in-place: MBR disk ID preserved"
    assert_eq "1234:5678" "$new_owner" "sticky dir in-place: non-root ownership preserved"

    if has_no_trailing_free_space "$img"; then
      log_pass "sticky dir in-place: no trailing unpartitioned space after truncation"
    else
      log_fail "sticky dir in-place: unexpected trailing unpartitioned space remains"
    fi

    if check_ext_fs "$img" 1; then
      log_pass "sticky dir in-place: shrunk p1 passes e2fsck -fn"
      verify_ext4_contents "$img" 1 "sticky dir in-place"
    else
      log_fail "sticky dir in-place: shrunk p1 failed e2fsck -fn"
    fi
  fi

  # 2. Copy mode into sticky 1777 dir from a non-root-owned source.
  #    pishrink.sh copies src -> dst and chowns dst to src's non-root owner before
  #    shrinking/truncating dst inside the sticky dir.
  local src="$WORKDIR/sticky-copy-src.img"
  local dst="$sticky_dir/nonroot-copy-dst.img"
  clone_fast_1part_template "$src"
  chown 1234:5678 "$src"

  local src_size
  src_size="$(stat -c %s "$src")"
  rc=0
  out="$("$PISHRINK_SH" -n -s "$src" "$dst" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "sticky dir copy mode from non-root-owned src exits 0 (issue #336)"
  if (( rc != 0 )); then
    echo "$out" >&2
  else
    local dst_size dst_owner
    dst_size="$(stat -c %s "$dst")"
    dst_owner="$(stat -c %u:%g "$dst")"
    assert_lt "$dst_size" "$src_size" "sticky dir copy mode: dst image shrank"
    assert_eq "1234:5678" "$dst_owner" "sticky dir copy mode: dst retains src non-root ownership"

    if has_no_trailing_free_space "$dst"; then
      log_pass "sticky dir copy mode: dst has no trailing unpartitioned space"
    else
      log_fail "sticky dir copy mode: dst has unexpected trailing unpartitioned space"
    fi

    if check_ext_fs "$dst" 1; then
      log_pass "sticky dir copy mode: dst p1 passes e2fsck -fn"
      verify_ext4_contents "$dst" 1 "sticky dir copy mode"
    else
      log_fail "sticky dir copy mode: dst p1 failed e2fsck -fn"
    fi
  fi

  _restore_protected_regular
  trap - RETURN
}

# ---------------------------------------------------------------------------
# 3. Single-partition MBR (p1 ext4 only)
# ---------------------------------------------------------------------------

test_single_part_mbr() {
  local img="$WORKDIR/single-part.img"
  create_1part_mbr_img "$img" 80

  local orig_size orig_disk_id
  orig_size="$(stat -c %s "$img")"
  orig_disk_id="$(get_disk_id "$img")"

  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "single-partition MBR shrink exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  local new_size new_disk_id
  new_size="$(stat -c %s "$img")"
  new_disk_id="$(get_disk_id "$img")"

  assert_lt "$new_size" "$((orig_size - 25 * 1024 * 1024))" "single-partition image shrank significantly"
  assert_eq "$orig_disk_id" "$new_disk_id" "single-partition image preserves MBR disk ID"

  if has_no_trailing_free_space "$img"; then
    log_pass "single-partition image has no trailing unpartitioned space"
  else
    log_fail "single-partition image has unexpected trailing unpartitioned space"
  fi

  if check_ext_fs "$img" 1; then
    log_pass "single-partition p1 passes e2fsck -fn"
  else
    log_fail "single-partition p1 failed e2fsck -fn"
  fi
  verify_ext4_contents "$img" 1 "single-part MBR" "_cb_verify_systemd"
}

# ---------------------------------------------------------------------------
# 4. Extended / logical partition layout (p1 FAT32 + p2 extended + p5 logical ext4)
# ---------------------------------------------------------------------------

test_logical_partition() {
  local img="$WORKDIR/logical-part.img"
  create_logical_mbr_img "$img" 120

  local orig_p5_size orig_p1_sha orig_disk_id
  orig_p5_size="$(get_part_size_bytes "$img" 5)"
  orig_p1_sha="$(get_part_sha256 "$img" 1)"
  orig_disk_id="$(get_disk_id "$img")"

  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "logical partition shrink exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  assert_contains "$out" "WARNING: PiShrink does not yet support autoexpanding of this type of image" \
    "logical partition warns about unsupported auto-expand"

  local new_p5_size new_p1_sha new_disk_id
  new_p5_size="$(get_part_size_bytes "$img" 5)"
  new_p1_sha="$(get_part_sha256 "$img" 1)"
  new_disk_id="$(get_disk_id "$img")"

  assert_lt "$new_p5_size" "$orig_p5_size" "logical partition p5 shrank"
  assert_eq "$orig_p1_sha" "$new_p1_sha" "logical layout preserves p1 FAT32 SHA256"
  assert_eq "$orig_disk_id" "$new_disk_id" "logical layout preserves MBR disk ID"

  if check_ext_fs "$img" 5; then
    log_pass "logical partition p5 passes e2fsck -fn"
  else
    log_fail "logical partition p5 failed e2fsck -fn"
  fi
  verify_ext4_contents "$img" 5 "logical partition" "_cb_verify_no_systemd"
}

# ---------------------------------------------------------------------------
# 5. Auto-expand branches (legacy rc.local, minimal /etc, -s skip)
# ---------------------------------------------------------------------------

test_autoexpand_rclocal() {
  local img="$WORKDIR/rclocal.img"
  create_2part_mbr_img "$img" "rclocal" 112

  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "legacy rc.local shrink exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  assert_contains "$out" "falling back to legacy /etc/rc.local autoexpand" \
    "legacy rc.local fallback message emitted"

  if check_ext_fs "$img" 2; then
    log_pass "legacy rc.local p2 passes e2fsck -fn"
  else
    log_fail "legacy rc.local p2 failed e2fsck -fn"
  fi
  verify_ext4_contents "$img" 2 "legacy rc.local" "_cb_verify_rclocal"
}

test_autoexpand_false_positive_systemd_dirs() {
  local img="$WORKDIR/false-positive-systemd-dirs.img"
  create_2part_mbr_img "$img" "rclocal-with-systemd-dirs" 112

  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "non-systemd image with systemd unit dirs shrinks with exit 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  assert_contains "$out" "falling back to legacy /etc/rc.local autoexpand" \
    "non-systemd image with systemd unit dirs falls back to legacy /etc/rc.local"

  if check_ext_fs "$img" 2; then
    log_pass "false-positive systemd dirs p2 passes e2fsck -fn"
  else
    log_fail "false-positive systemd dirs p2 failed e2fsck -fn"
  fi
  verify_ext4_contents "$img" 2 "false-positive systemd dirs" "_cb_verify_rclocal"
}

test_autoexpand_minimal_etc() {
  local img="$WORKDIR/minimal-etc.img"
  create_2part_mbr_img "$img" "minimal" 112

  local orig_size
  orig_size="$(stat -c %s "$img")"

  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "minimal /etc image (issue #343) shrinks with exit 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  assert_contains "$out" "WARNING: Neither systemd nor /etc/rc.local was found in the image, autoexpand will not be enabled" \
    "minimal /etc emits expected autoexpand warning"

  local new_size
  new_size="$(stat -c %s "$img")"
  assert_lt "$new_size" "$((orig_size - 25 * 1024 * 1024))" "minimal /etc image shrank significantly"

  if check_ext_fs "$img" 2; then
    log_pass "minimal /etc p2 passes e2fsck -fn"
  else
    log_fail "minimal /etc p2 failed e2fsck -fn"
  fi
  verify_ext4_contents "$img" 2 "minimal /etc" "_cb_verify_no_systemd"
}

test_skip_autoexpand_flag() {
  local img="$WORKDIR/skip-autoexpand.img"
  clone_2part_template "$img"

  local out rc=0
  out="$("$PISHRINK_SH" -n -s "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "-s flag shrink exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  assert_contains "$out" "Skipping autoexpanding process..." "-s flag logs skip message"

  if check_ext_fs "$img" 2; then
    log_pass "-s shrunk p2 passes e2fsck -fn"
  else
    log_fail "-s shrunk p2 failed e2fsck -fn"
  fi
  verify_ext4_contents "$img" 2 "skip autoexpand (-s)" "_cb_verify_no_systemd"
}

BASE_1PART_SYSTEMD_FAST_IMG=""

ensure_fast_1part_systemd_template() {
  if [[ -z "$BASE_1PART_SYSTEMD_FAST_IMG" || ! -f "$BASE_1PART_SYSTEMD_FAST_IMG" ]]; then
    BASE_1PART_SYSTEMD_FAST_IMG="$WORKDIR/template-1part-systemd-fast.img"
    clone_fast_1part_template "$BASE_1PART_SYSTEMD_FAST_IMG"
    local loop mnt
    loop="$(attach_part_loop "$BASE_1PART_SYSTEMD_FAST_IMG" 1)" || return 1
    mnt="$(mktemp -d "$WORKDIR/fastsysmnt.XXXXXX")"
    register_mount "$mnt"
    mount "$loop" "$mnt" || { unmount_dir "$mnt"; detach_loop "$loop"; return 1; }
    mkdir -p "$mnt/etc/systemd/system" "$mnt/etc/systemd/system/sysinit.target.wants" "$mnt/usr/lib/systemd"
    printf '#!/bin/sh\nexit 0\n' > "$mnt/usr/lib/systemd/systemd"
    chmod 755 "$mnt/usr/lib/systemd/systemd"
    sync
    unmount_dir "$mnt"
    detach_loop "$loop"
  fi
}

# Helper for issue #227 read-only rootfs shrink-time tests.
# Args: label slug init_mode(systemd|rclocal) expect_mode(skip|enable) expected_reason fstab overlay_conf overlay_local_conf
_run_readonly_rootfs_shrink_case() {
  local label="$1"
  local slug="$2"
  local init_mode="$3"
  local expect_mode="$4"
  local expected_reason="$5"
  local fstab_content="$6"
  local overlay_conf="$7"
  local overlay_local_conf="$8"

  local img="$WORKDIR/ro-case-${slug}.img"
  if [[ "$init_mode" == "systemd" ]]; then
    ensure_fast_1part_systemd_template
    cp --sparse=always "$BASE_1PART_SYSTEMD_FAST_IMG" "$img"
  else
    clone_fast_1part_template "$img"
  fi

  local loop mnt
  loop="$(attach_part_loop "$img" 1)" || { log_fail "$label: failed to attach loop"; return 1; }
  mnt="$(mktemp -d "$WORKDIR/romnt.XXXXXX")"
  register_mount "$mnt"
  mount "$loop" "$mnt" || { unmount_dir "$mnt"; detach_loop "$loop"; log_fail "$label: failed to mount"; return 1; }

  if [[ "$init_mode" == "rclocal" ]]; then
    printf '%s' "$RCLOCAL_ORIG_CONTENT" > "$mnt/etc/rc.local"
    chmod 755 "$mnt/etc/rc.local"
  fi
  if [[ -n "$fstab_content" ]]; then
    printf '%s' "$fstab_content" > "$mnt/etc/fstab"
  fi
  if [[ -n "$overlay_conf" ]]; then
    printf '%s' "$overlay_conf" > "$mnt/etc/overlayroot.conf"
  fi
  if [[ -n "$overlay_local_conf" ]]; then
    printf '%s' "$overlay_local_conf" > "$mnt/etc/overlayroot.local.conf"
  fi

  sync
  unmount_dir "$mnt"
  detach_loop "$loop"

  local orig_size
  orig_size="$(stat -c %s "$img")"

  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "$label: pishrink.sh -n exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  local new_size
  new_size="$(stat -c %s "$img")"
  assert_lt "$new_size" "$orig_size" "$label: image shrank cleanly"

  if [[ "$expect_mode" == "skip" ]]; then
    assert_contains "$out" "WARNING: Read-only root filesystem detected" "$label: emits read-only rootfs warning"
    if [[ -n "$expected_reason" ]]; then
      assert_contains "$out" "$expected_reason" "$label: warning includes reason '$expected_reason'"
    fi
  else
    assert_not_contains "$out" "Read-only root filesystem detected" "$label: does not emit false-positive read-only warning"
    assert_contains "$out" "Configured systemd auto-expand service (pishrink-expand.service)" "$label: auto-expand enabled"
  fi

  if check_ext_fs "$img" 1; then
    log_pass "$label: shrunk p1 passes e2fsck -fn"
  else
    log_fail "$label: shrunk p1 failed e2fsck -fn"
  fi

  local verify_cb="_cb_verify_systemd"
  if [[ "$expect_mode" == "skip" ]]; then
    if [[ "$init_mode" == "rclocal" ]]; then
      verify_cb="_cb_verify_rclocal_untouched"
    else
      verify_cb="_cb_verify_no_systemd"
    fi
  fi
  verify_ext4_contents "$img" 1 "$label" "$verify_cb"
}

test_autoexpand_readonly_rootfs_skip() {
  # 1. fstab / with defaults,noatime,ro (spaces, tabs, PARTUUID)
  _run_readonly_rootfs_shrink_case \
    "RO skip (fstab ro + PARTUUID/tabs)" "fstab-ro" "systemd" "skip" "ro mount option in /etc/fstab" \
    $'proc\t/proc\tproc\tdefaults\t0\t0\nPARTUUID=deadbeef-01  /boot/firmware  vfat  defaults  0  2\nPARTUUID=deadbeef-02\t/\text4\tdefaults,noatime,ro\t0\t1\n' \
    "" ""

  # 2. fstab / with defaults,rw,ro (last wins -> ro)
  _run_readonly_rootfs_shrink_case \
    "RO skip (fstab rw,ro last-wins)" "fstab-rw-ro" "systemd" "skip" "ro mount option in /etc/fstab" \
    $'UUID=1111-2222 / ext4 defaults,rw,ro 0 1\n' \
    "" ""

  # 3. fstab / with fstype overlay
  _run_readonly_rootfs_shrink_case \
    "RO skip (fstab fstype overlay)" "fstab-overlay" "systemd" "skip" "overlay filesystem in /etc/fstab" \
    $'overlay / overlay lowerdir=/lower,upperdir=/upper,workdir=/work 0 0\n' \
    "" ""

  # 4. /etc/overlayroot.conf with overlayroot="tmpfs"
  _run_readonly_rootfs_shrink_case \
    "RO skip (overlayroot.conf tmpfs)" "overlayroot-conf" "systemd" "skip" "overlayroot=tmpfs in /etc/overlayroot.conf" \
    $'PARTUUID=deadbeef-02 / ext4 defaults,noatime 0 1\n' \
    $'# Ubuntu/Armbian overlayroot config\noverlayroot="tmpfs"\n' \
    ""

  # 5. /etc/overlayroot.local.conf overriding "disabled" -> "tmpfs"
  _run_readonly_rootfs_shrink_case \
    "RO skip (overlayroot.local.conf override -> tmpfs)" "overlayroot-local-enable" "systemd" "skip" "overlayroot=tmpfs in /etc/overlayroot.local.conf" \
    $'PARTUUID=deadbeef-02 / ext4 defaults,noatime 0 1\n' \
    $'overlayroot="disabled"\n' \
    $'overlayroot="tmpfs" # local override\n'

  # 6. Legacy rc.local image with ro in fstab -> /etc/rc.local untouched & no .bak
  _run_readonly_rootfs_shrink_case \
    "RO skip (legacy rc.local + fstab ro)" "rclocal-fstab-ro" "rclocal" "skip" "ro mount option in /etc/fstab" \
    $'/dev/mmcblk0p2 / ext4 defaults,ro 0 1\n' \
    "" ""
}

test_autoexpand_readonly_rootfs_no_false_positives() {
  # 1. fstab / with errors=remount-ro must NOT trigger read-only skip
  _run_readonly_rootfs_shrink_case \
    "RO negative (errors=remount-ro)" "neg-remount-ro" "systemd" "enable" "" \
    $'PARTUUID=deadbeef-02 / ext4 defaults,noatime,errors=remount-ro 0 1\n' \
    "" ""

  # 2. commented ro line, ro on /boot/firmware only, and / with defaults,ro,rw (last wins -> rw)
  _run_readonly_rootfs_shrink_case \
    "RO negative (comment + /boot ro + ro,rw)" "neg-comment-boot-rorw" "systemd" "enable" "" \
    $'# PARTUUID=deadbeef-02 / ext4 defaults,ro 0 1\nPARTUUID=deadbeef-01 /boot/firmware vfat defaults,ro 0 2\nPARTUUID=deadbeef-02 / ext4 defaults,ro,rw 0 1\n' \
    "" ""

  # 3. overlayroot.conf with overlayroot="" and commented # overlayroot="tmpfs"
  _run_readonly_rootfs_shrink_case \
    "RO negative (overlayroot empty/commented)" "neg-overlay-empty" "systemd" "enable" "" \
    $'PARTUUID=deadbeef-02 / ext4 defaults 0 1\n' \
    $'# overlayroot="tmpfs"\noverlayroot=""\n' \
    ""

  # 4. overlayroot.local.conf setting "disabled" overrides overlayroot.conf "tmpfs"
  _run_readonly_rootfs_shrink_case \
    "RO negative (overlayroot.local.conf disabled override)" "neg-overlay-local-disabled" "systemd" "enable" "" \
    $'PARTUUID=deadbeef-02 / ext4 defaults 0 1\n' \
    $'overlayroot="tmpfs"\n' \
    $'overlayroot="disabled"\n'
}

test_unit_expand_script_readonly_bailout() {
  # Regression test for issue #227 boot-time safety net:
  # Verify extracted embedded pishrink-expand.sh bails out cleanly (exit 0)
  # without invoking any partition/resize/cleanup tools when / is mounted
  # read-only or on an overlay/squashfs/tmpfs filesystem, via both findmnt
  # and /proc/mounts fallback, while allowing rw,errors=remount-ro through.
  local unit_dir="$WORKDIR/expand-ro-unit"
  local extracted="$unit_dir/pishrink-expand.raw.sh"
  local run_script="$unit_dir/pishrink-expand.run.sh"
  local lib_script="$unit_dir/pishrink-expand.lib.sh"
  local mock_bin="$unit_dir/mock-bin"
  local mock_sysfs="$unit_dir/sys"
  local mock_proc="$unit_dir/proc"
  local markers="$unit_dir/markers"

  mkdir -p "$mock_bin" "$mock_sysfs/class/block" "$mock_proc" "$markers"

  awk "/<<'EOFEXPAND'/{flag=1; next} /^EOFEXPAND$/{flag=0} flag" "$PISHRINK_SH" > "$extracted"
  if [[ ! -s "$extracted" ]]; then
    log_fail "Failed to extract embedded pishrink-expand.sh for RO bailout tests"
    return 1
  fi

  # Runnable copy (keeps main "$@") with mocked PATH prefix and /proc,/sys paths
  sed \
    -e "s|^export PATH=.*|export PATH=\"${mock_bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\"|" \
    -e "s|/sys/class/block|${mock_sysfs}/class/block|g" \
    -e "s|/proc/cmdline|${mock_proc}/cmdline|g" \
    -e "s|/proc/mounts|${mock_proc}/mounts|g" \
    "$extracted" > "$run_script"
  chmod 755 "$run_script"

  # Library copy (main "$@" stripped) for direct check_root_readonly unit assertions
  sed -e '/^main "\$@"$/d' "$run_script" > "$lib_script"

  # Stub destructive/downstream tools to record any unexpected invocation and fail loudly
  local tool
  for tool in parted sfdisk growpart sgdisk partx partprobe resize2fs raspi-config systemctl blkid mountpoint; do
    cat <<EOF > "$mock_bin/$tool"
#!/bin/sh
printf '%s %s\n' "$tool" "\$*" >> "$markers/tool_called"
exit 99
EOF
    chmod 755 "$mock_bin/$tool"
  done

  # Controllable mock findmnt driven by MOCK_FINDMNT_FAIL, MOCK_FSTYPE, MOCK_OPTS, MOCK_SOURCE
  cat <<'EOF' > "$mock_bin/findmnt"
#!/bin/sh
if [ "${MOCK_FINDMNT_FAIL:-0}" = "1" ]; then
  exit 1
fi
case "$*" in
  *FSTYPE*)  printf '%s\n' "${MOCK_FSTYPE:-}" ;;
  *OPTIONS*) printf '%s\n' "${MOCK_OPTS:-}" ;;
  *SOURCE*)  printf '%s\n' "${MOCK_SOURCE:-}" ;;
  *) exit 1 ;;
esac
EOF
  chmod 755 "$mock_bin/findmnt"

  # Put a real-looking root= on mock cmdline to prove overlay/RO bails out BEFORE cmdline fallback
  printf 'console=serial0,115200 root=/dev/mmcblk0p2 rootfstype=ext4 rootwait\n' > "$mock_proc/cmdline"

  local out rc

  # 1. findmnt: ext4 with ro,noatime -> exit 0, logs skip, zero tools called
  rm -f "$markers/tool_called"
  : > "$mock_proc/mounts"
  rc=0
  out="$(MOCK_FINDMNT_FAIL=0 MOCK_FSTYPE="ext4" MOCK_OPTS="ro,noatime" bash "$run_script" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "RO bailout (findmnt ro,noatime): main() exits 0"
  assert_contains "$out" "skipping auto-expand" "RO bailout (findmnt ro,noatime): logs skip message"
  assert_contains "$out" "read-only" "RO bailout (findmnt ro,noatime): logs read-only reason"
  assert_file_not_exists "$markers/tool_called" "RO bailout (findmnt ro,noatime): invoked zero downstream tools"

  # 2. /proc/mounts fallback: ext4 with ro,noatime -> exit 0, logs skip, zero tools called
  rm -f "$markers/tool_called"
  printf 'rootfs / rootfs rw 0 0\n/dev/mmcblk0p2 / ext4 ro,noatime 0 0\n' > "$mock_proc/mounts"
  rc=0
  out="$(MOCK_FINDMNT_FAIL=1 bash "$run_script" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "RO bailout (/proc/mounts ro,noatime): main() exits 0"
  assert_contains "$out" "skipping auto-expand" "RO bailout (/proc/mounts ro,noatime): logs skip message"
  assert_contains "$out" "read-only" "RO bailout (/proc/mounts ro,noatime): logs read-only reason"
  assert_file_not_exists "$markers/tool_called" "RO bailout (/proc/mounts ro,noatime): invoked zero downstream tools"

  # 3. findmnt: overlay with rw options + root= in cmdline -> exit 0, zero tools called
  rm -f "$markers/tool_called"
  : > "$mock_proc/mounts"
  rc=0
  out="$(MOCK_FINDMNT_FAIL=0 MOCK_FSTYPE="overlay" MOCK_OPTS="rw,relatime,lowerdir=/lower,upperdir=/upper" bash "$run_script" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "RO bailout (findmnt overlay rw): main() exits 0"
  assert_contains "$out" "as overlay" "RO bailout (findmnt overlay rw): logs overlay reason"
  assert_contains "$out" "skipping auto-expand" "RO bailout (findmnt overlay rw): logs skip message"
  assert_file_not_exists "$markers/tool_called" "RO bailout (findmnt overlay rw): invoked zero downstream tools"

  # 4. /proc/mounts fallback: overlayfs with rw options + root= in cmdline -> exit 0, zero tools called
  rm -f "$markers/tool_called"
  printf 'rootfs / rootfs rw 0 0\noverlayroot / overlayfs rw,relatime 0 0\n' > "$mock_proc/mounts"
  rc=0
  out="$(MOCK_FINDMNT_FAIL=1 bash "$run_script" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "RO bailout (/proc/mounts overlayfs rw): main() exits 0"
  assert_contains "$out" "as overlayfs" "RO bailout (/proc/mounts overlayfs rw): logs overlayfs reason"
  assert_contains "$out" "skipping auto-expand" "RO bailout (/proc/mounts overlayfs rw): logs skip message"
  assert_file_not_exists "$markers/tool_called" "RO bailout (/proc/mounts overlayfs rw): invoked zero downstream tools"

  # 5. findmnt: squashfs -> exit 0, zero tools called
  rm -f "$markers/tool_called"
  : > "$mock_proc/mounts"
  rc=0
  out="$(MOCK_FINDMNT_FAIL=0 MOCK_FSTYPE="squashfs" MOCK_OPTS="ro,relatime" bash "$run_script" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "RO bailout (findmnt squashfs): main() exits 0"
  assert_contains "$out" "as squashfs" "RO bailout (findmnt squashfs): logs squashfs reason"
  assert_file_not_exists "$markers/tool_called" "RO bailout (findmnt squashfs): invoked zero downstream tools"

  # 6. /proc/mounts fallback: tmpfs -> exit 0, zero tools called
  rm -f "$markers/tool_called"
  printf 'rootfs / rootfs rw 0 0\ntmpfs / tmpfs rw,relatime 0 0\n' > "$mock_proc/mounts"
  rc=0
  out="$(MOCK_FINDMNT_FAIL=1 bash "$run_script" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "RO bailout (/proc/mounts tmpfs): main() exits 0"
  assert_contains "$out" "as tmpfs" "RO bailout (/proc/mounts tmpfs): logs tmpfs reason"
  assert_file_not_exists "$markers/tool_called" "RO bailout (/proc/mounts tmpfs): invoked zero downstream tools"

  # 7. findmnt: ext4 with rw,relatime,errors=remount-ro -> passes guard (not RO)
  rm -f "$markers/tool_called"
  : > "$mock_proc/mounts"
  : > "$mock_proc/cmdline"
  rc=0
  (
    # shellcheck disable=SC1090
    source "$lib_script"
    MOCK_FINDMNT_FAIL=0 MOCK_FSTYPE="ext4" MOCK_OPTS="rw,relatime,errors=remount-ro" check_root_readonly >/dev/null
  ) || rc=$?
  assert_eq "1" "$rc" "RO guard (findmnt rw,errors=remount-ro): check_root_readonly returns 1 (writable)"

  rc=0
  out="$(MOCK_FINDMNT_FAIL=0 MOCK_FSTYPE="ext4" MOCK_OPTS="rw,relatime,errors=remount-ro" MOCK_SOURCE="/dev/nonexistent-pishrink-test" bash "$run_script" 2>&1)" || rc=$?
  assert_eq "1" "$rc" "RO guard (findmnt rw,errors=remount-ro): main() proceeds past guard to resolve_root_device"
  assert_not_contains "$out" "skipping auto-expand" "RO guard (findmnt rw,errors=remount-ro): did not bail out as RO"
  assert_contains "$out" "Failed to resolve root disk/partition" "RO guard (findmnt rw,errors=remount-ro): reached resolve_root_device"

  # 8. /proc/mounts fallback: ext4 with rw,relatime,errors=remount-ro -> passes guard (not RO)
  rm -f "$markers/tool_called"
  printf 'rootfs / rootfs rw 0 0\n/dev/nonexistent-pishrink-test / ext4 rw,relatime,errors=remount-ro 0 0\n' > "$mock_proc/mounts"
  rc=0
  (
    # shellcheck disable=SC1090
    source "$lib_script"
    MOCK_FINDMNT_FAIL=1 check_root_readonly >/dev/null
  ) || rc=$?
  assert_eq "1" "$rc" "RO guard (/proc/mounts rw,errors=remount-ro): check_root_readonly returns 1 (writable)"

  rc=0
  out="$(MOCK_FINDMNT_FAIL=1 bash "$run_script" 2>&1)" || rc=$?
  assert_eq "1" "$rc" "RO guard (/proc/mounts rw,errors=remount-ro): main() proceeds past guard to resolve_root_device"
  assert_not_contains "$out" "skipping auto-expand" "RO guard (/proc/mounts rw,errors=remount-ro): did not bail out as RO"
  assert_contains "$out" "Failed to resolve root disk/partition" "RO guard (/proc/mounts rw,errors=remount-ro): reached resolve_root_device"
}

test_unit_embedded_expand_functions() {
  local unit_dir="$WORKDIR/expand-unit"
  local extracted="$unit_dir/pishrink-expand.raw.sh"
  local lib_script="$unit_dir/pishrink-expand.lib.sh"
  local mock_bin="$unit_dir/mock-bin"
  local mock_bin_fail="$unit_dir/mock-bin-fail"
  local mock_sysfs="$unit_dir/sys"
  local mock_proc="$unit_dir/proc"
  local markers="$unit_dir/markers"

  mkdir -p "$mock_bin" "$mock_bin_fail" "$mock_sysfs/class/block/fake0/fake0p2" "$mock_proc" "$markers"

  awk "/<<'EOFEXPAND'/{flag=1; next} /^EOFEXPAND$/{flag=0} flag" "$PISHRINK_SH" > "$extracted"
  if [[ ! -s "$extracted" ]]; then
    log_fail "Failed to extract embedded pishrink-expand.sh for unit tests"
    return 1
  fi

  # Strip trailing main invocation and point sysfs/proc paths to unit-test mocks
  sed \
    -e '/^main "\$@"$/d' \
    -e "s|/sys/class/block|${mock_sysfs}/class/block|g" \
    -e "s|/proc/cmdline|${mock_proc}/cmdline|g" \
    -e "s|/proc/mounts|${mock_proc}/mounts|g" \
    "$extracted" > "$lib_script"

  # 1. is_gpt_disk returns 1 without calling sfdisk/parted when blkid returns "dos"
  cat <<'EOF' > "$mock_bin/blkid"
#!/bin/sh
echo "dos"
exit 0
EOF
  cat <<EOF > "$mock_bin/sfdisk"
#!/bin/sh
touch "$markers/sfdisk_called"
exit 0
EOF
  cat <<EOF > "$mock_bin/parted"
#!/bin/sh
touch "$markers/parted_called"
exit 0
EOF
  chmod 755 "$mock_bin/blkid" "$mock_bin/sfdisk" "$mock_bin/parted"

  local rc=0
  (
    # shellcheck disable=SC1090
    source "$lib_script"
    export PATH="$mock_bin:/usr/bin:/bin"
    ROOT_DISK="/dev/fake0"
    is_gpt_disk
  ) || rc=$?
  assert_eq "1" "$rc" "is_gpt_disk returns 1 when blkid reports dos"
  assert_file_not_exists "$markers/sfdisk_called" "is_gpt_disk does not call sfdisk when blkid reports dos"
  assert_file_not_exists "$markers/parted_called" "is_gpt_disk does not call parted when blkid reports dos"

  # 2. Empty cmdline_tokens is guarded for Bash <= 4.3 and does not crash under set -u
  local raw_content=""
  raw_content="$(cat "$extracted")"
  assert_contains "$raw_content" 'if [ "${#cmdline_tokens[@]}" -gt 0 ]; then' \
    "embedded pishrink-expand.sh guards cmdline_tokens expansion for Bash <= 4.3 set -u"

  : > "$mock_proc/cmdline"
  : > "$mock_proc/mounts"
  cat <<'EOF' > "$mock_bin/findmnt"
#!/bin/sh
exit 1
EOF
  cat <<'EOF' > "$mock_bin/mountpoint"
#!/bin/sh
exit 1
EOF
  chmod 755 "$mock_bin/findmnt" "$mock_bin/mountpoint"

  local resolve_err=""
  rc=0
  resolve_err="$(
    (
      # shellcheck disable=SC1090
      source "$lib_script"
      export PATH="$mock_bin:/usr/bin:/bin"
      resolve_root_device
    ) 2>&1
  )" || rc=$?
  assert_eq "1" "$rc" "resolve_root_device with empty cmdline_tokens returns 1 cleanly under set -u"
  assert_contains "$resolve_err" "Failed to resolve root disk/partition" \
    "resolve_root_device with empty cmdline_tokens reaches normal error path (no unbound variable)"
  if [[ "$resolve_err" == *"unbound variable"* ]]; then
    log_fail "resolve_root_device triggered unbound variable error on empty cmdline_tokens"
  else
    log_pass "resolve_root_device produced no unbound variable error on empty cmdline_tokens"
  fi

  # 3. notify_kernel_partition_table rejects silent no-op (partx exits 0, size unchanged, trailing > 2048)
  printf '1000000\n' > "$mock_sysfs/class/block/fake0/size"
  printf '10000\n' > "$mock_sysfs/class/block/fake0/fake0p2/start"
  printf '100000\n' > "$mock_sysfs/class/block/fake0/fake0p2/size"

  cat <<'EOF' > "$mock_bin/partx"
#!/bin/sh
exit 0
EOF
  cat <<'EOF' > "$mock_bin/partprobe"
#!/bin/sh
exit 0
EOF
  chmod 755 "$mock_bin/partx" "$mock_bin/partprobe"

  rc=0
  (
    # shellcheck disable=SC1090
    source "$lib_script"
    export PATH="$mock_bin:/usr/bin:/bin"
    DISK_NAME="fake0"
    PART_NAME="fake0p2"
    PART_NUM="2"
    ROOT_DISK="/dev/fake0"
    ROOT_PART="/dev/fake0p2"
    notify_kernel_partition_table 100000
  ) || rc=$?
  assert_eq "1" "$rc" "notify_kernel_partition_table rejects silent no-op (partx rc=0, size unchanged, trailing > 2048)"

  # Also verify online-reload-failed returns 2 and genuine sysfs growth returns 0
  cat <<'EOF' > "$mock_bin_fail/partx"
#!/bin/sh
exit 1
EOF
  cat <<'EOF' > "$mock_bin_fail/partprobe"
#!/bin/sh
exit 1
EOF
  chmod 755 "$mock_bin_fail/partx" "$mock_bin_fail/partprobe"

  rc=0
  (
    # shellcheck disable=SC1090
    source "$lib_script"
    export PATH="$mock_bin_fail:/usr/bin:/bin"
    DISK_NAME="fake0"
    PART_NAME="fake0p2"
    PART_NUM="2"
    ROOT_DISK="/dev/fake0"
    ROOT_PART="/dev/fake0p2"
    notify_kernel_partition_table 100000
  ) || rc=$?
  assert_eq "2" "$rc" "notify_kernel_partition_table returns 2 when kernel reload fails online and size unchanged"

  printf '990000\n' > "$mock_sysfs/class/block/fake0/fake0p2/size"
  rc=0
  (
    # shellcheck disable=SC1090
    source "$lib_script"
    export PATH="$mock_bin:/usr/bin:/bin"
    DISK_NAME="fake0"
    PART_NAME="fake0p2"
    PART_NUM="2"
    ROOT_DISK="/dev/fake0"
    ROOT_PART="/dev/fake0p2"
    notify_kernel_partition_table 100000
  ) || rc=$?
  assert_eq "0" "$rc" "notify_kernel_partition_table returns 0 when sysfs confirms partition growth"
}

# ---------------------------------------------------------------------------
# 6. Compression & utility flags (-z, -za, -Z, -Za, copy+.gz/.xz, -v -d)
# ---------------------------------------------------------------------------

_run_compress_verify() {
  local label="$1"
  local flags="$2"
  local ext="$3"
  local decompress_cmd="$4"

  local img="$WORKDIR/comp-${label}.img"
  local archive="${img}.${ext}"
  local unpacked="$WORKDIR/comp-${label}-unpacked.img"
  clone_2part_template "$img"

  local out rc=0
  # shellcheck disable=SC2086
  out="$("$PISHRINK_SH" -n -s $flags "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "compression ($label: $flags) exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  assert_file_exists "$archive" "compression ($label) produced $archive"
  assert_file_not_exists "$img" "compression ($label) replaced uncompressed input"

  if $decompress_cmd -dc "$archive" > "$unpacked"; then
    log_pass "compression ($label) archive decompressed cleanly"
  else
    log_fail "compression ($label) failed to decompress"
    return 1
  fi

  if check_ext_fs "$unpacked" 2; then
    log_pass "compression ($label) decompressed p2 passes e2fsck -fn"
  else
    log_fail "compression ($label) decompressed p2 failed e2fsck -fn"
  fi
  verify_ext4_contents "$unpacked" 2 "compression ($label)"
}

test_compress_gzip() {
  _run_compress_verify "gzip" "-z" "gz" "gzip"
}

test_compress_pigz() {
  _run_compress_verify "pigz" "-za" "gz" "gzip"
}

test_compress_xz() {
  _run_compress_verify "xz" "-Z" "xz" "xz"
}

test_compress_xz_parallel() {
  _run_compress_verify "xz-parallel" "-Za" "xz" "xz"
}

test_compress_copy_target_extensions() {
  local src="$WORKDIR/comp-copy-src.img"
  clone_2part_template "$src"
  local src_sha
  src_sha="$(sha256sum "$src" | awk '{print $1}')"

  # Copy mode with target ending in .gz
  local dst_gz="$WORKDIR/comp-copy-dst.img.gz"
  local unpacked_gz="$WORKDIR/comp-copy-unpacked-gz.img"
  local out rc=0
  out="$("$PISHRINK_SH" -n -s -z "$src" "$dst_gz" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "copy mode with .gz target exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
  else
    assert_file_exists "$dst_gz" "copy mode created exact .gz target"
    assert_file_not_exists "${dst_gz}.gz" "copy mode did not double-append .gz"
    if gzip -dc "$dst_gz" > "$unpacked_gz" && check_ext_fs "$unpacked_gz" 2; then
      log_pass "copy mode .gz decompressed & passed e2fsck -fn"
      verify_ext4_contents "$unpacked_gz" 2 "copy mode .gz"
    else
      log_fail "copy mode .gz failed decompression or e2fsck"
    fi
  fi

  # Copy mode with target ending in .xz
  local dst_xz="$WORKDIR/comp-copy-dst.img.xz"
  local unpacked_xz="$WORKDIR/comp-copy-unpacked-xz.img"
  rc=0
  out="$("$PISHRINK_SH" -n -s -Z "$src" "$dst_xz" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "copy mode with .xz target exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
  else
    assert_file_exists "$dst_xz" "copy mode created exact .xz target"
    assert_file_not_exists "${dst_xz}.xz" "copy mode did not double-append .xz"
    if xz -dc "$dst_xz" > "$unpacked_xz" && check_ext_fs "$unpacked_xz" 2; then
      log_pass "copy mode .xz decompressed & passed e2fsck -fn"
      verify_ext4_contents "$unpacked_xz" 2 "copy mode .xz"
    else
      log_fail "copy mode .xz failed decompression or e2fsck"
    fi
  fi

  local src_sha_after
  src_sha_after="$(sha256sum "$src" | awk '{print $1}')"
  assert_eq "$src_sha" "$src_sha_after" "copy+compress left source image untouched"
}

test_verbose_debug_log() {
  local logdir="$WORKDIR/debug-log-run"
  mkdir -p "$logdir"
  local img="$logdir/debug-target.img"
  clone_2part_template "$img"

  local rc=0
  (
    cd "$logdir" && "$PISHRINK_SH" -n -s -v -d "$img"
  ) > "$logdir/console.out" 2>&1 || rc=$?

  assert_eq "0" "$rc" "-n -v -d run exits 0"

  # Allow async tee process substitution a brief moment to flush final lines
  local wait_i=0
  while (( wait_i < 20 )); do
    if [[ -s "$logdir/pishrink.log" ]] && grep -q 'aftersize:' "$logdir/pishrink.log" 2>/dev/null; then
      break
    fi
    sleep 0.1
    wait_i=$((wait_i + 1))
  done

  assert_file_exists "$logdir/pishrink.log" "pishrink.log created in current working directory"
  if [[ -s "$logdir/pishrink.log" ]]; then
    log_pass "pishrink.log is non-empty"
    local log_content
    log_content="$(cat "$logdir/pishrink.log")"
    assert_contains "$log_content" "minsize:" "pishrink.log contains debug variable dump"
  else
    log_fail "pishrink.log is empty"
  fi
}

_run_verbose_compress_case() {
  local label="$1"
  local flags="$2"
  local ext="$3"
  local decompress_cmd="$4"
  local expected_verbose_mode="$5" # gzip | pigz | xz

  local img="$WORKDIR/comp-verbose-${label}.img"
  local archive="${img}.${ext}"
  local unpacked="$WORKDIR/comp-verbose-${label}-unpacked.img"
  clone_fast_1part_template "$img"

  local out rc=0
  # shellcheck disable=SC2086
  out="$("$PISHRINK_SH" -n -s $flags "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "verbose compression ($label: $flags) exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  case "$expected_verbose_mode" in
    gzip)
      assert_contains "$out" "replaced with" "verbose compression ($label) emitted gzip -v output"
      ;;
    pigz)
      assert_contains "$out" "${img} to ${archive}" "verbose compression ($label) emitted pigz -v output"
      ;;
    xz)
      assert_contains "$out" "${img}:" "verbose compression ($label) emitted xz -v target summary"
      assert_contains "$out" " = " "verbose compression ($label) emitted xz -v ratio output"
      ;;
  esac

  assert_file_exists "$archive" "verbose compression ($label) produced $archive"
  assert_file_not_exists "$img" "verbose compression ($label) replaced uncompressed input"

  if $decompress_cmd -dc "$archive" > "$unpacked" && check_ext_fs "$unpacked" 1; then
    log_pass "verbose compression ($label) decompressed & passed e2fsck -fn"
    verify_ext4_contents "$unpacked" 1 "verbose compression ($label)"
  else
    log_fail "verbose compression ($label) failed decompression or e2fsck -fn"
  fi
}

test_compress_verbose_variants() {
  _run_verbose_compress_case "zv" "-z -v" "gz" "gzip" "gzip"
  _run_verbose_compress_case "Zv" "-Z -v" "xz" "xz" "xz"
  _run_verbose_compress_case "zav" "-z -a -v" "gz" "gzip" "pigz"
  _run_verbose_compress_case "Zav" "-Z -a -v" "xz" "xz" "xz"
}

test_compress_env_var_overrides() {
  local wrap_dir="$WORKDIR/comp-env-wrappers"
  local call_log="$wrap_dir/calls.log"
  mkdir -p "$wrap_dir"

  local real_gzip real_pigz real_xz
  real_gzip="$(command -v gzip)"
  real_pigz="$(command -v pigz)"
  real_xz="$(command -v xz)"

  local tool real_path
  for tool in gzip pigz xz; do
    case "$tool" in
      gzip) real_path="$real_gzip" ;;
      pigz) real_path="$real_pigz" ;;
      xz)   real_path="$real_xz" ;;
    esac
    cat <<EOF > "$wrap_dir/$tool"
#!/usr/bin/env bash
printf '%s %s\n' "$tool" "\$*" >> "$call_log"
exec "$real_path" "\$@"
EOF
    chmod 755 "$wrap_dir/$tool"
  done

  local img archive unpacked out rc logged

  # 1. PISHRINK_GZIP="-1" with -z
  : > "$call_log"
  img="$WORKDIR/env-gzip-z.img"
  archive="${img}.gz"
  unpacked="$WORKDIR/env-gzip-z-unpacked.img"
  clone_fast_1part_template "$img"
  rc=0
  out="$(PATH="$wrap_dir:$PATH" PISHRINK_GZIP="-1" "$PISHRINK_SH" -n -s -z "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "PISHRINK_GZIP=-1 with -z exits 0"
  logged="$(cat "$call_log")"
  assert_eq "gzip -1 $img" "$logged" "PISHRINK_GZIP=-1 with -z passes exact '-1' to gzip"
  assert_file_exists "$archive" "PISHRINK_GZIP=-1 with -z produced .gz archive"
  if gzip -dc "$archive" > "$unpacked" && check_ext_fs "$unpacked" 1; then
    log_pass "PISHRINK_GZIP=-1 (-z) archive decompressed & passed e2fsck -fn"
    verify_ext4_contents "$unpacked" 1 "PISHRINK_GZIP=-1 (-z)"
  else
    log_fail "PISHRINK_GZIP=-1 (-z) failed decompression or e2fsck -fn"
  fi

  # 2. PISHRINK_GZIP="-1" with -za (overrides default -f9)
  : > "$call_log"
  img="$WORKDIR/env-gzip-za.img"
  archive="${img}.gz"
  unpacked="$WORKDIR/env-gzip-za-unpacked.img"
  clone_fast_1part_template "$img"
  rc=0
  out="$(PATH="$wrap_dir:$PATH" PISHRINK_GZIP="-1" "$PISHRINK_SH" -n -s -za "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "PISHRINK_GZIP=-1 with -za exits 0"
  logged="$(cat "$call_log")"
  assert_eq "pigz -1 $img" "$logged" "PISHRINK_GZIP=-1 with -za overrides default -f9 on pigz"
  assert_not_contains "$logged" "-f9" "PISHRINK_GZIP=-1 with -za does not retain default -f9"
  assert_file_exists "$archive" "PISHRINK_GZIP=-1 with -za produced .gz archive"
  if gzip -dc "$archive" > "$unpacked" && check_ext_fs "$unpacked" 1; then
    log_pass "PISHRINK_GZIP=-1 (-za) archive decompressed & passed e2fsck -fn"
    verify_ext4_contents "$unpacked" 1 "PISHRINK_GZIP=-1 (-za)"
  else
    log_fail "PISHRINK_GZIP=-1 (-za) failed decompression or e2fsck -fn"
  fi

  # 3. PISHRINK_XZ="-0" with -Z
  : > "$call_log"
  img="$WORKDIR/env-xz-Z.img"
  archive="${img}.xz"
  unpacked="$WORKDIR/env-xz-Z-unpacked.img"
  clone_fast_1part_template "$img"
  rc=0
  out="$(PATH="$wrap_dir:$PATH" PISHRINK_XZ="-0" "$PISHRINK_SH" -n -s -Z "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "PISHRINK_XZ=-0 with -Z exits 0"
  logged="$(cat "$call_log")"
  assert_eq "xz -0 $img" "$logged" "PISHRINK_XZ=-0 with -Z passes exact '-0' to xz"
  assert_file_exists "$archive" "PISHRINK_XZ=-0 with -Z produced .xz archive"
  if xz -dc "$archive" > "$unpacked" && check_ext_fs "$unpacked" 1; then
    log_pass "PISHRINK_XZ=-0 (-Z) archive decompressed & passed e2fsck -fn"
    verify_ext4_contents "$unpacked" 1 "PISHRINK_XZ=-0 (-Z)"
  else
    log_fail "PISHRINK_XZ=-0 (-Z) failed decompression or e2fsck -fn"
  fi

  # 4. PISHRINK_XZ="-0" with -Za (overrides default -T0)
  : > "$call_log"
  img="$WORKDIR/env-xz-Za.img"
  archive="${img}.xz"
  unpacked="$WORKDIR/env-xz-Za-unpacked.img"
  clone_fast_1part_template "$img"
  rc=0
  out="$(PATH="$wrap_dir:$PATH" PISHRINK_XZ="-0" "$PISHRINK_SH" -n -s -Za "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "PISHRINK_XZ=-0 with -Za exits 0"
  logged="$(cat "$call_log")"
  assert_eq "xz -0 $img" "$logged" "PISHRINK_XZ=-0 with -Za overrides default -T0 on xz"
  assert_not_contains "$logged" "-T0" "PISHRINK_XZ=-0 with -Za does not retain default -T0"
  assert_file_exists "$archive" "PISHRINK_XZ=-0 with -Za produced .xz archive"
  if xz -dc "$archive" > "$unpacked" && check_ext_fs "$unpacked" 1; then
    log_pass "PISHRINK_XZ=-0 (-Za) archive decompressed & passed e2fsck -fn"
    verify_ext4_contents "$unpacked" 1 "PISHRINK_XZ=-0 (-Za)"
  else
    log_fail "PISHRINK_XZ=-0 (-Za) failed decompression or e2fsck -fn"
  fi

  # 5. PISHRINK_GZIP="-1" combined with -z -v (appends -v to override options)
  : > "$call_log"
  img="$WORKDIR/env-gzip-zv.img"
  archive="${img}.gz"
  unpacked="$WORKDIR/env-gzip-zv-unpacked.img"
  clone_fast_1part_template "$img"
  rc=0
  out="$(PATH="$wrap_dir:$PATH" PISHRINK_GZIP="-1" "$PISHRINK_SH" -n -s -z -v "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "PISHRINK_GZIP=-1 with -z -v exits 0"
  logged="$(cat "$call_log")"
  assert_eq "gzip -1 -v $img" "$logged" "PISHRINK_GZIP=-1 with -z -v appends -v to override options"
  assert_contains "$out" "replaced with" "PISHRINK_GZIP=-1 with -z -v emits gzip verbose output"
  assert_file_exists "$archive" "PISHRINK_GZIP=-1 with -z -v produced .gz archive"
  if gzip -dc "$archive" > "$unpacked" && check_ext_fs "$unpacked" 1; then
    log_pass "PISHRINK_GZIP=-1 (-z -v) archive decompressed & passed e2fsck -fn"
    verify_ext4_contents "$unpacked" 1 "PISHRINK_GZIP=-1 (-z -v)"
  else
    log_fail "PISHRINK_GZIP=-1 (-z -v) failed decompression or e2fsck -fn"
  fi

  # 6. PISHRINK_XZ="-0" combined with -Z -v (appends -v to override options)
  : > "$call_log"
  img="$WORKDIR/env-xz-Zv.img"
  archive="${img}.xz"
  unpacked="$WORKDIR/env-xz-Zv-unpacked.img"
  clone_fast_1part_template "$img"
  rc=0
  out="$(PATH="$wrap_dir:$PATH" PISHRINK_XZ="-0" "$PISHRINK_SH" -n -s -Z -v "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "PISHRINK_XZ=-0 with -Z -v exits 0"
  logged="$(cat "$call_log")"
  assert_eq "xz -0 -v $img" "$logged" "PISHRINK_XZ=-0 with -Z -v appends -v to override options"
  assert_contains "$out" "${img}:" "PISHRINK_XZ=-0 with -Z -v emits xz verbose output"
  assert_file_exists "$archive" "PISHRINK_XZ=-0 with -Z -v produced .xz archive"
  if xz -dc "$archive" > "$unpacked" && check_ext_fs "$unpacked" 1; then
    log_pass "PISHRINK_XZ=-0 (-Z -v) archive decompressed & passed e2fsck -fn"
    verify_ext4_contents "$unpacked" 1 "PISHRINK_XZ=-0 (-Z -v)"
  else
    log_fail "PISHRINK_XZ=-0 (-Z -v) failed decompression or e2fsck -fn"
  fi
}

test_compress_copy_without_extension() {
  local src="$WORKDIR/comp-copy-noext-src.img"
  clone_fast_1part_template "$src"
  local src_sha
  src_sha="$(sha256sum "$src" | awk '{print $1}')"

  # -z copy mode with plain dst.img -> creates dst.img.gz
  local dst_gz_base="$WORKDIR/comp-copy-noext-gz.img"
  local unpacked_gz="$WORKDIR/comp-copy-noext-gz-unpacked.img"
  local out rc=0
  out="$("$PISHRINK_SH" -n -s -z "$src" "$dst_gz_base" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "copy mode -z without .gz extension on target exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
  else
    assert_file_exists "${dst_gz_base}.gz" "copy mode -z created dst.img.gz"
    assert_file_not_exists "$dst_gz_base" "copy mode -z replaced uncompressed dst.img"
    if gzip -dc "${dst_gz_base}.gz" > "$unpacked_gz" && check_ext_fs "$unpacked_gz" 1; then
      log_pass "copy mode -z (no ext) decompressed & passed e2fsck -fn"
      verify_ext4_contents "$unpacked_gz" 1 "copy mode -z (no ext)"
    else
      log_fail "copy mode -z (no ext) failed decompression or e2fsck -fn"
    fi
  fi

  # -Z copy mode with plain dst.img -> creates dst.img.xz
  local dst_xz_base="$WORKDIR/comp-copy-noext-xz.img"
  local unpacked_xz="$WORKDIR/comp-copy-noext-xz-unpacked.img"
  rc=0
  out="$("$PISHRINK_SH" -n -s -Z "$src" "$dst_xz_base" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "copy mode -Z without .xz extension on target exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
  else
    assert_file_exists "${dst_xz_base}.xz" "copy mode -Z created dst.img.xz"
    assert_file_not_exists "$dst_xz_base" "copy mode -Z replaced uncompressed dst.img"
    if xz -dc "${dst_xz_base}.xz" > "$unpacked_xz" && check_ext_fs "$unpacked_xz" 1; then
      log_pass "copy mode -Z (no ext) decompressed & passed e2fsck -fn"
      verify_ext4_contents "$unpacked_xz" 1 "copy mode -Z (no ext)"
    else
      log_fail "copy mode -Z (no ext) failed decompression or e2fsck -fn"
    fi
  fi

  local src_sha_after
  src_sha_after="$(sha256sum "$src" | awk '{print $1}')"
  assert_eq "$src_sha" "$src_sha_after" "copy+compress without target extension left src untouched"
}

test_compress_conflicting_flags() {
  local img_xz="$WORKDIR/conflict-z-Z.img"
  local unpacked_xz="$WORKDIR/conflict-z-Z-unpacked.img"
  clone_fast_1part_template "$img_xz"

  local out rc=0
  out="$("$PISHRINK_SH" -n -s -z -Z "$img_xz" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "conflicting flags -z -Z exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
  else
    assert_file_exists "${img_xz}.xz" "conflicting flags -z -Z: last flag (-Z) wins -> .xz created"
    assert_file_not_exists "${img_xz}.gz" "conflicting flags -z -Z: .gz not created"
    assert_file_not_exists "$img_xz" "conflicting flags -z -Z: uncompressed input removed"
    if xz -dc "${img_xz}.xz" > "$unpacked_xz" && check_ext_fs "$unpacked_xz" 1; then
      log_pass "conflicting flags -z -Z decompressed with xz & passed e2fsck -fn"
      verify_ext4_contents "$unpacked_xz" 1 "conflicting -z -Z"
    else
      log_fail "conflicting flags -z -Z failed xz decompression or e2fsck -fn"
    fi
  fi

  local img_gz="$WORKDIR/conflict-Z-z.img"
  local unpacked_gz="$WORKDIR/conflict-Z-z-unpacked.img"
  clone_fast_1part_template "$img_gz"

  rc=0
  out="$("$PISHRINK_SH" -n -s -Z -z "$img_gz" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "conflicting flags -Z -z exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
  else
    assert_file_exists "${img_gz}.gz" "conflicting flags -Z -z: last flag (-z) wins -> .gz created"
    assert_file_not_exists "${img_gz}.xz" "conflicting flags -Z -z: .xz not created"
    assert_file_not_exists "$img_gz" "conflicting flags -Z -z: uncompressed input removed"
    if gzip -dc "${img_gz}.gz" > "$unpacked_gz" && check_ext_fs "$unpacked_gz" 1; then
      log_pass "conflicting flags -Z -z decompressed with gzip & passed e2fsck -fn"
      verify_ext4_contents "$unpacked_gz" 1 "conflicting -Z -z"
    else
      log_fail "conflicting flags -Z -z failed gzip decompression or e2fsck -fn"
    fi
  fi
}

test_debug_copy_compress_combo() {
  local logdir="$WORKDIR/debug-copy-compress"
  mkdir -p "$logdir"
  local src="$logdir/src.img"
  local dst="$logdir/dst.img"
  local unpacked="$logdir/dst-unpacked.img"
  clone_fast_1part_template "$src"

  # Set a distinctive non-root uid:gid on src so log ownership matching is genuinely verified
  chown 1234:5678 "$src"
  local src_owner src_sha
  src_owner="$(stat -c %u:%g "$src")"
  src_sha="$(sha256sum "$src" | awk '{print $1}')"
  assert_eq "1234:5678" "$src_owner" "distinctive ownership set on src image"

  local rc=0
  (
    cd "$logdir" && "$PISHRINK_SH" -n -s -d -z "$src" "$dst"
  ) > "$logdir/console.out" 2>&1 || rc=$?
  assert_eq "0" "$rc" "-n -s -d -z copy+compress run exits 0"
  if (( rc != 0 )); then
    cat "$logdir/console.out" >&2
    return 1
  fi

  local wait_i=0
  while (( wait_i < 20 )); do
    if [[ -s "$logdir/pishrink.log" ]] && grep -q 'aftersize:' "$logdir/pishrink.log" 2>/dev/null; then
      break
    fi
    sleep 0.1
    wait_i=$((wait_i + 1))
  done

  assert_file_exists "${dst}.gz" "-n -s -d -z created compressed destination ${dst}.gz"
  assert_file_not_exists "$dst" "-n -s -d -z removed uncompressed copy destination"

  local src_sha_after
  src_sha_after="$(sha256sum "$src" | awk '{print $1}')"
  assert_eq "$src_sha" "$src_sha_after" "-n -s -d -z left source image untouched"

  if gzip -dc "${dst}.gz" > "$unpacked" && check_ext_fs "$unpacked" 1; then
    log_pass "-n -s -d -z archive decompressed & passed e2fsck -fn"
    verify_ext4_contents "$unpacked" 1 "-n -s -d -z"
  else
    log_fail "-n -s -d -z archive failed decompression or e2fsck -fn"
  fi

  assert_file_exists "$logdir/pishrink.log" "-n -s -d -z created pishrink.log"
  if [[ -s "$logdir/pishrink.log" ]]; then
    log_pass "-n -s -d -z pishrink.log is non-empty"
    local log_content log_owner
    log_content="$(cat "$logdir/pishrink.log")"
    assert_contains "$log_content" "aftersize:" "-n -s -d -z pishrink.log contains aftersize:"
    log_owner="$(stat -c %u:%g "$logdir/pishrink.log")"
    assert_eq "$src_owner" "$log_owner" "-n -s -d -z pishrink.log ownership matches src ($src_owner)"
  else
    log_fail "-n -s -d -z pishrink.log is empty"
  fi
}

# ---------------------------------------------------------------------------
# 6b. CLI help/usage, update check (-n vs default), and repair (-r)
# ---------------------------------------------------------------------------

test_cli_help_and_usage() {
  local fast_curl_dir="$WORKDIR/cli-help-nocurl"
  mkdir -p "$fast_curl_dir"
  cat <<'EOF' > "$fast_curl_dir/curl"
#!/bin/sh
exit 1
EOF
  chmod 755 "$fast_curl_dir/curl"

  local dummy="$WORKDIR/cli-help-dummy.img"
  : > "$dummy"

  local out rc

  # -h prints usage and exits 1
  rc=0
  out="$("$PISHRINK_SH" -h 2>&1)" || rc=$?
  assert_eq "1" "$rc" "-h exits with code 1"
  assert_contains "$out" "Usage:" "-h prints Usage:"
  assert_contains "$out" "[-adhnrsvzZ]" "-h usage lists supported flags"

  # No args at all prints usage and exits 1 (mock curl avoids waiting on network)
  rc=0
  out="$(PATH="$fast_curl_dir:$PATH" "$PISHRINK_SH" 2>&1)" || rc=$?
  assert_eq "1" "$rc" "no arguments exits with code 1"
  assert_contains "$out" "Usage:" "no arguments prints Usage:"

  # Flags only (-n, no positional image) prints usage and exits 1
  rc=0
  out="$("$PISHRINK_SH" -n 2>&1)" || rc=$?
  assert_eq "1" "$rc" "-n with no positional image exits with code 1"
  assert_contains "$out" "Usage:" "-n with no positional image prints Usage:"

  # Unknown flag (-q) prints usage and exits 1
  rc=0
  out="$("$PISHRINK_SH" -q "$dummy" 2>&1)" || rc=$?
  assert_eq "1" "$rc" "unknown flag -q exits with code 1"
  assert_contains "$out" "Usage:" "unknown flag -q prints Usage:"
}

test_cli_update_check() {
  local mock_dir="$WORKDIR/mock-curl-update"
  local curl_log="$mock_dir/curl.log"
  mkdir -p "$mock_dir"

  cat <<EOF > "$mock_dir/curl"
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$curl_log"
printf '{"tag_name":"v99.99.99"}\n'
exit 0
EOF
  chmod 755 "$mock_dir/curl"

  # 1. With -n: mock curl must NEVER be invoked
  local img_n="$WORKDIR/update-check-disabled.img"
  clone_fast_1part_template "$img_n"
  rm -f "$curl_log"

  local out rc=0
  out="$(PATH="$mock_dir:$PATH" "$PISHRINK_SH" -n -s "$img_n" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "shrink with -n exits 0"
  assert_file_not_exists "$curl_log" "with -n, curl is never invoked"
  assert_not_contains "$out" "WARNING: You do not appear to be running the latest version of PiShrink" \
    "with -n, no outdated-version warning is emitted"
  if check_ext_fs "$img_n" 1; then
    log_pass "update-check (-n) shrunk image passes e2fsck -fn"
  else
    log_fail "update-check (-n) shrunk image failed e2fsck -fn"
  fi

  # 2. Without -n: mock curl IS invoked, warning emitted, and shrink succeeds
  local img_def="$WORKDIR/update-check-enabled.img"
  clone_fast_1part_template "$img_def"
  rm -f "$curl_log"

  local orig_size
  orig_size="$(stat -c %s "$img_def")"
  rc=0
  out="$(PATH="$mock_dir:$PATH" "$PISHRINK_SH" -s "$img_def" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "shrink without -n exits 0 even when newer version is advertised"
  assert_file_exists "$curl_log" "without -n, mock curl was invoked"
  if [[ -f "$curl_log" ]]; then
    local curl_args
    curl_args="$(cat "$curl_log")"
    assert_contains "$curl_args" "https://api.github.com/repos/Drewsif/PiShrink/releases/latest" \
      "without -n, curl queried GitHub releases/latest endpoint"
  fi
  assert_contains "$out" "WARNING: You do not appear to be running the latest version of PiShrink" \
    "without -n, outdated-version warning is emitted"
  assert_contains "$out" "v99.99.99" \
    "without -n, warning includes latest tag v99.99.99"

  local new_size
  new_size="$(stat -c %s "$img_def")"
  assert_lt "$new_size" "$orig_size" "without -n, image still shrank cleanly"
  if check_ext_fs "$img_def" 1; then
    log_pass "update-check (default) shrunk image passes e2fsck -fn"
    verify_ext4_contents "$img_def" 1 "update-check (default)"
  else
    log_fail "update-check (default) shrunk image failed e2fsck -fn"
  fi
}

test_cli_repair_flag() {
  # Create a sparse 152 MiB single-partition MBR image (p1 = 151 MiB > 128 MiB) so
  # mkfs.ext4 -b 4096 creates a genuine backup superblock at block 32768.
  local base_repair="$WORKDIR/repair-base-152m.img"
  create_1part_mbr_img "$base_repair" 152

  # Confirm backup superblock 32768 genuinely exists on the template filesystem
  local loop sb_info
  loop="$(attach_part_loop "$base_repair" 1)" || {
    log_fail "repair: failed to attach loop on 152 MiB template"
    return 1
  }
  sb_info="$(dumpe2fs "$loop" 2>/dev/null | grep -i "Backup superblock at 32768" || true)"
  # Ensure s_lastcheck >= s_mtime deterministically regardless of 1-second wall-clock
  # boundary ticks between mkfs.ext4 and umount, so Subcase 1 (where mock -pf returns 4
  # and fallback e2fsck -y runs without -f) is never rejected by resize2fs -p.
  e2fsck -fy "$loop" >/dev/null 2>&1 || true
  detach_loop "$loop"
  assert_contains "$sb_info" "32768" "152 MiB ext4 template genuinely has backup superblock at block 32768"

  local real_e2fsck
  real_e2fsck="$(command -v e2fsck)"

  # Subcase 1: Phase 1 recovery (-pf returns 4, -y succeeds via real e2fsck)
  local mock_p1="$WORKDIR/mock-e2fsck-phase1"
  local log_p1="$mock_p1/e2fsck.log"
  mkdir -p "$mock_p1"
  cat <<EOF > "$mock_p1/e2fsck"
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log_p1"
if [[ "\${1:-}" == "-pf" ]]; then
  exit 4
fi
exec "$real_e2fsck" "\$@"
EOF
  chmod 755 "$mock_p1/e2fsck"

  local img_p1="$WORKDIR/repair-phase1.img"
  cp --sparse=always "$base_repair" "$img_p1"
  local out rc=0 calls
  out="$(PATH="$mock_p1:$PATH" "$PISHRINK_SH" -n -s "$img_p1" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "Phase 1 recovery (-pf rc=4, -y ok) exits 0"
  assert_contains "$out" "Filesystem error detected!" "Phase 1 recovery logs filesystem error"
  assert_contains "$out" "Trying to recover corrupted filesystem" "Phase 1 recovery logs recovery attempt"
  assert_not_contains "$out" "Phase 2" "Phase 1 recovery does not enter Phase 2"
  calls="$(cat "$log_p1")"
  assert_contains "$calls" "-pf " "Phase 1 recovery invoked e2fsck -pf"
  assert_contains "$calls" "-y " "Phase 1 recovery invoked e2fsck -y"
  assert_not_contains "$calls" "-b 32768" "Phase 1 recovery did not invoke backup superblock check"
  if check_ext_fs "$img_p1" 1; then
    log_pass "Phase 1 recovery shrunk image passes e2fsck -fn"
    verify_ext4_contents "$img_p1" 1 "repair Phase 1"
  else
    log_fail "Phase 1 recovery shrunk image failed e2fsck -fn"
  fi

  # Subcase 2: Phase 1 fails (-pf rc=4 and -y rc=4) WITHOUT -r -> exits 9
  local mock_p2="$WORKDIR/mock-e2fsck-phase2"
  local log_p2="$mock_p2/e2fsck.log"
  mkdir -p "$mock_p2"
  cat <<EOF > "$mock_p2/e2fsck"
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log_p2"
if [[ "\${1:-}" == "-pf" || "\${1:-}" == "-y" ]]; then
  exit 4
fi
exec "$real_e2fsck" "\$@"
EOF
  chmod 755 "$mock_p2/e2fsck"

  local img_fail="$WORKDIR/repair-fail-no-r.img"
  cp --sparse=always "$base_repair" "$img_fail"
  : > "$log_p2"
  rc=0
  out="$(PATH="$mock_p2:$PATH" "$PISHRINK_SH" -n -s "$img_fail" 2>&1)" || rc=$?
  assert_eq "9" "$rc" "Phase 1 failure without -r exits with code 9"
  assert_contains "$out" "Filesystem recoveries failed. Giving up..." "Phase 1 failure without -r emits give-up error"
  assert_not_contains "$out" "Phase 2" "without -r, Phase 2 is not attempted"
  calls="$(cat "$log_p2")"
  assert_contains "$calls" "-pf " "without -r: invoked e2fsck -pf"
  assert_contains "$calls" "-y " "without -r: invoked e2fsck -y"
  assert_not_contains "$calls" "-b 32768" "without -r: never invoked e2fsck -fy -b 32768"

  # Subcase 3: Phase 1 fails (-pf rc=4 and -y rc=4) WITH -r -> Phase 2 (-fy -b 32768) runs real e2fsck & succeeds
  local img_r="$WORKDIR/repair-phase2-with-r.img"
  cp --sparse=always "$base_repair" "$img_r"
  local orig_size
  orig_size="$(stat -c %s "$img_r")"
  : > "$log_p2"
  rc=0
  out="$(PATH="$mock_p2:$PATH" "$PISHRINK_SH" -n -s -r "$img_r" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "Phase 2 recovery with -r (real e2fsck -fy -b 32768) exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi
  assert_contains "$out" "Trying to recover corrupted filesystem - Phase 2" "with -r, logs Phase 2 recovery"
  calls="$(cat "$log_p2")"
  assert_contains "$calls" "-pf " "with -r: invoked e2fsck -pf"
  assert_contains "$calls" "-y " "with -r: invoked e2fsck -y"
  assert_contains "$calls" "-fy -b 32768 " "with -r: invoked real e2fsck -fy -b 32768"

  local new_size
  new_size="$(stat -c %s "$img_r")"
  assert_lt "$new_size" "$((orig_size - 80 * 1024 * 1024))" "with -r, 152 MiB image shrank significantly after Phase 2 repair"
  if check_ext_fs "$img_r" 1; then
    log_pass "with -r Phase 2 shrunk image passes e2fsck -fn"
    verify_ext4_contents "$img_r" 1 "repair Phase 2 (-r)"
  else
    log_fail "with -r Phase 2 shrunk image failed e2fsck -fn"
  fi
}

# ---------------------------------------------------------------------------
# 7. Negative / error-handling tests
# ---------------------------------------------------------------------------

test_error_missing_file() {
  local rc=0
  "$PISHRINK_SH" -n "$WORKDIR/definitely-does-not-exist.img" >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "missing image file exits with code 2"
}

test_error_non_root() {
  if (( EUID != 0 )); then
    log_skip "non-root test skipped because runner is not root"
    return 0
  fi

  # Create a world-traversable dir & readable dummy file so nobody passes the -f check
  # and hits the EUID != 0 check cleanly.
  local nr_dir
  nr_dir="$(mktemp -d "$TEST_TMP_BASE/pishrink-nonroot.XXXXXX")"
  register_tmp "$nr_dir"
  chmod 755 "$nr_dir"
  local dummy="$nr_dir/dummy.img"
  printf 'placeholder\n' > "$dummy"
  chmod 644 "$dummy"

  # Ensure nobody can read/execute pishrink.sh (if repo path is restrictive, copy to nr_dir)
  local script_to_run="$PISHRINK_SH"
  if ! runuser -u nobody -- test -r "$PISHRINK_SH" 2>/dev/null; then
    cp "$PISHRINK_SH" "$nr_dir/pishrink.sh"
    chmod 755 "$nr_dir/pishrink.sh"
    script_to_run="$nr_dir/pishrink.sh"
  fi

  local rc=0
  if command -v runuser >/dev/null 2>&1; then
    runuser -u nobody -- bash "$script_to_run" -n "$dummy" >/dev/null 2>&1 || rc=$?
  elif command -v su >/dev/null 2>&1; then
    su -s /bin/bash nobody -c "bash '$script_to_run' -n '$dummy'" >/dev/null 2>&1 || rc=$?
  else
    log_skip "neither runuser nor su available for non-root test"
    return 0
  fi

  assert_eq "3" "$rc" "non-root invocation exits with code 3"
}

test_error_no_partition_table() {
  local raw="$WORKDIR/raw-no-ptable.img"
  truncate -s 16M "$raw"

  local rc=0
  "$PISHRINK_SH" -n "$raw" >/dev/null 2>&1 || rc=$?
  assert_eq "6" "$rc" "raw image with no partition table exits with code 6"
}

test_error_non_ext_last_part() {
  local img="$WORKDIR/fat32-last-part.img"
  truncate -s 40M "$img"
  parted -s "$img" mklabel msdos
  parted -s "$img" mkpart primary fat32 1MiB 100%

  local loop
  loop="$(attach_part_loop "$img" 1)"
  mkfs.vfat -F 32 "$loop" >/dev/null
  detach_loop "$loop"

  local rc=0
  "$PISHRINK_SH" -n "$img" >/dev/null 2>&1 || rc=$?
  assert_eq "7" "$rc" "image with FAT32 last partition exits with code 7"
}

test_error_missing_required_tool() {
  local no_pigz_bin="$WORKDIR/no-pigz-bin"
  mkdir -p "$no_pigz_bin"

  local tool tool_path
  for tool in bash env parted losetup tune2fs md5sum e2fsck resize2fs; do
    tool_path="$(command -v "$tool")"
    ln -sf "$tool_path" "$no_pigz_bin/$tool"
  done

  local dummy="$WORKDIR/missing-tool-dummy.img"
  printf 'placeholder\n' > "$dummy"

  local out rc=0
  out="$(PATH="$no_pigz_bin" bash "$PISHRINK_SH" -n -za "$dummy" 2>&1)" || rc=$?
  assert_eq "4" "$rc" "missing pigz with -za exits with code 4"
  assert_contains "$out" "pigz is not installed" "missing pigz emits expected error message"
}

test_autoexpand_rollback_on_resize2fs_failure() {
  local mock_dir="$WORKDIR/mock-resize2fs-fail"
  local resize_log="$mock_dir/resize2fs.log"
  mkdir -p "$mock_dir"

  local real_resize2fs
  real_resize2fs="$(command -v resize2fs)"
  cat <<EOF > "$mock_dir/resize2fs"
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$resize_log"
if [[ "\${1:-}" == "-P" ]]; then
  exec "$real_resize2fs" "\$@"
fi
echo "simulated resize2fs failure on: \$*" >&2
exit 1
EOF
  chmod 755 "$mock_dir/resize2fs"

  # 1. Systemd auto-expand rollback on resize2fs failure (exit 12)
  local img_sys="$WORKDIR/rollback-systemd.img"
  clone_2part_template "$img_sys"
  : > "$resize_log"

  local out rc=0 calls
  out="$(PATH="$mock_dir:$PATH" "$PISHRINK_SH" -n "$img_sys" 2>&1)" || rc=$?
  assert_eq "12" "$rc" "systemd rollback: resize2fs failure exits with code 12"
  assert_contains "$out" "Configured systemd auto-expand service (pishrink-expand.service)" \
    "systemd rollback: auto-expand was installed prior to resize2fs failure"
  assert_contains "$out" "resize2fs failed with rc 1" \
    "systemd rollback: emitted resize2fs failure error"
  calls="$(cat "$resize_log")"
  assert_contains "$calls" "-P " "systemd rollback: resize2fs -P succeeded first"
  assert_contains "$calls" "-p " "systemd rollback: resize2fs -p was attempted and failed"

  if check_ext_fs "$img_sys" 2; then
    log_pass "systemd rollback: p2 still passes e2fsck -fn"
  else
    log_fail "systemd rollback: p2 failed e2fsck -fn"
  fi
  verify_ext4_contents "$img_sys" 2 "systemd rollback" "_cb_verify_no_systemd"

  # 2. Legacy rc.local auto-expand rollback on resize2fs failure (exit 12)
  local img_rc="$WORKDIR/rollback-rclocal.img"
  create_2part_mbr_img "$img_rc" "rclocal" 112
  : > "$resize_log"

  rc=0
  out="$(PATH="$mock_dir:$PATH" "$PISHRINK_SH" -n "$img_rc" 2>&1)" || rc=$?
  assert_eq "12" "$rc" "rc.local rollback: resize2fs failure exits with code 12"
  assert_contains "$out" "falling back to legacy /etc/rc.local autoexpand" \
    "rc.local rollback: legacy rc.local auto-expand path triggered"
  assert_contains "$out" "Creating new /etc/rc.local" \
    "rc.local rollback: original /etc/rc.local was backed up prior to resize2fs failure"
  assert_contains "$out" "resize2fs failed with rc 1" \
    "rc.local rollback: emitted resize2fs failure error"
  calls="$(cat "$resize_log")"
  assert_contains "$calls" "-P " "rc.local rollback: resize2fs -P succeeded first"
  assert_contains "$calls" "-p " "rc.local rollback: resize2fs -p was attempted and failed"

  if check_ext_fs "$img_rc" 2; then
    log_pass "rc.local rollback: p2 still passes e2fsck -fn"
  else
    log_fail "rc.local rollback: p2 failed e2fsck -fn"
  fi
  verify_ext4_contents "$img_rc" 2 "rc.local rollback" "_cb_verify_rclocal_rolled_back"
}

# ---------------------------------------------------------------------------
# 8. Appliance & HAOS synthetic layouts (8-part GPT HAOS, SquashFS MBR & GPT)
# ---------------------------------------------------------------------------

# Write a minimal SquashFS little-endian magic header ("hsqs") and deterministic
# non-ext payload at the start of partition <partnum>.
write_squashfs_stub() {
  local img="$1"
  local partnum="$2"
  local start
  start="$(get_part_start_bytes "$img" "$partnum")" || return 1

  # SquashFS little-endian magic ("hsqs") + non-ext header bytes
  printf 'hsqs\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00' \
    | dd of="$img" bs=1 seek="$start" conv=notrunc status=none
  dd if=/dev/zero bs=4096 count=16 status=none | tr '\0' 'S' \
    | dd of="$img" bs=1 seek="$((start + 4096))" conv=notrunc status=none
}

# Creates a 160 MiB 8-partition GPT image replicating Home Assistant OS (HAOS):
#   p1 hassos-boot      (FAT32, 36 MiB)
#   p2 hassos-kernel0   (raw,    4 MiB)
#   p3 hassos-system0   (SquashFS stub, 8 MiB)
#   p4 hassos-kernel1   (raw,    4 MiB)
#   p5 hassos-system1   (SquashFS stub, 8 MiB)
#   p6 hassos-bootstate (raw,    2 MiB)
#   p7 hassos-overlay   (ext4,  16 MiB)
#   p8 hassos-data      (ext4, ~81 MiB, data-only partition with no /etc)
create_haos_8part_gpt_img() {
  local img="$1"
  local size_mb="${2:-160}"

  rm -f "$img"
  truncate -s "${size_mb}M" "$img"
  parted -s "$img" mklabel gpt
  parted -s "$img" mkpart hassos-boot fat32 1MiB 37MiB
  parted -s "$img" mkpart hassos-kernel0 37MiB 41MiB
  parted -s "$img" mkpart hassos-system0 41MiB 49MiB
  parted -s "$img" mkpart hassos-kernel1 49MiB 53MiB
  parted -s "$img" mkpart hassos-system1 53MiB 61MiB
  parted -s "$img" mkpart hassos-bootstate 61MiB 63MiB
  parted -s "$img" mkpart hassos-overlay ext4 63MiB 79MiB
  parted -s "$img" mkpart hassos-data ext4 79MiB 100%

  # p1: FAT32 boot partition
  local loop mnt
  loop="$(attach_part_loop "$img" 1)" || return 1
  mkfs.vfat -F 32 -n HASSOSBOOT "$loop" >/dev/null || { detach_loop "$loop"; return 1; }
  detach_loop "$loop"

  # p3, p5: SquashFS read-only system slots
  write_squashfs_stub "$img" 3 || return 1
  write_squashfs_stub "$img" 5 || return 1

  # p7: ext4 overlay partition
  loop="$(attach_part_loop "$img" 7)" || return 1
  mkfs.ext4 -q -F -L hassos-overlay -b 4096 "$loop" || { detach_loop "$loop"; return 1; }
  detach_loop "$loop"

  # p8: ext4 data partition (no /etc rootfs)
  loop="$(attach_part_loop "$img" 8)" || return 1
  mkfs.ext4 -q -F -L hassos-data -b 4096 "$loop" || { detach_loop "$loop"; return 1; }
  mnt="$(mktemp -d "$WORKDIR/haos-data.XXXXXX")"
  register_mount "$mnt"
  mount "$loop" "$mnt" || { unmount_dir "$mnt"; detach_loop "$loop"; return 1; }

  mkdir -p "$mnt/supervisor" "$mnt/docker"
  printf '%s\n' "$SENTINEL_CONTENT" > "$mnt/supervisor/config.json"
  dd if=/dev/zero bs=1M count=4 status=none | tr '\0' 'H' > "$mnt/docker/layer.bin"
  sync

  unmount_dir "$mnt"
  detach_loop "$loop"
}

test_haos_8part_gpt_layout() {
  local img="$WORKDIR/haos-8part-gpt.img"
  create_haos_8part_gpt_img "$img" 160

  local orig_size orig_p1_sha orig_p3_sha orig_p7_sha p8_start
  orig_size="$(stat -c %s "$img")"
  orig_p1_sha="$(get_part_sha256 "$img" 1)"
  orig_p3_sha="$(get_part_sha256 "$img" 3)"
  orig_p7_sha="$(get_part_sha256 "$img" 7)"
  p8_start="$(get_part_start_bytes "$img" 8)"

  # Current pishrink.sh behavior on 8-partition GPT HAOS:
  # - Mounts p8 (hassos-data), logs "/etc not found, autoexpand will not be enabled"
  # - Shrinks p8 ext4 filesystem and truncates the file right after p8, exiting 0
  # - Known GPT caveats asserted below:
  #   1. Truncation chops off the backup GPT header at EOF, so parted fails on the
  #      shrunk image file itself (and re-running pishrink.sh exits 6) until flashed
  #      onto a disk >= original size where the primary GPT table is still intact.
  #   2. "parted mkpart primary ..." overwrites p8's GPT partition name from
  #      "hassos-data" to "primary" (though the ext4 FS label remains "hassos-data").
  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "HAOS 8-part GPT shrink currently exits 0"
  if (( rc != 0 )); then
    echo "$out" >&2
    return 1
  fi

  assert_contains "$out" "/etc not found, autoexpand will not be enabled" \
    "HAOS p8 (no /etc) skips autoexpand with clear message"

  local new_size
  new_size="$(stat -c %s "$img")"
  assert_lt "$new_size" "$((orig_size - 25 * 1024 * 1024))" \
    "HAOS 8-part GPT image shrank significantly"

  # Verify shrunk p8 ext4 filesystem directly at p8_start (parted cannot read truncated GPT)
  local loop mnt actual_sha fs_label
  loop="$(losetup -f --show -o "$p8_start" "$img")" || {
    log_fail "HAOS: failed to attach loop at p8_start=$p8_start"
    return 1
  }
  register_loop "$loop"

  if e2fsck -fn "$loop" >/dev/null 2>&1; then
    log_pass "HAOS shrunk p8 ext4 passes e2fsck -fn"
  else
    log_fail "HAOS shrunk p8 ext4 failed e2fsck -fn"
  fi

  fs_label="$(blkid -o value -s LABEL "$loop" 2>/dev/null || true)"
  assert_eq "hassos-data" "$fs_label" "HAOS p8 ext4 filesystem label preserved"

  mnt="$(mktemp -d "$WORKDIR/haos-verify.XXXXXX")"
  register_mount "$mnt"
  if mount -o ro "$loop" "$mnt"; then
    if [[ -f "$mnt/supervisor/config.json" ]]; then
      actual_sha="$(sha256sum "$mnt/supervisor/config.json" | awk '{print $1}')"
      assert_eq "$SENTINEL_SHA256" "$actual_sha" "HAOS p8 sentinel payload intact"
    else
      log_fail "HAOS p8 missing /supervisor/config.json"
    fi
    assert_file_not_exists "$mnt/PiShrink_zero_file" "HAOS p8 PiShrink_zero_file removed"
  else
    log_fail "HAOS: failed to mount shrunk p8 read-only"
  fi
  unmount_dir "$mnt"
  detach_loop "$loop"

  # Document & assert current GPT backup-header truncation behavior
  local parted_out parted_rc=0
  parted_out="$(parted -ms "$img" unit B print 2>&1)" || parted_rc=$?
  assert_ne "0" "$parted_rc" \
    "HAOS truncated GPT image currently causes parted to fail (missing backup GPT header)"
  assert_contains "$parted_out" "end of file while reading" \
    "HAOS truncated GPT parted error reports EOF"

  local rerun_rc=0
  "$PISHRINK_SH" -n "$img" >/dev/null 2>&1 || rerun_rc=$?
  assert_eq "6" "$rerun_rc" \
    "re-running pishrink.sh -n on truncated GPT image exits 6 (parted failure)"

  # Simulate flashing to original-size media: primary GPT header recovers all 8 partitions
  local flashed="$WORKDIR/haos-8part-flashed.img"
  cp --sparse=always "$img" "$flashed"
  truncate -s "$orig_size" "$flashed"

  local flashed_p8_line
  flashed_p8_line="$(parted -ms "$flashed" unit B print 2>/dev/null | awk -F: '$1 == "8" {print; exit}')"
  assert_contains "$flashed_p8_line" ":ext4:primary:" \
    "HAOS GPT p8 partition name is currently overwritten to 'primary' by mkpart"

  local flashed_p1_sha flashed_p3_sha flashed_p7_sha
  flashed_p1_sha="$(get_part_sha256 "$flashed" 1)"
  flashed_p3_sha="$(get_part_sha256 "$flashed" 3)"
  flashed_p7_sha="$(get_part_sha256 "$flashed" 7)"
  assert_eq "$orig_p1_sha" "$flashed_p1_sha" "HAOS p1 (hassos-boot) byte-for-byte intact"
  assert_eq "$orig_p3_sha" "$flashed_p3_sha" "HAOS p3 (hassos-system0 SquashFS) byte-for-byte intact"
  assert_eq "$orig_p7_sha" "$flashed_p7_sha" "HAOS p7 (hassos-overlay) byte-for-byte intact"

  if check_ext_fs "$flashed" 7; then
    log_pass "HAOS p7 (hassos-overlay) passes e2fsck -fn"
  else
    log_fail "HAOS p7 (hassos-overlay) failed e2fsck -fn"
  fi
  if check_ext_fs "$flashed" 8; then
    log_pass "HAOS flashed p8 (hassos-data) passes e2fsck -fn"
  else
    log_fail "HAOS flashed p8 (hassos-data) failed e2fsck -fn"
  fi
}

_run_squashfs_appliance_test() {
  local label="$1"
  local ptable="$2" # msdos | gpt

  local img="$WORKDIR/appliance-squashfs-${ptable}.img"
  rm -f "$img"
  truncate -s 68M "$img"
  parted -s "$img" mklabel "$ptable"
  if [[ "$ptable" == "gpt" ]]; then
    parted -s "$img" mkpart boot fat32 1MiB 37MiB
    parted -s "$img" mkpart system 37MiB 100%
  else
    parted -s "$img" mkpart primary fat32 1MiB 37MiB
    parted -s "$img" mkpart primary 37MiB 100%
  fi

  local loop
  loop="$(attach_part_loop "$img" 1)" || return 1
  mkfs.vfat -F 32 -n SYSTEM "$loop" >/dev/null || { detach_loop "$loop"; return 1; }
  detach_loop "$loop"

  write_squashfs_stub "$img" 2 || return 1

  local orig_size orig_sha
  orig_size="$(stat -c %s "$img")"
  orig_sha="$(sha256sum "$img" | awk '{print $1}')"

  local out rc=0
  out="$("$PISHRINK_SH" -n "$img" 2>&1)" || rc=$?
  assert_eq "7" "$rc" "$label: SquashFS last partition exits cleanly with code 7"
  assert_contains "$out" "tune2fs failed. Unable to shrink this type of image" \
    "$label: emits clear tune2fs unsupported-image error"

  local new_size new_sha
  new_size="$(stat -c %s "$img")"
  new_sha="$(sha256sum "$img" | awk '{print $1}')"
  assert_eq "$orig_size" "$new_size" "$label: image file size unchanged on error"
  assert_eq "$orig_sha" "$new_sha" "$label: image SHA256 completely unchanged (no corruption)"
}

test_error_squashfs_last_part_mbr() {
  _run_squashfs_appliance_test "Appliance SquashFS MBR" "msdos"
}

test_error_squashfs_last_part_gpt() {
  _run_squashfs_appliance_test "Appliance SquashFS GPT" "gpt"
}

# ---------------------------------------------------------------------------
# Main execution
# ---------------------------------------------------------------------------

main() {
  log_info "Starting Tier 1 (Lint & Synthetic Disk Image Tests)"
  log_info "REPO_ROOT=$REPO_ROOT"
  log_info "PISHRINK_SH=$PISHRINK_SH"
  log_info "WORKDIR=$WORKDIR"

  # 1. Lint
  run_test "Lint: pishrink.sh syntax (bash -n)" test_lint_pishrink_syntax
  run_test "Lint: pishrink.sh LF line endings (issue #347)" test_lint_no_crlf
  run_test "Lint: embedded pishrink-expand.sh syntax" test_lint_embedded_expand_script

  # 2. Standard 2-partition MBR
  run_test "2-part MBR: in-place shrink + full integrity" test_2part_inplace_shrink
  run_test "2-part MBR: idempotency & already-shrunk path" test_2part_idempotency
  run_test "2-part MBR: copy mode (src unchanged, dst shrunk)" test_2part_copy_mode
  run_test "2-part MBR: zeroed-bootcode disk ID preserved (issue #255)" test_zero_bootcode_mbr_disk_id
  run_test "Sticky dir (/tmp): non-root-owned image shrink & truncate (issue #336)" test_sticky_dir_nonroot_image

  # 3. Single-partition MBR
  run_test "1-part MBR: ext4-only layout" test_single_part_mbr

  # 4. Extended / logical partition
  run_test "Extended/logical MBR: p1 FAT32 + p2 ext + p5 logical ext4" test_logical_partition

  # 5. Auto-expand branches
  run_test "Auto-expand: legacy /etc/rc.local fallback" test_autoexpand_rclocal
  run_test "Auto-expand: false-positive systemd dirs without binary fall back to rc.local" test_autoexpand_false_positive_systemd_dirs
  run_test "Auto-expand: minimal /etc without systemd or rc.local (issue #343)" test_autoexpand_minimal_etc
  run_test "Auto-expand: -s skip flag leaves systemd untouched" test_skip_autoexpand_flag
  run_test "Auto-expand: read-only & overlayroot images skip auto-expand (issue #227)" test_autoexpand_readonly_rootfs_skip
  run_test "Auto-expand: rw/remount-ro/disabled overlayroot still enable auto-expand (issue #227)" test_autoexpand_readonly_rootfs_no_false_positives
  run_test "Auto-expand unit: pishrink-expand.sh RO/overlay boot-time bailout (issue #227)" test_unit_expand_script_readonly_bailout
  run_test "Auto-expand unit: pishrink-expand.sh helpers (is_gpt_disk, cmdline_tokens, notify_kernel)" test_unit_embedded_expand_functions

  # 6. Compression & utility flags
  run_test "Compression: -z (gzip)" test_compress_gzip
  run_test "Compression: -za (pigz)" test_compress_pigz
  run_test "Compression: -Z (xz)" test_compress_xz
  run_test "Compression: -Za (parallel xz)" test_compress_xz_parallel
  run_test "Compression: copy mode with .gz and .xz target extensions" test_compress_copy_target_extensions
  run_test "Compression: verbose variants (-zv, -Zv, -zav, -Zav)" test_compress_verbose_variants
  run_test "Compression: PISHRINK_GZIP & PISHRINK_XZ env var overrides" test_compress_env_var_overrides
  run_test "Compression: copy mode without target extension (-z, -Z)" test_compress_copy_without_extension
  run_test "Compression: conflicting flags (-z -Z vs -Z -z, last wins)" test_compress_conflicting_flags
  run_test "Utility: -v -d verbose & debug log creation" test_verbose_debug_log
  run_test "Utility: -d + copy mode + compression (-n -s -d -z) ownership & log" test_debug_copy_compress_combo

  # 6b. CLI help/usage, update check, and filesystem repair
  run_test "CLI: help, missing args, and unknown flag (-h, no args, -q)" test_cli_help_and_usage
  run_test "CLI: update check (-n suppresses curl; default queries & warns)" test_cli_update_check
  run_test "CLI: filesystem repair Phase 1 & -r Phase 2 (e2fsck -fy -b 32768)" test_cli_repair_flag

  # 7. Negative / error handling & rollback
  run_test "Error handling: missing file -> exit 2" test_error_missing_file
  run_test "Error handling: non-root invocation -> exit 3" test_error_non_root
  run_test "Error handling: missing required tool (pigz with -za) -> exit 4" test_error_missing_required_tool
  run_test "Error handling: raw file with no partition table -> exit 6" test_error_no_partition_table
  run_test "Error handling: non-ext (FAT32) last partition -> exit 7" test_error_non_ext_last_part
  run_test "Rollback: resize2fs failure (exit 12) reverts systemd & rc.local auto-expand" test_autoexpand_rollback_on_resize2fs_failure

  # 8. Appliance & HAOS synthetic layouts
  run_test "HAOS 8-part GPT: shrink behavior, data integrity & GPT caveats" test_haos_8part_gpt_layout
  run_test "Appliance SquashFS MBR: non-ext last partition -> exit 7 unchanged" test_error_squashfs_last_part_mbr
  run_test "Appliance SquashFS GPT: non-ext last partition -> exit 7 unchanged" test_error_squashfs_last_part_gpt

  print_summary "Tier 1 (Synthetic)"
}

main "$@"
