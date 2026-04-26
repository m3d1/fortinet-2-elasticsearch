#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# FortiDragon stack helper installer
# - Vector: config-dir loading, env vars, OS buffering sysctl tuning (per docs)
# - VictoriaLogs: best-effort install + systemd service (generic; adjustable)
# - ElastiDragon (Elasticsearch loader): runs ELK/load.sh from fortinet-2-elasticsearch repo (per docs)
#
# Modes:
#   --mode interactive   (default) prompts for values (example : sudo ./vector.sh --mode interactive or sudo ./vector.sh )
#   --mode silent        uses --config KEY=VALUE file (example : sudo ./vector.sh --mode silent --config ./elast.conf)
#
#
# Outputs:
#   - Summary:  /var/log/fortidragon-installer/summary.txt
#   - Log file: /var/log/fortidragon-installer/install.log
#   - Reinstall env: /var/log/fortidragon-installer/reinstall.env
# ==============================================================================

SCRIPT_NAME="$(basename "$0")"
MODE="interactive"
CONFIG_FILE=""
DRY_RUN="false"

LOG_DIR="/var/log/fortidragon-installer"
LOG_FILE="$LOG_DIR/install.log"
SUMMARY_FILE="$LOG_DIR/summary.txt"
REINSTALL_FILE="$LOG_DIR/reinstall.env"

# -----------------------------
# Defaults (can be overridden)
# -----------------------------
INSTALL_VECTOR="true"
INSTALL_VICTORIA_LOGS="true"
INSTALL_ELASTIDRAGON="true"

# Vector / FortiDragon config repo
FD_REPO_URL="https://github.com/m3d1/fortinet-2-elasticsearch.git"
FD_CLONE_DIR="/opt/FortiDragon"

VECTOR_CONFIG_DIR="/etc/vector"
# Will be determined by OS family: /etc/default/vector (Debian) or /etc/sysconfig/vector (RHEL)
VECTOR_ENV_FILE=""

# Required by docs
INTERNAL_NETWORKS='["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","fc00::/7"]'

# Example source ports (Fortigate shown)
FORTIGATE_SYSLOG_UDP_PORT="5140"
FORTIGATE_SYSLOG_TCP_PORT="5140"

# Sinks
VICTORIA_LOGS_ENDPOINT="http://localhost:9428"
VICTORIA_LOGS_USER=""
VICTORIA_LOGS_PASS=""

ELASTICSEARCH_ENDPOINT="https://localhost:9200"
ELASTICSEARCH_USER="elastic"
ELASTICSEARCH_PASS="changeme"

# OS buffering tuning (per docs)
SYSCTL_TUNING_FILE="/etc/sysctl.d/99-network-tuning.conf"
NET_CORE_RMEM_MAX="134217728"
NET_CORE_RMEM_DEFAULT="16777216"
NET_CORE_NETDEV_MAX_BACKLOG="5000"
NET_CORE_WMEM_MAX="134217728"
NET_CORE_WMEM_DEFAULT="16777216"

# VictoriaLogs generic install (adjustable)
VLOGS_USER="victorialogs"
VLOGS_DATA_DIR="/var/lib/victorialogs"
VLOGS_LISTEN_ADDR=":9428"
VLOGS_BIN="/usr/local/bin/victoria-logs"
VLOGS_SERVICE="/etc/systemd/system/victoria-logs.service"
# If you want to pin a binary URL, set in env file:
# VLOGS_BIN_URL="https://.../victoria-logs-linux-amd64-vX.Y.Z.tar.gz"
VLOGS_BIN_URL=""

# ElastiDragon loader (per docs)
ES_URL="https://localhost:9200"
INSECURE="false"
AUTH_METHOD="user" # user|apikey
ES_USERNAME="elastic"
ES_PASSWORD="changeme"
ES_API_KEY=""

LOAD_ECS="true"
LOAD_COMPONENT="true"
LOAD_ILM="true"
LOAD_INDEX_TEMPLATES="true"
LOAD_INGEST_PIPELINES="false"
LOAD_TRANSFORMS="false"

# -----------------------------
# Helpers
# -----------------------------
ts() { date +"%Y-%m-%d %H:%M:%S"; }

