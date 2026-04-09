#!/bin/bash

# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  hvisor build_world — unified build orchestrator                           ║
# ║  https://github.com/syswonder/hvisor                                       ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

set -uo pipefail
# Note: not using set -e — we handle errors per-step and show a summary

# ── Acquire sudo upfront ────────────────────────────────────────────────────
# Some build steps (nonroot rootfs) need sudo. Ask once here so the password
# prompt doesn't get swallowed by the spinner.
if ! sudo -n true 2>/dev/null; then
    echo -e "\033[1;33m⚡\033[0m sudo required for build steps (nonroot rootfs, etc.)"
    sudo -v || { echo "sudo auth failed"; exit 1; }
fi
# Keep sudo alive in background for the duration of the build
(while true; do sudo -n true; sleep 50; done) &
SUDO_KEEPER_PID=$!
trap "kill $SUDO_KEEPER_PID 2>/dev/null" EXIT

# ── Palette ──────────────────────────────────────────────────────────────────
RST='\033[0m'
BOLD='\033[1m'
DIM='\033[2m'
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
BG_RED='\033[41m'

# ── Symbols ──────────────────────────────────────────────────────────────────
SYM_RUNNING="›"
SYM_OK="✓"
SYM_FAIL="✗"
SYM_SKIP="–"
SYM_ARROW="→"
SYM_BULLET="•"

# ── Dependencies ─────────────────────────────────────────────────────────────
if ! command -v jq &>/dev/null; then
  echo -e "${YELLOW}jq not found, installing…${RST}"
  sudo apt-get -qq update && sudo apt-get -qq install -y jq
fi

# ── Config ───────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${SCRIPT_DIR}/logs"
mkdir -p "$LOG_DIR"
CURRENT_LOG="${LOG_DIR}/build_$(date +%Y%m%d_%H%M%S).log"
BUILD_START=$(date +%s)

[ -f "$SCRIPT_DIR/.config" ] || { echo -e "${RED}error:${RST} .config not found"; exit 1; }

ZONES_CONFIG="$SCRIPT_DIR/zones.json"
[ -f "$ZONES_CONFIG" ] || { echo -e "${RED}error:${RST} zones.json not found"; exit 1; }

