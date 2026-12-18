#!/usr/bin/env bash
# Distro registry, metadata, and cached image acquisition helpers for PiShrink
# Tiers 2 and 3.
#
# Can be sourced by test scripts or invoked directly as a CLI helper:
#   bash tests/lib/distros.sh list
#   bash tests/lib/distros.sh resolve-cache-key <distro>

if [[ "${BASH_SOURCE[0]}" != "$0" && -n "${_PISHRINK_TEST_DISTROS_SOURCED:-}" ]]; then
  return 0
fi
_PISHRINK_TEST_DISTROS_SOURCED=1

CACHE_DIR="${CACHE_DIR:-${PISHRINK_TEST_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/pishrink-tests}}"

DISTRO_LIST=(pios ubuntu dietpi armbian void)

# Default upstream sources
DEFAULT_PIOS_URL="https://downloads.raspberrypi.com/raspios_lite_arm64_latest"
DEFAULT_UBUNTU_RELEASE="24.04"
DEFAULT_DIETPI_URL="https://dietpi.com/downloads/images/DietPi_RPi234-ARMv8-Trixie.img.xz"
DEFAULT_ARMBIAN_BOARD="rpi4b"
DEFAULT_ARMBIAN_VARIANT="Trixie_current_minimal"
DEFAULT_VOID_BASE_URL="https://repo-default.voidlinux.org/live/current"

# State populated by resolve_distro_upstream / acquire_distro_image
DISTRO_RESOLVED_FILENAME=""
DISTRO_RESOLVED_SHA256=""
DISTRO_RESOLVED_URLS=()
DISTRO_IMG_XZ=""

# Fallback logging helpers if sourced standalone without tests/lib/common.sh
if ! declare -F log_info >/dev/null 2>&1; then
  log_info() { echo "[INFO] $*"; }
  log_warn() { echo "[WARN] $*" >&2; }
  log_pass() { echo "[PASS] $*"; }
  log_fail() { echo "[FAIL] $*" >&2; }
fi

# ---------------------------------------------------------------------------
# Registry metadata helpers
# ---------------------------------------------------------------------------

is_valid_distro() {
  local target="${1:-}"
  local d
  for d in "${DISTRO_LIST[@]}"; do
    if [[ "$d" == "$target" ]]; then
      return 0
    fi
  done
  return 1
}

get_distro_name() {
  case "${1:-}" in
    pios)    echo "Raspberry Pi OS Lite arm64 (latest)" ;;
    ubuntu)  echo "Ubuntu Server ${PISHRINK_UBUNTU_RELEASE:-$DEFAULT_UBUNTU_RELEASE} LTS arm64 (Raspberry Pi)" ;;
    dietpi)  echo "DietPi RPi234 ARMv8 (Debian Trixie)" ;;
    armbian) echo "Armbian RPi4b Minimal arm64 (Debian Trixie)" ;;
    void)    echo "Void Linux RPi arm64 (runit, no systemd)" ;;
    *)       return 1 ;;
  esac
}

get_distro_desc() {
  case "${1:-}" in
    pios)    echo "Official Raspberry Pi OS Lite arm64 (MBR, FAT32+ext4, PARTUUID, growpart+raspi-config)" ;;
    ubuntu)  echo "Official Ubuntu Server 24.04 LTS for Raspberry Pi arm64 (MBR, LABEL=writable, cloud-init+growpart, no raspi-config)" ;;
    dietpi)  echo "Official DietPi RPi234 ARMv8 Trixie (MBR, minimal Debian, no growpart/raspi-config -> exercises sfdisk fallback)" ;;
    armbian) echo "Official Armbian RPi4b Minimal arm64 Trixie (MBR, LABEL=armbi_root, no growpart -> exercises sfdisk fallback)" ;;
    void)    echo "Official Void Linux RPi arm64 (MBR, runit, no systemd -> exercises unified /etc/rc.local -> pishrink-expand.sh auto-expand)" ;;
    *)       return 1 ;;
  esac
}

# Expected auto-expand mechanism installed by pishrink.sh: "systemd" or "rc.local"
get_distro_autoexpand_mode() {
  case "${1:-}" in
    void) echo "rc.local" ;;
    *)    echo "systemd" ;;
  esac
}

# Returns 0 if Tier 3 QEMU arm64 live boot is supported for this distro, 1 if skipped.
distro_supports_tier3() {
  is_valid_distro "${1:-}"
}