log() {
  mkdir -p "$LOG_DIR"
  echo "[$(ts)] $*" | tee -a "$LOG_FILE" >/dev/null
}

die() {
  log "ERROR: $*"
  echo "ERROR: $*" >&2
  exit 1
}

run() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] $*"
  else
    log "RUN: $*"
    eval "$@"
  fi
}

need_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "This script must be run as root (use sudo)."
}

has_cmd() { command -v "$1" >/dev/null 2>&1; }

detect_os() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_LIKE="${ID_LIKE:-}"
  else
    OS_ID="unknown"
    OS_LIKE=""
  fi

  if has_cmd apt-get; then
    PKG_FAMILY="debian"
    PKG_INSTALL="apt-get install -y"
    PKG_UPDATE="apt-get update -y"
    VECTOR_ENV_FILE="/etc/default/vector"
  elif has_cmd dnf; then
    PKG_FAMILY="rhel"
    PKG_INSTALL="dnf install -y"
    PKG_UPDATE="dnf makecache -y"
    VECTOR_ENV_FILE="/etc/sysconfig/vector"
  elif has_cmd yum; then
    PKG_FAMILY="rhel"
    PKG_INSTALL="yum install -y"
    PKG_UPDATE="yum makecache -y"
    VECTOR_ENV_FILE="/etc/sysconfig/vector"
  else
    die "Unsupported OS: no apt-get/yum/dnf found."
  fi

  log "Detected OS: ID=$OS_ID, LIKE=$OS_LIKE, pkg_family=$PKG_FAMILY"
}

install_prereqs() {
  run "$PKG_UPDATE"
  # Keep this minimal and portable
  run "$PKG_INSTALL curl ca-certificates git jq unzip tar gzip coreutils"
}

load_env_file() {
  local f="$1"
  [[ -f "$f" ]] || die "Config file not found: $f"
  log "Loading config file: $f"
  # shellcheck disable=SC1090
  set -a
  # Accept KEY=VALUE lines, ignore comments
  source <(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$f" | sed 's/\r$//')
  set +a
}

prompt_yn() {
  local label="$1" default="$2" answer
  local hint="[y/n] (default: $default)"
  read -r -p "$label $hint: " answer || true
  answer="${answer:-$default}"
  case "$answer" in
    y|Y|yes|YES) echo "true" ;;
    n|N|no|NO) echo "false" ;;
    *) echo "$default" ;;
  esac
}

prompt_val() {
  local label="$1" default="$2" secret="${3:-false}" v
  if [[ "$secret" == "true" ]]; then
    read -r -s -p "$label (default: $default): " v || true
    echo
  else
    read -r -p "$label (default: $default): " v || true
  fi
  echo "${v:-$default}"
}

