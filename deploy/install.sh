#!/usr/bin/env bash
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# oxlify installer / manager  (Crystal game server daemon for pyloxdactyl)
#
# Interactive menu:
#   sudo bash <(curl -fsSL https://raw.githubusercontent.com/PyloxLabs/oxlify/main/scripts/install.sh)
#
# Direct actions:
#   sudo bash scripts/install.sh --install
#   sudo bash scripts/install.sh --update
#   sudo bash scripts/install.sh --uninstall
#
# The panel (pyloxdactyl) is installed separately from its own repository.
#
# Animations are enabled automatically on UTF-8 terminals. Disable them with
# PYLOX_NO_ANIM=1 (or NO_COLOR=1).
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

set -Eeuo pipefail

INSTALLER_URL="https://raw.githubusercontent.com/PyloxLabs/oxlify/main/scripts/install.sh"

PRIMARY=$'\033[38;5;208m'
ACCENT=$'\033[38;5;209m'
GREEN=$'\033[38;5;78m'
RED=$'\033[38;5;196m'
YELLOW=$'\033[38;5;214m'
ROSE=$'\033[38;5;211m'
WHITE=$'\033[38;5;231m'
GREY=$'\033[38;5;245m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
NC=$'\033[0m'

# Coral -> red gradient (256-colour palette indexes)
GRADIENT=(88 124 160 196 197 203 209 203 197 196 160)

log() {
  if [[ "${1:-}" == "-e" ]]; then
    shift
    printf '%b\n' "$*"
  else
    printf '%s\n' "$*"
  fi
}
info() { printf '%b[*]%b %s\n' "$PRIMARY" "$NC" "$*"; }
ok()   { printf '%b[✓]%b %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%b[!]%b %s\n' "$YELLOW" "$NC" "$*" >&2; }
die()  { printf '%b[ERROR]%b %s\n' "$RED" "$NC" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
oxlify installer / manager

Usage: sudo bash <(curl -fsSL https://raw.githubusercontent.com/PyloxLabs/oxlify/main/scripts/install.sh) [options]
       sudo bash scripts/install.sh [options]

With no options, an interactive menu is shown (when stdin is a terminal).

Actions:
  --install             Fresh install (default for non-interactive use)
  --update              Update from GitHub if the shard.yml version increased
  --uninstall           Remove oxlify
  -h, --help            Show this help

Source options:
  --repo OWNER/REPO     GitHub repository (default: PyloxLabs/oxlify)
  --ref REF             Branch, tag, or commit (default: main; alias: --branch)
  --source-dir DIR      Use a local source tree instead of downloading

Install options:
  --port PORT           Daemon HTTP/WebSocket port (default: 8080)
  --sftp-port PORT      SFTP port (default: 2022)
  --token TOKEN         Node daemon token (default: randomly generated)
  --docker-socket PATH  Docker Engine socket (default: /var/run/docker.sock)
  --docker-network NAME Docker network for game servers (default: pylox-servers)
  --install-dir DIR     Source/build directory (default: /opt/oxlify)
  --config-dir DIR      Configuration directory (default: /etc/oxlify)
  --data-dir DIR        Game server data directory (default: /var/lib/oxlify)
  --log-dir DIR         Log directory (default: /var/log/oxlify)
  --service NAME        systemd service name (default: oxlify)
  --no-docker           Skip Docker installation/network setup
  --no-sftp             Do not build/enable the libssh SFTP helper
  --force               Allow installing into a non-empty source directory;
                        with --update, re-apply even if the version did not increase
  -y, --yes             Do not ask confirmation prompts

Environment equivalents: REPO_SLUG/REPO, REF, SOURCE_DIR, DAEMON_PORT,
SFTP_PORT, DAEMON_TOKEN, DOCKER_SOCKET, DOCKER_NETWORK, INSTALL_DIR,
CONFIG_DIR, DATA_DIR, LOG_DIR and SERVICE_NAME are also accepted. Set
PYLOX_NO_ANIM=1 to disable animations.
EOF
}

REPO_SLUG="${REPO_SLUG:-${REPO:-PyloxLabs/oxlify}}"
REF="${REF:-main}"
SOURCE_DIR="${SOURCE_DIR:-}"

INSTALL_DIR="${INSTALL_DIR:-/opt/oxlify}"
CONFIG_DIR="${CONFIG_DIR:-/etc/oxlify}"
DATA_DIR="${DATA_DIR:-/var/lib/oxlify}"
LOG_DIR="${LOG_DIR:-/var/log/oxlify}"
SERVICE_NAME="${SERVICE_NAME:-oxlify}"
DAEMON_PORT="${DAEMON_PORT:-8080}"
SFTP_PORT="${SFTP_PORT:-2022}"
DAEMON_TOKEN="${DAEMON_TOKEN:-}"
DOCKER_SOCKET="${DOCKER_SOCKET:-/var/run/docker.sock}"
DOCKER_NETWORK="${DOCKER_NETWORK:-pylox-servers}"
BINDIR="${BINDIR:-/usr/local/bin}"
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/oxlify}"
CONFIG_FILE="$CONFIG_DIR/config.json"
METADATA_FILE="$CONFIG_DIR/.oxlify-install"
CLI_PATH="$BINDIR/oxlifyctl"
SFTP_ENABLED="true"

FORCE=0
NO_DOCKER=0
NO_SFTP=0
ACTION=""
HAD_ARGS=$(( $# > 0 ? 1 : 0 ))
ASSUME_YES=0
PKG_UPDATED=0
TMP_DIR=""
SRC_DIR=""
SOURCE_LABEL=""
LAST_BACKUP_DIR=""
UI_ANIM=0

cleanup() {
  if [[ -t 1 ]]; then
    printf '\033[?25h'
  fi
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxlify-install.XXXXXX")" || die "Could not create a temporary directory."
trap cleanup EXIT
trap 'exit 130' INT TERM

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install)          ACTION="install" ;;
    --update)           ACTION="update" ;;
    --uninstall)        ACTION="uninstall" ;;
    --repo)             REPO_SLUG="${2:-}"; shift ;;
    --repo=*)           REPO_SLUG="${1#*=}" ;;
    --ref)              REF="${2:-}"; shift ;;
    --ref=*)            REF="${1#*=}" ;;
    --branch)           REF="${2:-}"; shift ;;
    --branch=*)         REF="${1#*=}" ;;
    --source-dir)       SOURCE_DIR="${2:-}"; shift ;;
    --source-dir=*)     SOURCE_DIR="${1#*=}" ;;
    --port)             DAEMON_PORT="${2:-}"; shift ;;
    --port=*)           DAEMON_PORT="${1#*=}" ;;
    --sftp-port)        SFTP_PORT="${2:-}"; shift ;;
    --sftp-port=*)      SFTP_PORT="${1#*=}" ;;
    --token)            DAEMON_TOKEN="${2:-}"; shift ;;
    --token=*)          DAEMON_TOKEN="${1#*=}" ;;
    --docker-socket)    DOCKER_SOCKET="${2:-}"; shift ;;
    --docker-socket=*)  DOCKER_SOCKET="${1#*=}" ;;
    --docker-network)   DOCKER_NETWORK="${2:-}"; shift ;;
    --docker-network=*) DOCKER_NETWORK="${1#*=}" ;;
    --install-dir)      INSTALL_DIR="${2:-}"; shift ;;
    --install-dir=*)    INSTALL_DIR="${1#*=}" ;;
    --config-dir)       CONFIG_DIR="${2:-}"; shift ;;
    --config-dir=*)     CONFIG_DIR="${1#*=}" ;;
    --data-dir)         DATA_DIR="${2:-}"; shift ;;
    --data-dir=*)       DATA_DIR="${1#*=}" ;;
    --log-dir)          LOG_DIR="${2:-}"; shift ;;
    --log-dir=*)        LOG_DIR="${1#*=}" ;;
    --service)          SERVICE_NAME="${2:-}"; shift ;;
    --service=*)        SERVICE_NAME="${1#*=}" ;;
    --no-docker)        NO_DOCKER=1 ;;
    --no-sftp)          NO_SFTP=1 ;;
    --force)            FORCE=1 ;;
    -y|--yes)           ASSUME_YES=1 ;;
    -h|--help)          usage; exit 0 ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
  shift
