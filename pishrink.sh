#!/usr/bin/env bash

# Project: PiShrink
# Description: PiShrink is a bash script that automatically shrink a pi image that will then resize to the max size of the SD card on boot.
# Link: https://github.com/Drewsif/PiShrink

version="v26.12.16"
startSeconds=$SECONDS

CURRENT_DIR="$(pwd)"
SCRIPTNAME="${0##*/}"
MYNAME="${SCRIPTNAME%.*}"
LOGFILE="${CURRENT_DIR}/${SCRIPTNAME%.*}.log"
REQUIRED_TOOLS="parted losetup tune2fs md5sum e2fsck resize2fs"
ZIPTOOLS=("gzip xz")
declare -A ZIP_PARALLEL_TOOL=( [gzip]="pigz" [xz]="xz" ) # parallel zip tool to use in parallel mode
declare -A ZIP_PARALLEL_OPTIONS=( [gzip]="-f9" [xz]="-T0" ) # options for zip tools in parallel mode
declare -A ZIPEXTENSIONS=( [gzip]="gz" [xz]="xz" ) # extensions of zipped files

function info() {
	echo "$SCRIPTNAME: $1"
}

function error() {
	echo -n "$SCRIPTNAME: ERROR occurred in line $1: "
	shift
	echo "$@"
}

function cleanup() {
	if [ -n "$mountdir" ] && mountpoint -q "$mountdir" 2>/dev/null; then
		umount "$mountdir" 2>/dev/null
	fi
	if [ -n "$loopback" ] && losetup "$loopback" &>/dev/null; then
		losetup -d "$loopback"
	fi
	if [ -n "$mountdir" ] && [ -d "$mountdir" ]; then
		rmdir "$mountdir" 2>/dev/null
	fi
	if [ "$debug" = true ]; then
		local old_owner=$(stat -c %u:%g "$src")
		chown "$old_owner" "$LOGFILE"
	fi

}

function logVariables() {
	if [ "$debug" = true ]; then
		echo "Line $1" >> "$LOGFILE"
		shift
		local v var
		for var in "$@"; do
			eval "v=\$$var"
			echo "$var: $v" >> "$LOGFILE"
		done
	fi
}

function checkFilesystem() {
	info "Checking filesystem"
	e2fsck -pf "$loopback"
	(( $? < 4 )) && return

	info "Filesystem error detected!"

	info "Trying to recover corrupted filesystem"
	e2fsck -y "$loopback"
	(( $? < 4 )) && return

if [[ $repair == true ]]; then
	info "Trying to recover corrupted filesystem - Phase 2"
	e2fsck -fy -b 32768 "$loopback"
	(( $? < 4 )) && return
fi
	error $LINENO "Filesystem recoveries failed. Giving up..."
	exit 9

}

function rollback_autoexpand() {
    if [ -z "$autoexpand_method" ]; then
        return
    fi
    if [ -z "$mountdir" ]; then
        mountdir=$(mktemp -d)
    fi
    if mount "$loopback" "$mountdir"; then
        if [ "$autoexpand_method" = "systemd" ]; then
            rm -f "$mountdir/etc/systemd/system/sysinit.target.wants/pishrink-expand.service"
            rm -f "$mountdir/etc/systemd/system/pishrink-expand.service"
            rm -f "$mountdir/usr/local/sbin/pishrink-expand.sh"
        elif [ "$autoexpand_method" = "rc.local" ]; then
            if [ -f "$mountdir/etc/rc.local.bak" ]; then
                mv -f "$mountdir/etc/rc.local.bak" "$mountdir/etc/rc.local"
            fi
            rm -f "$mountdir/usr/local/sbin/pishrink-expand.sh"
        fi
        umount "$mountdir"
    else
        info "WARNING: Unable to mount loopback to roll back autoexpand changes"
    fi
}

