#!/usr/bin/env bash
# Shared test library for PiShrink test suite (Tiers 1, 2, and 3).
# Zero external framework dependencies; plain Bash + standard Linux disk tools.

if [[ -n "${_PISHRINK_TEST_COMMON_SOURCED:-}" ]]; then
  return 0
fi
_PISHRINK_TEST_COMMON_SOURCED=1
export LC_ALL=C

_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$_COMMON_DIR/../.." && pwd)"
PISHRINK_SH="${PISHRINK_SH:-$REPO_ROOT/pishrink.sh}"
CACHE_DIR="${PISHRINK_TEST_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/pishrink-tests}"
TEST_TMP_BASE="${PISHRINK_TEST_TMPDIR:-/tmp}"
TEST_VERBOSE="${PISHRINK_TEST_VERBOSE:-0}"
if [[ ! "$TEST_VERBOSE" =~ ^[0-9]+$ ]]; then
  TEST_VERBOSE=0
elif (( TEST_VERBOSE > 2 )); then
  TEST_VERBOSE=2
fi

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
TEST_PASS_COUNT=0
TEST_FAIL_COUNT=0
TEST_SKIP_COUNT=0
_IN_RUN_TEST=0
_ACTIVE_CAPTURE_FILE=""
_ACTIVE_TEST_NAME=""
_ACTIVE_ORIG_OUT=""
_ACTIVE_ORIG_ERR=""
_SUMMARY_WRITTEN=0
_SUITE_START_SECONDS="$SECONDS"
_STANDALONE_HEADER_PRINTED=0
_STANDALONE_DOTS_PRINTED=0
_STANDALONE_GROUP=""
_PYTEST_WIDTH=76

# Color helpers (only when stdout is a terminal)
if [[ -t 1 ]]; then
  _CLR_RED=$'\033[0;31m'
  _CLR_GREEN=$'\033[0;32m'
  _CLR_YELLOW=$'\033[0;33m'
  _CLR_BLUE=$'\033[0;34m'
  _CLR_RESET=$'\033[0m'
else
  _CLR_RED=""
  _CLR_GREEN=""
  _CLR_YELLOW=""
  _CLR_BLUE=""
  _CLR_RESET=""
fi

# ---------------------------------------------------------------------------
# Logging & test counters
# ---------------------------------------------------------------------------

_format_duration() {
  local total="$1"
  local mins=$((total / 60))
  local secs=$((total % 60))
  if (( mins > 0 )); then
    printf '%dm %ds' "$mins" "$secs"
  else
    printf '%ds' "$secs"
  fi
}

_pytest_banner() {
  local ch="$1"
  local text="$2"
  local width="${3:-$_PYTEST_WIDTH}"
  local content=" ${text} "
  local len=${#content}
  if (( len >= width )); then
    printf '%s\n' "$content"
    return 0
  fi
  local rem=$((width - len))
  local left=$((rem / 2))
  local right=$((rem - left))
  local lpad="" rpad=""
  if (( left > 0 )); then
    printf -v lpad '%*s' "$left" ''
    lpad="${lpad// /$ch}"
  fi
  if (( right > 0 )); then
    printf -v rpad '%*s' "$right" ''
    rpad="${rpad// /$ch}"
  fi
  printf '%s%s%s\n' "$lpad" "$content" "$rpad"
}

_record_pytest_failure() {
  local session_dir="$1"
  local group_name="$2"
  local test_name="$3"
  local capture_file="$4"

  mkdir -p "$session_dir/failures"
  local fail_seq_file="$session_dir/.fail_seq"
  local fail_idx=0
  if [[ -f "$fail_seq_file" ]]; then
    fail_idx="$(cat "$fail_seq_file" 2>/dev/null || echo 0)"
    [[ "$fail_idx" =~ ^[0-9]+$ ]] || fail_idx=0
  fi
  fail_idx=$((fail_idx + 1))
  printf '%d\n' "$fail_idx" > "$fail_seq_file"

  local fail_file
  printf -v fail_file '%s/failures/%04d.log' "$session_dir" "$fail_idx"
  {
    printf '%s::%s\n' "$group_name" "$test_name"
    if [[ -s "$capture_file" ]]; then
      awk '{print}' "$capture_file"
    else
      printf '(no output captured)\n'
    fi
  } > "$fail_file"

  printf 'FAILED %s::%s\n' "$group_name" "$test_name" >> "$session_dir/short_summary"
}

_print_pytest_report() {
  local session_dir="$1"
  local t_pass="$2"
  local t_fail="$3"
  local t_skip="$4"
  local total_assertions="$5"
  local elapsed_secs="$6"
  local elapsed_str
  elapsed_str="$(_format_duration "$elapsed_secs")"

  echo ""
  if (( t_fail > 0 )); then
    printf '%s%s%s\n' "$_CLR_RED" "$(_pytest_banner "=" "FAILURES")" "$_CLR_RESET"
    if [[ -d "$session_dir/failures" ]]; then
      local fail_file fail_title
      for fail_file in "$session_dir/failures/"*.log; do
        [[ -f "$fail_file" ]] || continue
        IFS= read -r fail_title < "$fail_file" || fail_title="unknown"
        printf '%s%s%s\n' "$_CLR_RED" "$(_pytest_banner "_" "$fail_title")" "$_CLR_RESET"
        tail -n +2 "$fail_file"
        echo ""
      done
    fi
    printf '%s%s%s\n' "$_CLR_YELLOW" "$(_pytest_banner "=" "short test summary info")" "$_CLR_RESET"
    if [[ -f "$session_dir/short_summary" ]]; then
      local line
      while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ "$line" == FAILED\ * ]]; then
          printf '%sFAILED%s %s\n' "$_CLR_RED" "$_CLR_RESET" "${line#FAILED }"
        else
          printf '%s\n' "$line"
        fi
      done < "$session_dir/short_summary"
    fi
    local summary_text="${t_fail} failed, ${t_pass} passed, ${t_skip} skipped in ${elapsed_str}"
    printf '%s%s%s\n' "$_CLR_RED" "$(_pytest_banner "=" "$summary_text")" "$_CLR_RESET"
  else
    local summary_text=""
    if (( t_skip > 0 )); then
      summary_text="${t_pass} passed, ${t_skip} skipped (${total_assertions} assertions) in ${elapsed_str}"
    else
      summary_text="${t_pass} passed (${total_assertions} assertions) in ${elapsed_str}"
    fi
    printf '%s%s%s\n' "$_CLR_GREEN" "$(_pytest_banner "=" "$summary_text")" "$_CLR_RESET"
  fi
}