done

CONFIG_FILE="$CONFIG_DIR/config.json"
METADATA_FILE="$CONFIG_DIR/.oxlify-install"
CLI_PATH="$BINDIR/oxlifyctl"

# Directories we create, overwrite or delete must never be a system path.
assert_safe_dir() {
  local label="$1" dir="$2" trimmed
  [[ "$dir" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "$label must be an absolute path (letters, numbers, . _ - /): $dir"
  [[ "$dir" != *..* ]] || die "$label must not contain '..': $dir"
  trimmed="${dir%/}"
  case "$trimmed" in
    ""|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/usr/local|/usr/bin|/usr/lib|/var|/var/lib|/var/log|/var/backups|/var/www)
      die "$label points at a system directory ($dir); choose a dedicated directory." ;;
  esac
}

valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

validate_settings() {
  [[ "$REPO_SLUG" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "--repo must be OWNER/REPO."
  [[ "$REF" =~ ^[A-Za-z0-9_./-]+$ ]] || die "--ref contains unsupported characters."
  valid_port "$DAEMON_PORT" || die "--port must be a number between 1 and 65535."
  valid_port "$SFTP_PORT" || die "--sftp-port must be a number between 1 and 65535."
  [[ "$DAEMON_PORT" != "$SFTP_PORT" ]] || die "--port and --sftp-port must be different."
  [[ -z "$DAEMON_TOKEN" || "$DAEMON_TOKEN" =~ ^[A-Za-z0-9._-]{16,}$ ]] || die "--token must be 16+ characters of letters, numbers, . _ -"
  [[ "$DOCKER_SOCKET" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "--docker-socket must be an absolute socket path."
  [[ "$DOCKER_NETWORK" =~ ^[A-Za-z0-9_.-]+$ ]] || die "--docker-network contains unsupported characters."
  [[ "$SERVICE_NAME" =~ ^[A-Za-z0-9_.-]+$ ]] || die "--service contains unsupported characters."
  assert_safe_dir "--install-dir" "$INSTALL_DIR"
  assert_safe_dir "--config-dir" "$CONFIG_DIR"
  assert_safe_dir "--data-dir" "$DATA_DIR"
  assert_safe_dir "--log-dir" "$LOG_DIR"
}

[[ "$(uname -s)" == "Linux" ]] || die "This installer supports Linux only."
[[ $EUID -eq 0 ]] || die "Run as root: sudo bash <(curl -fsSL ${INSTALLER_URL})"
command -v systemctl >/dev/null 2>&1 || warn "systemd was not found; oxlify requires systemd (the unit will still be written)."

validate_settings

if [[ "$HAD_ARGS" -eq 1 && -n "$ACTION" ]]; then
  ASSUME_YES=1
fi
if [[ "$HAD_ARGS" -eq 0 && ! -t 0 ]]; then
  ACTION="install"
  ASSUME_YES=1
fi

PKG_MANAGER=""
if command -v apt-get >/dev/null 2>&1; then
  PKG_MANAGER="apt"
elif command -v dnf >/dev/null 2>&1; then
  PKG_MANAGER="dnf"
elif command -v yum >/dev/null 2>&1; then
  PKG_MANAGER="yum"
elif command -v zypper >/dev/null 2>&1; then
  PKG_MANAGER="zypper"
elif command -v pacman >/dev/null 2>&1; then
  PKG_MANAGER="pacman"
elif command -v apk >/dev/null 2>&1; then
  PKG_MANAGER="apk"
else
  die "No supported package manager found (apt/dnf/yum/zypper/pacman/apk)."
fi

pkg_update_once() {
  if [[ $PKG_UPDATED -eq 1 ]]; then
    return
  fi
  case "$PKG_MANAGER" in
    apt) apt-get update -qq ;;
    dnf|yum) "$PKG_MANAGER" -y makecache >/dev/null ;;
    zypper) zypper --non-interactive refresh >/dev/null ;;
    pacman) pacman -Sy --noconfirm >/dev/null ;;
    apk) apk update >/dev/null ;;
  esac
  PKG_UPDATED=1
}

pkg_install() {
  case "$PKG_MANAGER" in
    apt) DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@" ;;
    dnf|yum) "$PKG_MANAGER" -y install "$@" ;;
    zypper) zypper --non-interactive install "$@" ;;
    pacman) pacman -S --needed --noconfirm "$@" ;;
    apk) apk add --no-cache "$@" ;;
  esac
}

