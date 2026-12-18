#!/usr/bin/env bash
# Main entrypoint for the PiShrink test suite.
set -uo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CACHE_DIR="${PISHRINK_TEST_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/pishrink-tests}"
TEST_TMP_BASE="${PISHRINK_TEST_TMPDIR:-/tmp}"

# shellcheck source=lib/distros.sh
source "$SCRIPT_DIR/lib/distros.sh"

usage() {
  cat <<'EOF'
Usage: tests/run-tests.sh [OPTIONS]

Run the PiShrink automated test suite.
With no tier flags (or --all), runs Tier 1, Tier 2, and Tier 3 across all
enabled distros. Tier flags can be combined (for example: --distros --boot).

Options:
  --all              Run all tiers (Tier 1, Tier 2, Tier 3) [default]
  --fast             Run Tier 1 only (lint + synthetic disk image tests)
  --distros          Run Tier 2 (real-world arm64 distro shrink tests)
  --pi-os            Backwards-compatible alias: run Tier 2 for 'pios'
                     (unless --distro is specified)
  --boot             Run Tier 3 (QEMU arm64 first-boot auto-expand tests)
  --distro <list>    Select distro(s) for Tier 2/3: comma-separated or repeatable
                     (e.g. --distro ubuntu, --distro pios,dietpi, --distro all)
  --list-distros     List supported real-world arm64 distro IDs and exit
  --docker           Build tests/Dockerfile.test and run tests in privileged Docker
  -v, --verbose      Show per-test PASS/FAIL/SKIP lines and failure details
                     (PISHRINK_TEST_VERBOSE=1; default is pytest-style dots)
  -vv                Show full live streaming test output and docker build logs
                     (PISHRINK_TEST_VERBOSE=2)
  -h, --help         Show this help message

Environment variables:
  PISHRINK_TEST_VERBOSE     Output verbosity: 0=pytest dot output (default),
                            1=per-test PASS/FAIL/SKIP (-v/--verbose),
                            2=full live streaming output (-vv)
  PISHRINK_TEST_CACHE       Directory to cache downloaded distro & QEMU images
                            (default: ${XDG_CACHE_HOME:-$HOME/.cache}/pishrink-tests)
  PISHRINK_TEST_TMPDIR      Linux tmp directory for working disk images (default: /tmp)
  PISHRINK_TEST_LOGDIR      Optional directory to save per-distro Tier 2/3 logs
  PISHRINK_TIER2_OUTPUT_IMG Optional path to save/pass shrunk image (single-distro runs)
  PISHRINK_<DISTRO>_URL     Optional override URL (e.g. PISHRINK_PIOS_URL)
  PISHRINK_<DISTRO>_IMG_XZ  Optional local .img.xz override (e.g. PISHRINK_UBUNTU_IMG_XZ)
  PISHRINK_UBUNTU_RELEASE   Optional Ubuntu LTS release (default: 24.04)
  PISHRINK_QEMU_TIMEOUT     QEMU boot timeout in seconds per distro (default: 300)
EOF
}

use_docker=false
run_t1=false
run_t2=false
run_t3=false
any_tier_selected=false
used_all_flag=false
used_pios_flag=false
used_distros_flag=false
test_verbose="${PISHRINK_TEST_VERBOSE:-0}"
cli_verbose=0
distro_args=()
remaining_args=()