log_info() {
  if (( TEST_VERBOSE >= 2 || _IN_RUN_TEST == 1 )); then
    echo "${_CLR_BLUE}[INFO]${_CLR_RESET} $*"
  fi
}

log_warn() {
  echo "${_CLR_YELLOW}[WARN]${_CLR_RESET} $*" >&2
}

log_pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "${_CLR_GREEN}[PASS]${_CLR_RESET} $*"
}

log_fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "${_CLR_RED}[FAIL]${_CLR_RESET} $*" >&2
}

log_skip() {
  SKIP_COUNT=$((SKIP_COUNT + 1))
  echo "${_CLR_YELLOW}[SKIP]${_CLR_RESET} $*"
}

# Run a named test function in the current shell so counters, shared globals,
# and cleanup state stay coherent. Returns 0 if the test passed/skipped, 1 if it failed.
run_test() {
  local name="$1"
  local fn="$2"
  shift 2

  local prev_pass="$PASS_COUNT"
  local prev_fail="$FAIL_COUNT"
  local prev_skip="$SKIP_COUNT"
  local start_s="$SECONDS"
  local rc=0

  if (( TEST_VERBOSE >= 2 )); then
    echo ""
    log_info "=== TEST: $name ==="
    _IN_RUN_TEST=1
    "$fn" "$@" || rc=$?
    _IN_RUN_TEST=0

    local delta_pass=$((PASS_COUNT - prev_pass))
    local delta_fail=$((FAIL_COUNT - prev_fail))
    local delta_skip=$((SKIP_COUNT - prev_skip))

    if (( rc != 0 || delta_fail > 0 )); then
      if (( delta_fail == 0 )); then
        log_fail "$name (returned exit code $rc)"
      fi
      TEST_FAIL_COUNT=$((TEST_FAIL_COUNT + 1))
      return 1
    elif (( delta_skip > 0 && delta_pass == 0 )); then
      TEST_SKIP_COUNT=$((TEST_SKIP_COUNT + 1))
      return 0
    else
      if (( delta_pass == 0 )); then
        log_pass "$name"
      fi
      TEST_PASS_COUNT=$((TEST_PASS_COUNT + 1))
      return 0
    fi
  fi

  local capture_dir="$TEST_TMP_BASE"
  if [[ -n "${_CLEANUP_REGISTRY_DIR:-}" && -d "$_CLEANUP_REGISTRY_DIR" ]]; then
    capture_dir="$_CLEANUP_REGISTRY_DIR"
  fi
  local capture_file
  capture_file="$(mktemp "$capture_dir/.capture.XXXXXX")"

  # Capture stdout/stderr in the current shell (NO subshell) so test globals stay intact.
  # Hold dynamic backup FDs so cleanup_all can always restore FD 1/2 even when Bash runs
  # EXIT/signal traps while a brace-group redirection is still active.
  local orig_out="" orig_err=""
  exec {orig_out}>&1 {orig_err}>&2
  _IN_RUN_TEST=1
  _ACTIVE_CAPTURE_FILE="$capture_file"
  _ACTIVE_TEST_NAME="$name"
  _ACTIVE_ORIG_OUT="$orig_out"
  _ACTIVE_ORIG_ERR="$orig_err"
  { "$fn" "$@"; } >"$capture_file" 2>&1 || rc=$?
  _ACTIVE_CAPTURE_FILE=""
  _ACTIVE_TEST_NAME=""
  _ACTIVE_ORIG_OUT=""
  _ACTIVE_ORIG_ERR=""
  _IN_RUN_TEST=0
  exec {orig_out}>&- {orig_err}>&-

  local elapsed=$((SECONDS - start_s))
  local delta_pass=$((PASS_COUNT - prev_pass))
  local delta_fail=$((FAIL_COUNT - prev_fail))
  local delta_skip=$((SKIP_COUNT - prev_skip))

  # Verbosity level 1 (-v / --verbose): per-test PASS/FAIL/SKIP lines
  if (( TEST_VERBOSE == 1 )); then
    if (( delta_fail > 0 || rc != 0 )); then
      if (( delta_fail == 0 )); then
        FAIL_COUNT=$((FAIL_COUNT + 1))
        printf '%s[FAIL]%s %s (returned exit code %d)\n' "$_CLR_RED" "$_CLR_RESET" "$name" "$rc" >> "$capture_file"
      fi
      TEST_FAIL_COUNT=$((TEST_FAIL_COUNT + 1))
      printf '%sFAIL%s  %s (%ds)\n' "$_CLR_RED" "$_CLR_RESET" "$name" "$elapsed"
      printf '  --- captured output (%s) ---\n' "$name"
      if [[ -s "$capture_file" ]]; then
        sed 's/^/  | /' "$capture_file"
      else
        echo "  | (no output captured)"
      fi
      printf '  --- end captured output ---\n'
      rm -f -- "$capture_file"
      return 1
    elif (( delta_skip > 0 && delta_pass == 0 )); then
      TEST_SKIP_COUNT=$((TEST_SKIP_COUNT + 1))
      local skip_line=""
      skip_line="$(grep -m1 '\[SKIP\]' "$capture_file" || true)"
      if [[ -n "$skip_line" ]]; then
        local skip_reason="${skip_line#*\[SKIP\]}"
        skip_reason="${skip_reason#$_CLR_RESET}"
        skip_reason="${skip_reason# }"
        printf '%sSKIP%s  %s (%ds) - %s\n' "$_CLR_YELLOW" "$_CLR_RESET" "$name" "$elapsed" "$skip_reason"
      else
        printf '%sSKIP%s  %s (%ds)\n' "$_CLR_YELLOW" "$_CLR_RESET" "$name" "$elapsed"
      fi
      rm -f -- "$capture_file"
      return 0
    else
      if (( delta_pass == 0 )); then
        PASS_COUNT=$((PASS_COUNT + 1))
      fi
      TEST_PASS_COUNT=$((TEST_PASS_COUNT + 1))
      printf '%sPASS%s  %s (%ds)\n' "$_CLR_GREEN" "$_CLR_RESET" "$name" "$elapsed"
      rm -f -- "$capture_file"
      return 0
    fi
  fi

  # Verbosity level 0 (default): pytest condensed dot mode
  local session_dir=""
  local group_name=""
  if [[ -n "${PISHRINK_SESSION_DIR:-}" && -d "$PISHRINK_SESSION_DIR" ]]; then
    session_dir="$PISHRINK_SESSION_DIR"
    group_name="${PISHRINK_SESSION_GROUP:-$(basename "${0:-tests}")}"
    printf '.' >> "$session_dir/group_dots"
  else
    session_dir="${_CLEANUP_REGISTRY_DIR:-$TEST_TMP_BASE}/session"
    mkdir -p "$session_dir"
    if (( _STANDALONE_HEADER_PRINTED == 0 )); then
      _STANDALONE_HEADER_PRINTED=1
      _STANDALONE_GROUP="${PISHRINK_SESSION_GROUP:-$(basename "${0:-tests}")}"
      _pytest_banner "=" "test session starts"
      printf '%s ' "$_STANDALONE_GROUP"
    fi
    group_name="$_STANDALONE_GROUP"
    _STANDALONE_DOTS_PRINTED=$((_STANDALONE_DOTS_PRINTED + 1))
  fi

  if (( delta_fail > 0 || rc != 0 )); then
    if (( delta_fail == 0 )); then
      FAIL_COUNT=$((FAIL_COUNT + 1))
      printf '%s[FAIL]%s %s (returned exit code %d)\n' "$_CLR_RED" "$_CLR_RESET" "$name" "$rc" >> "$capture_file"
    fi
    TEST_FAIL_COUNT=$((TEST_FAIL_COUNT + 1))
    printf '%sF%s' "$_CLR_RED" "$_CLR_RESET"
    _record_pytest_failure "$session_dir" "$group_name" "$name" "$capture_file"
    rm -f -- "$capture_file"
    return 1
  elif (( delta_skip > 0 && delta_pass == 0 )); then
    TEST_SKIP_COUNT=$((TEST_SKIP_COUNT + 1))
    printf '%ss%s' "$_CLR_YELLOW" "$_CLR_RESET"
    rm -f -- "$capture_file"
    return 0
  else
    if (( delta_pass == 0 )); then
      PASS_COUNT=$((PASS_COUNT + 1))
    fi
    TEST_PASS_COUNT=$((TEST_PASS_COUNT + 1))
    printf '%s.%s' "$_CLR_GREEN" "$_CLR_RESET"
    rm -f -- "$capture_file"
    return 0
  fi
}