have_systemd() {
  command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

start_service() {
  local name="$1"
  if have_systemd; then
    systemctl enable "$name" >/dev/null 2>&1 || true
    systemctl start "$name"
  elif command -v service >/dev/null 2>&1; then
    service "$name" start
  elif command -v rc-service >/dev/null 2>&1; then
    rc-service "$name" start
  else
    warn "Could not start $name automatically; no supported init system found."
  fi
}

# ── UI: terminal detection ───────────────────────────────────────────────────
# Animations need a real terminal and a UTF-8 locale (the banner is sliced
# character by character). Otherwise everything falls back to static output.
setup_ui() {
  UI_ANIM=0
  if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" \
        && "${PYLOX_NO_ANIM:-0}" != "1" && "${OXLIFY_NO_ANIM:-0}" != "1" ]]; then
    local cm
    cm="$(locale charmap 2>/dev/null || true)"
    if [[ "${cm^^}" != "UTF-8" ]] && locale -a 2>/dev/null | grep -qiE '^c\.utf-?8$'; then
      export LC_ALL=C.UTF-8
      cm="$(locale charmap 2>/dev/null || true)"
    fi
    if [[ "${cm^^}" == "UTF-8" ]]; then
      UI_ANIM=1
    fi
  fi
  return 0
}
setup_ui

term_cols() {
  local sz cols=""
  sz="$(stty size 2>/dev/null || true)"
  cols="${sz##* }"
  if ! [[ "$cols" =~ ^[0-9]+$ ]] || (( cols < 20 )); then
    cols="$(tput cols 2>/dev/null || true)"
  fi
  if ! [[ "$cols" =~ ^[0-9]+$ ]] || (( cols < 20 )); then
    cols="${COLUMNS:-80}"
  fi
  printf '%s' "$cols"
}

hide_cursor() {
  if [[ $UI_ANIM -eq 1 ]]; then printf '\033[?25l'; fi
  return 0
}

show_cursor() {
  if [[ $UI_ANIM -eq 1 ]]; then printf '\033[?25h'; fi
  return 0
}

clear_screen() {
  if [[ -t 1 ]]; then printf '\033[2J\033[H'; fi
  return 0
}

type_line() {
  local color="$1" text="$2" i
  for (( i = 0; i < ${#text}; i++ )); do
    printf '%b%s%b' "$color" "${text:$i:1}" "$NC"
    sleep 0.006
  done
  printf '\n'
}

gradient_rule() {
  local w="${1:-72}" i n=${#GRADIENT[@]} out=""
  for (( i = 0; i < w; i++ )); do
    out+=$'\033[38;5;'"${GRADIENT[$(( i * n / w ))]}"$'m━'
  done
  printf '%s%s\n' "$out" "$NC"
}

# ── UI: banner (gradient + shimmer) ──────────────────────────────────────────
BIG_W=45
COMPACT_W=17
BIG_BANNER=(
  ' ██████╗ ██╗  ██╗██╗     ██╗███████╗██╗   ██╗'
  '██╔═══██╗╚██╗██╔╝██║     ██║██╔════╝╚██╗ ██╔╝'
  '██║   ██║ ╚███╔╝ ██║     ██║███████╗ ╚████╔╝ '
  '██║   ██║ ██╔██╗ ██║     ██║██╔════╝  ╚██╔╝  '
  '╚██████╔╝██╔╝ ██╗███████╗██║██║        ██║   '
  ' ╚═════╝ ╚═╝  ╚═╝╚══════╝╚═╝╚═╝        ╚═╝   '
)
COMPACT_BANNER='◆  O X L I F Y  ◆'

BANNER_ROWS=()
BASE_COLOR=()
BANNER_W=0
BANNER_TOP=2
BANNER_COL=4
BANNER_SEEN=0
TAG_ROW=0
INFO_ROW=0
END_ROW=0
MENU_TOP=0

# Picks the big or compact banner for the current terminal width and
# precomputes the per-column gradient colours and the screen layout rows.
init_banner() {
  local cols w n c rule
  cols="$(term_cols)"
  if (( cols >= BIG_W + BANNER_COL + 2 )); then
    BANNER_ROWS=("${BIG_BANNER[@]}")
    w=$BIG_W
  else
    BANNER_ROWS=("$COMPACT_BANNER")
    w=$COMPACT_W
  fi
  BANNER_W=$w
  rule="$(printf '%*s' "$w" '')"
  BANNER_ROWS+=("${rule// /━}")

  n=${#GRADIENT[@]}
  BASE_COLOR=()
  for (( c = 0; c < w; c++ )); do
    BASE_COLOR[c]="${GRADIENT[$(( c * n / w ))]}"
  done

  TAG_ROW=$(( BANNER_TOP + ${#BANNER_ROWS[@]} + 1 ))
  INFO_ROW=$(( TAG_ROW + 1 ))
  END_ROW=$(( INFO_ROW + 2 ))
  MENU_TOP=$END_ROW
}

# draw_banner_frame SHINE [REVEAL]
#   SHINE  column of the diagonal highlight (use -100 for "no highlight")
#   REVEAL only columns <= REVEAL are drawn (used by the intro wipe)
draw_banner_frame() {
  local shine="$1" reveal="${2:-9999}"
  local nrows=${#BANNER_ROWS[@]}
  local r c d attr color key last out line ch frame=""

  for (( r = 0; r < nrows; r++ )); do
    line="${BANNER_ROWS[$r]}"
    out=""
    last=""
    for (( c = 0; c < BANNER_W; c++ )); do
      ch="${line:c:1}"
      if [[ -z "$ch" || "$ch" == " " || $c -gt $reveal ]]; then
        out+=" "
        continue
      fi

      d=$(( c - shine + r * 2 ))
      d=${d#-}
      attr=""
      if (( d <= 1 )); then
        color=231
        attr=";1"
      elif (( d <= 3 )); then
        color=224
      elif (( d <= 5 )); then
        color=217
      else
        color="${BASE_COLOR[c]}"
        case "$ch" in
          ╗|╔|╝|╚|║|═) attr=";2" ;;
        esac
      fi

      key="${attr}:${color}"
      if [[ "$key" != "$last" ]]; then
        out+=$'\033[0'"${attr};38;5;${color}m"
        last="$key"
      fi
      out+="$ch"
    done
    frame+=$'\033['"$(( BANNER_TOP + r ));${BANNER_COL}H${out}"$'\033[0m'
  done
  printf '%s' "$frame"
}

print_tagline() {
  local typed="${1:-0}"
  local text="▸ Crystal game server daemon for pyloxdactyl"
  local len=${#text} n=${#GRADIENT[@]} i

  printf '\033[%d;%dH' "$TAG_ROW" "$BANNER_COL"
  for (( i = 0; i < len; i++ )); do
    printf '\033[38;5;%dm%s' "${GRADIENT[$(( i * n / len ))]}" "${text:i:1}"
    if [[ $typed -eq 1 ]]; then sleep 0.012; fi
  done
  printf '%b' "$NC"
  printf '\033[%d;%dH%b%s%b' "$INFO_ROW" "$BANNER_COL" "${DIM}${GREY}" \
    "github.com/${REPO_SLUG}  ·  Crystal  ·  Docker  ·  systemd  ·  SFTP" "$NC"
}

banner() {
  local first=0 c row
  if [[ $BANNER_SEEN -eq 0 ]]; then first=1; fi
  BANNER_SEEN=1

  clear_screen
  init_banner

  if [[ $UI_ANIM -eq 1 ]]; then
    hide_cursor
    if [[ $first -eq 1 ]]; then
      # Intro: a bright edge wipes the logo in from the left
      for (( c = -2; c <= BANNER_W + 4; c += 3 )); do
        draw_banner_frame "$c" "$c"
        sleep 0.012
      done
      draw_banner_frame -100
      print_tagline 1
    else
      draw_banner_frame -100
      print_tagline 0
    fi
    printf '\033[%d;1H' "$END_ROW"
    show_cursor
  else
    printf '\n'
    for row in "${BANNER_ROWS[@]}"; do
      printf '   %b%s%b\n' "$PRIMARY" "$row" "$NC"
    done
    printf '\n'
    type_line "$ACCENT" "   Crystal game server daemon for pyloxdactyl"
    printf '\n'
  fi
}

# ── UI: steps, spinner, prompts ──────────────────────────────────────────────
step() {
  local text="$1" n m title bar="" i filled gn=${#GRADIENT[@]} width=20
  if [[ "$text" =~ ^([0-9]+)/([0-9]+)[[:space:]]+(.*)$ ]]; then
    n="${BASH_REMATCH[1]}"
    m="${BASH_REMATCH[2]}"
    title="${BASH_REMATCH[3]}"
    filled=$(( n * width / m ))
    for (( i = 0; i < width; i++ )); do
      if (( i < filled )); then
        bar+=$'\033[38;5;'"${GRADIENT[$(( i * gn / width ))]}"$'m█'
      else
        bar+="${DIM}${GREY}░"
      fi
    done
    bar+="$NC"
    printf '\n%b━━%b %b%s%b\n   %s %b%s/%s%b\n' \
      "$PRIMARY" "$NC" "$BOLD" "$title" "$NC" "$bar" "${DIM}${GREY}" "$n" "$m" "$NC"
  else
    printf '\n%b━━ %s%b\n' "$PRIMARY" "$text" "$NC"
  fi
}

run_with_spinner() {
  local label="$1"
  shift
  local log="$TMP_DIR/spinner.log"
  local pid status i=0 start=$SECONDS color n=${#GRADIENT[@]}
  local -a frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  : > "$log"

  hide_cursor
  "$@" > "$log" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    color="${GRADIENT[$(( i % n ))]}"
    printf '\r  \033[38;5;%dm%s%b %b%-56s%b %b%3ds%b' \
      "$color" "${frames[$(( i % ${#frames[@]} ))]}" "$NC" \
      "$ACCENT" "$label" "$NC" "${DIM}${GREY}" "$(( SECONDS - start ))" "$NC"
    i=$(( i + 1 ))
    sleep 0.08
  done

  if wait "$pid"; then status=0; else status=$?; fi
  printf '\r\033[2K'
  show_cursor

  if [[ $status -eq 0 ]]; then
    printf '  %b✓%b %s %b(%ds)%b\n' "$GREEN" "$NC" "$label" "${DIM}${GREY}" "$(( SECONDS - start ))" "$NC"
  else
    printf '  %b✗%b %s\n' "$RED" "$NC" "$label"
    cat "$log" >&2
    return "$status"
  fi
}

press_enter() {
  if [[ -t 0 ]]; then
    printf '\n%bPress Enter to return to the menu...%b' "$ACCENT" "$NC"
    read -r _ || true
  fi
}

ask_yes_no() {
  local prompt="$1"
  local default="${2:-n}"
  local answer=""

  if [[ $ASSUME_YES -eq 1 || ! -t 0 ]]; then
    [[ "$default" == "y" ]]
    return
  fi

  if [[ "$default" == "y" ]]; then
    read -r -p "$prompt [Y/n]: " answer
    [[ -z "$answer" || "$answer" =~ ^[Yy] ]]
  else
    read -r -p "$prompt [y/N]: " answer
    [[ "$answer" =~ ^[Yy] ]]
  fi
}

# ── Generic helpers ─────────────────────────────────────────────────────────
ensure_base_packages() {
  pkg_update_once
  case "$PKG_MANAGER" in
    apt)   pkg_install curl ca-certificates openssl tar gnupg python3 apt-transport-https ;;
    dnf|yum) pkg_install curl ca-certificates openssl tar gnupg2 python3 ;;
    zypper) pkg_install curl ca-certificates openssl tar gzip python3 ;;
    pacman) pkg_install curl ca-certificates openssl tar python ;;
    apk)   pkg_install curl ca-certificates openssl tar python3 ;;
  esac
}

crystal_version() {
  crystal --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 || true
}

ensure_crystal() {
  local v
  if command -v crystal >/dev/null 2>&1; then
    v="$(crystal_version)"
    if [[ -n "$v" ]] && version_ge "$v" "1.9.0"; then
      ok "Crystal found: $(crystal --version | head -n1)"
      return
    fi
    warn "Crystal $(crystal --version | head -n1) is too old; need >= 1.9"
  else
    warn "Crystal compiler not found; installing Crystal >= 1.9"
  fi

  case "$PKG_MANAGER" in
    apt|dnf|yum|zypper)
      curl -fsSL https://crystal-lang.org/install.sh | bash
      ;;
    pacman|apk)
      pkg_install crystal
      ;;
  esac

  command -v crystal >/dev/null 2>&1 || die "Crystal installation failed. See https://crystal-lang.org/install/"
  v="$(crystal_version)"
  [[ -n "$v" ]] && version_ge "$v" "1.9.0" \
    || die "Crystal >= 1.9 is required (found ${v:-unknown}). See https://crystal-lang.org/install/"
  ok "Crystal installed: $(crystal --version | head -n1)"
}

ensure_libssh() {
  [[ $NO_SFTP -eq 0 ]] || { warn "SFTP helper build skipped (--no-sftp)."; return; }
  case "$PKG_MANAGER" in
    apt)   pkg_install build-essential libssh-dev ;;
    dnf|yum) pkg_install gcc make libssh-devel ;;
    zypper) pkg_install gcc make libssh-devel ;;
    pacman) pkg_install base-devel libssh ;;
    apk)   pkg_install build-base libssh-dev ;;
  esac
  ok "libssh headers and C build tools ready"
}

docker_cmd() {
  if [[ "$DOCKER_SOCKET" == "/var/run/docker.sock" ]]; then
    printf 'docker'
  else
    printf 'docker -H unix://%s' "$DOCKER_SOCKET"
  fi
}

ensure_docker() {
  local -a dc
  read -r -a dc <<< "$(docker_cmd)"

  if [[ $NO_DOCKER -eq 1 ]]; then
    warn "Docker setup skipped (--no-docker). oxlify cannot run game servers without Docker."
    return
  fi

  if ! command -v docker >/dev/null 2>&1; then
    warn "Docker not found; installing Docker Engine"
    if [[ "$PKG_MANAGER" == "apk" ]]; then
      pkg_install docker
      rc-update add docker default >/dev/null 2>&1 || true
    else
      curl -fsSL https://get.docker.com | sh
    fi
    start_service docker
    ok "Docker installed: $(docker --version)"
  else
    ok "Docker found: $(docker --version)"
  fi

  # The daemon talks to Docker through the socket, so make sure Docker is up.
  if ! "${dc[@]}" info >/dev/null 2>&1; then
    start_service docker 2>/dev/null || true
    sleep 2
  fi

  if "${dc[@]}" info >/dev/null 2>&1; then
    if ! "${dc[@]}" network inspect "$DOCKER_NETWORK" >/dev/null 2>&1; then
      "${dc[@]}" network create "$DOCKER_NETWORK" >/dev/null
      ok "Created Docker network: $DOCKER_NETWORK"
    else
      ok "Docker network $DOCKER_NETWORK already exists"
    fi
  else
    warn "Docker daemon is not reachable at ${DOCKER_SOCKET}; create the ${DOCKER_NETWORK} network later."
  fi
}

prepare_source() {
  if [[ -n "$SOURCE_DIR" ]]; then
    SOURCE_DIR="$(cd "$SOURCE_DIR" 2>/dev/null && pwd)" || die "--source-dir is not a valid directory."
    [[ -f "$SOURCE_DIR/shard.yml" && -f "$SOURCE_DIR/src/oxlify.cr" ]] \
      || die "--source-dir does not look like an oxlify source tree."
    SRC_DIR="$SOURCE_DIR"
    SOURCE_LABEL="local: $SRC_DIR"
    ok "Using local source: $SRC_DIR"
    return
  fi

  SRC_DIR="$TMP_DIR/source"
  mkdir -p "$SRC_DIR"
  local archive="$TMP_DIR/source.tar.gz"
  local url
  SOURCE_LABEL="GitHub: ${REPO_SLUG}@${REF}"

  local urls=(
    "https://codeload.github.com/${REPO_SLUG}/tar.gz/refs/heads/${REF}"
    "https://codeload.github.com/${REPO_SLUG}/tar.gz/refs/tags/${REF}"
    "https://api.github.com/repos/${REPO_SLUG}/tarball/${REF}"
  )
  run_with_spinner "Downloading ${REPO_SLUG} (${REF})" \
    bash -c 'out="$1"; shift; for u in "$@"; do if curl -fsSL "$u" -o "$out"; then exit 0; fi; done; exit 1' \
    _ "$archive" "${urls[@]}" \
    || die "Failed to download ${REPO_SLUG} (${REF})."

  run_with_spinner "Extracting oxlify source" \
    tar -xzf "$archive" -C "$SRC_DIR" --strip-components=1 \
    || die "Failed to extract the source archive."

  [[ -f "$SRC_DIR/shard.yml" && -f "$SRC_DIR/src/oxlify.cr" ]] \
    || die "Downloaded source does not look like oxlify."
}

read_version() {
  sed -n -E 's/^[[:space:]]*version:[[:space:]]*"?([^"#]+)"?.*/\1/p' "$1" \
    | head -n1 | tr -d '[:space:]' | sed 's/^v//'
}

semver_gt() {
  local a="${1#v}" b="${2#v}"
  a="${a%%-*}"
  b="${b%%-*}"
  local IFS=.
  local -a av=($a) bv=($b)
  local i x y

  for i in 0 1 2; do
    x="${av[$i]:-0}"
    y="${bv[$i]:-0}"
    x="${x//[!0-9]/}"
    y="${y//[!0-9]/}"
    x="${x:-0}"
    y="${y:-0}"
    if (( 10#$x > 10#$y )); then return 0; fi
    if (( 10#$x < 10#$y )); then return 1; fi
  done
  return 1
}

version_ge() {
  [[ "$1" == "$2" ]] && return 0
  semver_gt "$1" "$2"
}

generate_token() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
  else
    od -An -tx1 -N32 /dev/urandom | tr -d ' \n'
  fi
}

generate_uuid() {
  local h
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid
    return
  fi
  h="$(generate_token)"
  printf '%s-%s-%s-%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:12:4}" "${h:16:4}" "${h:20:12}"
}

# Value lookup for a dotted key in config.json (python3 with a grep fallback).
config_value() {
  local key="$1" v=""
  if command -v python3 >/dev/null 2>&1 && [[ -f "$CONFIG_FILE" ]]; then
    v="$(python3 - "$CONFIG_FILE" "$key" <<'PY' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1]) as f:
        value = json.load(f)
    for part in sys.argv[2].split('.'):
        value = value[part]
    if isinstance(value, bool):
        print('true' if value else 'false')
    else:
        print(value)
except Exception:
    pass
PY
)"
  fi
  if [[ -z "$v" && -f "$CONFIG_FILE" ]]; then
    case "$key" in
      token)
        v="$(grep -oE '"token"[[:space:]]*:[[:space:]]*"[^"]*"' "$CONFIG_FILE" \
            | head -n1 | sed -E 's/.*:[[:space:]]*"([^"]*)".*/\1/' || true)" ;;
      port)
        v="$(grep -oE '"port"[[:space:]]*:[[:space:]]*[0-9]+' "$CONFIG_FILE" \
            | head -n1 | grep -oE '[0-9]+$' || true)" ;;
      sftp.port)
        v="$(grep -oE '"sftp"[[:space:]]*:[[:space:]]*\{[^}]*\}' "$CONFIG_FILE" \
            | grep -oE '"port"[[:space:]]*:[[:space:]]*[0-9]+' \
            | head -n1 | grep -oE '[0-9]+$' || true)"
        if [[ -z "$v" ]]; then
          v="$(sed -n '/"sftp"/,/}/p' "$CONFIG_FILE" \
              | grep -oE '"port"[[:space:]]*:[[:space:]]*[0-9]+' \
              | head -n1 | grep -oE '[0-9]+$' || true)"
        fi
        ;;
    esac
  fi
  printf '%s' "$v"
}