write_reinstall_env() {
  log "Writing reinstall env file: $REINSTALL_FILE"
  cat > "$REINSTALL_FILE" <<EOF
# Generated by $SCRIPT_NAME on $(ts)
MODE="silent"

INSTALL_VECTOR="$INSTALL_VECTOR"
INSTALL_VICTORIA_LOGS="$INSTALL_VICTORIA_LOGS"
INSTALL_ELASTIDRAGON="$INSTALL_ELASTIDRAGON"

FD_REPO_URL="$FD_REPO_URL"
FD_CLONE_DIR="$FD_CLONE_DIR"

VECTOR_CONFIG_DIR="$VECTOR_CONFIG_DIR"
VECTOR_ENV_FILE="$VECTOR_ENV_FILE"

INTERNAL_NETWORKS='$INTERNAL_NETWORKS'
FORTIGATE_SYSLOG_UDP_PORT="$FORTIGATE_SYSLOG_UDP_PORT"
FORTIGATE_SYSLOG_TCP_PORT="$FORTIGATE_SYSLOG_TCP_PORT"

VICTORIA_LOGS_ENDPOINT="$VICTORIA_LOGS_ENDPOINT"
VICTORIA_LOGS_USER="$VICTORIA_LOGS_USER"
VICTORIA_LOGS_PASS="$VICTORIA_LOGS_PASS"

ELASTICSEARCH_ENDPOINT="$ELASTICSEARCH_ENDPOINT"
ELASTICSEARCH_USER="$ELASTICSEARCH_USER"
ELASTICSEARCH_PASS="$ELASTICSEARCH_PASS"

SYSCTL_TUNING_FILE="$SYSCTL_TUNING_FILE"
NET_CORE_RMEM_MAX="$NET_CORE_RMEM_MAX"
NET_CORE_RMEM_DEFAULT="$NET_CORE_RMEM_DEFAULT"
NET_CORE_NETDEV_MAX_BACKLOG="$NET_CORE_NETDEV_MAX_BACKLOG"
NET_CORE_WMEM_MAX="$NET_CORE_WMEM_MAX"
NET_CORE_WMEM_DEFAULT="$NET_CORE_WMEM_DEFAULT"

VLOGS_USER="$VLOGS_USER"
VLOGS_DATA_DIR="$VLOGS_DATA_DIR"
VLOGS_LISTEN_ADDR="$VLOGS_LISTEN_ADDR"
VLOGS_BIN="$VLOGS_BIN"
VLOGS_SERVICE="$VLOGS_SERVICE"
VLOGS_BIN_URL="$VLOGS_BIN_URL"

ES_URL="$ES_URL"
INSECURE="$INSECURE"
AUTH_METHOD="$AUTH_METHOD"
ES_USERNAME="$ES_USERNAME"
ES_PASSWORD="$ES_PASSWORD"
ES_API_KEY="$ES_API_KEY"

LOAD_ECS="$LOAD_ECS"
LOAD_COMPONENT="$LOAD_COMPONENT"
LOAD_ILM="$LOAD_ILM"
LOAD_INDEX_TEMPLATES="$LOAD_INDEX_TEMPLATES"
LOAD_INGEST_PIPELINES="$LOAD_INGEST_PIPELINES"
LOAD_TRANSFORMS="$LOAD_TRANSFORMS"
EOF
  chmod 600 "$REINSTALL_FILE"
}

write_summary() {
  log "Writing summary: $SUMMARY_FILE"
  cat > "$SUMMARY_FILE" <<EOF
FortiDragon Stack Installation Summary
Generated: $(ts)

OS / Package family:
  - OS_ID: ${OS_ID:-unknown}
  - PKG_FAMILY: ${PKG_FAMILY:-unknown}

Selected components:
  - Vector:          $INSTALL_VECTOR
  - VictoriaLogs:    $INSTALL_VICTORIA_LOGS
  - ElastiDragon:    $INSTALL_ELASTIDRAGON

Vector configuration:
  - Config dir:      $VECTOR_CONFIG_DIR
  - Env file:        $VECTOR_ENV_FILE
  - INTERNAL_NETWORKS: $INTERNAL_NETWORKS
  - FortiGate syslog UDP port: $FORTIGATE_SYSLOG_UDP_PORT
  - FortiGate syslog TCP port: $FORTIGATE_SYSLOG_TCP_PORT
  - VictoriaLogs endpoint: $VICTORIA_LOGS_ENDPOINT
  - Elasticsearch endpoint: $ELASTICSEARCH_ENDPOINT

OS buffering sysctl tuning:
  - File:            $SYSCTL_TUNING_FILE
  - net.core.rmem_max:        $NET_CORE_RMEM_MAX
  - net.core.rmem_default:    $NET_CORE_RMEM_DEFAULT
  - net.core.netdev_max_backlog: $NET_CORE_NETDEV_MAX_BACKLOG
  - net.core.wmem_max:        $NET_CORE_WMEM_MAX
  - net.core.wmem_default:    $NET_CORE_WMEM_DEFAULT

VictoriaLogs:
  - User:            $VLOGS_USER
  - Data dir:        $VLOGS_DATA_DIR
  - Listen:          $VLOGS_LISTEN_ADDR
  - Binary:          $VLOGS_BIN

ElastiDragon (Elasticsearch loader):
  - Repo dir:        $FD_CLONE_DIR
  - ES_URL:          $ES_URL
  - INSECURE:        $INSECURE
  - AUTH_METHOD:     $AUTH_METHOD
  - LOAD_ECS:        $LOAD_ECS
  - LOAD_COMPONENT:  $LOAD_COMPONENT
  - LOAD_ILM:        $LOAD_ILM
  - LOAD_INDEX_TEMPLATES: $LOAD_INDEX_TEMPLATES
  - LOAD_INGEST_PIPELINES: $LOAD_INGEST_PIPELINES
  - LOAD_TRANSFORMS: $LOAD_TRANSFORMS

Artifacts:
  - Install log:     $LOG_FILE
  - Summary:         $SUMMARY_FILE
  - Reinstall env:   $REINSTALL_FILE
EOF
  chmod 600 "$SUMMARY_FILE"
}