# ---------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------

assert_eq() {
  local expected="$1"
  local actual="$2"
  local msg="${3:-assert_eq}"
  if [[ "$expected" == "$actual" ]]; then
    log_pass "$msg"
    return 0
  else
    log_fail "$msg (expected: '$expected', actual: '$actual')"
    return 1
  fi
}

assert_ne() {
  local unexpected="$1"
  local actual="$2"
  local msg="${3:-assert_ne}"
  if [[ "$unexpected" != "$actual" ]]; then
    log_pass "$msg"
    return 0
  else
    log_fail "$msg (did not expect: '$unexpected', actual: '$actual')"
    return 1
  fi
}

assert_lt() {
  local a="$1"
  local b="$2"
  local msg="${3:-assert_lt}"
  if [[ "$a" =~ ^-?[0-9]+$ && "$b" =~ ^-?[0-9]+$ ]] && (( a < b )); then
    log_pass "$msg ($a < $b)"
    return 0
  else
    log_fail "$msg (expected $a < $b)"
    return 1
  fi
}

assert_gt() {
  local a="$1"
  local b="$2"
  local msg="${3:-assert_gt}"
  if [[ "$a" =~ ^-?[0-9]+$ && "$b" =~ ^-?[0-9]+$ ]] && (( a > b )); then
    log_pass "$msg ($a > $b)"
    return 0
  else
    log_fail "$msg (expected $a > $b)"
    return 1
  fi
}