write_config() {
  if [[ -f "$CONFIG_FILE" ]]; then
    warn "Existing $CONFIG_FILE kept (daemon token and settings unchanged)"
    chmod 640 "$CONFIG_FILE"
    return
  fi

  [[ -n "$DAEMON_TOKEN" ]] || DAEMON_TOKEN="$(generate_token)"
  local node_uuid
  node_uuid="$(generate_uuid)"

  mkdir -p "$CONFIG_DIR"
  umask 027
  cat > "$CONFIG_FILE" <<EOF
{
  "uuid": "${node_uuid}",
  "token": "${DAEMON_TOKEN}",
  "host": "0.0.0.0",
  "port": ${DAEMON_PORT},
  "data_dir": "${DATA_DIR}",
  "log_dir": "${LOG_DIR}",
  "log_level": "info",
  "ssl": {
    "enabled": false,
    "cert": "${CONFIG_DIR}/cert.pem",
    "key": "${CONFIG_DIR}/key.pem"
  },
  "docker": {
    "socket": "${DOCKER_SOCKET}",
    "network": "${DOCKER_NETWORK}",
    "network_mode": "${DOCKER_NETWORK}"
  },
  "sftp": {
    "enabled": ${SFTP_ENABLED},
    "host": "0.0.0.0",
    "port": ${SFTP_PORT},
    "helper": "oxlify-sftp"
  },
  "limits": {
    "disk_check_interval": 30,
    "stats_sample_interval": 2,
    "disk_usage_ttl": 30,
    "stop_timeout": 30,
    "startup_timeout": 300,
    "console_buffer": 4096,
    "console_throttle_ms": 50
  }
}
EOF
  umask 022
  chown root:root "$CONFIG_FILE"
  chmod 640 "$CONFIG_FILE"
  ok "Configuration written to $CONFIG_FILE"
}