# -----------------------------
# Vector (config per docs)
# -----------------------------
ensure_vector_installed_best_effort() {
  if has_cmd vector; then
      log "Vector is already installed: $(vector --version || true)"
      return 0
    fi

    log "Vector not found. Installing from official Vector repositories."

    if [[ "$PKG_FAMILY" == "debian" ]]; then
      # Add official APT repo, then install
      run "$PKG_UPDATE"
      run "$PKG_INSTALL apt-transport-https curl gnupg"
      run "bash -c \"\$(curl -L https://setup.vector.dev)\""
      run "$PKG_UPDATE"
      run "$PKG_INSTALL vector"

    else
      # RHEL / Oracle Linux: add yum repo, then install
      run "cat <<'EOF' > /etc/yum.repos.d/vector.repo
  [vector]
  name = Vector
  baseurl = https://yum.vector.dev/stable/vector-0/\\\$basearch/
  enabled=1
  gpgcheck=1
  repo_gpgcheck=1
  gpgkey=https://keys.datadoghq.com/DATADOG_RPM_KEY_CURRENT.public
        https://keys.datadoghq.com/DATADOG_RPM_KEY_B01082D3.public
        https://keys.datadoghq.com/DATADOG_RPM_KEY_FD4BF915.public
  EOF"
      run "$PKG_UPDATE"
      run "$PKG_INSTALL vector"
    fi
}

sync_fortidragon_vector_configs() {
  log "Syncing FortiDragon Vector config files into $VECTOR_CONFIG_DIR"
  run "mkdir -p '$VECTOR_CONFIG_DIR'"

  if [[ -d "$FD_CLONE_DIR/.git" ]]; then
    run "cd '$FD_CLONE_DIR' && git pull --rebase"
  else
    run "git clone '$FD_REPO_URL' '$FD_CLONE_DIR'"
  fi

  # Copy vector configs if present
  if [[ -d "$FD_CLONE_DIR/vector" ]]; then
    run "cp -a '$FD_CLONE_DIR/vector/'*.yaml '$VECTOR_CONFIG_DIR/' 2>/dev/null || true"
    run "cp -a '$FD_CLONE_DIR/vector/'*.yml  '$VECTOR_CONFIG_DIR/' 2>/dev/null || true"
  fi

  #Dirty Cleaning
  if [[ -f "$VECTOR_CONFIG_DIR/fortiweb.yaml" ]]; then
  run "rm $VECTOR_CONFIG_DIR/fortiweb.yaml"
  fi
  if [[ -f "$VECTOR_CONFIG_DIR/fortiwebcloud.yaml" ]]; then
  run "rm $VECTOR_CONFIG_DIR/fortiwebcloud.yaml"
  fi
  if [[ -f "$VECTOR_CONFIG_DIR/fortiedr.yaml" ]]; then
  run "rm $VECTOR_CONFIG_DIR/fortiedr.yaml"
  fi
  if [[ -f "$VECTOR_CONFIG_DIR/fortimail.yaml"]]; then
  run "rm $VECTOR_CONFIG_DIR/fortimail.yaml"
  fi

  # Ensure base vector.yaml exists (some distros require it)
  if [[ ! -f "$VECTOR_CONFIG_DIR/vector.yaml" && -f "$VECTOR_CONFIG_DIR/vector.yml" ]]; then
    run "ln -sf '$VECTOR_CONFIG_DIR/vector.yml' '$VECTOR_CONFIG_DIR/vector.yaml'"
  fi
}