while (( $# > 0 )); do
  case "$1" in
    --docker)
      use_docker=true
      ;;
    --all)
      run_t1=true
      run_t2=true
      run_t3=true
      any_tier_selected=true
      used_all_flag=true
      remaining_args+=("$1")
      ;;
    --fast)
      run_t1=true
      any_tier_selected=true
      remaining_args+=("$1")
      ;;
    --pi-os)
      run_t2=true
      any_tier_selected=true
      used_pios_flag=true
      remaining_args+=("$1")
      ;;
    --distros)
      run_t2=true
      any_tier_selected=true
      used_distros_flag=true
      remaining_args+=("$1")
      ;;
    --boot)
      run_t3=true
      any_tier_selected=true
      remaining_args+=("$1")
      ;;
    --distro)
      if (( $# < 2 )) || [[ -z "$2" ]]; then
        echo "ERROR: --distro requires a non-empty argument (e.g. --distro ubuntu or --distro pios,dietpi)" >&2
        exit 2
      fi
      distro_args+=("$2")
      remaining_args+=("$1" "$2")
      shift
      ;;
    --distro=*)
      val="${1#--distro=}"
      if [[ -z "$val" ]]; then
        echo "ERROR: --distro= requires a non-empty value" >&2
        exit 2
      fi
      distro_args+=("$val")
      remaining_args+=("$1")
      ;;
    --list-distros)
      echo "Available real-world arm64 distros:"
      list_distros
      exit 0
      ;;
    -v|--verbose)
      if (( cli_verbose < 2 )); then
        cli_verbose=$((cli_verbose + 1))
      fi
      remaining_args+=("$1")
      ;;
    -vv)
      cli_verbose=2
      remaining_args+=("$1")
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      echo "" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if [[ "$any_tier_selected" == false ]]; then
  run_t1=true
  run_t2=true
  run_t3=true
fi

if (( cli_verbose > 0 )); then
  test_verbose="$cli_verbose"
fi
if [[ ! "$test_verbose" =~ ^[0-9]+$ ]]; then
  test_verbose=0
elif (( test_verbose > 2 )); then
  test_verbose=2
fi

export PISHRINK_TEST_VERBOSE="$test_verbose"