# Adds keys that exist in the shipped example config but not in the user's
# config yet. Existing values (especially the token) are never overwritten.
merge_config_defaults() {
  local example="$SRC_DIR/config/config.example.json"
  command -v python3 >/dev/null 2>&1 || return 0
  [[ -f "$example" && -f "$CONFIG_FILE" ]] || return 0

  python3 - "$CONFIG_FILE" "$example" <<'PY' || return 0
import json, os, sys

path, example = sys.argv[1], sys.argv[2]
try:
    with open(path) as f:
        config = json.load(f)
    with open(example) as f:
        defaults = json.load(f)
except Exception:
    sys.exit(0)

changed = False

def merge(dst, src):
    global changed
    for key, value in src.items():
        if key not in dst:
            dst[key] = value
            changed = True
        elif isinstance(value, dict) and isinstance(dst[key], dict):
            merge(dst[key], value)

merge(config, defaults)
if changed:
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(config, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
    os.chmod(path, 0o640)
PY
}

load_metadata() {
  local meta="$METADATA_FILE"
  if [[ ! -f "$meta" && -f "$INSTALL_DIR/.oxlify-install" ]]; then
    meta="$INSTALL_DIR/.oxlify-install"
  fi
  if [[ -f "$meta" ]]; then
    # shellcheck disable=SC1090
    source "$meta"
    [[ "$SERVICE_NAME" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Invalid service name in $meta."
    assert_safe_dir "Install directory (metadata)" "$INSTALL_DIR"
    assert_safe_dir "Config directory (metadata)" "$CONFIG_DIR"
    assert_safe_dir "Data directory (metadata)" "$DATA_DIR"
    assert_safe_dir "Log directory (metadata)" "$LOG_DIR"
    CONFIG_FILE="$CONFIG_DIR/config.json"
    CLI_PATH="$BINDIR/oxlifyctl"
  fi
}

write_metadata() {
  mkdir -p "$INSTALL_DIR" "$CONFIG_DIR"
  {
    printf 'SERVICE_NAME=%q\n' "$SERVICE_NAME"
    printf 'INSTALL_DIR=%q\n' "$INSTALL_DIR"
    printf 'CONFIG_DIR=%q\n' "$CONFIG_DIR"
    printf 'DATA_DIR=%q\n' "$DATA_DIR"
    printf 'LOG_DIR=%q\n' "$LOG_DIR"
  } > "$METADATA_FILE"
  chmod 600 "$METADATA_FILE"
  # Keep a copy in the source directory: it is independent of --config-dir,
  # so a later `oxlify --update` without flags can still find this install.
  cp -f "$METADATA_FILE" "$INSTALL_DIR/.oxlify-install" 2>/dev/null || true
}

write_systemd_unit() {
  have_systemd || return 0
  local docker_deps=""
  if systemctl cat docker.service >/dev/null 2>&1; then
    docker_deps=$'After=docker.service\nRequires=docker.service'
  fi

  cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=oxlify game server daemon
Documentation=https://github.com/PyloxLabs/oxlify
After=network-online.target
Wants=network-online.target
${docker_deps}

[Service]
Type=simple
User=root
ExecStart=${BINDIR}/oxlify --config ${CONFIG_FILE}
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
LimitNPROC=65535
TimeoutStopSec=30
KillMode=mixed
StandardOutput=journal
StandardError=journal
SyslogIdentifier=${SERVICE_NAME}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
}

# The `oxlifyctl` control command (start/stop/restart/status/logs/token).
write_cli() {
  sed -e "s|__SERVICE__|${SERVICE_NAME}|g" \
      -e "s|__CONFIG__|${CONFIG_FILE}|g" > "$CLI_PATH" <<'CLI_EOF'
#!/usr/bin/env bash
# oxlify daemon control CLI (generated by the installer)
SERVICE="__SERVICE__"
CONFIG="__CONFIG__"
PRIMARY=$'\033[38;5;208m'
NC=$'\033[0m'

usage() {
  cat <<'EOF'
Usage: oxlifyctl [command]

Commands:
  (none)    Start the daemon (if needed) and stream its logs.
            The daemon keeps running if you close this console.
  start     Start as a background service, enabled at boot (24/7)
  stop      Stop the background service
  restart   Restart the background service
  status    Show background service status
  logs      Tail the background service logs (Ctrl+C to exit)
  token     Print the daemon token (needed to add this node in the panel)
  help      Show this help message
EOF
}

cmd="${1:-}"
case "$cmd" in
  help|-h|--help) usage; exit 0 ;;
esac

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Error: this command must be run as root (sudo oxlifyctl ${cmd})" >&2
  exit 1
fi

case "$cmd" in
  ""|run)
    systemctl enable "$SERVICE" >/dev/null 2>&1
    systemctl start "$SERVICE"
    if ! systemctl is-active --quiet "$SERVICE"; then
      echo "Failed to start oxlify daemon. Check: oxlifyctl logs" >&2
      exit 1
    fi
    echo " Daemon running in the background; attaching to its logs."
    echo " Closing this console keeps the daemon running. Detach with Ctrl+C."
    echo " Stop the daemon with: oxlifyctl stop"
    echo ""
    exec journalctl -u "$SERVICE" -f
    ;;
  start)
    systemctl enable "$SERVICE" >/dev/null 2>&1
    systemctl start "$SERVICE"
    if systemctl is-active --quiet "$SERVICE"; then
      echo "oxlify daemon started as a background service (enabled at boot)."
      echo "Follow logs with: oxlifyctl logs"
    else
      echo "Failed to start oxlify daemon. Check: oxlifyctl logs" >&2
      exit 1
    fi
    ;;
  stop)
    systemctl stop "$SERVICE"
    echo "oxlify daemon stopped."
    ;;
  restart)
    systemctl restart "$SERVICE"
    if systemctl is-active --quiet "$SERVICE"; then
      echo "oxlify daemon restarted."
    else
      echo "Failed to restart oxlify daemon. Check: oxlifyctl logs" >&2
      exit 1
    fi
    ;;
  status)
    systemctl status "$SERVICE"
    ;;
  logs)
    journalctl -u "$SERVICE" -f
    ;;
  token)
    grep -m1 '"token"' "$CONFIG" | sed -E 's/.*"token"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/'
    ;;
  *)
    echo "Unknown command: $cmd" >&2
    echo ""
    usage
    exit 1
    ;;