# Expected partition resize tool path in Tier 3 QEMU boot:
#   growpart -> expects growpart to expand /dev/vda<N>
#   fallback -> expects sfdisk or parted fallback (no growpart installed)
get_distro_expected_resize_mode() {
  case "${1:-}" in
    pios|ubuntu|void) echo "growpart" ;;
    dietpi|armbian)   echo "fallback" ;;
    *)                echo "any" ;;
  esac
}

list_distros() {
  local d
  for d in "${DISTRO_LIST[@]}"; do
    printf '  %-10s %s\n' "$d" "$(get_distro_desc "$d")"
  done
}

# Parse comma-separated or space-separated distro tokens (including "all") into
# a deduplicated newline-separated list on stdout. Returns 1 on unknown distro.
parse_distro_list() {
  local -a result=()
  local -a tokens=()
  local raw token d existing dup

  for raw in "$@"; do
    IFS=',' read -r -a tokens <<< "$raw"
    for token in "${tokens[@]+"${tokens[@]}"}"; do
      token="$(printf '%s' "$token" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
      [[ -z "$token" ]] && continue
      if [[ "$token" == "all" ]]; then
        for d in "${DISTRO_LIST[@]}"; do
          dup=false
          for existing in "${result[@]+"${result[@]}"}"; do
            [[ "$existing" == "$d" ]] && dup=true && break
          done
          [[ "$dup" == false ]] && result+=("$d")
        done
      elif is_valid_distro "$token"; then
        dup=false
        for existing in "${result[@]+"${result[@]}"}"; do
          [[ "$existing" == "$token" ]] && dup=true && break
        done
        [[ "$dup" == false ]] && result+=("$token")
      else
        echo "ERROR: Unknown distro '$token'. Valid distros: ${DISTRO_LIST[*]}, all" >&2
        return 1
      fi
    done
  done

  if (( ${#result[@]} == 0 )); then
    echo "ERROR: Empty distro list. Valid distros: ${DISTRO_LIST[*]}, all" >&2
    return 1
  fi

  printf '%s\n' "${result[@]}"
}

# ---------------------------------------------------------------------------
# Upstream URL & SHA256 resolution
# ---------------------------------------------------------------------------

_fetch_sha256_hash() {
  local sha_url="$1"
  local raw hash
  raw="$(curl -fsSL --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 2 "$sha_url" 2>/dev/null)" || return 1
  hash="$(awk '{print $1; exit}' <<< "$raw" | tr '[:upper:]' '[:lower:]')"
  if [[ "$hash" =~ ^[0-9a-f]{64}$ ]]; then
    echo "$hash"
    return 0
  fi
  return 1
}

_resolve_pios_upstream() {
  local pios_url="${PISHRINK_PIOS_URL:-$DEFAULT_PIOS_URL}"
  local resolved_url=""
  resolved_url="$(curl -fsSLI --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 3 -o /dev/null -w '%{url_effective}' "$pios_url" 2>/dev/null || true)"
  [[ -z "$resolved_url" ]] && return 1

  local clean_url="${resolved_url%%\?*}"
  local filename
  filename="$(basename "$clean_url")"
  [[ -z "$filename" || "$filename" == "/" ]] && return 1

  local sha=""
  if sha="$(_fetch_sha256_hash "${clean_url}.sha256")"; then
    :
  elif sha="$(_fetch_sha256_hash "${pios_url}.sha256")"; then
    :
  elif [[ "$pios_url" == "$DEFAULT_PIOS_URL" ]] && sha="$(_fetch_sha256_hash "https://downloads.raspberrypi.com/raspios_lite_arm64_latest.sha256")"; then
    :
  else
    return 1
  fi

  DISTRO_RESOLVED_FILENAME="$filename"
  DISTRO_RESOLVED_SHA256="$sha"
  DISTRO_RESOLVED_URLS=("$resolved_url")
  return 0
}

_resolve_ubuntu_upstream() {
  if [[ -n "${PISHRINK_UBUNTU_URL:-}" ]]; then
    local url="$PISHRINK_UBUNTU_URL"
    local clean_url="${url%%\?*}"
    local filename dir_url sha=""
    filename="$(basename "$clean_url")"
    dir_url="${clean_url%/*}"
    if sha="$(_fetch_sha256_hash "${clean_url}.sha256")"; then
      :
    else
      local sums_line
      sums_line="$(curl -fsSL --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 2 "${dir_url}/SHA256SUMS" 2>/dev/null | awk -v fn="$filename" '{f=$2; sub(/^\*/, "", f); if (f == fn) {print $1; exit}}' | tr '[:upper:]' '[:lower:]' || true)"
      if [[ "$sums_line" =~ ^[0-9a-f]{64}$ ]]; then
        sha="$sums_line"
      else
        return 1
      fi
    fi
    DISTRO_RESOLVED_FILENAME="$filename"
    DISTRO_RESOLVED_SHA256="$sha"
    DISTRO_RESOLVED_URLS=("$url")
    return 0
  fi

  local release="${PISHRINK_UBUNTU_RELEASE:-$DEFAULT_UBUNTU_RELEASE}"
  local base_url="https://cdimage.ubuntu.com/releases/${release}/release"
  local sums_content=""
  sums_content="$(curl -fsSL --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 3 "${base_url}/SHA256SUMS" 2>/dev/null || true)"
  [[ -z "$sums_content" ]] && return 1

  local escaped_rel="${release//./\\.}"
  local line=""
  line="$(grep -E "ubuntu-${escaped_rel}(\.[0-9]+)?-preinstalled-server-arm64\+raspi\.img\.xz$" <<< "$sums_content" | sort -k2 -V | tail -n 1 || true)"
  [[ -z "$line" ]] && return 1

  local sha filename
  sha="$(awk '{print $1}' <<< "$line" | tr '[:upper:]' '[:lower:]')"
  filename="$(awk '{sub(/^\*/, "", $2); print $2}' <<< "$line")"
  if [[ ! "$sha" =~ ^[0-9a-f]{64}$ || -z "$filename" ]]; then
    return 1
  fi

  DISTRO_RESOLVED_FILENAME="$filename"
  DISTRO_RESOLVED_SHA256="$sha"
  DISTRO_RESOLVED_URLS=("${base_url}/${filename}")
  return 0
}

_resolve_dietpi_upstream() {
  local url="${PISHRINK_DIETPI_URL:-$DEFAULT_DIETPI_URL}"
  local clean_url="${url%%\?*}"
  local filename
  filename="$(basename "$clean_url")"
  [[ -z "$filename" || "$filename" == "/" ]] && return 1

  local sha=""
  sha="$(_fetch_sha256_hash "${clean_url}.sha256")" || return 1

  DISTRO_RESOLVED_FILENAME="$filename"
  DISTRO_RESOLVED_SHA256="$sha"
  DISTRO_RESOLVED_URLS=("$url")
  return 0
}

_resolve_armbian_upstream() {
  local board="${PISHRINK_ARMBIAN_BOARD:-$DEFAULT_ARMBIAN_BOARD}"
  local variant="${PISHRINK_ARMBIAN_VARIANT:-$DEFAULT_ARMBIAN_VARIANT}"

  if [[ -n "${PISHRINK_ARMBIAN_URL:-}" ]]; then
    local url="$PISHRINK_ARMBIAN_URL"
    local resolved_url=""
    resolved_url="$(curl -fsSLI --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 2 -o /dev/null -w '%{url_effective}' "$url" 2>/dev/null || echo "$url")"
    local clean_url="${resolved_url%%\?*}"
    local filename sha=""
    filename="$(basename "$clean_url")"
    if sha="$(_fetch_sha256_hash "${clean_url}.sha")"; then
      :
    elif sha="$(_fetch_sha256_hash "${clean_url}.sha256")"; then
      :
    elif sha="$(_fetch_sha256_hash "${url}.sha")"; then
      :
    else
      return 1
    fi
    DISTRO_RESOLVED_FILENAME="$filename"
    DISTRO_RESOLVED_SHA256="$sha"
    DISTRO_RESOLVED_URLS=("$resolved_url")
    return 0
  fi

  local sha_url="https://dl.armbian.com/${board}/${variant}.sha"
  local sha_raw=""
  sha_raw="$(curl -fsSL --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 3 "$sha_url" 2>/dev/null || true)"
  [[ -z "$sha_raw" ]] && return 1

  local sha filename
  sha="$(awk '{print $1; exit}' <<< "$sha_raw" | tr '[:upper:]' '[:lower:]')"
  filename="$(awk '{sub(/^\*/, "", $2); print $2; exit}' <<< "$sha_raw")"
  if [[ ! "$sha" =~ ^[0-9a-f]{64}$ || -z "$filename" ]]; then
    return 1
  fi

  DISTRO_RESOLVED_FILENAME="$filename"
  DISTRO_RESOLVED_SHA256="$sha"
  # Primary Armbian redirector first, with official origin & mirror fallbacks
  # (in case GeoIP selects a congested mirror; SHA256 is always verified against dl.armbian.com)
  DISTRO_RESOLVED_URLS=(
    "https://dl.armbian.com/${board}/archive/${filename}"
    "https://imola.armbian.com/dl/${board}/archive/${filename}"
    "https://armbian.hosthatch.com/dl/${board}/archive/${filename}"
  )
  return 0
}

_resolve_void_upstream() {
  if [[ -n "${PISHRINK_VOID_URL:-}" ]]; then
    local url="$PISHRINK_VOID_URL"
    local clean_url="${url%%\?*}"
    local filename dir_url sha=""
    filename="$(basename "$clean_url")"
    dir_url="${clean_url%/*}"
    if sha="$(_fetch_sha256_hash "${clean_url}.sha256")"; then
      :
    else
      local sums_raw
      sums_raw="$(curl -fsSL --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 2 "${dir_url}/sha256sum.txt" 2>/dev/null || true)"
      sha="$(awk -v fn="(${filename})" '$2 == fn {print $NF; exit}' <<< "$sums_raw" | tr '[:upper:]' '[:lower:]')"
      [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || return 1
    fi
    DISTRO_RESOLVED_FILENAME="$filename"
    DISTRO_RESOLVED_SHA256="$sha"
    DISTRO_RESOLVED_URLS=("$url")
    return 0
  fi

  local base_url="$DEFAULT_VOID_BASE_URL"
  local sums_content=""
  sums_content="$(curl -fsSL --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 3 "${base_url}/sha256sum.txt" 2>/dev/null || true)"
  [[ -z "$sums_content" ]] && return 1

  local line=""
  line="$(grep -E '^SHA256 \(void-rpi-aarch64-[0-9]+\.img\.xz\) = [0-9a-fA-F]{64}$' <<< "$sums_content" | sort -V | tail -n 1 || true)"
  [[ -z "$line" ]] && return 1

  local filename sha
  filename="$(sed -nE 's/^SHA256 \(([^)]+)\) = .*/\1/p' <<< "$line")"
  sha="$(awk '{print $NF}' <<< "$line" | tr '[:upper:]' '[:lower:]')"
  if [[ ! "$sha" =~ ^[0-9a-f]{64}$ || -z "$filename" ]]; then
    return 1
  fi

  DISTRO_RESOLVED_FILENAME="$filename"
  DISTRO_RESOLVED_SHA256="$sha"
  DISTRO_RESOLVED_URLS=("${base_url}/${filename}")
  return 0
}

resolve_distro_upstream() {
  local distro="$1"
  DISTRO_RESOLVED_FILENAME=""
  DISTRO_RESOLVED_SHA256=""
  DISTRO_RESOLVED_URLS=()

  case "$distro" in
    pios)    _resolve_pios_upstream ;;
    ubuntu)  _resolve_ubuntu_upstream ;;
    dietpi)  _resolve_dietpi_upstream ;;
    armbian) _resolve_armbian_upstream ;;
    void)    _resolve_void_upstream ;;
    *)       return 1 ;;
  esac
}