function write_expand_script() {
    if ! mkdir -p "$mountdir/usr/local/sbin"; then
        info "Unable to create /usr/local/sbin, autoexpand will not be enabled"
        return 1
    fi

    if ! cat <<'EOFEXPAND' > "$mountdir/usr/local/sbin/pishrink-expand.sh"
#!/usr/bin/env bash
## PiShrink https://github.com/Drewsif/PiShrink ##
set -u

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LANGUAGE=C
export LC_ALL=C
export LANG=C

ROOT_SOURCE=""
ROOT_DEV=""
ROOT_DISK=""
ROOT_PART=""
DISK_NAME=""
PART_NAME=""
PART_NUM=""

log() {
  echo "pishrink-expand: $*"
}

err() {
  echo "pishrink-expand: ERROR: $*" >&2
}

resolve_root_device() {
  local maj_min="" hex_mm="" mp_mm="" sys_part=""
  local cmdline_root="" resolved_cmdline="" token=""
  local -a cmdline_tokens=()

  if command -v findmnt >/dev/null 2>&1; then
    ROOT_SOURCE="$(findmnt -n -o SOURCE / 2>/dev/null | tail -n 1 || true)"
  fi
  if [ -z "$ROOT_SOURCE" ] && [ -r /proc/mounts ]; then
    ROOT_SOURCE="$(awk '$2 == "/" && $1 != "rootfs" { dev=$1 } END { print dev }' /proc/mounts 2>/dev/null || true)"
  fi

  # Strip btrfs/mount subvolume suffix (e.g. /dev/sda2[/@])
  ROOT_SOURCE="${ROOT_SOURCE%%\[*\]}"

  if [ -n "$ROOT_SOURCE" ] && [ -e "$ROOT_SOURCE" ]; then
    ROOT_DEV="$(readlink -f "$ROOT_SOURCE" 2>/dev/null || echo "$ROOT_SOURCE")"
  fi

  # Resolve major:minor from block device node first (works for btrfs too)
  if [ -n "$ROOT_DEV" ] && [ -b "$ROOT_DEV" ]; then
    hex_mm="$(stat -L -c '%t:%T' "$ROOT_DEV" 2>/dev/null || true)"
    if [[ "$hex_mm" =~ ^[0-9a-fA-F]+:[0-9a-fA-F]+$ ]]; then
      maj_min="$((16#${hex_mm%%:*})):$((16#${hex_mm##*:}))"
    fi
  fi

  # Handle /dev/root or missing node via mountpoint -d /
  if [ -z "$maj_min" ] || [[ "$maj_min" == 0:* ]] || [ ! -e "/sys/dev/block/$maj_min" ]; then
    maj_min=""
    if command -v mountpoint >/dev/null 2>&1; then
      mp_mm="$(mountpoint -d / 2>/dev/null || true)"
      if [[ "$mp_mm" =~ ^[1-9][0-9]*:[0-9]+$ ]] && [ -e "/sys/dev/block/$mp_mm" ]; then
        maj_min="$mp_mm"
      fi
    fi
  fi

  # Fallback to /proc/cmdline root=... if still unresolved
  if [ -z "$maj_min" ] && [ -r /proc/cmdline ]; then
    read -r -a cmdline_tokens < /proc/cmdline || true
    if [ "${#cmdline_tokens[@]}" -gt 0 ]; then
      for token in "${cmdline_tokens[@]}"; do
        case "$token" in
          root=*) cmdline_root="${token#root=}" ;;
        esac
      done
    fi
    case "$cmdline_root" in
      PARTUUID=*|UUID=*|PARTLABEL=*|LABEL=*)
        if command -v blkid >/dev/null 2>&1; then
          resolved_cmdline="$(blkid -t "$cmdline_root" -o device 2>/dev/null | head -n 1 || true)"
        fi
        ;;
      /dev/*)
        resolved_cmdline="$cmdline_root"
        ;;
    esac
    if [ -n "$resolved_cmdline" ] && [ -b "$resolved_cmdline" ]; then
      ROOT_DEV="$(readlink -f "$resolved_cmdline" 2>/dev/null || echo "$resolved_cmdline")"
      hex_mm="$(stat -L -c '%t:%T' "$ROOT_DEV" 2>/dev/null || true)"
      if [[ "$hex_mm" =~ ^[0-9a-fA-F]+:[0-9a-fA-F]+$ ]]; then
        maj_min="$((16#${hex_mm%%:*})):$((16#${hex_mm##*:}))"
      fi
    fi
  fi

  if [ -n "$maj_min" ] && [ -e "/sys/dev/block/$maj_min" ]; then
    sys_part="$(readlink -f "/sys/dev/block/$maj_min")"
    if [ -r "$sys_part/partition" ]; then
      PART_NUM="$(cat "$sys_part/partition")"
      PART_NAME="$(basename "$sys_part")"
      DISK_NAME="$(basename "$(dirname "$sys_part")")"
      ROOT_PART="/dev/$PART_NAME"
      ROOT_DISK="/dev/$DISK_NAME"
    else
      err "Root device (${ROOT_DEV:-$ROOT_SOURCE}, $maj_min) is not a standard partition (no sysfs partition attribute); cannot auto-expand."
      return 1
    fi
  elif [ -n "$ROOT_DEV" ] && [ "$ROOT_DEV" != "/dev/root" ]; then
    # Fallback regex parsing if sysfs is unavailable
    if [[ "$ROOT_DEV" =~ ^(/dev/(mmcblk[0-9]+|nvme[0-9]+n[0-9]+|loop[0-9]+|nbd[0-9]+|md[0-9]+))p([0-9]+)$ ]]; then
      ROOT_DISK="${BASH_REMATCH[1]}"
      PART_NUM="${BASH_REMATCH[3]}"
      ROOT_PART="$ROOT_DEV"
      DISK_NAME="$(basename "$ROOT_DISK")"
      PART_NAME="$(basename "$ROOT_PART")"
    elif [[ "$ROOT_DEV" =~ ^(/dev/[a-z]+)([0-9]+)$ ]]; then
      ROOT_DISK="${BASH_REMATCH[1]}"
      PART_NUM="${BASH_REMATCH[2]}"
      ROOT_PART="$ROOT_DEV"
      DISK_NAME="$(basename "$ROOT_DISK")"
      PART_NAME="$(basename "$ROOT_PART")"
    fi
  fi

  if [ -z "$ROOT_DISK" ] || [ -z "$ROOT_PART" ] || ! [[ "$PART_NUM" =~ ^[0-9]+$ ]] || [ ! -b "$ROOT_DISK" ] || [ ! -b "$ROOT_PART" ]; then
    err "Failed to resolve root disk/partition (source='${ROOT_SOURCE}', disk='${ROOT_DISK}', part='${ROOT_PART}', num='${PART_NUM}')."
    return 1
  fi

  return 0
}

get_partition_size() {
  local part_size=""
  if [ -r "/sys/class/block/${DISK_NAME}/${PART_NAME}/size" ]; then
    part_size="$(cat "/sys/class/block/${DISK_NAME}/${PART_NAME}/size")"
    if [[ "$part_size" =~ ^[0-9]+$ ]]; then
      echo "$part_size"
      return 0
    fi
  fi
  return 1
}

get_trailing_sectors() {
  local disk_sectors="" part_start="" part_size="" part_end=0
  if [ -r "/sys/class/block/${DISK_NAME}/size" ] && \
     [ -r "/sys/class/block/${DISK_NAME}/${PART_NAME}/start" ] && \
     [ -r "/sys/class/block/${DISK_NAME}/${PART_NAME}/size" ]; then
    disk_sectors="$(cat "/sys/class/block/${DISK_NAME}/size")"
    part_start="$(cat "/sys/class/block/${DISK_NAME}/${PART_NAME}/start")"
    part_size="$(cat "/sys/class/block/${DISK_NAME}/${PART_NAME}/size")"
    if [[ "$disk_sectors" =~ ^[0-9]+$ ]] && [[ "$part_start" =~ ^[0-9]+$ ]] && [[ "$part_size" =~ ^[0-9]+$ ]]; then
      part_end=$((part_start + part_size))
      if (( disk_sectors > part_end )); then
        echo $((disk_sectors - part_end))
      else
        echo 0
      fi
      return 0
    fi
  fi
  return 1
}

is_gpt_disk() {
  local pttype="" sfdisk_label=""
  if command -v blkid >/dev/null 2>&1; then
    pttype="$(blkid -p -o value -s PTTYPE "$ROOT_DISK" 2>/dev/null || true)"
    if [ "$pttype" = "gpt" ]; then
      return 0
    elif [ -n "$pttype" ]; then
      return 1
    fi
  fi
  if command -v sfdisk >/dev/null 2>&1; then
    sfdisk_label="$(sfdisk -l "$ROOT_DISK" 2>/dev/null | awk '/[Dd]isklabel [Tt]ype:/ { sub(/^[^:]*:[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); print tolower($0); exit }' || true)"
    if [ "$sfdisk_label" = "gpt" ]; then
      return 0
    elif [ -n "$sfdisk_label" ]; then
      return 1
    fi
  fi
  if command -v parted >/dev/null 2>&1; then
    if parted -ms "$ROOT_DISK" print 2>/dev/null | grep -qi ':gpt:'; then
      return 0
    fi
  fi
  return 1
}

fix_gpt_header() {
  log "Detected GPT partition table on ${ROOT_DISK}; relocating backup GPT header if needed"
  if command -v sgdisk >/dev/null 2>&1; then
    if sgdisk -e "$ROOT_DISK"; then
      return 0
    fi
    err "sgdisk -e failed on ${ROOT_DISK}; trying fallback GPT header fix"
  fi
  if command -v sfdisk >/dev/null 2>&1 && sfdisk --help 2>&1 | grep -q -- '--relocate'; then
    local -a sfdisk_reloc_opts=(--no-reread)
    if sfdisk --help 2>&1 | grep -q -- '--no-tell-kernel'; then
      sfdisk_reloc_opts+=(--no-tell-kernel)
    fi
    if sfdisk "${sfdisk_reloc_opts[@]}" --relocate gpt-bak-std "$ROOT_DISK"; then
      return 0
    fi
    err "sfdisk --relocate gpt-bak-std failed on ${ROOT_DISK}; trying fallback GPT header fix"
  fi
  if command -v parted >/dev/null 2>&1; then
    if parted --help 2>&1 | grep -q -- '--fix'; then
      if parted -s -f "$ROOT_DISK" print >/dev/null; then
        return 0
      fi
    else
      if printf 'Fix\n' | parted ---pretend-input-tty "$ROOT_DISK" print >/dev/null; then
        return 0
      fi
    fi
    err "parted GPT header fix failed on ${ROOT_DISK}"
  fi
  err "Unable to relocate GPT backup header on ${ROOT_DISK}"
  return 1
}

notify_kernel_partition_table() {
  local pre_part_size="${1:-}"
  local post_part_size="" updated_trailing="" reload_ok=false sysfs_checked=false

  if command -v partx >/dev/null 2>&1; then
    if partx -u -n "$PART_NUM" "$ROOT_DISK" || partx -u "$ROOT_DISK"; then
      reload_ok=true
    fi
  fi
  if [ "$reload_ok" != true ] && command -v partprobe >/dev/null 2>&1; then
    if partprobe "$ROOT_DISK"; then
      reload_ok=true
    fi
  fi

  # Verify via sysfs that the kernel sees an expanded partition (also covers BLKPG tools like parted)
  post_part_size="$(get_partition_size || true)"
  if [[ "$pre_part_size" =~ ^[0-9]+$ ]] && [[ "$post_part_size" =~ ^[0-9]+$ ]]; then
    sysfs_checked=true
    if (( post_part_size > pre_part_size )); then
      return 0
    fi
  fi

  updated_trailing="$(get_trailing_sectors || true)"
  if [[ "$updated_trailing" =~ ^[0-9]+$ ]]; then
    sysfs_checked=true
    if (( updated_trailing <= 2048 )); then
      return 0
    fi
  fi

  if [ "$sysfs_checked" = true ]; then
    if [ "$reload_ok" = true ]; then
      # Kernel reloaded partition table without error, yet partition did not grow (silent no-op)
      return 1
    fi
    # Kernel could not reload partition table online; expansion will complete on next boot
    return 2
  fi

  # Sysfs unavailable: fall back to reload exit status
  if [ "$reload_ok" = true ]; then
    return 0
  fi
  return 2
}

settle_udev() {
  if command -v udevadm >/dev/null 2>&1; then
    udevadm settle >/dev/null 2>&1 || true
  fi
}

expand_partition() {
  local trailing_sectors="" pre_part_size="" growpart_out="" growpart_rc=0 notify_rc=0 gpt_disk=false

  if is_gpt_disk; then
    gpt_disk=true
  fi

  if trailing_sectors="$(get_trailing_sectors)"; then
    if (( trailing_sectors <= 2048 )); then
      log "Partition ${ROOT_PART} already extends to end of ${ROOT_DISK} (${trailing_sectors} trailing sectors); skipping partition resize."
      return 0
    fi
  fi

  pre_part_size="$(get_partition_size || true)"

  # Method 1: growpart (handles MBR, GPT header relocation, and kernel notification)
  if command -v growpart >/dev/null 2>&1; then
    growpart_rc=0
    growpart_out="$(growpart "$ROOT_DISK" "$PART_NUM" 2>&1)" || growpart_rc=$?
    [ -n "$growpart_out" ] && echo "$growpart_out"
    if [ "$growpart_rc" -eq 0 ]; then
      log "growpart expanded ${ROOT_PART}"
      settle_udev
      return 0
    elif [ "$growpart_rc" -eq 1 ] && [[ "$growpart_out" == *NOCHANGE* ]]; then
      log "Partition ${ROOT_PART} is already at maximum size (growpart NOCHANGE)."
      return 0
    else
      err "growpart failed (rc=${growpart_rc}); trying fallback tools"
    fi
  fi

  # For sfdisk/parted on GPT, relocate backup GPT header to physical disk end first
  if [ "$gpt_disk" = true ]; then
    if ! fix_gpt_header; then
      log "WARNING: Could not relocate GPT backup header on ${ROOT_DISK}; attempting resize tools anyway"
    fi
  fi

  # Method 2: sfdisk (part of util-linux/fdisk, widely preinstalled)
  if command -v sfdisk >/dev/null 2>&1; then
    local -a sfdisk_opts=(--no-reread)
    if sfdisk --help 2>&1 | grep -q -- '--no-tell-kernel'; then
      sfdisk_opts+=(--no-tell-kernel)
    fi
    if echo ', +' | sfdisk "${sfdisk_opts[@]}" -N "$PART_NUM" "$ROOT_DISK"; then
      notify_rc=0
      notify_kernel_partition_table "$pre_part_size" || notify_rc=$?
      if [ "$notify_rc" -eq 0 ]; then
        log "sfdisk expanded ${ROOT_PART}"
        settle_udev
        return 0
      elif [ "$notify_rc" -eq 2 ]; then
        err "Partition table updated by sfdisk on ${ROOT_DISK}, but kernel could not reload it online; expansion will complete on next boot."
        return 2
      fi
      err "sfdisk exited 0 on ${ROOT_DISK}, but partition ${ROOT_PART} did not grow; trying fallback tools"
    else
      err "sfdisk failed on ${ROOT_DISK}; trying fallback tools"
    fi
  fi

  # Method 3: parted
  if command -v parted >/dev/null 2>&1; then
    local parted_ok=false
    if parted --help 2>&1 | grep -q -- '--fix'; then
      if parted -s -f "$ROOT_DISK" resizepart "$PART_NUM" 100% || \
         printf 'Yes\n' | parted ---pretend-input-tty "$ROOT_DISK" resizepart "$PART_NUM" 100%; then
        parted_ok=true
      fi
    else
      if parted -s "$ROOT_DISK" resizepart "$PART_NUM" 100% || \
         printf 'Yes\n' | parted ---pretend-input-tty "$ROOT_DISK" resizepart "$PART_NUM" 100%; then
        parted_ok=true
      fi
    fi

    if [ "$parted_ok" = true ]; then
      notify_rc=0
      notify_kernel_partition_table "$pre_part_size" || notify_rc=$?
      if [ "$notify_rc" -eq 0 ]; then
        log "parted expanded ${ROOT_PART}"
        settle_udev
        return 0
      elif [ "$notify_rc" -eq 2 ]; then
        err "Partition table updated by parted on ${ROOT_DISK}, but kernel could not reload it online; expansion will complete on next boot."
        return 2
      fi
      err "parted exited 0 on ${ROOT_DISK}, but partition ${ROOT_PART} did not grow; trying fallback tools"
    else
      err "parted failed on ${ROOT_DISK}; trying fallback tools"
    fi
  fi

  # Method 4: raspi-config (Raspberry Pi OS fallback)
  if command -v raspi-config >/dev/null 2>&1; then
    if raspi-config --expand-rootfs; then
      notify_rc=0
      notify_kernel_partition_table "$pre_part_size" || notify_rc=$?
      if [ "$notify_rc" -eq 0 ]; then
        log "raspi-config expanded ${ROOT_PART}"
        settle_udev
        return 0
      elif [ "$notify_rc" -eq 2 ]; then
        err "raspi-config updated ${ROOT_DISK}, but kernel could not reload partition table online; expansion will complete on next boot."
        return 2
      fi
      err "raspi-config --expand-rootfs exited 0, but partition ${ROOT_PART} did not grow"
    else
      err "raspi-config --expand-rootfs failed"
    fi
  fi

  err "No supported partition resize tool (growpart, sfdisk, parted, raspi-config) succeeded for ${ROOT_PART}."
  return 1
}

cleanup_autoexpand() {
  log "Disabling and removing PiShrink auto-expand..."
  rm -f /etc/systemd/system/sysinit.target.wants/pishrink-expand.service
  rm -f /etc/systemd/system/pishrink-expand.service
  if [ -f /etc/rc.local.bak ] && [ -f /etc/rc.local ] && \
     grep -q "## PiShrink https://github.com/Drewsif/PiShrink ##" /etc/rc.local 2>/dev/null; then
    mv -f /etc/rc.local.bak /etc/rc.local || err "Failed to restore /etc/rc.local from /etc/rc.local.bak"
  fi
  rm -f /usr/local/sbin/pishrink-expand.sh
}

check_root_readonly() {
  local root_fstype="" root_opts=""

  if command -v findmnt >/dev/null 2>&1; then
    root_fstype="$(findmnt -n -o FSTYPE / 2>/dev/null | tail -n 1 || true)"
    root_opts="$(findmnt -n -o OPTIONS / 2>/dev/null | tail -n 1 || true)"
  fi

  if [ -z "$root_fstype" ] && [ -r /proc/mounts ]; then
    root_fstype="$(awk '$2 == "/" && $1 != "rootfs" { fs=$3 } END { print fs }' /proc/mounts 2>/dev/null || true)"
  fi
  if [ -z "$root_opts" ] && [ -r /proc/mounts ]; then
    root_opts="$(awk '$2 == "/" && $1 != "rootfs" { opts=$4 } END { print opts }' /proc/mounts 2>/dev/null || true)"
  fi

  case "$root_fstype" in
    overlay|overlayfs|squashfs|tmpfs|aufs)
      echo "as ${root_fstype}"
      return 0
      ;;
  esac

  case ",${root_opts}," in
    *,ro,*)
      echo "read-only (${root_opts})"
      return 0
      ;;
  esac

  return 1
}

main() {
  local rc=0 ro_reason=""

  if ro_reason="$(check_root_readonly)"; then
    log "Root filesystem is mounted ${ro_reason}; skipping auto-expand."
    exit 0
  fi

  if ! resolve_root_device; then
    exit 1
  fi

  log "Resolved root partition=${ROOT_PART}, disk=${ROOT_DISK}, part_num=${PART_NUM}"

  expand_partition || rc=$?
  if [ "$rc" -ne 0 ]; then
    err "Partition expansion did not complete (rc=${rc}); leaving auto-expand enabled."
    exit 1
  fi

  if ! command -v resize2fs >/dev/null 2>&1; then
    err "resize2fs is not installed; cannot expand filesystem on ${ROOT_PART}."
    exit 1
  fi

  log "Expanding filesystem on ${ROOT_PART}..."
  if ! resize2fs "$ROOT_PART"; then
    err "resize2fs failed on ${ROOT_PART}; leaving auto-expand enabled."
    exit 1
  fi

  log "Root filesystem expansion succeeded on ${ROOT_PART}."
  cleanup_autoexpand
  exit 0
}

main "$@"
EOFEXPAND
    then
        rm -f "$mountdir/usr/local/sbin/pishrink-expand.sh"
        info "Unable to write pishrink-expand.sh, autoexpand will not be enabled"
        return 1
    fi

    if ! chmod 755 "$mountdir/usr/local/sbin/pishrink-expand.sh"; then
        rm -f "$mountdir/usr/local/sbin/pishrink-expand.sh"
        info "Unable to set permissions on pishrink-expand.sh, autoexpand will not be enabled"
        return 1
    fi

    return 0
}

function is_readonly_rootfs() {
    local rootfs="${1:-$mountdir}"
    local fstab_reason=""

    if [ -f "$rootfs/etc/fstab" ] && [ -r "$rootfs/etc/fstab" ] && [[ "$(readlink "$rootfs/etc/fstab" 2>/dev/null || true)" != /* ]]; then
        if fstab_reason="$(awk '
            {
                sub(/\r$/, "")
                if ($0 ~ /^[[:space:]]*(#|$)/) next
                if (NF >= 4 && $2 == "/") {
                    fstype = tolower($3)
                    opts = $4
                    found = 1
                }
            }
            END {
                if (!found) exit 1
                if (fstype == "overlay" || fstype == "overlayfs") {
                    print fstype " filesystem in /etc/fstab"
                    exit 0
                }
                n = split(opts, arr, ",")
                mode = ""
                for (i = 1; i <= n; i++) {
                    if (arr[i] == "ro" || arr[i] == "rw") {
                        mode = arr[i]
                    }
                }
                if (mode == "ro") {
                    print "ro mount option in /etc/fstab"
                    exit 0
                }
                exit 1
            }
        ' "$rootfs/etc/fstab")"; then
            echo "$fstab_reason"
            return 0
        fi
    fi

    local overlay_val="" overlay_src="" cfg="" line="" val=""
    for cfg in "$rootfs/etc/overlayroot.conf" "$rootfs/etc/overlayroot.local.conf"; do
        if [ -f "$cfg" ] && [ -r "$cfg" ] && [[ "$(readlink "$cfg" 2>/dev/null || true)" != /* ]]; then
            while IFS= read -r line || [ -n "$line" ]; do
                line="${line%$'\r'}"
                line="${line#"${line%%[![:space:]]*}"}"
                case "$line" in
                    ""|\#*) continue ;;
                    overlayroot=*)
                        val="${line#overlayroot=}"
                        if [[ "$val" =~ ^\"([^\"]*)\"([[:space:]]*(#.*)?)?$ ]]; then
                            val="${BASH_REMATCH[1]}"
                        elif [[ "$val" =~ ^\'([^\']*)\'([[:space:]]*(#.*)?)?$ ]]; then
                            val="${BASH_REMATCH[1]}"
                        else
                            val="${val%%#*}"
                            val="${val%"${val##*[![:space:]]}"}"
                        fi
                        overlay_val="$val"
                        overlay_src="/etc/${cfg##*/}"
                        ;;
                esac
            done < "$cfg"
        fi
    done

    if [ -n "$overlay_val" ] && [ "$overlay_val" != "disabled" ]; then
        echo "overlayroot=${overlay_val} in ${overlay_src}"
        return 0
    fi

    return 1
}