esac
CLI_EOF
  chmod 755 "$CLI_PATH"
}

build_and_install() {
  make -C "$SRC_DIR" release
  if [[ $NO_SFTP -eq 0 ]] && command -v cc >/dev/null 2>&1; then
    make -C "$SRC_DIR" sftp || warn "Could not build oxlify-sftp (install libssh-dev); SFTP will be disabled."
  elif [[ $NO_SFTP -eq 0 ]]; then
    warn "No C compiler found; skipping oxlify-sftp."
  fi

  mkdir -p "$BINDIR"
  install -m 0755 "$SRC_DIR/bin/oxlify" "$BINDIR/oxlify"
  if [[ -f "$SRC_DIR/bin/oxlify-sftp" ]]; then
    install -m 0755 "$SRC_DIR/bin/oxlify-sftp" "$BINDIR/oxlify-sftp"
  fi
}

restart_daemon() {
  if have_systemd; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || {
      systemctl daemon-reload >/dev/null 2>&1 || true
      systemctl restart "$SERVICE_NAME"
    }
    ok "Service ${SERVICE_NAME} restarted"
  else
    warn "systemd not detected; restart the daemon manually: ${BINDIR}/oxlify --config ${CONFIG_FILE}"
  fi
}

daemon_port() {
  local port=""
  if [[ -f "$CONFIG_FILE" ]]; then
    port="$(config_value port)"
  fi
  printf '%s' "${port:-$DAEMON_PORT}"
}

# GET /health is unauthenticated and answers as soon as the HTTP server is up.
health_check() {
  local port="$1"
  local healthy=0
  local i

  for i in {1..20}; do
    if curl -fsS "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then
      healthy=1
      break
    fi
    sleep 1
  done

  if [[ $healthy -eq 1 ]]; then
    ok "Daemon is responding on port ${port}"
  else
    warn "Daemon did not respond on port ${port} yet. Check the service logs."
    if have_systemd; then
      log "  journalctl -u ${SERVICE_NAME} -n 100 --no-pager"
    fi
  fi
}

final_summary() {
  local title="$1" show_next="${2:-0}"
  local daemon_token
  daemon_token="$(config_value token)"

  log ""
  gradient_rule 72
  log -e "  ${BOLD}${GREEN}✔ ${title}${NC}"
  gradient_rule 72
  log ""
  log -e "  ${GREY}Daemon port   ${NC}${YELLOW}$(daemon_port)${NC}"
  log -e "  ${GREY}SFTP port     ${NC}${YELLOW}$(config_value sftp.port)${NC}"
  log -e "  ${GREY}Source        ${NC}${YELLOW}${SOURCE_LABEL}${NC}"
  log -e "  ${GREY}Binaries      ${NC}${YELLOW}${BINDIR}${NC}"
  log -e "  ${GREY}Config        ${NC}${YELLOW}${CONFIG_FILE}${NC}"
  log -e "  ${GREY}Data dir      ${NC}${YELLOW}${DATA_DIR}${NC}"
  log -e "  ${GREY}Log dir       ${NC}${YELLOW}${LOG_DIR}${NC}"
  log -e "  ${GREY}Service       ${NC}${YELLOW}${SERVICE_NAME}${NC}"
  if [[ -n "$LAST_BACKUP_DIR" ]]; then
    log -e "  ${GREY}Backup        ${NC}${YELLOW}${LAST_BACKUP_DIR}${NC}"
  fi
  if [[ "$show_next" -eq 1 ]]; then
    log ""
    log -e "  ${ROSE}Add this node in the panel (Admin -> Nodes)${NC}"
    log -e "    ${GREY}Address${NC}  ${YELLOW}your-server-ip:$(daemon_port)${NC}"
    log -e "    ${GREY}Token${NC}    ${YELLOW}${daemon_token}${NC}"
    log ""
    log -e "  ${ROSE}Next steps${NC}"
    log -e "    ${PRIMARY}1.${NC} Open $(daemon_port)/tcp (panel -> daemon) and $(config_value sftp.port)/tcp (SFTP) in your firewall,"
    log -e "       plus the allocation ports your game servers will use."
    log -e "    ${PRIMARY}2.${NC} Add allocations to the node, then create a server."
    log -e "    ${PRIMARY}3.${NC} Settings live in ${CONFIG_FILE}; run 'sudo oxlifyctl restart' after editing."
  fi
  log ""
  if have_systemd; then
    log -e "  ${ROSE}Commands${NC}"
    log -e "    sudo oxlifyctl            ${DIM}${GREY}# start + stream logs (survives console close)${NC}"
    log -e "    sudo oxlifyctl status | restart | logs | token"
    log ""
  fi
  gradient_rule 72
}