assert_file_exists() {
  local path="$1"
  local msg="${2:-file exists: $path}"
  if [[ -f "$path" ]]; then
    log_pass "$msg"
    return 0
  else
    log_fail "$msg (missing file: '$path')"
    return 1
  fi
}

assert_file_not_exists() {
  local path="$1"
  local msg="${2:-file does not exist: $path}"
  if [[ ! -e "$path" && ! -L "$path" ]]; then
    log_pass "$msg"
    return 0
  else
    log_fail "$msg (unexpectedly exists: '$path')"
    return 1
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="${3:-assert_contains}"
  if [[ "$haystack" == *"$needle"* ]]; then
    log_pass "$msg"
    return 0
  else
    log_fail "$msg (expected output to contain: '$needle')"
    return 1
  fi
}

# ---------------------------------------------------------------------------
# File-backed cleanup registry (survives $(...) command substitution subshells)
# ---------------------------------------------------------------------------

mkdir -p "$TEST_TMP_BASE"
_CLEANUP_OWNER_PID="$BASHPID"
_CLEANUP_REGISTRY_DIR="$(mktemp -d "$TEST_TMP_BASE/.pishrink-cleanup.XXXXXX")"
_CLEANUP_DONE=0
: > "$_CLEANUP_REGISTRY_DIR/loops"
: > "$_CLEANUP_REGISTRY_DIR/mounts"
: > "$_CLEANUP_REGISTRY_DIR/tmps"
: > "$_CLEANUP_REGISTRY_DIR/hooks"

_registry_add() {
  local file="$1"
  local item="$2"
  [[ -z "$item" ]] && return 0
  [[ -d "$_CLEANUP_REGISTRY_DIR" ]] || return 0
  if ! grep -Fxq -- "$item" "$_CLEANUP_REGISTRY_DIR/$file" 2>/dev/null; then
    printf '%s\n' "$item" >> "$_CLEANUP_REGISTRY_DIR/$file"
  fi
}

_registry_remove() {
  local file="$1"
  local item="$2"
  [[ -z "$item" ]] && return 0
  [[ -f "$_CLEANUP_REGISTRY_DIR/$file" ]] || return 0
  local tmp_f
  tmp_f="$(mktemp "$_CLEANUP_REGISTRY_DIR/.rm.XXXXXX")"
  grep -Fxv -- "$item" "$_CLEANUP_REGISTRY_DIR/$file" > "$tmp_f" 2>/dev/null || true
  mv -f "$tmp_f" "$_CLEANUP_REGISTRY_DIR/$file"
}

register_loop() {
  _registry_add "loops" "$1"
}

unregister_loop() {
  _registry_remove "loops" "$1"
}

register_mount() {
  _registry_add "mounts" "$1"
}

unregister_mount() {
  _registry_remove "mounts" "$1"
}