resolve_distro_cache_key() {
  local distro="$1"
  if ! is_valid_distro "$distro"; then
    echo "ERROR: Unknown distro '$distro'" >&2
    return 1
  fi
  if ! resolve_distro_upstream "$distro"; then
    echo "ERROR: Failed to resolve upstream metadata for '$distro'" >&2
    return 1
  fi
  printf '%s-%s\n' "$DISTRO_RESOLVED_FILENAME" "${DISTRO_RESOLVED_SHA256:0:12}"
}

# ---------------------------------------------------------------------------
# Cached image acquisition (download once, SHA256-verified, offline fallback)
# ---------------------------------------------------------------------------

_try_offline_cache_fallback() {
  local distro="$1"
  local distro_cache="$2"
  local ptr_file cached_name cached_path cached_sha_file

  local -a candidates=()
  candidates+=("$distro_cache/latest|$distro_cache")
  if [[ "$distro" == "pios" ]]; then
    candidates+=("$CACHE_DIR/raspios_lite_arm64.latest|$CACHE_DIR")
  fi

  local entry dir
  for entry in "${candidates[@]}"; do
    ptr_file="${entry%%|*}"
    dir="${entry##*|}"
    [[ -f "$ptr_file" ]] || continue
    cached_name="$(head -n 1 "$ptr_file" | tr -d '\r\n')"
    [[ -n "$cached_name" ]] || continue
    cached_path="$dir/$cached_name"
    cached_sha_file="$dir/${cached_name}.sha256"
    if [[ -f "$cached_path" && -s "$cached_path" ]]; then
      log_warn "Network resolution failed for '$distro'; falling back to cached image: $cached_path"
      if [[ -f "$cached_sha_file" ]]; then
        local expected_sha actual_sha
        expected_sha="$(awk '{print $1; exit}' "$cached_sha_file" | tr '[:upper:]' '[:lower:]')"
        actual_sha="$(sha256sum "$cached_path" | awk '{print $1}')"
        if [[ "$expected_sha" != "$actual_sha" ]]; then
          log_fail "Offline cached '$distro' image SHA256 mismatch (expected $expected_sha, actual $actual_sha)"
          return 1
        fi
        log_pass "Offline cached '$distro' image matches cached .sha256 (${expected_sha:0:16}...)"
      fi
      DISTRO_IMG_XZ="$cached_path"
      log_pass "Using cached '$distro' image (offline fallback): $DISTRO_IMG_XZ"
      return 0
    fi
  done

  return 1
}