configure_vector_systemd_override() {
  log "Configuring Vector systemd override to load configs from $VECTOR_CONFIG_DIR"
  run "mkdir -p /etc/systemd/system/vector.service.d"

  cat > /etc/systemd/system/vector.service.d/override.conf <<EOF
[Service]
ExecStartPre=
ExecStartPre=/usr/bin/vector validate --config-dir $VECTOR_CONFIG_DIR
ExecStart=
ExecStart=/usr/bin/vector --config-dir $VECTOR_CONFIG_DIR
ExecReload=
ExecReload=/usr/bin/vector validate --no-environment --config-dir $VECTOR_CONFIG_DIR
ExecReload=/bin/kill -HUP \$MAINPID
EOF

  run "systemctl daemon-reload"
}

configure_vector_env() {
  log "Writing Vector environment variables file: $VECTOR_ENV_FILE"
  run "mkdir -p '$(dirname "$VECTOR_ENV_FILE")'"

  cat > "$VECTOR_ENV_FILE" <<EOF
### Sources ###
FORTIGATE_SYSLOG_UDP_PORT="$FORTIGATE_SYSLOG_UDP_PORT"
FORTIGATE_SYSLOG_TCP_PORT="$FORTIGATE_SYSLOG_TCP_PORT"

### Sinks ###
VICTORIA_LOGS_ENDPOINT="$VICTORIA_LOGS_ENDPOINT"
VICTORIA_LOGS_USER="$VICTORIA_LOGS_USER"
VICTORIA_LOGS_PASS="$VICTORIA_LOGS_PASS"

ELASTICSEARCH_ENDPOINT="$ELASTICSEARCH_ENDPOINT"
ELASTICSEARCH_USER="$ELASTICSEARCH_USER"
ELASTICSEARCH_PASS="$ELASTICSEARCH_PASS"

### Transforms ###
INTERNAL_NETWORKS=$INTERNAL_NETWORKS
EOF

  chmod 640 "$VECTOR_ENV_FILE" || true
}

apply_os_buffering_sysctl() {
  log "Applying OS buffering tuning to: $SYSCTL_TUNING_FILE"
  cat > "$SYSCTL_TUNING_FILE" <<EOF
# UDP receive buffer tuning for high-volume logging
net.core.rmem_max = $NET_CORE_RMEM_MAX
net.core.rmem_default = $NET_CORE_RMEM_DEFAULT
net.core.netdev_max_backlog = $NET_CORE_NETDEV_MAX_BACKLOG

# Optional: increase write buffers too if you're forwarding logs
net.core.wmem_max = $NET_CORE_WMEM_MAX
net.core.wmem_default = $NET_CORE_WMEM_DEFAULT
EOF

  run "sysctl --system"
}

start_vector() {
  log "Enabling and starting Vector"
  run "systemctl enable --now vector"
  run "systemctl restart vector"
  run "systemctl --no-pager --full status vector | sed -n '1,25p' || true"
}

install_and_configure_vector() {
  ensure_vector_installed_best_effort
  start_vector

  log "Vector UDP buffer monitoring hint: cat /proc/net/snmp | column -t | grep -w Udp"
}