# Resolve target distro list (validated before launching Docker so invalid flags fail fast)
selected_distros=()
if (( ${#distro_args[@]} > 0 )); then
  parsed_distros="$(parse_distro_list "${distro_args[@]}")" || exit 2
  mapfile -t selected_distros <<< "$parsed_distros"
elif [[ "$used_pios_flag" == true && "$used_distros_flag" == false && "$used_all_flag" == false ]]; then
  # Backwards compatibility: --pi-os (e.g. --pi-os, --fast --pi-os, --pi-os --boot) without --distro/--all targets pios only
  selected_distros=(pios)
else
  selected_distros=("${DISTRO_LIST[@]}")
fi

# ---------------------------------------------------------------------------
# Docker delegation mode
# ---------------------------------------------------------------------------
if [[ "$use_docker" == true ]]; then
  if ! command -v docker >/dev/null 2>&1; then
    echo "ERROR: 'docker' is not installed or not in PATH." >&2
    exit 1
  fi
  dockerfile="$REPO_ROOT/tests/Dockerfile.test"
  if [[ ! -f "$dockerfile" ]]; then
    echo "ERROR: Missing test Dockerfile: $dockerfile" >&2
    exit 1
  fi

  mkdir -p "$CACHE_DIR"

  if (( test_verbose >= 2 )); then
    echo "[INFO] Building Docker test image 'pishrink-test' from $dockerfile..."
    if ! docker build -t pishrink-test - < "$dockerfile"; then
      echo "ERROR: Failed to build pishrink-test Docker image." >&2
      exit 1
    fi
  else
    build_log="$(mktemp "${TMPDIR:-/tmp}/pishrink-docker-build.XXXXXX")"
    trap 'rm -f -- "${build_log:-}"' EXIT
    if ! docker build -t pishrink-test - < "$dockerfile" >"$build_log" 2>&1; then
      echo "ERROR: Failed to build pishrink-test Docker image." >&2
      cat "$build_log" >&2
      rm -f -- "$build_log"
      exit 1
    fi
    rm -f -- "$build_log"
    trap - EXIT
  fi

  docker_args=(
    -v "$REPO_ROOT:/repo"
    -v "$CACHE_DIR:/cache"
    -e "PISHRINK_TEST_CACHE=/cache"
    -e "PISHRINK_TEST_TMPDIR=/tmp"
    -e "PISHRINK_TEST_VERBOSE=$test_verbose"
  )

  if [[ -n "${PISHRINK_TEST_LOGDIR:-}" ]]; then
    mkdir -p "$PISHRINK_TEST_LOGDIR"
    docker_args+=(-v "$PISHRINK_TEST_LOGDIR:/logs" -e "PISHRINK_TEST_LOGDIR=/logs")
  fi

  for env_var in \
    PISHRINK_PIOS_URL PISHRINK_UBUNTU_URL PISHRINK_DIETPI_URL PISHRINK_ARMBIAN_URL PISHRINK_VOID_URL \
    PISHRINK_UBUNTU_RELEASE PISHRINK_ARMBIAN_BOARD PISHRINK_ARMBIAN_VARIANT \
    PISHRINK_QEMU_TIMEOUT PISHRINK_TIER2_EXPAND_MIB PISHRINK_TIER2_DIRTY_MIB \
    PISHRINK_TIER3_EXPAND_MIB PISHRINK_DEBIAN_MIRROR PISHRINK_DEBIAN_SUITE; do
    if [[ -n "${!env_var:-}" ]]; then
      docker_args+=(-e "${env_var}=${!env_var}")
    fi
  done

  if (( test_verbose >= 2 )); then
    echo "[INFO] Running tests in privileged Docker container..."
  fi
  exec docker run --rm --init --privileged \
    "${docker_args[@]}" \
    pishrink-test /repo/tests/run-tests.sh ${remaining_args[@]+"${remaining_args[@]}"}
fi

# ---------------------------------------------------------------------------
# Host / in-container execution mode
# ---------------------------------------------------------------------------
if (( EUID != 0 )); then
  echo "ERROR: PiShrink tests require root privileges (for losetup, mount, and pishrink.sh)." >&2
  echo "Run with sudo:" >&2
  echo "  sudo $0 ${remaining_args[*]:-}" >&2
  echo "Or run inside Docker:" >&2
  echo "  $0 --docker ${remaining_args[*]:-}" >&2
  exit 1
fi

handoff_dir=""
session_dir=""
cleanup_runner() {
  if [[ -n "$handoff_dir" && -d "$handoff_dir" ]]; then
    rm -rf -- "$handoff_dir" 2>/dev/null || true
  fi
  if [[ -n "$session_dir" && -d "$session_dir" ]]; then
    rm -rf -- "$session_dir" 2>/dev/null || true
  fi
}
trap cleanup_runner EXIT
trap 'cleanup_runner; exit 130' INT
trap 'cleanup_runner; exit 143' TERM

# Color helpers (only when stdout is a terminal)
if [[ -t 1 ]]; then
  _CLR_RED=$'\033[0;31m'
  _CLR_GREEN=$'\033[0;32m'
  _CLR_YELLOW=$'\033[0;33m'
  _CLR_RESET=$'\033[0m'
else
  _CLR_RED=""
  _CLR_GREEN=""
  _CLR_YELLOW=""
  _CLR_RESET=""
fi

_PYTEST_WIDTH=76
suite_start="$SECONDS"
overall_rc=0
_printed_tier=0

format_duration() {
  local total="$1"
  local mins=$((total / 60))
  local secs=$((total % 60))
  if (( mins > 0 )); then
    printf '%dm %ds' "$mins" "$secs"
  else
    printf '%ds' "$secs"
  fi
}

pytest_banner() {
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

start_pytest_group() {
  local label="$1"
  : > "$session_dir/group_dots"
  printf '%s ' "$label"
}

finish_pytest_group() {
  local label="$1"
  local idx="$2"
  local total="$3"
  local dots_len=0
  if [[ -f "$session_dir/group_dots" ]]; then
    dots_len="$(wc -c < "$session_dir/group_dots" | tr -d '[:space:]')"
  fi
  local cur_col=$(( ${#label} + 1 + dots_len ))
  local target_col=$(( _PYTEST_WIDTH - 6 ))
  local pad=$(( target_col - cur_col ))
  (( pad < 1 )) && pad=1
  local pct=100
  if (( total > 0 && idx < total )); then
    pct=$(( (idx * 100 + total / 2) / total ))
  fi
  printf '%*s[%3d%%]\n' "$pad" '' "$pct"
}

count_recorded_failures() {
  if [[ -f "$session_dir/short_summary" ]]; then
    wc -l < "$session_dir/short_summary" | tr -d '[:space:]'
  else
    echo 0
  fi
}

record_runner_failure() {
  local group_name="$1"
  local test_name="$2"
  local message="$3"

  printf '%sF%s' "$_CLR_RED" "$_CLR_RESET"
  printf '.' >> "$session_dir/group_dots"
  printf '0 1 0 0 1 0\n' >> "$session_dir/counts"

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
    printf '%s\n' "$message"
  } > "$fail_file"

  printf 'FAILED %s::%s\n' "$group_name" "$test_name" >> "$session_dir/short_summary"
}

run_tier() {
  local label="$1"
  local script="$2"
  shift 2

  if (( test_verbose >= 2 )); then
    echo ""
    echo "######################################################################"
    echo "# Running $label ($script)"
    echo "######################################################################"
  elif (( test_verbose == 1 )); then
    if (( _printed_tier )); then
      echo ""
    fi
    _printed_tier=1
    echo "=== $label ==="
  fi

  if [[ ! -f "$script" ]]; then
    if (( test_verbose == 0 )); then
      record_runner_failure "${PISHRINK_SESSION_GROUP:-$label}" "$script" "ERROR: Test script not found: $script"
    else
      echo "ERROR: Test script not found: $script" >&2
    fi
    return 1
  fi

  if (( test_verbose == 0 )); then
    local before_fails after_fails rc=0
    before_fails="$(count_recorded_failures)"
    bash "$script" "$@" || rc=$?
    after_fails="$(count_recorded_failures)"
    if (( rc != 0 && after_fails == before_fails )); then
      record_runner_failure "${PISHRINK_SESSION_GROUP:-$label}" "$label" "Script $script exited with code $rc before recording a test failure."
    fi
    return "$rc"
  fi

  bash "$script" "$@"
}

total_groups=0
group_idx=0
if (( test_verbose == 0 )); then
  mkdir -p "$TEST_TMP_BASE"
  session_dir="$(mktemp -d "$TEST_TMP_BASE/pishrink-session.XXXXXX")"
  : > "$session_dir/counts"
  : > "$session_dir/short_summary"
  : > "$session_dir/group_dots"
  mkdir -p "$session_dir/failures"

  if [[ "$run_t1" == true ]]; then
    total_groups=$((total_groups + 1))
  fi
  if [[ "$run_t2" == true || "$run_t3" == true ]]; then
    total_groups=$((total_groups + ${#selected_distros[@]}))
  fi

  pytest_banner "=" "test session starts"
fi

if [[ "$run_t1" == true ]]; then
  if (( test_verbose == 0 )); then
    group_idx=$((group_idx + 1))
    group_label="tier1 (synthetic)"
    start_pytest_group "$group_label"
    if ! PISHRINK_SESSION_DIR="$session_dir" \
         PISHRINK_SESSION_GROUP="$group_label" \
         run_tier "Tier 1: Synthetic & Lint" "$SCRIPT_DIR/tier1_synthetic.sh"; then
      overall_rc=1
    fi
    finish_pytest_group "$group_label" "$group_idx" "$total_groups"
  else
    if ! run_tier "Tier 1: Synthetic & Lint" "$SCRIPT_DIR/tier1_synthetic.sh"; then
      overall_rc=1
    fi
  fi
fi

if [[ "$run_t2" == true || "$run_t3" == true ]]; then
  if (( test_verbose >= 2 )); then
    echo ""
    echo "[INFO] Selected distros for Tier 2/3: ${selected_distros[*]}"
  fi

  if [[ "$run_t2" == true && "$run_t3" == true && ( -z "${PISHRINK_TIER2_OUTPUT_IMG:-}" || ${#selected_distros[@]} -gt 1 ) ]]; then
    mkdir -p "$TEST_TMP_BASE"
    handoff_dir="$(mktemp -d "$TEST_TMP_BASE/pishrink-handoff.XXXXXX")"
  fi

  distro=""
  for distro in "${selected_distros[@]}"; do
    distro_name="$(get_distro_name "$distro")"
    t2_rc=0
    local_handoff=""
    handoff_move="0"

    if [[ "$run_t2" == true && "$run_t3" == true ]]; then
      group_label="${distro} (T2+T3)"
      if [[ -n "${PISHRINK_TIER2_OUTPUT_IMG:-}" && ${#selected_distros[@]} -eq 1 ]]; then
        local_handoff="$PISHRINK_TIER2_OUTPUT_IMG"
        handoff_move="0"
      else
        local_handoff="$handoff_dir/${distro}-shrunk.img"
        handoff_move="1"
      fi
    elif [[ "$run_t2" == true ]]; then
      group_label="${distro} (T2)"
      if [[ -n "${PISHRINK_TIER2_OUTPUT_IMG:-}" && ${#selected_distros[@]} -eq 1 ]]; then
        local_handoff="$PISHRINK_TIER2_OUTPUT_IMG"
      fi
    else
      group_label="${distro} (T3)"
      if [[ -n "${PISHRINK_TIER2_OUTPUT_IMG:-}" && ${#selected_distros[@]} -eq 1 ]]; then
        local_handoff="$PISHRINK_TIER2_OUTPUT_IMG"
      fi
    fi

    if (( test_verbose == 0 )); then
      group_idx=$((group_idx + 1))
      start_pytest_group "$group_label"
    fi

    if [[ "$run_t2" == true ]]; then
      if (( test_verbose == 0 )); then
        if ! PISHRINK_SESSION_DIR="$session_dir" \
             PISHRINK_SESSION_GROUP="$group_label" \
             PISHRINK_DISTRO="$distro" \
             PISHRINK_TIER2_OUTPUT_IMG="$local_handoff" \
             run_tier "Tier 2 [${distro}]: ${distro_name}" "$SCRIPT_DIR/tier2_distros.sh" "$distro"; then
          t2_rc=1
          overall_rc=1
        fi
      else
        if ! PISHRINK_DISTRO="$distro" \
             PISHRINK_TIER2_OUTPUT_IMG="$local_handoff" \
             run_tier "Tier 2 [${distro}]: ${distro_name}" "$SCRIPT_DIR/tier2_distros.sh" "$distro"; then
          t2_rc=1
          overall_rc=1
        fi
      fi
    fi

    if [[ "$run_t3" == true ]]; then
      if [[ "$run_t2" == true && "$t2_rc" -ne 0 ]]; then
        if (( test_verbose == 0 )); then
          printf '%ss%s' "$_CLR_YELLOW" "$_CLR_RESET"
          printf '.' >> "$session_dir/group_dots"
          printf '0 0 1 0 0 0\n' >> "$session_dir/counts"
        else
          echo ""
          echo "[WARN] Skipping Tier 3 [${distro}] because Tier 2 [${distro}] failed and did not produce a verified shrunk image." >&2
        fi
        overall_rc=1
      else
        if (( test_verbose == 0 )); then
          if ! PISHRINK_SESSION_DIR="$session_dir" \
               PISHRINK_SESSION_GROUP="$group_label" \
               PISHRINK_DISTRO="$distro" \
               PISHRINK_TIER2_OUTPUT_IMG="$local_handoff" \
               PISHRINK_TIER2_HANDOFF_MOVE="$handoff_move" \
               run_tier "Tier 3 [${distro}]: QEMU ARM64 Boot" "$SCRIPT_DIR/tier3_boot.sh" "$distro"; then
            overall_rc=1
          fi
        else
          if ! PISHRINK_DISTRO="$distro" \
               PISHRINK_TIER2_OUTPUT_IMG="$local_handoff" \
               PISHRINK_TIER2_HANDOFF_MOVE="$handoff_move" \
               run_tier "Tier 3 [${distro}]: QEMU ARM64 Boot" "$SCRIPT_DIR/tier3_boot.sh" "$distro"; then
            overall_rc=1
          fi
        fi
      fi
    fi

    if (( test_verbose == 0 )); then
      finish_pytest_group "$group_label" "$group_idx" "$total_groups"
    fi

    # Always reclaim disk space from per-distro handoff image before moving to the next distro
    if [[ -n "$handoff_dir" && -f "$handoff_dir/${distro}-shrunk.img" ]]; then
      rm -f -- "$handoff_dir/${distro}-shrunk.img" 2>/dev/null || true
    fi
  done
fi

elapsed_str="$(format_duration "$((SECONDS - suite_start))")"

if (( test_verbose == 0 )); then
  total_test_pass=0
  total_test_fail=0
  total_test_skip=0
  total_assert_pass=0
  total_assert_fail=0
  while read -r tp tf ts ap af as; do
    [[ -n "${tp:-}" ]] || continue
    total_test_pass=$((total_test_pass + tp))
    total_test_fail=$((total_test_fail + tf))
    total_test_skip=$((total_test_skip + ts))
    total_assert_pass=$((total_assert_pass + ap))
    total_assert_fail=$((total_assert_fail + af))
  done < "$session_dir/counts"
  total_assertions=$((total_assert_pass + total_assert_fail))

  echo ""
  if (( total_test_fail > 0 || overall_rc != 0 )); then
    if (( total_test_fail == 0 )); then
      total_test_fail=1
    fi
    printf '%s%s%s\n' "$_CLR_RED" "$(pytest_banner "=" "FAILURES")" "$_CLR_RESET"
    for fail_file in "$session_dir/failures/"*.log; do
      [[ -f "$fail_file" ]] || continue
      IFS= read -r fail_title < "$fail_file" || fail_title="unknown"
      printf '%s%s%s\n' "$_CLR_RED" "$(pytest_banner "_" "$fail_title")" "$_CLR_RESET"
      tail -n +2 "$fail_file"
      echo ""
    done
    printf '%s%s%s\n' "$_CLR_YELLOW" "$(pytest_banner "=" "short test summary info")" "$_CLR_RESET"
    if [[ -f "$session_dir/short_summary" ]]; then
      while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ "$line" == FAILED\ * ]]; then
          printf '%sFAILED%s %s\n' "$_CLR_RED" "$_CLR_RESET" "${line#FAILED }"
        else
          printf '%s\n' "$line"
        fi
      done < "$session_dir/short_summary"
    fi
    summary_text="${total_test_fail} failed, ${total_test_pass} passed, ${total_test_skip} skipped in ${elapsed_str}"
    printf '%s%s%s\n' "$_CLR_RED" "$(pytest_banner "=" "$summary_text")" "$_CLR_RESET"
  else
    if (( total_test_skip > 0 )); then
      summary_text="${total_test_pass} passed, ${total_test_skip} skipped (${total_assertions} assertions) in ${elapsed_str}"
    else
      summary_text="${total_test_pass} passed (${total_assertions} assertions) in ${elapsed_str}"
    fi
    printf '%s%s%s\n' "$_CLR_GREEN" "$(pytest_banner "=" "$summary_text")" "$_CLR_RESET"
  fi
else
  echo ""
  if (( overall_rc == 0 )); then
    if (( test_verbose >= 2 )); then
      echo "======================================================================"
      echo "ALL SELECTED PISHRINK TEST TIERS PASSED (${elapsed_str})"
      echo "======================================================================"
    else
      echo "ALL SELECTED PISHRINK TEST TIERS PASSED (${elapsed_str})"
    fi
  else
    if (( test_verbose >= 2 )); then
      echo "======================================================================"
      echo "ONE OR MORE PISHRINK TEST TIERS FAILED (${elapsed_str})"
      echo "======================================================================"
    else
      echo "ONE OR MORE PISHRINK TEST TIERS FAILED (${elapsed_str})"
    fi
  fi
fi

exit "$overall_rc"