acquire_distro_image() {
  local distro="$1"
  DISTRO_IMG_XZ=""

  if ! is_valid_distro "$distro"; then
    log_fail "Unknown distro: '$distro'"
    return 1
  fi

  local upper_distro
  upper_distro="$(printf '%s' "$distro" | tr '[:lower:]' '[:upper:]')"
  local local_override_var="PISHRINK_${upper_distro}_IMG_XZ"
  local local_override="${!local_override_var:-}"

  # Override 1: Local pre-downloaded .img.xz file
  if [[ -n "$local_override" ]]; then
    log_info "Using local $distro image override ($local_override_var): $local_override"
    if [[ ! -f "$local_override" || ! -s "$local_override" ]]; then
      log_fail "$local_override_var does not exist or is empty: $local_override"
      return 1
    fi
    if [[ -f "${local_override}.sha256" ]]; then
      local expected_sha actual_sha
      expected_sha="$(awk '{print $1; exit}' "${local_override}.sha256" | tr '[:upper:]' '[:lower:]')"
      actual_sha="$(sha256sum "$local_override" | awk '{print $1}')"
      if [[ "$expected_sha" != "$actual_sha" ]]; then
        log_fail "Local $distro image SHA256 mismatch (expected $expected_sha, actual $actual_sha)"
        return 1
      fi
      log_pass "Local $distro image matches sibling .sha256"
    fi
    DISTRO_IMG_XZ="$local_override"
    log_pass "Acquired local $distro image: $DISTRO_IMG_XZ"
    return 0
  fi

  local distro_cache="$CACHE_DIR/$distro"
  mkdir -p "$distro_cache"

  log_info "Resolving official $(get_distro_name "$distro") release metadata..."
  if ! resolve_distro_upstream "$distro"; then
    if _try_offline_cache_fallback "$distro" "$distro_cache"; then
      return 0
    fi
    log_fail "Failed to resolve upstream release for '$distro' and no cached image is available"
    return 1
  fi

  local filename="$DISTRO_RESOLVED_FILENAME"
  local expected_sha="$DISTRO_RESOLVED_SHA256"
  log_info "Resolved $distro release: $filename (SHA256=${expected_sha:0:16}...)"

  local cached_xz="$distro_cache/$filename"
  local cached_sha="$distro_cache/${filename}.sha256"
  local cache_hit=false
  local used_legacy_cache=false

  # Check primary cache location ($CACHE_DIR/<distro>/<filename>)
  if [[ -f "$cached_xz" && -s "$cached_xz" ]]; then
    log_info "Found cached $distro image at $cached_xz; verifying SHA256..."
    local existing_sha
    existing_sha="$(sha256sum "$cached_xz" | awk '{print $1}')"
    if [[ "$existing_sha" == "$expected_sha" ]]; then
      cache_hit=true
      DISTRO_IMG_XZ="$cached_xz"
      log_pass "Cache hit ($distro): $filename verified (SHA256=${expected_sha:0:16}...)"
    else
      log_warn "Cached $distro file SHA256 mismatch (got $existing_sha, expected $expected_sha); removing stale copy"
      rm -f "$cached_xz"
    fi
  fi

  # Backwards compatibility for existing warm Pi OS cache directly in $CACHE_DIR/
  if [[ "$cache_hit" == false && "$distro" == "pios" && -f "$CACHE_DIR/$filename" && -s "$CACHE_DIR/$filename" ]]; then
    log_info "Found legacy cached Pi OS image at $CACHE_DIR/$filename; verifying SHA256..."
    local legacy_sha
    legacy_sha="$(sha256sum "$CACHE_DIR/$filename" | awk '{print $1}')"
    if [[ "$legacy_sha" == "$expected_sha" ]]; then
      cache_hit=true
      used_legacy_cache=true
      DISTRO_IMG_XZ="$CACHE_DIR/$filename"
      log_pass "Cache hit ($distro, legacy cache): $filename verified (SHA256=${expected_sha:0:16}...)"
    else
      log_warn "Legacy cached Pi OS file SHA256 mismatch (got $legacy_sha, expected $expected_sha); ignoring"
    fi
  fi

  if [[ "$cache_hit" == false ]]; then
    local tmp_dl="$distro_cache/.${filename}.tmp.$$"
    if declare -F register_tmp >/dev/null 2>&1; then
      register_tmp "$tmp_dl"
    fi

    local dl_ok=false url
    local -a speed_opts=(--speed-limit 50000 --speed-time 60)
    if (( ${#DISTRO_RESOLVED_URLS[@]} > 1 )); then
      # Fail over quickly if a mirror stalls when fallback mirrors exist
      speed_opts=(--speed-limit 200000 --speed-time 30)
    fi

    for url in "${DISTRO_RESOLVED_URLS[@]}"; do
      rm -f "$tmp_dl"
      log_info "Downloading $filename from $url..."
      if curl -fsSL --connect-timeout 20 --retry 2 --retry-delay 5 "${speed_opts[@]}" -o "$tmp_dl" "$url"; then
        local dl_sha
        dl_sha="$(sha256sum "$tmp_dl" | awk '{print $1}')"
        if [[ "$dl_sha" == "$expected_sha" ]]; then
          dl_ok=true
          break
        else
          log_warn "SHA256 mismatch from $url (expected $expected_sha, actual $dl_sha)"
          rm -f "$tmp_dl"
        fi
      else
        log_warn "Download failed or timed out from $url"
        rm -f "$tmp_dl"
      fi
    done

    if [[ "$dl_ok" == false ]]; then
      log_fail "Failed to download and SHA256-verify $filename for '$distro'"
      return 1
    fi

    mv -f "$tmp_dl" "$cached_xz"
    DISTRO_IMG_XZ="$cached_xz"
    log_pass "Downloaded and SHA256-verified $distro image: $filename (${expected_sha:0:16}...)"
  fi

  # Persist checksum and latest pointer metadata matching the actual cache path
  if [[ "$used_legacy_cache" == true ]]; then
    printf '%s  %s\n' "$expected_sha" "$filename" > "$CACHE_DIR/${filename}.sha256"
    printf '%s\n' "$filename" > "$CACHE_DIR/raspios_lite_arm64.latest"
  else
    printf '%s  %s\n' "$expected_sha" "$filename" > "$cached_sha"
    printf '%s\n' "$filename" > "$distro_cache/latest"
  fi

  return 0
}

# ---------------------------------------------------------------------------
# Optional standalone CLI entrypoint
# ---------------------------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -uo pipefail
  case "${1:-}" in
    list)
      list_distros
      ;;
    ids)
      printf '%s\n' "${DISTRO_LIST[@]}"
      ;;
    resolve-cache-key)
      if [[ -z "${2:-}" ]]; then
        echo "Usage: $0 resolve-cache-key <distro>" >&2
        exit 2
      fi
      resolve_distro_cache_key "$2"
      ;;
    *)
      echo "Usage: $0 {list|ids|resolve-cache-key <distro>}" >&2
      exit 2
      ;;
  esac
fi