# -----------------------------
# VictoriaLogs (generic best-effort)
# -----------------------------
install_victoria_logs_best_effort() {
  # if [[ -x "$VLOGS_BIN" ]]; then
  #   log "VictoriaLogs binary already present: $VLOGS_BIN"
  #   return 0
  # fi

  # log "Installing VictoriaLogs (best-effort). You can pin VLOGS_BIN_URL in config."
  # run "id -u $VLOGS_USER >/dev/null 2>&1 || useradd --system --home /nonexistent --shell /usr/sbin/nologin $VLOGS_USER"
  # run "mkdir -p '$VLOGS_DATA_DIR'"
  # run "chown -R '$VLOGS_USER:$VLOGS_USER' '$VLOGS_DATA_DIR'"

  # if [[ -n "$VLOGS_BIN_URL" ]]; then
  #   tmpd="$(mktemp -d)"
  #   run "curl -fsSL '$VLOGS_BIN_URL' -o '$tmpd/vlogs.tgz'"
  #   run "tar -xzf '$tmpd/vlogs.tgz' -C '$tmpd'"
  #   # Try to find a binary named victoria-logs or victorialogs
  #   run "install -m 0755 \$(find '$tmpd' -maxdepth 2 -type f \\( -name 'victoria-logs' -o -name 'victorialogs' \\) | head -n1) '$VLOGS_BIN'"
  #   run "rm -rf '$tmpd'"
  # else
  #   die "VLOGS_BIN_URL not set. Provide a VictoriaLogs tarball URL in the config file (VLOGS_BIN_URL=...)."
  # fi  

  # If already installed, nothing to do
  if [[ -x "$VLOGS_BIN" ]]; then
    log "VictoriaLogs binary already present: $VLOGS_BIN"
    return 0
  fi

  log "Installing VictoriaLogs (best-effort). Provide VLOGS_BIN_URL in config to pin a release."

  # Ensure service user exists
  if ! id -u "$VLOGS_USER" >/dev/null 2>&1; then
    run "useradd --system --home /nonexistent --shell /usr/sbin/nologin '$VLOGS_USER'"
  fi

  # Ensure data directory exists with correct ownership
  run "mkdir -p '$VLOGS_DATA_DIR'"
  run "chown -R '$VLOGS_USER:$VLOGS_USER' '$VLOGS_DATA_DIR'"

  # Require download URL (pin a specific version)
  if [[ -z "${VLOGS_BIN_URL:-}" ]]; then
    die "VLOGS_BIN_URL is not set. Provide a VictoriaLogs release tarball URL in the config file (VLOGS_BIN_URL=...)."
  fi

  local tmpd archive src
  tmpd="$(mktemp -d)"
  archive="$tmpd/victoria-logs.tar.gz"

  log "Downloading VictoriaLogs from: $VLOGS_BIN_URL"
  run "curl -fL --retry 3 --retry-delay 2 --connect-timeout 10 '$VLOGS_BIN_URL' -o '$archive'"

  # Basic sanity check (not perfect, but catches obvious HTML error pages)
  if [[ ! -s "$archive" ]]; then
    run "rm -rf '$tmpd'"
    die "Downloaded archive is empty: $archive"
  fi

  log "Extracting VictoriaLogs archive..."
  run "tar -xzf '$archive' -C '$tmpd'"

  # Locate the binary inside the extracted content.
  # Official docs show the binary name as 'victoria-logs-prod'. [1](https://docs.victoriametrics.com/victorialogs/quickstart/)
  src="$(find "$tmpd" -maxdepth 3 -type f \
        \( -name 'victoria-logs-prod' -o -name 'victoria-logs' -o -name 'victorialogs' \) \
        | head -n1)"

  if [[ -z "$src" ]]; then
    log "ERROR: Could not locate VictoriaLogs binary in extracted archive."
    log "DEBUG: Extracted file listing (maxdepth 3):"
    find "$tmpd" -maxdepth 3 -type f -printf '  - %p\n' | tee -a "$LOG_FILE" >/dev/null || true
    run "rm -rf '$tmpd'"
    die "VictoriaLogs binary not found in the downloaded archive. Check VLOGS_BIN_URL and the archive contents."
  fi

  log "Installing VictoriaLogs binary: $src -> $VLOGS_BIN"
  # 'install' expects SOURCE DEST. [2](https://www.gnu.org/software/coreutils/manual/html_node/install-invocation.html)
  run "install -m 0755 '$src' '$VLOGS_BIN'"

  # Cleanup
  run "rm -rf '$tmpd'"

  # Optional: quick version check (won't fail the script if not supported)
  if [[ -x "$VLOGS_BIN" ]]; then
    run "'$VLOGS_BIN' --version >/dev/null 2>&1 || true"
  fi

  log "VictoriaLogs installed successfully at: $VLOGS_BIN"
}

configure_victoria_logs_systemd() {
  log "Configuring VictoriaLogs systemd service: $VLOGS_SERVICE"
  cat > "$VLOGS_SERVICE" <<EOF
[Unit]
Description=VictoriaLogs
After=network-online.target
Wants=network-online.target

[Service]
User=$VLOGS_USER
Group=$VLOGS_USER
ExecStart=$VLOGS_BIN -storageDataPath=$VLOGS_DATA_DIR -httpListenAddr=$VLOGS_LISTEN_ADDR
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

  run "systemctl daemon-reload"
  run "systemctl enable --now victoria-logs"
  run "systemctl --no-pager --full status victoria-logs | sed -n '1,25p' || true"
}