unmount_dir() {
  local mnt="${1:-}"
  [[ -z "$mnt" ]] && return 0
  if mountpoint -q "$mnt" 2>/dev/null; then
    umount "$mnt" 2>/dev/null || umount -l "$mnt" 2>/dev/null || true
  fi
  if ! mountpoint -q "$mnt" 2>/dev/null; then
    unregister_mount "$mnt"
    rmdir "$mnt" 2>/dev/null || true
    return 0
  fi
  return 1
}

register_tmp() {
  _registry_add "tmps" "$1"
}

register_cleanup_hook() {
  _registry_add "hooks" "$1"
}

unregister_cleanup_hook() {
  _registry_remove "hooks" "$1"
}

cleanup_all() {
  # Only the shell that initialized common.sh performs global cleanup.
  if [[ "${BASHPID:-$$}" != "$_CLEANUP_OWNER_PID" ]]; then
    return 0
  fi
  if (( _CLEANUP_DONE )); then
    return 0
  fi
  _CLEANUP_DONE=1

  # Restore original stdout/stderr if aborted while run_test redirection is active
  if [[ -n "${_ACTIVE_ORIG_OUT:-}" && -n "${_ACTIVE_ORIG_ERR:-}" ]]; then
    exec 1>&"$_ACTIVE_ORIG_OUT" 2>&"$_ACTIVE_ORIG_ERR"
    exec {_ACTIVE_ORIG_OUT}>&- {_ACTIVE_ORIG_ERR}>&-
    _ACTIVE_ORIG_OUT=""
    _ACTIVE_ORIG_ERR=""
  fi

  # Flush active test capture if aborted mid-test (e.g. set -u / exit / signal)
  if [[ -n "${_ACTIVE_CAPTURE_FILE:-}" ]]; then
    local active_cap="$_ACTIVE_CAPTURE_FILE"
    local active_name="${_ACTIVE_TEST_NAME:-unknown}"
    _ACTIVE_CAPTURE_FILE=""
    _ACTIVE_TEST_NAME=""
    _IN_RUN_TEST=0

    if (( TEST_VERBOSE == 0 )) && [[ -n "${PISHRINK_SESSION_DIR:-}" && -d "$PISHRINK_SESSION_DIR" ]]; then
      local active_group="${PISHRINK_SESSION_GROUP:-$(basename "${0:-tests}")}"
      FAIL_COUNT=$((FAIL_COUNT + 1))
      TEST_FAIL_COUNT=$((TEST_FAIL_COUNT + 1))
      if [[ -f "$active_cap" ]]; then
        if [[ ! -s "$active_cap" ]]; then
          printf '%s[FAIL]%s %s (terminated abnormally)\n' "$_CLR_RED" "$_CLR_RESET" "$active_name" > "$active_cap"
        fi
        _record_pytest_failure "$PISHRINK_SESSION_DIR" "$active_group" "$active_name" "$active_cap"
      else
        local fallback_cap=""
        fallback_cap="$(mktemp "${PISHRINK_SESSION_DIR}/.abort.XXXXXX" 2>/dev/null || true)"
        if [[ -n "$fallback_cap" ]]; then
          printf '%s[FAIL]%s %s (terminated abnormally)\n' "$_CLR_RED" "$_CLR_RESET" "$active_name" > "$fallback_cap"
          _record_pytest_failure "$PISHRINK_SESSION_DIR" "$active_group" "$active_name" "$fallback_cap"
          rm -f -- "$fallback_cap" 2>/dev/null || true
        fi
      fi
      printf '%sF%s' "$_CLR_RED" "$_CLR_RESET"
      printf '.' >> "$PISHRINK_SESSION_DIR/group_dots"
    else
      if (( TEST_VERBOSE == 0 && _STANDALONE_HEADER_PRINTED == 1 )); then
        printf '\n' >&2
      fi
      printf '%s[FAIL]%s %s (terminated abnormally)\n' "$_CLR_RED" "$_CLR_RESET" "$active_name" >&2
      if [[ -s "$active_cap" ]]; then
        cat "$active_cap" >&2
      fi
    fi
  fi

  # Flush accumulated session counts if exiting abnormally before print_summary
  if (( _SUMMARY_WRITTEN == 0 && TEST_VERBOSE == 0 )) && \
     [[ -n "${PISHRINK_SESSION_DIR:-}" && -d "$PISHRINK_SESSION_DIR" ]]; then
    if (( TEST_PASS_COUNT + TEST_FAIL_COUNT + TEST_SKIP_COUNT + PASS_COUNT + FAIL_COUNT + SKIP_COUNT > 0 )); then
      printf '%d %d %d %d %d %d\n' \
        "$TEST_PASS_COUNT" "$TEST_FAIL_COUNT" "$TEST_SKIP_COUNT" \
        "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT" >> "$PISHRINK_SESSION_DIR/counts"
      _SUMMARY_WRITTEN=1
    fi
  fi

  if [[ ! -d "$_CLEANUP_REGISTRY_DIR" ]]; then
    return 0
  fi

  local item="" i=0
  local -a items=()

  # 0. Run registered cleanup hooks (reverse order)
  if [[ -f "$_CLEANUP_REGISTRY_DIR/hooks" ]]; then
    items=()
    while IFS= read -r item; do
      [[ -n "$item" ]] && items+=("$item")
    done < "$_CLEANUP_REGISTRY_DIR/hooks"
    for (( i=${#items[@]}-1; i>=0; i-- )); do
      if declare -F "${items[$i]}" >/dev/null 2>&1; then
        "${items[$i]}" || true
      fi
    done
  fi

  # 1. Unmount registered mountpoints (reverse order)
  if [[ -f "$_CLEANUP_REGISTRY_DIR/mounts" ]]; then
    items=()
    while IFS= read -r item; do
      [[ -n "$item" ]] && items+=("$item")
    done < "$_CLEANUP_REGISTRY_DIR/mounts"
    for (( i=${#items[@]}-1; i>=0; i-- )); do
      if mountpoint -q "${items[$i]}" 2>/dev/null; then
        umount "${items[$i]}" 2>/dev/null || umount -l "${items[$i]}" 2>/dev/null || true
      fi
    done
  fi

  # 2. Detach registered loop devices (reverse order)
  if [[ -f "$_CLEANUP_REGISTRY_DIR/loops" ]]; then
    items=()
    while IFS= read -r item; do
      [[ -n "$item" ]] && items+=("$item")
    done < "$_CLEANUP_REGISTRY_DIR/loops"
    for (( i=${#items[@]}-1; i>=0; i-- )); do
      if losetup "${items[$i]}" >/dev/null 2>&1; then
        losetup -d "${items[$i]}" 2>/dev/null || true
      fi
    done
  fi

  # 3. Remove registered temp files/directories (reverse order)
  if [[ -f "$_CLEANUP_REGISTRY_DIR/tmps" ]]; then
    items=()
    while IFS= read -r item; do
      [[ -n "$item" ]] && items+=("$item")
    done < "$_CLEANUP_REGISTRY_DIR/tmps"
    for (( i=${#items[@]}-1; i>=0; i-- )); do
      if [[ -n "${items[$i]}" && "${items[$i]}" != "/" && "${items[$i]}" != "$TEST_TMP_BASE" ]]; then
        rm -rf -- "${items[$i]}" 2>/dev/null || true
      fi
    done
  fi

  rm -rf -- "$_CLEANUP_REGISTRY_DIR" 2>/dev/null || true
}

trap cleanup_all EXIT
trap 'cleanup_all; exit 130' INT
trap 'cleanup_all; exit 143' TERM

make_workdir() {
  local prefix="${1:-pishrink-tests}"
  mkdir -p "$TEST_TMP_BASE"
  local dir
  dir="$(mktemp -d "$TEST_TMP_BASE/${prefix}.XXXXXX")"
  register_tmp "$dir"
  echo "$dir"
}

# ---------------------------------------------------------------------------
# Disk & partition helpers
# ---------------------------------------------------------------------------

# Returns lowercase MBR disk identifier (8 hex chars, no 0x prefix) or GPT PTUUID.
get_disk_id() {
  local img="$1"
  local id=""

  if command -v blkid >/dev/null 2>&1; then
    id="$(blkid -p -o value -s PTUUID "$img" 2>/dev/null || true)"
  fi

  if [[ -z "$id" ]] && command -v sfdisk >/dev/null 2>&1; then
    id="$(sfdisk -d "$img" 2>/dev/null | awk -F': ' '/^label-id:/ {print $2; exit}' || true)"
    id="${id#0x}"
    id="${id#0X}"
    if [[ "$id" =~ ^[0-9a-fA-F]{1,8}$ ]]; then
      id="$(printf '%08x' "0x$id")"
    fi
  fi

  if [[ -z "$id" ]]; then
    return 1
  fi

  printf '%s\n' "$id" | tr '[:upper:]' '[:lower:]'
}

_sfdisk_part_field_bytes() {
  local img="$1"
  local partnum="$2"
  local field="$3" # start | size | end
  command -v sfdisk >/dev/null 2>&1 || return 1
  sfdisk -d "$img" 2>/dev/null | awk -v img="$img" -v p="$partnum" -v field="$field" '
    BEGIN { sec = 512 }
    /^sector-size:/ { sec = $2 + 0; next }
    /start=/ && /size=/ {
      dev = $1
      sub(/^.*\//, "", dev)
      base = img
      sub(/^.*\//, "", base)
      # Strip image basename prefix and optional "p" separator
      if (index(dev, base) == 1) {
        suffix = substr(dev, length(base) + 1)
        sub(/^p/, "", suffix)
      } else {
        suffix = dev
        sub(/^.*[^0-9]/, "", suffix)
      }
      if (suffix == p) {
        start_s = ""; size_s = ""
        if (match($0, /start=[ ]*[0-9]+/)) {
          start_s = substr($0, RSTART, RLENGTH)
          sub(/^start=[ ]*/, "", start_s)
        }
        if (match($0, /size=[ ]*[0-9]+/)) {
          size_s = substr($0, RSTART, RLENGTH)
          sub(/^size=[ ]*/, "", size_s)
        }
        if (start_s != "" && size_s != "") {
          if (field == "start") print start_s * sec
          else if (field == "size") print size_s * sec
          else if (field == "end") print ((start_s + size_s) * sec) - 1
          exit 0
        }
      }
    }
  '
}

get_part_start_bytes() {
  local img="$1"
  local partnum="$2"
  local val
  val="$(parted -ms "$img" unit B print 2>/dev/null | awk -F: -v p="$partnum" '$1 == p { gsub(/B$/, "", $2); print $2; exit }')"
  if [[ -z "$val" || ! "$val" =~ ^[0-9]+$ ]]; then
    val="$(_sfdisk_part_field_bytes "$img" "$partnum" start || true)"
  fi
  if [[ -z "$val" || ! "$val" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  echo "$val"
}

get_part_end_bytes() {
  local img="$1"
  local partnum="$2"
  local val
  val="$(parted -ms "$img" unit B print 2>/dev/null | awk -F: -v p="$partnum" '$1 == p { gsub(/B$/, "", $3); print $3; exit }')"
  if [[ -z "$val" || ! "$val" =~ ^[0-9]+$ ]]; then
    val="$(_sfdisk_part_field_bytes "$img" "$partnum" end || true)"
  fi
  if [[ -z "$val" || ! "$val" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  echo "$val"
}

get_part_size_bytes() {
  local img="$1"
  local partnum="$2"
  local val
  val="$(parted -ms "$img" unit B print 2>/dev/null | awk -F: -v p="$partnum" '$1 == p { gsub(/B$/, "", $4); print $4; exit }')"
  if [[ -z "$val" || ! "$val" =~ ^[0-9]+$ ]]; then
    val="$(_sfdisk_part_field_bytes "$img" "$partnum" size || true)"
  fi
  if [[ -z "$val" || ! "$val" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  echo "$val"
}

# Compute SHA256 of the raw bytes of partition <partnum> inside <img>.
get_part_sha256() {
  local img="$1"
  local partnum="$2"
  local start size
  start="$(get_part_start_bytes "$img" "$partnum")" || return 1
  size="$(get_part_size_bytes "$img" "$partnum")" || return 1
  dd if="$img" bs=65536 iflag=skip_bytes,count_bytes skip="$start" count="$size" status=none \
    | sha256sum | awk '{print $1}'
}

attach_part_loop() {
  local img="$1"
  local partnum="$2"
  local start size dev
  start="$(get_part_start_bytes "$img" "$partnum")" || return 1
  size="$(get_part_size_bytes "$img" "$partnum")" || return 1
  dev="$(losetup -f --show -o "$start" --sizelimit "$size" "$img")" || return 1
  register_loop "$dev"
  echo "$dev"
}

detach_loop() {
  local dev="${1:-}"
  [[ -z "$dev" ]] && return 0
  if losetup "$dev" >/dev/null 2>&1; then
    losetup -d "$dev" 2>/dev/null || true
  fi
  unregister_loop "$dev"
}

# Attach partition <partnum> of <img>, run e2fsck -fn, detach loop, return e2fsck exit code.
check_ext_fs() {
  local img="$1"
  local partnum="$2"
  local dev rc=0
  dev="$(attach_part_loop "$img" "$partnum")" || return 1
  e2fsck -fn "$dev" >/dev/null 2>&1 || rc=$?
  detach_loop "$dev"
  return "$rc"
}

# Format byte counts as human-readable MiB (e.g. "1234.5 MiB").
bytes_to_mib() {
  local bytes="$1"
  awk -v b="$bytes" 'BEGIN { printf "%.1f MiB", b / 1048576 }'
}

# Detect the last (root) partition number of an image using parted -ms,
# matching the partition selection logic in pishrink.sh.
detect_root_partnum() {
  local img="$1"
  local partnum=""
  partnum="$(parted -ms "$img" unit B print 2>/dev/null | awk -F: '$1 ~ /^[0-9]+$/ { last=$1 } END { print last }')"
  if [[ -z "$partnum" || ! "$partnum" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  echo "$partnum"
}

# Detect a boot partition number if the image has a partition preceding the root partition.
# Prints partition number (typically 1) if present, or empty string for single-partition images.
detect_boot_partnum() {
  local img="$1"
  local root_part="${2:-}"
  if [[ -z "$root_part" ]]; then
    root_part="$(detect_root_partnum "$img")" || return 1
  fi
  if (( root_part <= 1 )); then
    return 0
  fi
  local first_part=""
  first_part="$(parted -ms "$img" unit B print 2>/dev/null | awk -F: -v r="$root_part" '$1 ~ /^[0-9]+$/ && ($1 + 0) < (r + 0) { print $1; exit }')"
  if [[ -n "$first_part" && "$first_part" =~ ^[0-9]+$ ]]; then
    echo "$first_part"
  fi
  return 0
}

# Read filesystem LABEL of partition <partnum> inside <img> via low-level blkid probe.
get_part_label() {
  local img="$1"
  local partnum="$2"
  local dev="" label=""
  dev="$(attach_part_loop "$img" "$partnum")" || return 1
  label="$(blkid -p -o value -s LABEL "$dev" 2>/dev/null || true)"
  detach_loop "$dev"
  printf '%s\n' "$label"
}

# Returns 0 iff there is no trailing unpartitioned free space at the end of <img>.
has_no_trailing_free_space() {
  local img="$1"
  local last_line
  last_line="$(parted -ms "$img" unit B print free 2>/dev/null | tail -n 1)"
  [[ -n "$last_line" && "$last_line" != *free\; ]]
}

# Verify systemd auto-expand payload installed inside a mounted root filesystem.
verify_systemd_autoexpand() {
  local mountdir="$1"
  local ok=0
  local svc="$mountdir/etc/systemd/system/pishrink-expand.service"
  local link="$mountdir/etc/systemd/system/sysinit.target.wants/pishrink-expand.service"
  local script="$mountdir/usr/local/sbin/pishrink-expand.sh"

  if [[ ! -f "$svc" ]]; then
    log_warn "verify_systemd_autoexpand: missing service unit $svc"
    ok=1
  fi

  if [[ ! -L "$link" ]]; then
    log_warn "verify_systemd_autoexpand: missing symlink $link"
    ok=1
  else
    local target
    target="$(readlink "$link")"
    if [[ "$target" != "/etc/systemd/system/pishrink-expand.service" ]]; then
      log_warn "verify_systemd_autoexpand: unexpected symlink target '$target'"
      ok=1
    fi
  fi

  if [[ ! -f "$script" ]]; then
    log_warn "verify_systemd_autoexpand: missing script $script"
    ok=1
  elif [[ ! -x "$script" ]]; then
    log_warn "verify_systemd_autoexpand: script is not executable: $script"
    ok=1
  elif ! bash -n "$script"; then
    log_warn "verify_systemd_autoexpand: bash -n failed on $script"
    ok=1
  fi

  return "$ok"
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

print_summary() {
  local label="${1:-Test Suite}"
  _SUMMARY_WRITTEN=1
  if (( TEST_VERBOSE >= 2 )); then
    echo ""
    echo "=========================================="
    echo "$label Summary: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    echo "=========================================="
    (( FAIL_COUNT == 0 && TEST_FAIL_COUNT == 0 ))
    return $?
  elif (( TEST_VERBOSE == 1 )); then
    echo "Summary ($label): PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    (( FAIL_COUNT == 0 && TEST_FAIL_COUNT == 0 ))
    return $?
  fi

  # Verbosity level 0 (default): pytest condensed dot mode
  if [[ -n "${PISHRINK_SESSION_DIR:-}" && -d "$PISHRINK_SESSION_DIR" ]]; then
    printf '%d %d %d %d %d %d\n' \
      "$TEST_PASS_COUNT" "$TEST_FAIL_COUNT" "$TEST_SKIP_COUNT" \
      "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT" >> "$PISHRINK_SESSION_DIR/counts"
    (( FAIL_COUNT == 0 && TEST_FAIL_COUNT == 0 ))
    return $?
  fi

  # Standalone invocation (no PISHRINK_SESSION_DIR): complete line and print pytest report
  local session_dir="${_CLEANUP_REGISTRY_DIR:-$TEST_TMP_BASE}/session"
  if (( _STANDALONE_HEADER_PRINTED == 1 )); then
    local cur_col=$(( ${#_STANDALONE_GROUP} + 1 + _STANDALONE_DOTS_PRINTED ))
    local target_col=$(( _PYTEST_WIDTH - 6 ))
    local pad=$(( target_col - cur_col ))
    (( pad < 1 )) && pad=1
    printf '%*s[100%%]\n' "$pad" ''
  else
    _pytest_banner "=" "test session starts"
  fi

  local total_assertions=$((PASS_COUNT + FAIL_COUNT))
  _print_pytest_report "$session_dir" \
    "$TEST_PASS_COUNT" "$TEST_FAIL_COUNT" "$TEST_SKIP_COUNT" \
    "$total_assertions" "$((SECONDS - _SUITE_START_SECONDS))"

  (( FAIL_COUNT == 0 && TEST_FAIL_COUNT == 0 ))
}