function set_autoexpand() {
    #Make pi expand rootfs on next boot
    mountdir=$(mktemp -d)
    partprobe "$loopback"
    sleep 3
    umount "$loopback" > /dev/null 2>&1
    mount "$loopback" "$mountdir" -o rw
    if (( $? != 0 )); then
      info "Unable to mount loopback, autoexpand will not be enabled"
      return
    fi

    if [ ! -d "$mountdir/etc" ]; then
        info "/etc not found, autoexpand will not be enabled"
        umount "$mountdir"
        return
    fi

    local ro_reason=""
    if ro_reason="$(is_readonly_rootfs "$mountdir")"; then
        info "WARNING: Read-only root filesystem detected (${ro_reason}), autoexpand will not be enabled"
        umount "$mountdir"
        return
    fi

    if { [ ! -L "$mountdir/usr/lib/systemd/systemd" ] && [ -f "$mountdir/usr/lib/systemd/systemd" ] && [ -x "$mountdir/usr/lib/systemd/systemd" ]; } || \
       { [ ! -L "$mountdir/lib" ] && [ ! -L "$mountdir/lib/systemd/systemd" ] && [ -f "$mountdir/lib/systemd/systemd" ] && [ -x "$mountdir/lib/systemd/systemd" ]; }; then
        if ! mkdir -p "$mountdir/etc/systemd/system" "$mountdir/etc/systemd/system/sysinit.target.wants"; then
            info "Unable to create systemd autoexpand directories, autoexpand will not be enabled"
            umount "$mountdir"
            return
        fi

        if ! write_expand_script; then
            umount "$mountdir"
            return
        fi

        if ! cat <<'EOFUNIT' > "$mountdir/etc/systemd/system/pishrink-expand.service"
[Unit]
Description=PiShrink Root Filesystem Auto-Expand
DefaultDependencies=no
After=local-fs.target systemd-remount-fs.service
Before=sysinit.target shutdown.target
Conflicts=shutdown.target
ConditionPathExists=/usr/local/sbin/pishrink-expand.sh

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/pishrink-expand.sh
TimeoutStartSec=0
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=sysinit.target
EOFUNIT
        then
            rm -f "$mountdir/etc/systemd/system/pishrink-expand.service" "$mountdir/usr/local/sbin/pishrink-expand.sh"
            info "Unable to write pishrink-expand.service, autoexpand will not be enabled"
            umount "$mountdir"
            return
        fi
        chmod 644 "$mountdir/etc/systemd/system/pishrink-expand.service"

        if ! ln -sf /etc/systemd/system/pishrink-expand.service "$mountdir/etc/systemd/system/sysinit.target.wants/pishrink-expand.service"; then
            rm -f "$mountdir/etc/systemd/system/sysinit.target.wants/pishrink-expand.service" \
                  "$mountdir/etc/systemd/system/pishrink-expand.service" \
                  "$mountdir/usr/local/sbin/pishrink-expand.sh"
            info "Unable to enable pishrink-expand.service, autoexpand will not be enabled"
            umount "$mountdir"
            return
        fi

        autoexpand_method="systemd"
        info "Configured systemd auto-expand service (pishrink-expand.service)"
    elif [ -f "$mountdir/etc/rc.local" ]; then
        info "Systemd not detected in image, falling back to legacy /etc/rc.local autoexpand"
        if ! grep -q "## PiShrink https://github.com/Drewsif/PiShrink ##" "$mountdir/etc/rc.local"; then
          if ! write_expand_script; then
            umount "$mountdir"
            return
          fi

          echo "Creating new /etc/rc.local"
          if ! mv "$mountdir/etc/rc.local" "$mountdir/etc/rc.local.bak"; then
            rm -f "$mountdir/usr/local/sbin/pishrink-expand.sh"
            info "Unable to back up /etc/rc.local, autoexpand will not be enabled"
            umount "$mountdir"
            return
          fi

          if ! cat <<'EOFRC' > "$mountdir/etc/rc.local"
#!/bin/sh
## PiShrink https://github.com/Drewsif/PiShrink ##
if [ -x /usr/local/sbin/pishrink-expand.sh ] && /usr/local/sbin/pishrink-expand.sh; then
  if [ ! -e /usr/local/sbin/pishrink-expand.sh ] && [ -f /etc/rc.local ] && \
     ! grep -q "## PiShrink https://github.com/Drewsif/PiShrink ##" /etc/rc.local 2>/dev/null; then
    if [ -x /etc/rc.local ]; then
      /etc/rc.local
    elif [ -r /etc/rc.local ]; then
      . /etc/rc.local
    fi
  fi
fi
EOFRC
          then
            mv -f "$mountdir/etc/rc.local.bak" "$mountdir/etc/rc.local"
            rm -f "$mountdir/usr/local/sbin/pishrink-expand.sh"
            info "Unable to write /etc/rc.local, autoexpand will not be enabled"
            umount "$mountdir"
            return
          fi

          chmod +x "$mountdir/etc/rc.local"
          autoexpand_method="rc.local"
        fi
    else
        info "WARNING: Neither systemd nor /etc/rc.local was found in the image, autoexpand will not be enabled"
    fi
    umount "$mountdir"
}