install_and_configure_victoria_logs() {
  install_victoria_logs_best_effort
  configure_victoria_logs_systemd

  # Quick local check
  run "curl -fsS 'http://127.0.0.1${VLOGS_LISTEN_ADDR}/health' >/dev/null 2>&1 || true"
}

# -----------------------------
# ElastiDragon (per docs: ELK/load.sh)
# -----------------------------

install_elastidragon_loader() {
  log "Installing/Running ElastiDragon loader (ELK/load.sh)"

  if [[ -d "$FD_CLONE_DIR/.git" ]]; then
    run "cd '$FD_CLONE_DIR' && git pull --rebase"
  else
    run "git clone '$FD_REPO_URL' '$FD_CLONE_DIR'"
  fi

  [[ -f "$FD_CLONE_DIR/ELK/load.sh" ]] || die "ELK/load.sh not found in $FD_CLONE_DIR. Repo layout changed?"
  run "chmod +x '$FD_CLONE_DIR/ELK/load.sh'"

  # ---------------------------------------------------------------------------
  # Write .env for ELK/load.sh (reinstall-friendly) then run in a subshell
  # ---------------------------------------------------------------------------
  local elk_env="$FD_CLONE_DIR/ELK/.env"

  log "Writing ELK environment file: $elk_env"
  run "cat > '$elk_env' <<'EOF'
# Generated by installer on $(date -u +%Y-%m-%dT%H:%M:%SZ)

# Elasticsearch connection
ES_URL=\"${ES_URL}\"
INSECURE=\"${INSECURE}\"
AUTH_METHOD=\"${AUTH_METHOD}\"

# Auth (choose user/pass OR apikey)
ES_USERNAME=\"${ES_USERNAME}\"
ES_PASSWORD=\"${ES_PASSWORD}\"
ES_API_KEY=\"${ES_API_KEY}\"

# What to load
LOAD_ECS=\"${LOAD_ECS}\"
LOAD_COMPONENT=\"${LOAD_COMPONENT}\"
LOAD_ILM=\"${LOAD_ILM}\"
LOAD_INDEX_TEMPLATES=\"${LOAD_INDEX_TEMPLATES}\"
LOAD_INGEST_PIPELINES=\"${LOAD_INGEST_PIPELINES}\"
LOAD_TRANSFORMS=\"${LOAD_TRANSFORMS}\"

#Other options
ECS_VERSION="v9.0.0"
USE_EXISTING_ECS="false"
CONTINUE_ON_ERROR="false"
VERBOSE="true"
EOF"

  # Protect secrets
  run "chmod 600 '$elk_env'"

  # Run load.sh with vars loaded from .env (kept inside subshell)
  # This is consistent with "via environment variables" approach in docs. [1](https://enotspe.github.io/fortinet-2-elasticsearch/installation/storage/elasticsearch/)
  run "bash -lc 'set -a; cd \"$FD_CLONE_DIR/ELK\"; [[ -f .env ]] && source .env; set +a; ./load.sh' | tee -a '$LOG_FILE'"
}


# -----------------------------
# Args
# -----------------------------
usage() {
  cat <<EOF
Usage:
  sudo bash $SCRIPT_NAME [--mode interactive|silent] [--config /path/file.env] [--dry-run]

Examples:
  sudo bash $SCRIPT_NAME --mode interactive
  sudo bash $SCRIPT_NAME --mode silent --config ./fortidragon.env
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mode) MODE="${2:-interactive}"; shift 2;;
      --config) CONFIG_FILE="${2:-}"; shift 2;;
      --dry-run) DRY_RUN="true"; shift 1;;
      -h|--help) usage; exit 0;;
      *) die "Unknown argument: $1";;
    esac
  done
}