# ── 1. Install ───────────────────────────────────────────────────────────────
copy_source() {
  tar --exclude='./bin' \
      --exclude='./.git' \
      -cf - -C "$SRC_DIR" . | tar -xf - -C "$INSTALL_DIR" || return 1
}

do_install() {
  banner
  type_line "$PRIMARY" "Fresh installation"

  if [[ -e "$INSTALL_DIR" && ! -d "$INSTALL_DIR" ]]; then
    die "$INSTALL_DIR exists but is not a directory."
  fi
  if [[ -d "$INSTALL_DIR" && -n "$(ls -A "$INSTALL_DIR" 2>/dev/null)" && $FORCE -eq 0 ]]; then
    die "$INSTALL_DIR is not empty. Use --force to install over it, or set --install-dir."
  fi
  if [[ -f "$CONFIG_FILE" ]]; then
    warn "Existing configuration found at $CONFIG_FILE; it will be kept."
  fi

  step "1/10  Installing base packages"
  ensure_base_packages
  ok "Base packages ready"

  step "2/10  Checking Crystal compiler"
  ensure_crystal

  step "3/10  Fetching oxlify source"
  prepare_source

  step "4/10  Docker and game server network"
  ensure_docker

  step "5/10  libssh headers for SFTP"
  ensure_libssh

  step "6/10  Creating directories"
  mkdir -p "$INSTALL_DIR" "$CONFIG_DIR" "$DATA_DIR" "$LOG_DIR"
  mkdir -p "$DATA_DIR/volumes" "$DATA_DIR/backups" "$DATA_DIR/archives" "$DATA_DIR/tmp" "$DATA_DIR/sftp"
  chmod 755 "$INSTALL_DIR" "$DATA_DIR"
  chmod 750 "$CONFIG_DIR" "$LOG_DIR" "$DATA_DIR/sftp"
  ok "Directories ready"

  step "7/10  Copying source and building daemon"
  run_with_spinner "Copying oxlify source" copy_source || die "Failed to copy source files"
  run_with_spinner "Building oxlify (Crystal release)" build_and_install || die "Build failed"
  if [[ -x "$BINDIR/oxlify-sftp" ]]; then SFTP_ENABLED="true"; else SFTP_ENABLED="false"; fi
  ok "Binaries installed in $BINDIR"

  step "8/10  Writing configuration"
  write_config
  write_metadata

  step "9/10  Registering the service and oxlifyctl command"
  write_cli
  ok "Installed ${CLI_PATH}"
  write_systemd_unit
  if have_systemd; then
    systemctl restart "$SERVICE_NAME"
    ok "Service ${SERVICE_NAME} enabled and started"
  else
    warn "systemd not detected; start the daemon manually:"
    log "  ${BINDIR}/oxlify --config ${CONFIG_FILE}"
  fi

  step "10/10  Health check"
  health_check "$(daemon_port)"
  final_summary "oxlify ready" 1
}

# ── 2. Update ────────────────────────────────────────────────────────────────
# LAST_BACKUP_DIR must be set by the caller: this runs inside the spinner's
# background subshell, so assignments made here would not reach the caller.
backup_for_update() {
  mkdir -p "$LAST_BACKUP_DIR" || return 1
  chmod 700 "$BACKUP_ROOT" "$LAST_BACKUP_DIR" || return 1

  local f
  for f in config.json .oxlify-install; do
    if [[ -f "$CONFIG_DIR/$f" ]]; then
      cp -a "$CONFIG_DIR/$f" "$LAST_BACKUP_DIR/$f" || return 1
    fi
  done
  # SFTP identity: losing the host key makes every SFTP client warn about a
  # changed server, and users.db holds the panel-issued SFTP credentials.
  for f in sftp/ssh_host_key sftp/users.db; do
    if [[ -f "$DATA_DIR/$f" ]]; then
      cp -a "$DATA_DIR/$f" "$LAST_BACKUP_DIR/$(basename "$f")" || return 1
    fi
  done
}

do_update() {
  banner
  type_line "$PRIMARY" "Checking for updates"

  load_metadata
  [[ -f "$INSTALL_DIR/.oxlify-install" || -f "$METADATA_FILE" ]] \
    || die "oxlify does not appear to be installed in $INSTALL_DIR."

  step "1/7  Preparing"
  ensure_base_packages
  ensure_crystal

  local local_version remote_version
  local_version="$(read_version "$INSTALL_DIR/shard.yml")"
  [[ -n "$local_version" ]] || local_version="0.0.0"

  step "2/7  Fetching ${REPO_SLUG} (${REF})"
  prepare_source
  remote_version="$(read_version "$SRC_DIR/shard.yml")"
  [[ -n "$remote_version" ]] || die "Could not read the remote shard.yml version."

  if ! semver_gt "$remote_version" "$local_version"; then
    if [[ $FORCE -eq 1 ]]; then
      warn "Version did not increase (local ${local_version}, remote ${remote_version}); re-applying because of --force."
    else
      ok "Already up to date (local ${local_version}, remote ${remote_version})."
      return
    fi
  else
    info "Update available: ${local_version} -> ${remote_version}"
  fi

  if [[ $ASSUME_YES -eq 0 ]] && ! ask_yes_no "Apply this update? Game servers keep running; the daemon restarts briefly." y; then
    warn "Update cancelled."
    return
  fi

  step "3/7  Backing up configuration and SFTP identity"
  LAST_BACKUP_DIR="${BACKUP_ROOT}/$(date +%Y%m%d-%H%M%S)"
  run_with_spinner "Creating update backup" backup_for_update || die "Backup failed; update cancelled."
  ok "Backup saved to ${LAST_BACKUP_DIR}"

  step "4/7  Installing updated source"
  run_with_spinner "Replacing source files" copy_source || die "Failed to install updated source."

  step "5/7  Rebuilding daemon"
  ensure_libssh
  run_with_spinner "Building oxlify (Crystal release)" build_and_install || die "Build failed"

  step "6/7  Refreshing settings and service"
  merge_config_defaults
  write_metadata
  write_cli
  write_systemd_unit

  step "7/7  Restarting daemon"
  restart_daemon
  health_check "$(daemon_port)"

  final_summary "oxlify updated to ${remote_version}" 0
}