help() {
	local help
	read -r -d '' help << EOM
Usage: $0 [-adhnrsvzZ] imagefile.img [newimagefile.img]

  -s         Don't expand filesystem when image is booted the first time
  -v         Be verbose
  -n         Disable automatic update checking
  -r         Use advanced filesystem repair option if the normal one fails
  -z         Compress image after shrinking with gzip
  -Z         Compress image after shrinking with xz
  -a         Compress image in parallel using multiple cores
  -d         Write debug messages in a debug log file
EOM
	echo "$help"
	exit 1
}

should_skip_autoexpand=false
autoexpand_method=""
debug=false
update_check=true
repair=false
parallel=false
verbose=false
ziptool=""

while getopts ":adnhrsvzZ" opt; do
  case "${opt}" in
    a) parallel=true;;
    d) debug=true;;
    n) update_check=false;;
    h) help;;
    r) repair=true;;
    s) should_skip_autoexpand=true ;;
    v) verbose=true;;
    z) ziptool="gzip";;
    Z) ziptool="xz";;
    *) help;;
  esac
done
shift $((OPTIND-1))

if [ "$debug" = true ]; then
	info "Creating log file $LOGFILE"
	rm "$LOGFILE" &>/dev/null
	exec 1> >(stdbuf -i0 -o0 -e0 tee -a "$LOGFILE" >&1)
	exec 2> >(stdbuf -i0 -o0 -e0 tee -a "$LOGFILE" >&2)