interactive_config() {
  log "Interactive configuration started."

  INSTALL_VECTOR="$(prompt_yn "Install and configure Vector?" "$INSTALL_VECTOR")"
  INSTALL_VICTORIA_LOGS="$(prompt_yn "Install and configure VictoriaLogs?" "$INSTALL_VICTORIA_LOGS")"
  INSTALL_ELASTIDRAGON="$(prompt_yn "Run ElastiDragon (Elasticsearch loader) ELK/load.sh?" "$INSTALL_ELASTIDRAGON")"

  FD_CLONE_DIR="$(prompt_val "FortiDragon repo clone directory" "$FD_CLONE_DIR")"
  FD_REPO_URL="$(prompt_val "FortiDragon repo URL" "$FD_REPO_URL")"

  INTERNAL_NETWORKS="$(prompt_val "INTERNAL_NETWORKS JSON array (required)" "$INTERNAL_NETWORKS")"

  FORTIGATE_SYSLOG_UDP_PORT="$(prompt_val "FortiGate SYSLOG UDP port" "$FORTIGATE_SYSLOG_UDP_PORT")"
  FORTIGATE_SYSLOG_TCP_PORT="$(prompt_val "FortiGate SYSLOG TCP port" "$FORTIGATE_SYSLOG_TCP_PORT")"

  VICTORIA_LOGS_ENDPOINT="$(prompt_val "VictoriaLogs endpoint" "$VICTORIA_LOGS_ENDPOINT")"
  ELASTICSEARCH_ENDPOINT="$(prompt_val "Elasticsearch endpoint for Vector sink" "$ELASTICSEARCH_ENDPOINT")"
  ELASTICSEARCH_USER="$(prompt_val "Elasticsearch user" "$ELASTICSEARCH_USER")"
  ELASTICSEARCH_PASS="$(prompt_val "Elasticsearch password" "$ELASTICSEARCH_PASS" true)"

  if [[ "$INSTALL_VICTORIA_LOGS" == "true" ]]; then
    VLOGS_BIN_URL="$(prompt_val "VictoriaLogs tarball URL (required for install)" "$VLOGS_BIN_URL")"
  fi

  if [[ "$INSTALL_ELASTIDRAGON" == "true" ]]; then
    ES_URL="$(prompt_val "ES_URL for ELK/load.sh" "$ES_URL")"
    INSECURE="$(prompt_val "INSECURE (true/false) for ELK/load.sh" "$INSECURE")"
    AUTH_METHOD="$(prompt_val "AUTH_METHOD (user/apikey)" "$AUTH_METHOD")"
    if [[ "$AUTH_METHOD" == "apikey" ]]; then
      ES_API_KEY="$(prompt_val "ES_API_KEY" "$ES_API_KEY" true)"
    else
      ES_USERNAME="$(prompt_val "ES_USERNAME" "$ES_USERNAME")"
      ES_PASSWORD="$(prompt_val "ES_PASSWORD" "$ES_PASSWORD" true)"
    fi
  fi
}

main() {
  parse_args "$@"
  need_root
  detect_os
  install_prereqs

  if [[ "$MODE" == "silent" ]]; then
    [[ -n "$CONFIG_FILE" ]] || die "Silent mode requires --config /path/file.env"
    load_env_file "$CONFIG_FILE"
  else
    interactive_config
  fi

  # Ensure log dir is ready
  mkdir -p "$LOG_DIR"

  log "==== Starting installation (mode=$MODE, dry_run=$DRY_RUN) ===="

  if [[ "$INSTALL_VICTORIA_LOGS" == "true" ]]; then
    install_and_configure_victoria_logs
  else
    log "Skipping VictoriaLogs."
  fi

  if [[ "$INSTALL_VECTOR" == "true" ]]; then
    install_and_configure_vector
  else
    log "Skipping Vector."
  fi

  if [[ "$INSTALL_ELASTIDRAGON" == "true" ]]; then
    install_elastidragon_loader
    sync_fortidragon_vector_configs
    configure_vector_systemd_override
    configure_vector_env
    apply_os_buffering_sysctl
  else
    log "Skipping ElastiDragon loader."
  fi

  write_reinstall_env
  write_summary

  log "==== Completed successfully ===="
  echo
  echo "Done."
  echo " - Summary:        $SUMMARY_FILE"
  echo " - Install log:    $LOG_FILE"
  echo " - Reinstall env:  $REINSTALL_FILE"
}

main "$@"