# ── 3. Uninstall ─────────────────────────────────────────────────────────────
do_uninstall() {
  banner
  type_line "$PRIMARY" "Uninstalling oxlify"

  load_metadata
  [[ -e "$INSTALL_DIR" || -f "$METADATA_FILE" ]] || die "Nothing to uninstall in $INSTALL_DIR."
  [[ -f "$INSTALL_DIR/.oxlify-install" || -f "$METADATA_FILE" ]] \
    || die "$INSTALL_DIR does not look like an oxlify install; refusing to delete it."

  step "1/5  Stopping the daemon"
  if have_systemd; then
    systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
  elif command -v service >/dev/null 2>&1; then
    service "$SERVICE_NAME" stop >/dev/null 2>&1 || true
  fi
  ok "Daemon stopped (game server containers were not touched)"

  step "2/5  Removing the systemd unit and oxlifyctl command"
  if have_systemd; then
    rm -f "/etc/systemd/system/${SERVICE_NAME}.service"
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  rm -f "$CLI_PATH"
  ok "Service unit and command removed"

  step "3/5  Removing daemon files"
  rm -f "$BINDIR/oxlify" "$BINDIR/oxlify-sftp"
  rm -rf "$INSTALL_DIR"
  rm -f "$METADATA_FILE"
  ok "Removed binaries and $INSTALL_DIR"

  step "4/5  Game server containers"
  local -a containers=()
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    mapfile -t containers < <(docker ps -a --format '{{.Names}}' 2>/dev/null \
      | grep -E '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$|^oxlify-install-' || true)
  fi
  if (( ${#containers[@]} > 0 )); then
    info "Found ${#containers[@]} oxlify container(s): ${containers[*]}"
    if ask_yes_no "Stop and remove these game server containers?" n; then
      docker rm -f "${containers[@]}" >/dev/null 2>&1 || warn "Some containers could not be removed."
      ok "Containers removed"
    else
      warn "Containers kept; they will keep running without the daemon."
    fi
  else
    ok "No oxlify containers found"
  fi

  step "5/5  Configuration and data"
  if ask_yes_no "Also PERMANENTLY delete ${CONFIG_DIR}, ${DATA_DIR} (all game server files, SFTP keys/users) and ${LOG_DIR}?" n; then
    rm -rf "$CONFIG_DIR" "$DATA_DIR" "$LOG_DIR"
    ok "Removed ${CONFIG_DIR}, ${DATA_DIR} and ${LOG_DIR}"
  else
    warn "Kept ${CONFIG_DIR}, ${DATA_DIR} and ${LOG_DIR}."
  fi
  if [[ -d "$BACKUP_ROOT" ]]; then
    warn "Update backups are still in ${BACKUP_ROOT} (they contain your daemon token); delete them if no longer needed."
  fi

  log ""
  log -e "${ACCENT}oxlify has been uninstalled.${NC}"
  log -e "${DIM}${GREY}The Docker network ${DOCKER_NETWORK} and Docker itself were left in place.${NC}"
}

# ── Menu ─────────────────────────────────────────────────────────────────────
MENU_KEYS=(1 2 3 4)
MENU_LABELS=("Install oxlify" "Update oxlify" "Uninstall oxlify" "Exit")
MENU_DESCS=(
  "Fresh install of the Crystal daemon"
  "Pull the latest version from GitHub"
  "Remove the daemon from this server"
  "Leave the installer"
)
MENU_INNER=66

# Draws the boxed menu with the selected row highlighted.
draw_menu() {
  local sel="$1"
  local n=${#MENU_LABELS[@]} i row hline out="" line ptr kc lc dc

  hline="$(printf '%*s' "$MENU_INNER" '')"
  hline="${hline// /─}"

  out+=$'\033['"${MENU_TOP};${BANNER_COL}H${PRIMARY}╭${hline}╮${NC}"
  for (( i = 0; i < n; i++ )); do
    row=$(( MENU_TOP + 1 + i ))
    if (( i == sel )); then
      ptr="${ROSE}❯${NC}"
      kc="${ROSE}${BOLD}"
      lc="${BOLD}${WHITE}"
      dc="$ACCENT"
    else
      ptr=" "
      kc="$PRIMARY"
      lc="$GREY"
      dc="${DIM}${GREY}"
    fi
    printf -v line '\033[%d;%dH%b│%b %b %b%s%b  %b%-22s%b %b%-36s%b %b│%b' \
      "$row" "$BANNER_COL" "$PRIMARY" "$NC" "$ptr" "$kc" "${MENU_KEYS[$i]}" "$NC" \
      "$lc" "${MENU_LABELS[$i]}" "$NC" "$dc" "${MENU_DESCS[$i]}" "$NC" "$PRIMARY" "$NC"
    out+="$line"
  done
  out+=$'\033['"$(( MENU_TOP + n + 1 ));${BANNER_COL}H${PRIMARY}╰${hline}╯${NC}"
  printf '%s' "$out"
}

draw_hint() {
  local n=${#MENU_LABELS[@]}
  printf '\033[%d;%dH%b%s%b' "$(( MENU_TOP + n + 3 ))" "$BANNER_COL" "${DIM}${GREY}" \
    "↑/↓ navigate   enter select   1-4 jump   q quit" "$NC"
}

# Animated menu: arrow keys / number keys, plus a light sweep across the logo
# every few seconds while it waits for input.
main_menu_anim() {
  local sel=0 n=${#MENU_LABELS[@]} key seq rc act i
  local idle sweeping shine sweep_end t
  local idle_ticks=14   # 14 * 0.25s ≈ 3.5s between sweeps

  while true; do
    banner
    hide_cursor
    draw_menu "$sel"
    draw_hint
    printf '\033[%d;1H' "$(( MENU_TOP + n + 5 ))"

    sweep_end=$(( BANNER_W + 2 * ${#BANNER_ROWS[@]} + 8 ))
    act=""
    idle=0
    sweeping=0
    shine=0

    while [[ -z "$act" ]]; do
      t="0.25"
      if (( sweeping )); then t="0.03"; fi

      if IFS= read -rsn1 -t "$t" key; then
        case "$key" in
          $'\033')
            seq=""
            IFS= read -rsn2 -t 0.05 seq || true
            case "$seq" in
              '[A') sel=$(( (sel + n - 1) % n )); draw_menu "$sel" ;;
              '[B') sel=$(( (sel + 1) % n )); draw_menu "$sel" ;;
            esac
            ;;
          k) sel=$(( (sel + n - 1) % n )); draw_menu "$sel" ;;
          j) sel=$(( (sel + 1) % n )); draw_menu "$sel" ;;
          "") act="${MENU_KEYS[$sel]}" ;;
          [1-4])
            for (( i = 0; i < n; i++ )); do
              if [[ "${MENU_KEYS[$i]}" == "$key" ]]; then sel=$i; fi
            done
            draw_menu "$sel"
            act="$key"
            ;;
          q|Q) act=4 ;;
        esac
      else
        rc=$?
        if (( rc <= 128 )); then
          act=4   # stdin closed
        elif (( sweeping )); then
          draw_banner_frame "$shine"
          shine=$(( shine + 5 ))
          if (( shine > sweep_end )); then
            draw_banner_frame -100
            sweeping=0
            idle=0
          fi
        else
          idle=$(( idle + 1 ))
          if (( idle >= idle_ticks )); then
            sweeping=1
            shine=-6
          fi
        fi
      fi
    done

    show_cursor
    printf '\033[%d;1H\n' "$(( MENU_TOP + n + 5 ))"
    case "$act" in
      1) do_install ;;
      2) do_update ;;
      3) do_uninstall ;;
      4) printf '\n'; exit 0 ;;
    esac
    press_enter
  done
}

# Plain numbered menu (no animation): used when the terminal can't animate.
main_menu_plain() {
  local choice=""
  while true; do
    banner
    printf '%b  %s%b\n' "$ACCENT" "Main menu" "$NC"
    printf '\n'
    printf '  %b[1]%b %bInstall oxlify%b\n' "$PRIMARY" "$NC" "$ACCENT" "$NC"
    printf '  %b[2]%b %bUpdate oxlify%b\n' "$PRIMARY" "$NC" "$ACCENT" "$NC"
    printf '  %b[3]%b %bUninstall oxlify%b\n' "$PRIMARY" "$NC" "$ACCENT" "$NC"
    printf '  %b[4]%b %bExit%b\n' "$PRIMARY" "$NC" "$ACCENT" "$NC"
    printf '\n'
    printf '%bSelect an option:%b ' "$PRIMARY" "$NC"
    read -r choice || exit 0
    case "$choice" in
      1) do_install ;;
      2) do_update ;;
      3) do_uninstall ;;
      4) exit 0 ;;
      *) warn "Invalid option: $choice" ;;
    esac
    press_enter
  done
}

main_menu() {
  if [[ $UI_ANIM -eq 1 && -t 0 ]]; then
    main_menu_anim
  else
    main_menu_plain
  fi
}

case "$ACTION" in
  install)   do_install ;;
  update)    do_update ;;
  uninstall) do_uninstall ;;
  *)         main_menu ;;
esac