fi

echo -e "PiShrink $version - https://github.com/Drewsif/PiShrink\n"

# Try and check for updates
if $update_check; then
  latest_release=$(curl -m 5 https://api.github.com/repos/Drewsif/PiShrink/releases/latest 2>/dev/null | grep -i "tag_name" 2>/dev/null | awk -F '"' '{print $4}' 2>/dev/null)
  if [[ $? ]] && [ "$latest_release" \> "$version" ]; then
    echo "WARNING: You do not appear to be running the latest version of PiShrink. Head on over to https://github.com/Drewsif/PiShrink to grab $latest_release"
    echo ""
  fi
fi

#Args
src="$1"
img="$1"

#Usage checks
if [[ -z "$img" ]]; then
  help
fi

if [[ ! -f "$img" ]]; then
  error $LINENO "$img is not a file..."
  exit 2
fi
if (( EUID != 0 )); then
  error $LINENO "You need to be running as root."
  exit 3
fi

# set locale to POSIX(English) temporarily
# these locale settings only affect the script and its sub processes

export LANGUAGE=POSIX
export LC_ALL=POSIX
export LANG=POSIX

# check selected compression tool is supported and installed
if [[ -n $ziptool ]]; then
	if [[ ! " ${ZIPTOOLS[*]} " =~ $ziptool ]]; then
		error $LINENO "$ziptool is an unsupported ziptool."
		exit 17
	else
		if [[ $parallel == true && $ziptool == "gzip" ]]; then
			REQUIRED_TOOLS="$REQUIRED_TOOLS pigz"
		else
			REQUIRED_TOOLS="$REQUIRED_TOOLS $ziptool"
		fi
	fi
fi

#Check that what we need is installed
for command in $REQUIRED_TOOLS; do
  command -v $command >/dev/null 2>&1
  if (( $? != 0 )); then
    error $LINENO "$command is not installed."
    exit 4
  fi
done

#Copy to new file if requested
if [ -n "$2" ]; then
  f="$2"
  if [[ -n $ziptool && "${f##*.}" == "${ZIPEXTENSIONS[$ziptool]}" ]]; then	# remove zip extension if zip requested because zip tool will complain about extension
    f="${f%.*}"
  fi
  info "Copying $1 to $f..."
  cp --reflink=auto --sparse=always "$1" "$f"
  if (( $? != 0 )); then
    error $LINENO "Could not copy file..."
    exit 5
  fi
  old_owner=$(stat -c %u:%g "$1")
  chown "$old_owner" "$f"
  img="$f"
fi

# cleanup at script exit
trap cleanup EXIT

#Gather info
info "Gathering data"
beforesize="$(ls -lh "$img" | cut -d ' ' -f 5)"
parted_output="$(parted -ms "$img" unit B print)"
rc=$?
if (( $rc )); then
	error $LINENO "parted failed with rc $rc"
	info "Possibly invalid image. Run 'parted $img unit B print' manually to investigate"
	exit 6
fi
partnum="$(echo "$parted_output" | tail -n 1 | cut -d ':' -f 1)"
partstart="$(echo "$parted_output" | tail -n 1 | cut -d ':' -f 2 | tr -d 'B')"
if [ -z "$(parted -s "$img" unit B print | grep "$partstart" | grep logical)" ]; then
    parttype="primary"
else
    parttype="logical"
fi
loopback="$(losetup -f --show -o "$partstart" "$img")"
tune2fs_output="$(tune2fs -l "$loopback")"
rc=$?
if (( $rc )); then
    echo "$tune2fs_output"
    error $LINENO "tune2fs failed. Unable to shrink this type of image"
    exit 7
fi

currentsize="$(echo "$tune2fs_output" | grep '^Block count:' | tr -d ' ' | cut -d ':' -f 2)"
blocksize="$(echo "$tune2fs_output" | grep '^Block size:' | tr -d ' ' | cut -d ':' -f 2)"

logVariables $LINENO beforesize parted_output partnum partstart parttype tune2fs_output currentsize blocksize

#Check if we should make pi expand rootfs on next boot
if [ "$parttype" == "logical" ]; then
  echo "WARNING: PiShrink does not yet support autoexpanding of this type of image"
elif [ "$should_skip_autoexpand" = false ]; then
  set_autoexpand
else
  echo "Skipping autoexpanding process..."
fi

#Make sure filesystem is ok
checkFilesystem

if ! minsize=$(resize2fs -P "$loopback"); then
	rc=$?
	error $LINENO "resize2fs failed with rc $rc"
	rollback_autoexpand
	exit 10
fi
minsize=$(cut -d ':' -f 2 <<< "$minsize" | tr -d ' ')
logVariables $LINENO currentsize minsize
if [[ $currentsize -eq $minsize ]]; then
  info "Filesystem already shrunk to smallest size. Skipping filesystem shrinking"
else
  #Add some free space to the end of the filesystem
  extra_space=$(($currentsize - $minsize))
  logVariables $LINENO extra_space
  for space in 5000 1000 100; do
    if [[ $extra_space -gt $space ]]; then
      minsize=$(($minsize + $space))
      break
    fi
  done
  logVariables $LINENO minsize

  #Shrink filesystem
  info "Shrinking filesystem"
  if [ -z "$mountdir" ]; then
    mountdir=$(mktemp -d)
  fi

  resize2fs -p "$loopback" $minsize
  rc=$?
  if (( $rc )); then
    error $LINENO "resize2fs failed with rc $rc"
    rollback_autoexpand
    losetup -d "$loopback"
    exit 12
  else
    info "Zeroing any free space left"
    mount "$loopback" "$mountdir"
    cat /dev/zero > "$mountdir/PiShrink_zero_file" 2>/dev/null
    info "Zeroed $(ls -lh "$mountdir/PiShrink_zero_file" | cut -d ' ' -f 5)"
    rm -f "$mountdir/PiShrink_zero_file"
    umount "$mountdir"
  fi
  sleep 1

  #Shrink partition
  info "Shrinking partition"
  partnewsize=$(($minsize * $blocksize))
  newpartend=$(($partstart + $partnewsize))
  logVariables $LINENO partnewsize newpartend
  orig_mbr_sig=""
  parted_table_type="$(awk -F: '$0 == "BYT;" { getline; gsub(/\\:/, ""); print $6; exit }' <<< "$parted_output")"
  if [ "$parted_table_type" = "msdos" ]; then
    orig_mbr_sig="$(dd if="$img" bs=1 skip=440 count=4 2>/dev/null | od -An -tx1 | tr -d '[:space:]')"
  fi
  parted -s -a minimal "$img" rm "$partnum"
  rc=$?
  if (( $rc )); then
    error $LINENO "parted failed with rc $rc"
    exit 13
  fi

  parted -s "$img" unit B mkpart "$parttype" "$partstart" "$newpartend"
  rc=$?
  if (( $rc )); then
    error $LINENO "parted failed with rc $rc"
    exit 14
  fi

  if [[ "$orig_mbr_sig" =~ ^[0-9a-fA-F]{8}$ && "$orig_mbr_sig" != "00000000" ]]; then
    new_mbr_sig="$(dd if="$img" bs=1 skip=440 count=4 2>/dev/null | od -An -tx1 | tr -d '[:space:]')"
    if [ "$new_mbr_sig" != "$orig_mbr_sig" ]; then
      info "Restoring MBR disk signature"
      logVariables $LINENO orig_mbr_sig new_mbr_sig
      printf "\\x${orig_mbr_sig:0:2}\\x${orig_mbr_sig:2:2}\\x${orig_mbr_sig:4:2}\\x${orig_mbr_sig:6:2}" | dd of="$img" bs=1 seek=440 count=4 conv=notrunc,nocreat 2>/dev/null
      rc=$?
      if (( $rc )); then
        error $LINENO "Failed to restore MBR disk signature (rc $rc)"
        exit 14
      fi
    fi
  fi
fi

# Truncate the image file
info "Checking for unpartitioned space"
endresult=$(parted -ms "$img" unit B print free)
rc=$?
if (( $rc )); then
  error $LINENO "parted failed with rc $rc"
  exit 15
fi

endresult_last=$(tail -1 <<< "$endresult")
if [[ "$endresult_last" == *free\; ]]; then
  info "Truncating image"
  endresult=$(cut -d ':' -f 2 <<< "$endresult_last" | tr -d 'B')
  logVariables $LINENO endresult
  truncate -c -s "$endresult" "$img"
  rc=$?
  if (( $rc )); then
    error $LINENO "truncate failed with rc $rc"
    exit 16
  fi
fi

# handle compression
if [[ -n $ziptool ]]; then
	options=""
	envVarname="${MYNAME^^}_${ziptool^^}" # PISHRINK_GZIP or PISHRINK_XZ environment variables allow to override all options for gzip or xz
	[[ $parallel == true ]] && options="${ZIP_PARALLEL_OPTIONS[$ziptool]}"
	[[ -v $envVarname ]] && options="${!envVarname}" # if environment variable defined use these options
	[[ $verbose == true ]] && options="$options -v" # add verbose flag if requested

	if [[ $parallel == true ]]; then
		parallel_tool="${ZIP_PARALLEL_TOOL[$ziptool]}"
		info "Using $parallel_tool on the shrunk image"
		if ! $parallel_tool ${options} "$img"; then
			rc=$?
			error $LINENO "$parallel_tool failed with rc $rc"
			exit 18
		fi

	else # sequential
		info "Using $ziptool on the shrunk image"
		if ! $ziptool ${options} "$img"; then
			rc=$?
			error $LINENO "$ziptool failed with rc $rc"
			exit 19
		fi
	fi
	img=$img.${ZIPEXTENSIONS[$ziptool]}
fi

aftersize=$(ls -lh "$img" | cut -d ' ' -f 5)
logVariables $LINENO aftersize

finishSeconds=$SECONDS
elapsedSeconds=$((finishSeconds - startSeconds))
info "Shrunk $img from $beforesize to $aftersize in $((elapsedSeconds / 60))m $((elapsedSeconds % 60))s"