HVISOR_SRC_DIR=$(realpath "$(grep "^CONFIG_HVISOR_SRC_DIR=" "$SCRIPT_DIR/.config" | cut -d'"' -f2)")
HVISOR_LA64_LINUX_DIR=$(realpath "$(grep "^CONFIG_HVISOR_LA64_LINUX_DIR=" "$SCRIPT_DIR/.config" | cut -d'"' -f2)")
BUILDROOT_DIR=$(realpath "$(grep "^CONFIG_BUILDROOT_DIR=" "$SCRIPT_DIR/.config" | cut -d'"' -f2)")
HVISOR_TOOL_DIR=$(realpath "$(grep "^CONFIG_HVISOR_TOOL_DIR=" "$SCRIPT_DIR/.config" | cut -d'"' -f2)")
HVISOR_LA64_LINUX_DIR_FULL_PATH="$HVISOR_LA64_LINUX_DIR"

for d in "$HVISOR_SRC_DIR" "$HVISOR_LA64_LINUX_DIR" "$BUILDROOT_DIR" "$HVISOR_TOOL_DIR"; do
  [ -d "$d" ] || { echo -e "${RED}error:${RST} directory not found: $d"; exit 1; }
done

CHOSEN_ROOT=$(cat "$HVISOR_LA64_LINUX_DIR_FULL_PATH/chosen_root" 2>/dev/null)
CHOSEN_NONROOT=$(cat "$HVISOR_LA64_LINUX_DIR_FULL_PATH/chosen_nonroot" 2>/dev/null)
[ -n "$CHOSEN_ROOT" ] || { echo -e "${RED}error:${RST} chosen_root not set"; exit 1; }

NUM_ZONES=$(jq '.nonroot | length' "$ZONES_CONFIG")
TOTAL_STEPS=$((6 + NUM_ZONES))
CURRENT_STEP=0
FAILED=0
STEP_TIMES=()
STEP_NAMES=()
STEP_RESULTS=()

unset LD_LIBRARY_PATH 2>/dev/null || true

# ── Pretty-print helpers ─────────────────────────────────────────────────────

term_width() { echo "${COLUMNS:-$(tput cols 2>/dev/null || echo 100)}"; }

fmt_time() {
  local s=$1
  if [ "$s" -ge 60 ]; then
    printf "%dm%02ds" $((s / 60)) $((s % 60))
  else
    printf "%ds" "$s"
  fi
}

# Header block
print_header() {
  local w=$(term_width)
  local line=$(printf '─%.0s' $(seq 1 $((w > 72 ? 72 : w))))
  echo ""
  echo -e "${CYAN}${line}${RST}"
  echo -e "${CYAN}${BOLD}  hvisor build-world${RST}"
  echo -e "${DIM}  $(date '+%Y-%m-%d %H:%M:%S')  •  $(hostname)  •  zones: ${NUM_ZONES}${RST}"
  echo -e "${CYAN}${line}${RST}"
  echo ""
}

# Running line: spinner + step counter + elapsed + description + live output
run_command() {
  local cmd="$1"
  local desc="$2"
  local log_file="$3"

  CURRENT_STEP=$((CURRENT_STEP + 1))
  local step_start=$(date +%s)

  # Spinner characters
  local spin_chars='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  local spin_idx=0

  touch "$log_file" 2>/dev/null

  local pipe=$(mktemp -u)
  mkfifo "$pipe"

  local last_line=""

  # Background reader
  (
    while IFS= read -r line; do
      echo "$line" >> "$log_file"
      [[ "$line" =~ ^[[:space:]]*$ ]] && continue
      local clean=$(echo "$line" | tr -d '\r' | tr -s '[:space:]' ' ' | sed 's/^ //')
      [ -n "$clean" ] && echo "$clean" > "${pipe}.lastline" 2>/dev/null
    done < "$pipe"
  ) &
  local reader_pid=$!

  # Spinner loop in background
  touch "${pipe}.lastline"
  (
    while kill -0 $$ 2>/dev/null && [ -e "$pipe" ]; do
      local now=$(date +%s)
      local elapsed=$((now - step_start))
      local c="${spin_chars:$((spin_idx % ${#spin_chars})):1}"
      spin_idx=$((spin_idx + 1))
      local tail_line=$(cat "${pipe}.lastline" 2>/dev/null || echo "")

      local w=$(term_width)
      local prefix="  ${c} [${CURRENT_STEP}/${TOTAL_STEPS}] $(fmt_time $elapsed) ${desc}"
      # Strip ANSI for length calculation
      local prefix_plain=$(echo -e "$prefix" | sed 's/\x1b\[[0-9;]*m//g')
      local avail=$((w - ${#prefix_plain} - 4))

      if [ -n "$tail_line" ] && [ "$avail" -gt 10 ]; then
        if [ "${#tail_line}" -gt "$avail" ]; then
          tail_line="${tail_line:0:$((avail-1))}…"
        fi
        printf "\r\033[K  ${MAGENTA}${c}${RST} ${DIM}[${CURRENT_STEP}/${TOTAL_STEPS}]${RST} ${BLUE}%s${RST} %b ${DIM}%s${RST}" \
          "$(fmt_time $elapsed)" "$desc" "$tail_line"
      else
        printf "\r\033[K  ${MAGENTA}${c}${RST} ${DIM}[${CURRENT_STEP}/${TOTAL_STEPS}]${RST} ${BLUE}%s${RST} %b" \
          "$(fmt_time $elapsed)" "$desc"
      fi
      sleep 0.08
    done
  ) &
  local spinner_pid=$!

  # Execute
  local exit_code=0
  if eval "$cmd" > "$pipe" 2>&1; then
    exit_code=0
  else
    exit_code=$?
  fi

  # Cleanup
  rm -f "$pipe" "${pipe}.lastline"
  wait $reader_pid 2>/dev/null
  kill $spinner_pid 2>/dev/null; wait $spinner_pid 2>/dev/null

  local step_end=$(date +%s)
  local step_elapsed=$((step_end - step_start))

  STEP_NAMES+=("$desc")
  STEP_TIMES+=("$step_elapsed")

  if [ "$exit_code" -eq 0 ]; then
    printf "\r\033[K  ${GREEN}${SYM_OK}${RST} ${DIM}[${CURRENT_STEP}/${TOTAL_STEPS}]${RST} ${BLUE}%s${RST} %b\n" \
      "$(fmt_time $step_elapsed)" "$desc"
    STEP_RESULTS+=("ok")
    return 0
  else
    printf "\r\033[K  ${RED}${SYM_FAIL}${RST} ${DIM}[${CURRENT_STEP}/${TOTAL_STEPS}]${RST} ${BLUE}%s${RST} %b\n" \
      "$(fmt_time $step_elapsed)" "$desc"
    # Show last 5 lines of output for diagnosis
    echo ""
    echo -e "  ${RED}${BOLD}error output:${RST}"
    tail -n 5 "$log_file" 2>/dev/null | while IFS= read -r l; do
      echo -e "  ${DIM}│${RST} $l"
    done
    echo ""
    STEP_RESULTS+=("fail")
    FAILED=1
    return 1
  fi
}

# Skip line (for incremental builds)
print_skip() {
  local desc="$1"
  CURRENT_STEP=$((CURRENT_STEP + 1))
  printf "  ${YELLOW}${SYM_SKIP}${RST} ${DIM}[${CURRENT_STEP}/${TOTAL_STEPS}]${RST} ${DIM}skip${RST}   %b ${DIM}(cached)${RST}\n" "$desc"
  STEP_NAMES+=("$desc")
  STEP_TIMES+=(0)
  STEP_RESULTS+=("skip")
}

# Summary footer
print_summary() {
  local build_end=$(date +%s)
  local total=$((build_end - BUILD_START))
  local w=$(term_width)
  local line=$(printf '─%.0s' $(seq 1 $((w > 72 ? 72 : w))))

  echo ""
  echo -e "${CYAN}${line}${RST}"
  if [ "$FAILED" -eq 0 ]; then
    echo -e "${GREEN}${BOLD}  build completed${RST} in $(fmt_time $total)"
  else
    echo -e "${RED}${BOLD}  build failed${RST} after $(fmt_time $total)"
  fi
  echo ""

  # Timing breakdown
  for i in "${!STEP_NAMES[@]}"; do
    local result="${STEP_RESULTS[$i]}"
    local t="${STEP_TIMES[$i]}"
    local name="${STEP_NAMES[$i]}"
    # strip ANSI from name for clean display
    local name_plain=$(echo -e "$name" | sed 's/\x1b\[[0-9;]*m//g')
    local icon="${GREEN}${SYM_OK}${RST}"
    [ "$result" = "fail" ] && icon="${RED}${SYM_FAIL}${RST}"
    [ "$result" = "skip" ] && icon="${YELLOW}${SYM_SKIP}${RST}"
    printf "  %b %-6s %s\n" "$icon" "$(fmt_time $t)" "$name_plain"
  done

  echo ""
  echo -e "  ${DIM}log${RST}    $CURRENT_LOG"
  echo -e "  ${DIM}report${RST} $BUILD_REPORT"
  echo -e "${CYAN}${line}${RST}"
  echo ""
}

# ═══════════════════════════════════════════════════════════════════════════════
# BUILD PIPELINE
# ═══════════════════════════════════════════════════════════════════════════════

print_header

# ── 1. hvisor-tool ────────────────────────────────────────────────────────────
run_command \
  "cd \"$HVISOR_TOOL_DIR\" && make ARCH=loongarch KDIR=\"$HVISOR_LA64_LINUX_DIR_FULL_PATH/linux-$CHOSEN_ROOT\" all" \
  "hvisor-tool ${DIM}(driver + cmd)${RST}" \
  "$CURRENT_LOG" || true

# ── 2. Copy artifacts ─────────────────────────────────────────────────────────
run_command \
  "cp \"$HVISOR_TOOL_DIR/driver/hvisor.ko\" \"$BUILDROOT_DIR/board/loongson/ls3a5000/rootfs_ramdisk_overlay/tool/hvisor.ko\" && \
   cp \"$HVISOR_TOOL_DIR/tools/hvisor\" \"$BUILDROOT_DIR/board/loongson/ls3a5000/rootfs_ramdisk_overlay/tool/hvisor\"" \
  "copy hvisor ${SYM_ARROW} buildroot overlay" \
  "$CURRENT_LOG" || true

# ── 3. Nonroot rootfs ─────────────────────────────────────────────────────────
run_command \
  "cd $HVISOR_LA64_LINUX_DIR && ./build nonroot_setup" \
  "nonroot rootfs" \
  "$CURRENT_LOG" || true

# ── 4. Nonroot defconfig ──────────────────────────────────────────────────────
# Always run defconfig — the build script's cache handles incremental logic
HVISOR_LA64_LINUX_FLAG="$HVISOR_LA64_LINUX_DIR_FULL_PATH/.flag"
run_command \
  "cd \"$HVISOR_LA64_LINUX_DIR\" && ./build def nonroot" \
  "nonroot defconfig" \
  "$CURRENT_LOG" || true

# ── 5. Zone kernels ───────────────────────────────────────────────────────────
mkdir -p "$BUILDROOT_DIR/board/loongson/ls3a5000/rootfs_ramdisk_overlay/tool/nonroot"

jq -r '.nonroot[] | "\(.name) \(.load_addr)"' "$ZONES_CONFIG" | while read -r zone_name entry_point; do
  [ -z "$zone_name" ] && continue

  run_command \
    "cd \"$HVISOR_LA64_LINUX_DIR\" && ./build zone nonroot \"$zone_name\" \"$entry_point\"" \
    "kernel ${WHITE}${zone_name}${RST} ${DIM}@ ${entry_point}${RST}" \
    "$CURRENT_LOG" || true

  run_command \
    "cp \"$HVISOR_LA64_LINUX_DIR/target/nonroot-$zone_name/vmlinux-$zone_name.bin\" \
       \"$BUILDROOT_DIR/board/loongson/ls3a5000/rootfs_ramdisk_overlay/tool/nonroot/vmlinux-$zone_name.bin\" && \
     cp \"$HVISOR_LA64_LINUX_DIR/target/nonroot-$zone_name/build_timestamp.txt\" \
       \"$BUILDROOT_DIR/board/loongson/ls3a5000/rootfs_ramdisk_overlay/tool/nonroot/${zone_name}_build_timestamp.txt\"" \
    "copy ${zone_name} ${SYM_ARROW} buildroot" \
    "$CURRENT_LOG" || true
done

# ── 6. Buildroot ──────────────────────────────────────────────────────────────
run_command \
  "cd \"$BUILDROOT_DIR\" && make -j$(nproc)" \
  "buildroot" \
  "$CURRENT_LOG" || true

# ── 7. Root kernel ────────────────────────────────────────────────────────────
# Always run defconfig + build — the build script's cache handles incremental logic
run_command \
  "cd \"$HVISOR_LA64_LINUX_DIR\" && ./build def root && ./build kernel root" \
  "root kernel" \
  "$CURRENT_LOG" || true

# ═══════════════════════════════════════════════════════════════════════════════
# BUILD REPORT
# ═══════════════════════════════════════════════════════════════════════════════
BUILD_REPORT="$SCRIPT_DIR/BUILD_REPORT.txt"

repo_info() {
  local dir="$1"
  [ -d "$dir/.git" ] || { echo "  (not a git repo)"; return; }
  local branch=$(git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "DETACHED")
  local hash=$(git -C "$dir" rev-parse --short HEAD 2>/dev/null)
  local full=$(git -C "$dir" rev-parse HEAD 2>/dev/null)
  local date=$(git -C "$dir" log -1 --format="%ci" 2>/dev/null)
  local author=$(git -C "$dir" log -1 --format="%an <%ae>" 2>/dev/null)
  local msg=$(git -C "$dir" log -1 --format="%s" 2>/dev/null)
  local remote=$(git -C "$dir" remote get-url origin 2>/dev/null || echo "none")
  local dirty=""
  git -C "$dir" diff --quiet 2>/dev/null && git -C "$dir" diff --cached --quiet 2>/dev/null || dirty=" [DIRTY]"
  echo "  Branch:  $branch"
  echo "  Commit:  $hash ($full)"
  echo "  Date:    $date"
  echo "  Author:  $author"
  echo "  Message: $msg"
  echo "  Remote:  $remote"
  echo "  Status:  ${dirty:-clean}"
}

{
  echo "═══════════════════════════════════════════════════════════════════"
  echo "  HVISOR BUILD REPORT"
  echo "═══════════════════════════════════════════════════════════════════"
  echo ""
  echo "Time:    $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "Host:    $(hostname) ($(uname -srm))"
  echo "User:    $(whoami)"
  echo "Log:     $CURRENT_LOG"
  echo ""
  echo "─── Zones ──────────────────────────────────────────────────────"
  jq -r '.nonroot[] | "  \(.name) @ \(.load_addr)"' "$ZONES_CONFIG"
  echo "  root kernel:    $CHOSEN_ROOT"
  echo "  nonroot kernel: $CHOSEN_NONROOT"
  echo ""
  echo "─── Repositories ───────────────────────────────────────────────"
  for label_dir in \
    "hvisor_uefi_packer:$SCRIPT_DIR" \
    "hvisor:$HVISOR_SRC_DIR" \
    "hvisor-la64-linux:$HVISOR_LA64_LINUX_DIR" \
    "buildroot:$BUILDROOT_DIR" \
    "hvisor-tool:$HVISOR_TOOL_DIR"; do
    label="${label_dir%%:*}"
    dir="${label_dir#*:}"
    echo ""
    echo "[$label]"
    repo_info "$dir"
  done
  echo ""
  echo "─── Toolchain ──────────────────────────────────────────────────"
  cc=$(grep "^CONFIG_CROSS_COMPILE=" "$SCRIPT_DIR/.config" 2>/dev/null | cut -d'"' -f2)
  echo "  Cross:  ${cc:-n/a}"
  echo "  GCC:    $("${cc}gcc" --version 2>/dev/null | head -1 || echo "not found")"
  echo ""
  echo "═══════════════════════════════════════════════════════════════════"
} > "$BUILD_REPORT"

print_summary
