#!/bin/bash
set -Eeuo pipefail

# =========================================================================
# Hermes OCI VPS Guided Installation Script (Rootless Docker Edition)
# Version: 1.7
#
# -------------------------------------------------------------------------
# CONFIGURATION SETTINGS
#   Change USER_ACCOUNT to your account/user name.
#   Change HERMES_BASE_PATH to your preferred installation directory.
#   Change LOG_FILE if you want to store the install log somewhere else.
#   (Optional) export TELEGRAM_BOT_TOKEN="123:ABC..." before running to
#   validate a Telegram bot token at the end of the install.
# =========================================================================

# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
USER_ACCOUNT="ubuntu"
HERMES_BASE_PATH="/home/ubuntu/myApps/hermes"
LOG_FILE="$HERMES_BASE_PATH/$(basename "${0%.*}").log"
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

# -------------------------------------------------------------------------
# GLOBAL HELPERS
# -------------------------------------------------------------------------
# Tee all output to a logfile while keeping it on the terminal.
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

# Log the failing command + line on any unhandled error (errexit).
trap 'rc=$?; echo "[ERROR] Command failed at line $LINENO (exit $rc): $BASH_COMMAND" >&2' ERR

# retry <tries> <delay_seconds> <command...>
# Re-run a flaky command (curl/docker pull) up to <tries> times.
retry() {
  local tries="$1"; shift
  local delay="$1"; shift
  local n=0
  until "$@"; do
    n=$((n + 1))
    if [ "$n" -ge "$tries" ]; then
      echo "    [FAIL] Command failed after $tries attempts: $*" >&2
      return 1
    fi
    echo "    [retry $n/$tries] waiting ${delay}s before retrying: $*"
    sleep "$delay"
  done
  return 0
}

# Append a line to a sysctl drop-in only if not already present (idempotent).
append_sysctl() {
  local file="$1" line="$2"
  if [ -f "$file" ] && grep -qxF "$line" "$file"; then
    return 0
  fi
  echo "$line" | tee -a "$file" >/dev/null
}

# Allow a UFW rule only if not already present (idempotent).
ufw_allow() {
  local rule="$1"
  if ufw status | grep -q "$rule"; then
    return 0
  fi
  ufw allow "$rule"
}

# -------------------------------------------------------------------------
# PRE-FLIGHT
# -------------------------------------------------------------------------
if [ "$EUID" -ne 0 ]; then
  echo "Error: Please run this script as root or with sudo."
  exit 1
fi

echo "===================================================="
echo " Starting Hermes VPS Guided Installation Script "
echo " (Rootless Docker Edition) v1.6 "
echo " Base Path: $HERMES_BASE_PATH "
echo " Log File:  $LOG_FILE "
echo "===================================================="

# -------------------------------------------------------------------------
# PHASE 1: Inspect the VPS
# -------------------------------------------------------------------------
echo "--> Phase 1: Inspecting VPS system resources..."
ARCH=$(uname -m)
OS=$(lsb_release -d 2>/dev/null | cut -f2- || grep PRETTY_NAME /etc/os-release | cut -d= -f2- | tr -d '"' || echo "Linux")
echo "System OS: $OS"
echo "Architecture: $ARCH"
df -h /
free -h

# -------------------------------------------------------------------------
# PHASE 2: Secure the VPS
# -------------------------------------------------------------------------
echo "--> Phase 2: Hardening the VPS & Installing Essential Tools..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get upgrade -y
apt-get install -y --no-install-recommends \
  git curl wget unzip jq tmux htop btop ripgrep build-essential \
  ca-certificates gnupg lsof net-tools ufw fail2ban \
  unattended-upgrades logrotate acl uidmap dbus-user-session \
  slirp4netns fuse-overlayfs openssl

# Clear restrictive OCI iptables/ip6tables templates to prevent UFW conflicts
iptables -P INPUT ACCEPT
iptables -P FORWARD ACCEPT
iptables -P OUTPUT ACCEPT
iptables -F
iptables -X

if command -v ip6tables >/dev/null 2>&1; then
  ip6tables -P INPUT ACCEPT
  ip6tables -P FORWARD ACCEPT
  ip6tables -P OUTPUT ACCEPT
  ip6tables -F
  ip6tables -X
fi

# Persist the clean iptables/ip6tables state so default OCI rules do not reload on reboot
if command -v netfilter-persistent >/dev/null 2>&1; then
  netfilter-persistent save
fi

# Configure Host Firewall via UFW (idempotent)
ufw default deny incoming
ufw default allow outgoing
ufw_allow "OpenSSH"
ufw_allow "80/tcp"
ufw_allow "443/tcp"
ufw_allow "8080/tcp"
ufw_allow "8443/tcp"
ufw --force enable
ufw status verbose

# Configure fail2ban for SSH protection
mkdir -p /etc/fail2ban/jail.d
if [ ! -f /etc/fail2ban/jail.d/sshd.local ]; then
  tee /etc/fail2ban/jail.d/sshd.local >/dev/null <<'EOF'
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
fi
systemctl enable --now fail2ban
systemctl restart fail2ban

# Apply SSH Hardening Drop-in Configuration
mkdir -p /etc/ssh/sshd_config.d
tee /etc/ssh/sshd_config.d/99-agent-vps-hardening.conf >/dev/null <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
X11Forwarding no
MaxAuthTries 4
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
# Validate config before reloading to prevent lockout
sshd -t
systemctl reload ssh 2>/dev/null || systemctl reload sshd

# Enable automatic security upgrades
dpkg-reconfigure -f noninteractive unattended-upgrades
systemctl enable --now unattended-upgrades

# Kernel tuning for rootless Docker (idempotent)
# Allow unprivileged binding to ports starting from 80 (Caddy in rootless mode)
append_sysctl /etc/sysctl.d/99-rootless.conf "net.ipv4.ip_unprivileged_port_start=80"
# Enable user namespaces for Ubuntu compatibility
append_sysctl /etc/sysctl.d/00-local-userns.conf "user.max_user_namespaces=28633"

# Permanently increasing network buffers to 7.5MB for Coddy
# (also helps with large SearXNG result sets and CDP sessions)
append_sysctl /etc/sysctl.d/99-custom-network-buffers.conf "net.core.rmem_max = 7500000"
append_sysctl /etc/sysctl.d/99-custom-network-buffers.conf "net.core.wmem_max = 7500000"

sysctl --system

# -------------------------------------------------------------------------
# PHASE 3: Rootless Docker Engine
# -------------------------------------------------------------------------
echo "--> Phase 3: Setting up Rootless Docker..."

# Stop and disable system-wide Docker if running to avoid conflicts
if systemctl is-active --quiet docker; then
  echo "--> Stopping system-wide Docker daemon..."
  systemctl disable --now docker.service docker.socket
fi

# Create agent user
if ! id "$USER_ACCOUNT" >/dev/null 2>&1; then
  adduser --disabled-password --gecos "Agent Runtime User" "$USER_ACCOUNT"
fi

# Ensure subuid/subgid mapping exists for $USER_ACCOUNT (idempotent)
if ! grep -q "^${USER_ACCOUNT}:" /etc/subuid; then
  echo "${USER_ACCOUNT}:100000:165535" | tee -a /etc/subuid >/dev/null
fi
if ! grep -q "^${USER_ACCOUNT}:" /etc/subgid; then
  echo "${USER_ACCOUNT}:100000:165535" | tee -a /etc/subgid >/dev/null
fi

# Enable lingering for $USER_ACCOUNT so the user-level systemd service starts at boot
loginctl enable-linger "$USER_ACCOUNT"
sleep 1

# Configure AppArmor to allow rootlesskit user namespace (Ubuntu 23.10 / 24.04+)
if [ -d /etc/apparmor.d ]; then
  echo "--> Configuring AppArmor profile for rootlesskit..."
  sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 || true
  append_sysctl /etc/sysctl.conf "kernel.apparmor_restrict_unprivileged_userns=0"
  sysctl --system
  mount -o remount,exec /proc 2>/dev/null || true
  tee /etc/apparmor.d/home.$USER_ACCOUNT.bin.rootlesskit >/dev/null <<EOF
# ref: https://ubuntu.com/blog/ubuntu-23-10-restricted-unprivileged-user-namespaces
abi <abi/4.0>,
include <tunables/global>

/home/$USER_ACCOUNT/bin/rootlesskit flags=(unconfined) {
  userns,

  # Site-specific additions and overrides. See local/README for details.
  include if exists <local/home.$USER_ACCOUNT.bin.rootlesskit>
}
EOF
  if systemctl is-active --quiet apparmor; then
    systemctl restart apparmor.service || service apparmor restart || true
  fi
fi

# Install Rootless Docker (with retry)
echo "--> Installing Rootless Docker Engine..."
retry 3 10 sudo -i -u "$USER_ACCOUNT" env XDG_RUNTIME_DIR="/run/user/$(id -u "$USER_ACCOUNT")" \
  sh -c 'curl -fsSL https://get.docker.com/rootless | sh'

# Add environment variables to $USER_ACCOUNT bashrc (idempotent)
if ! grep -q "DOCKER_HOST" /home/$USER_ACCOUNT/.bashrc; then
  echo 'export PATH=$HOME/bin:$PATH' >> /home/$USER_ACCOUNT/.bashrc
  echo 'export DOCKER_HOST=unix:///run/user/$(id -u)/docker.sock' >> /home/$USER_ACCOUNT/.bashrc
fi

# Install Docker Compose CLI plugin for $USER_ACCOUNT (with retry)
echo "--> Installing Docker Compose CLI plugin..."
sudo -i -u "$USER_ACCOUNT" mkdir -p /home/$USER_ACCOUNT/.docker/cli-plugins
if [ "$ARCH" = "x86_64" ]; then
  COMPOSE_ARCH="x86_64"
elif [ "$ARCH" = "aarch64" ] || [ "$ARCH" = "arm64" ]; then
  COMPOSE_ARCH="aarch64"
else
  COMPOSE_ARCH="$ARCH"
fi
retry 3 10 sudo -i -u "$USER_ACCOUNT" curl -SL \
  "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$COMPOSE_ARCH" \
  -o /home/$USER_ACCOUNT/.docker/cli-plugins/docker-compose
sudo -i -u "$USER_ACCOUNT" chmod +x /home/$USER_ACCOUNT/.docker/cli-plugins/docker-compose

# Start and enable Docker user service
AGENT_UID=$(id -u "$USER_ACCOUNT")
RUN_AGENT="sudo -i -u $USER_ACCOUNT env PATH=/home/$USER_ACCOUNT/bin:/home/$USER_ACCOUNT/.docker/cli-plugins:\$PATH DOCKER_HOST=unix:///run/user/$AGENT_UID/docker.sock XDG_RUNTIME_DIR=/run/user/$AGENT_UID"
$RUN_AGENT systemctl --user daemon-reload
$RUN_AGENT systemctl --user enable --now docker

# -------------------------------------------------------------------------
# PHASE 4: Directories & Volume Permissions
# -------------------------------------------------------------------------
echo "--> Phase 4: Creating persistent directories and fixing volume permissions..."

mkdir -p "$HERMES_BASE_PATH/.hermes" \
         "$HERMES_BASE_PATH/hermes-compose/ssh_keys" \
         "$HERMES_BASE_PATH/hermes-compose/backup" \
         "$HERMES_BASE_PATH/hermes-compose/caddy_data" \
         "$HERMES_BASE_PATH/hermes-compose/caddy_config" \
         "$HERMES_BASE_PATH/hermes-compose/searxng"

# Change ownership of root directories to $USER_ACCOUNT (so rootless docker can read them)
chown -R "$USER_ACCOUNT:$USER_ACCOUNT" "$HERMES_BASE_PATH/.hermes" "$HERMES_BASE_PATH/hermes-compose"
chmod -R 700 "$HERMES_BASE_PATH/.hermes" "$HERMES_BASE_PATH/hermes-compose"

# Fix internal file ownership inside the container namespace using temporary containers
echo "--> Initializing volume mount permissions inside namespace..."
$RUN_AGENT docker pull alpine:latest >/dev/null 2>&1 || true

# /opt/data (.hermes): the Hermes image's stage2 init tries to chown /opt/data
# to user `hermes` (container UID 10000) at startup, and warns + continues when
# it can't (rootless). We do NOT try to predict that UID on the host side,
# because in rootless mode container UID 10000 maps to a different host UID
# (subuid_start + 10000 - 1 = 109999), and guessing wrong leaves files owned by
# `nobody` inside the namespace -> the runtime user can't write lock files:
#   [Errno 13] Permission denied: '/opt/data/.local/state/hermes/gateway-locks/...'
#
# Robust fix: pre-create the lock/state/kanban dirs and make the whole .hermes
# tree world-writable (0777). The `hermes` runtime user (whatever host UID it
# maps to) can then create its advisory locks. The host owner stays $USER_ACCOUNT
# (= container root), which is fine for the setup wizard and dashboard.
#
# Single-line sh -c body (no inline comments) to survive the sudo->env->sh -c
# double-quote wrapping used by $RUN_AGENT.
$RUN_AGENT docker run --rm \
  -v "$HERMES_BASE_PATH/.hermes:/opt/data" \
  alpine sh -c 'mkdir -p /opt/data/.local/state/hermes/gateway-locks /opt/data/kanban; chmod -R 0777 /opt/data 2>/dev/null; exit 0'
echo "    .hermes tree set to 0777 (gateway runtime-writable in rootless mode)."

$RUN_AGENT docker run --rm \
  -v "$HERMES_BASE_PATH/hermes-compose/caddy_data:/data" \
  -v "$HERMES_BASE_PATH/hermes-compose/caddy_config:/config" \
  alpine chown -R 1000:1000 /data /config
# SearXNG: container root (= host $USER_ACCOUNT) owns the dir; the `searx` runtime
# user only needs to READ settings.yml (0644). No 975 chown required.
$RUN_AGENT docker run --rm -v "$HERMES_BASE_PATH/hermes-compose/searxng:/cfg" \
  alpine chmod 0755 /cfg

# -------------------------------------------------------------------------
# PHASE 4b: Tear Down Existing Stack Before Re-Pull (idempotent re-runs)
# -------------------------------------------------------------------------
# On re-runs, previously-started containers (and the compose project) will
# hold port 80/443 and the `hermes-*` names, and `docker compose up -d` would
# either reuse stale containers or fail. Tear everything down first so the
# pulls and subsequent `up -d` start from a clean slate.
echo "--> Phase 4b: Removing any existing Hermes containers/stack..."

# (a) If a compose file already exists, bring the project down cleanly.
if [ -f "$HERMES_BASE_PATH/hermes-compose/docker-compose.yml" ]; then
  echo "    Bringing down existing compose project (if any)..."
  $RUN_AGENT sh -c "cd $HERMES_BASE_PATH/hermes-compose && docker compose down --remove-orphans" 2>/dev/null || true
fi

# (b) Belt-and-suspenders: remove any lingering hermes-* containers by name
#     (covers containers started outside compose, or from an older layout).
EXISTING_CTR="$($RUN_AGENT docker ps -a --format '{{.Names}}' 2>/dev/null | grep -E '^hermes-' || true)"
if [ -n "$EXISTING_CTR" ]; then
  echo "    Removing lingering containers:"
  echo "$EXISTING_CTR" | sed 's/^/      - /'
  # shellcheck disable=SC2086
  $RUN_AGENT docker rm -f $EXISTING_CTR >/dev/null 2>&1 || true
else
  echo "    No existing hermes-* containers found."
fi

# (c) Prune dangling images left from previous pulls (keeps disk usage tidy
#     on OCI's small boot volumes). Only dangling images — in-use images are
#     protected. Non-fatal.
$RUN_AGENT docker image prune -f >/dev/null 2>&1 || true

# -------------------------------------------------------------------------
# PHASE 5: Pull Container Images (with retry)
# -------------------------------------------------------------------------
echo "--> Phase 5: Pulling container images..."
retry 3 10 $RUN_AGENT docker pull nousresearch/hermes-agent:latest
retry 3 10 $RUN_AGENT docker pull searxng/searxng:latest
retry 3 10 $RUN_AGENT docker pull chromedp/headless-shell:latest
retry 3 10 $RUN_AGENT docker pull caddy:latest
retry 3 10 $RUN_AGENT docker pull alpine/git:latest

echo "--> Verifying Hermes image..."
$RUN_AGENT docker run --rm nousresearch/hermes-agent:latest version

# -------------------------------------------------------------------------
# PHASE 6: Interactive Configuration Wizard (idempotent + non-fatal)
# -------------------------------------------------------------------------
echo "--> Phase 6: Interactive Configuration Wizard"
CONFIG_PATH="$HERMES_BASE_PATH/.hermes/config.yaml"

# Skip the wizard on re-runs if a config already exists. `setup` errors out
# (exit 1) when config.yaml is already present, which previously aborted the
# whole install under `set -e`. Treat "already configured" as success.
if [ -s "$CONFIG_PATH" ]; then
  echo "    [SKIP] Found existing $CONFIG_PATH — wizard already completed."
  echo "           To reconfigure, delete it and re-run: rm '$CONFIG_PATH'"
else
  if [ -t 0 ] && [ -t 1 ]; then
    echo "    Launching interactive setup. Follow the on-screen prompts to"
    echo "    configure your model, messaging, and tools."
    # Route wizard I/O straight to the controlling tty so `docker run -it`
    # works even though stdout is being teed to the logfile.
    # Wrapped in `|| true` so a wizard failure or Ctrl-C does NOT abort the
    # install — the user can finish configuration later.
    $RUN_AGENT docker run -it --rm \
      -v "$HERMES_BASE_PATH/.hermes:/opt/data" \
      nousresearch/hermes-agent:latest setup </dev/tty >/dev/tty 2>&1 || true
  else
    echo "    [WARN] No interactive TTY detected (stdin/stdout not a terminal)."
    echo "           Skipping the interactive setup wizard for this run."
    echo "           To configure manually later, run:"
    echo "             sudo -u $USER_ACCOUNT DOCKER_HOST=unix:///run/user/$AGENT_UID/docker.sock \\"
    echo "               docker run -it --rm -v $HERMES_BASE_PATH/.hermes:/opt/data \\"
    echo "               nousresearch/hermes-agent:latest setup"
  fi
fi

# -------------------------------------------------------------------------
# PHASE 7: Generate Secrets & Configuration Files
# -------------------------------------------------------------------------
echo "--> Phase 7: Generating secrets, compose stack, and service configs..."

DASH_USER="hermes"
DASH_PASS="$(openssl rand -base64 24 | tr -d '\n')"
DASH_HASH="$($RUN_AGENT docker run --rm caddy caddy hash-password --plaintext "$DASH_PASS")"

# Generate dashboard basic_auth password hash (required for 0.0.0.0 binding)
DASH_AUTH_HASH="$($RUN_AGENT docker run --rm -v "$HERMES_BASE_PATH/.hermes:/opt/data" nousresearch/hermes-agent:latest python -c \
  "from plugins.dashboard_auth.basic import hash_password; print(hash_password('$DASH_PASS'))" 2>/dev/null | tail -1)"

# Secrets for the new services
SEARXNG_SECRET="$(openssl rand -hex 32)"
CHROMIUM_TOKEN="$(openssl rand -hex 24)"

# Store all credentials in a root-only file for reference
mkdir -p /root/hermes-dashboard
{
  printf 'Dashboard username: %s\n' "$DASH_USER"
  printf 'Dashboard password: %s\n' "$DASH_PASS"
  printf 'SearXNG secret_key: %s\n' "$SEARXNG_SECRET"
  printf 'Chromium (CDP) token: %s\n' "$CHROMIUM_TOKEN"
} > /root/hermes-dashboard/credentials.txt
chmod 600 /root/hermes-dashboard/credentials.txt

# Add dashboard basic_auth to config.yaml (required for dashboard to bind 0.0.0.0)
# This allows Caddy (reverse proxy) to reach the dashboard over hermes-net
DASH_CONFIG_SECTION=$(cat <<DASHEOF

dashboard:
  basic_auth:
    username: $DASH_USER
    password_hash: $DASH_AUTH_HASH
DASHEOF
)
# Append dashboard config if not already present
if ! grep -q "^dashboard:" "$HERMES_BASE_PATH/.hermes/config.yaml" 2>/dev/null; then
  echo "$DASH_CONFIG_SECTION" >> "$HERMES_BASE_PATH/.hermes/config.yaml"
fi

# --- SearXNG settings.yml -------------------------------------------------
# JSON format enabled so the Hermes agent can consume search results
# programmatically. Limiter/Redis disabled for a dependency-free deploy.
tee "$HERMES_BASE_PATH/hermes-compose/searxng/settings.yml" >/dev/null <<EOF
use_default_settings: true

general:
  debug: false
  instance_name: "Hermes SearXNG"

search:
  safe_search: 0
  autocomplete: ""
  default_lang: "en"
  formats:
    - html
    - json

server:
  secret_key: "${SEARXNG_SECRET}"
  bind_address: "0.0.0.0"
  port: 8081
  limiter: false
  image_proxy: true
  method: "POST"

ui:
  static_use_hash: true

redis:
  url: false

botdetection:
  ip_limit:
    limiter: false
  trusted_proxies:
    - 127.0.0.0/8
    - 172.16.0.0/12
    - 10.0.0.0/8

outgoing:
  request_timeout: 6.0
  max_request_timeout: 15.0
  useragent_suffix: ""

engines:
  - name: ahmia
    inactive: true
  - name: torch
    inactive: true
  - name: startpage
    engine: startpage
    shortcut: sp
    disabled: true
  - name: brave
    engine: brave
    disabled: true
  - name: startpage
    engine: startpage
    disabled: true
  - name: duckduckgo
    engine: duckduckgo
    disabled: false
  - name: wikipedia
    engine: wikipedia
    disabled: false
EOF
chmod 0644 "$HERMES_BASE_PATH/hermes-compose/searxng/settings.yml"

# --- SearXNG limiter.toml -------------------------------------------------
tee "$HERMES_BASE_PATH/hermes-compose/searxng/limiter.toml" >/dev/null <<EOF
[botdetection]
trusted_proxies = [
    "127.0.0.1",
    "172.16.0.0/12",
    "10.0.0.0/8"
]

[botdetection.ip_lists]
pass_ip = [
    "127.0.0.1",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "10.0.0.0/8"
]
EOF
chmod 0644 "$HERMES_BASE_PATH/hermes-compose/searxng/limiter.toml"

# --- Docker Compose stack -------------------------------------------------
# All app services share `hermes-net` so they resolve each other by name:
#   hermes  -> http://searxng:8081  (search) , ws://chromium:9222  (CDP)
#   caddy   -> http://dashboard:9119
# Backup has no inter-service dependency and stays on the default network.
tee "$HERMES_BASE_PATH/hermes-compose/docker-compose.yml" >/dev/null <<EOF
services:
  hermes:
    image: nousresearch/hermes-agent:latest
    container_name: hermes-gateway
    restart: unless-stopped
    command: gateway run
    volumes:
      - $HERMES_BASE_PATH/.hermes:/opt/data
    environment:
      AGENT_BROWSER_ARGS: "--no-sandbox,--disable-dev-shm-usage"
    ports:
      - "127.0.0.1:8642:8642"
    networks:
      - hermes-net
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

  dashboard:
    image: nousresearch/hermes-agent:latest
    container_name: hermes-dashboard
    restart: unless-stopped
    # NOTE: Binding to 0.0.0.0 is required so Caddy (running in a separate container
    # on hermes-net) can reach the dashboard via its container LAN IP (e.g. 172.18.0.5).
    # The dashboard's built-in OAuth auth gate is bypassed by --insecure, so no separate
    # auth-provider plugin is needed. Caddy enforces HTTP basicauth (DASH_USER/DASH_HASH
    # in Caddyfile), making Caddy the auth boundary.
    command: dashboard --host 0.0.0.0 --port 9119 --no-open --skip-build --insecure
    volumes:
      - $HERMES_BASE_PATH/.hermes:/opt/data
    environment:
      - GATEWAY_HEALTH_URL=http://hermes:8642
    depends_on:
      - hermes
    networks:
      - hermes-net
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

  searxng:
    image: searxng/searxng:latest
    container_name: hermes-searxng
    restart: unless-stopped
    volumes:
      - $HERMES_BASE_PATH/hermes-compose/searxng:/etc/searxng:rw
    environment:
      - SEARXNG_BASE_URL=http://searxng:8081/
      # Fix the rootless docker container chown permission error
      - SEARXNG_NO_CHOWN=1
      # Fix the header warning by disabling the internal limiter plugin (trust all incoming traffic)
      #- SEARXNG_SETTINGS_TEMPLATE
      #- LIMITER=false
      - BIND_ADDRESS=0.0.0.0
    #cap_drop:
    #  - ALL
    cap_add:
      - CHOWN
      - SETGID
    security_opt:
      - no-new-privileges:true
    networks:
      - hermes-net
    healthcheck:
      test: ["CMD-SHELL", "python3 -c \"import urllib.request;urllib.request.urlopen('http://127.0.0.1:8081/')\" 2>/dev/null || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 30s
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

  chromium:
    image: chromedp/headless-shell:latest
    container_name: hermes-chromium
    restart: unless-stopped
    shm_size: 1g
    command:
      - "--no-sandbox"
      - "--use-gl=angle"
      - "--use-angle=swiftshader"
      - "--disable-dev-shm-usage"
      - "--disable-gpu"
      - "--remote-debugging-address=0.0.0.0"
      - "--remote-debugging-port=9223"
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    networks:
      - hermes-net
    healthcheck:
      test: ["CMD-SHELL", "wget -q -O- http://127.0.0.1:9222/json/version >/dev/null 2>&1 || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 20s
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

  caddy:
    image: caddy:latest
    container_name: hermes-reverse-proxy
    restart: unless-stopped
    ports:
      - "8080:8080"
      - "8443:8443"
    volumes:
      - $HERMES_BASE_PATH/hermes-compose/Caddyfile:/etc/caddy/Caddyfile
      - $HERMES_BASE_PATH/hermes-compose/certs:/etc/caddy/certs:ro
      - $HERMES_BASE_PATH/hermes-compose/caddy_data:/data
      - $HERMES_BASE_PATH/hermes-compose/caddy_config:/config
    depends_on:
      - dashboard
    networks:
      - hermes-net
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

  backup:
    image: alpine/git:latest
    container_name: hermes-backup
    restart: unless-stopped
    volumes:
      - $HERMES_BASE_PATH/.hermes:/opt/data
      - $HERMES_BASE_PATH/hermes-compose/backup:/backup
      - $HERMES_BASE_PATH/hermes-compose/backup.sh:/backup.sh:ro
      - $HERMES_BASE_PATH/hermes-compose/ssh_keys:/root/.ssh:ro
    entrypoint: ["/bin/sh", "-c", "while true; do /backup.sh; sleep 3600; done"]
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

networks:
  hermes-net:
    driver: bridge
EOF

# --- Generate self-signed TLS certificates ----------------------------------
# Let's Encrypt doesn't issue certs for IP addresses, so we generate
# self-signed certs for use with https://<IP>:8443
# These are used ONLY when accessing via raw server IP. If you have a domain,
# update the Caddyfile tls directive to use: tls {email} for Let's Encrypt.

CERT_DIR="$HERMES_BASE_PATH/hermes-compose/certs"
mkdir -p "$CERT_DIR"

# Only generate if certs don't already exist (preserves existing certs on re-runs)
if [ ! -f "$CERT_DIR/server.crt" ] || [ ! -f "$CERT_DIR/server.key" ]; then
  SERVER_IP="$(hostname -I | awk '{print $1}')"
  echo " Generating self-signed TLS certificate for $SERVER_IP..."

  # Try with -addext (OpenSSL 1.1.1+), fall back without it
  if openssl req -x509 -nodes -newkey rsa:2048 \
    -keyout "$CERT_DIR/server.key" \
    -out "$CERT_DIR/server.crt" \
    -days 3650 \
    -subj "/C=US/ST=California/L=San Francisco/O=Hermes AI/OU=Dev/CN=${SERVER_IP}" \
    -addext "subjectAltName=IP:${SERVER_IP}" 2>/dev/null; then
    echo " Certificate generated successfully."
  elif openssl req -x309 -nodes -newkey rsa:2048 \
    -keyout "$CERT_DIR/server.key" \
    -out "$CERT_DIR/server.crt" \
    -days 3650 \
    -subj "/C=US/ST=California/L=San Francisco/O=Hermes AI/OU=Dev/CN=${SERVER_IP}" 2>/dev/null; then
    echo " Certificate generated (without SAN — older OpenSSL)."
  else
    echo " WARNING: Certificate generation failed. Generating fallback certificate..."
    openssl req -x509 -nodes -newkey rsa:2048 \
      -keyout "$CERT_DIR/server.key" \
      -out "$CERT_DIR/server.crt" \
      -days 3650 \
      -subj "/CN=hermes-dashboard" 2>/dev/null
  fi

  chmod 644 "$CERT_DIR/server.crt"
  chmod 600 "$CERT_DIR/server.key"
  echo " TLS certificate ready at $CERT_DIR/"
else
  echo " TLS certificate already exists, skipping generation."
fi

# --- Caddyfile (IP-only / self-signed TLS default) ------------------------
# DASH_USER and DASH_HASH expand at write time. SearXNG/Chromium are kept
# internal-only (reachable over hermes-net, not published). Uncomment the
# blocks below to expose them publicly behind Caddy + basicauth if desired.
tee "$HERMES_BASE_PATH/hermes-compose/Caddyfile" >/dev/null <<EOF
{
  servers {
    trusted_proxies static private_ranges
  }
}

# HTTP redirect - port 8080
http://:8080 {
  redir https://:8443{uri} permanent
}

# HTTPS - port 8443
https://:8443 {
  tls /etc/caddy/certs/server.crt /etc/caddy/certs/server.key
  basic_auth {
    ${DASH_USER} ${DASH_HASH}
  }

  handle_path /search* {
    reverse_proxy searxng:8081
  }

  handle {
    reverse_proxy dashboard:9119 {
      header_up Host {host}
    }
  }

  header {
    Strict-Transport-Security "max-age=31536000; includeSubDomains"
    X-Content-Type-Options "nosniff"
    X-Frame-Options "DENY"
    Referrer-Policy "no-referrer"
  }
}

# --- Optional: expose SearXNG at /search (uncomment to enable) ------------
# :443 {
#   tls internal
#   basicauth {
#     ${DASH_USER} ${DASH_HASH}
#   }
#   reverse_proxy searxng:8081
# }
#
# --- Optional: expose headless Chromium CDP (uncomment to enable) ---------
# NOTE: exposing CDP publicly is risky; restrict basicauth + source IPs.
# :443 {
#   tls internal
#   basicauth {
#     ${DASH_USER} ${DASH_HASH}
#   }
#   reverse_proxy chromium:9222
# }
EOF

# --- Backup Script (single-quoted EOF — variables must not expand now) -----
tee "$HERMES_BASE_PATH/hermes-compose/backup.sh" >/dev/null <<'EOF'
#!/bin/sh
set -eu

SRC="/opt/data"
DST="/backup"

cd "$DST"
if [ ! -d .git ]; then
  git init
  git branch -M main
  git config user.name "Hermes Backup Bot"
  git config user.email "hermes-backup@localhost"
fi

# Clean old copies of backed-up files/dirs
rm -rf config.yaml SOUL.md cron memories skills

# Copy only safe files
[ -f "$SRC/config.yaml" ] && cp "$SRC/config.yaml" .
[ -f "$SRC/SOUL.md" ]     && cp "$SRC/SOUL.md" .
[ -d "$SRC/cron" ]        && cp -r "$SRC/cron" .
[ -d "$SRC/memories" ]    && cp -r "$SRC/memories" .
[ -d "$SRC/skills" ]      && cp -r "$SRC/skills" .

git add .
if ! git diff --cached --quiet; then
  git commit -m "Hermes backup: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
else
  echo "No Hermes backup changes to commit."
fi

if git remote get-url origin >/dev/null 2>&1; then
  git push
else
  echo "No GitHub remote configured yet; local backup is complete."
fi
EOF

# --- SSH config for the backup container (uses deploy key for GitHub) -----
tee "$HERMES_BASE_PATH/hermes-compose/ssh_keys/config" >/dev/null <<'EOF'
Host github.com
  HostName github.com
  User git
  IdentityFile /root/.ssh/id_ed25519
  IdentitiesOnly yes
  StrictHostKeyChecking no
EOF

# Finalize file permissions for host configuration files.
#
# Ownership strategy (rootless mode):
#   - All of $HERMES_BASE_PATH is owned by $USER_ACCOUNT (host) = container
#     root in the rootless user namespace. This is correct for the setup
#     wizard, dashboard, caddy, and backup (all run as container root).
#   - We do NOT chown to a guessed runtime UID (e.g. 10000). In rootless mode
#     container UID 10000 maps to a DIFFERENT host UID (subuid_start + 9999 =
#     109999), so host-side `chown 10000` would make the files owned by
#     `nobody` inside the namespace and the runtime user couldn't write them.
#     The Hermes stage2 init attempts its own chown to `hermes` (10000) and
#     gracefully continues when it fails — that warning is expected/harmless.
#
# Permission strategy:
#   - compose/caddy/backup dirs: 0700 (container root only).
#   - .hermes (/opt/data): the gateway drops to a non-root user (via s6-overlay)
#     and must WRITE advisory lock files to .local/state/.../gateway-locks/ and
#     kanban/.dispatcher.lock. Since we can't predict the mapped host UID, we
#     make the entire .hermes tree 0777 (world-writable). Done INSIDE the
#     container namespace so the rootless mapping is respected.
#   - searxng/: 0755 dir + 0644 settings.yml (the `searx` runtime user reads it).
chown -R "$USER_ACCOUNT:$USER_ACCOUNT" "$HERMES_BASE_PATH"
chmod -R 700 "$HERMES_BASE_PATH"
chmod 0755 "$HERMES_BASE_PATH/hermes-compose/searxng"
chmod 0644 "$HERMES_BASE_PATH/hermes-compose/searxng/settings.yml"
chmod 750 "$HERMES_BASE_PATH/hermes-compose/backup.sh"
chmod 600 "$HERMES_BASE_PATH/hermes-compose/ssh_keys/config"

# Make the .hermes data tree world-writable (0777) INSIDE the container
# namespace, so the gateway's dropped runtime user can create its lock files
# regardless of the host-UID mapping. Single-line sh -c body (no inline
# comments) to survive the sudo->env->sh -c quote-wrapping layers.
$RUN_AGENT docker run --rm -v "$HERMES_BASE_PATH/.hermes:/opt/data" \
  alpine sh -c 'mkdir -p /opt/data/.local/state/hermes/gateway-locks /opt/data/kanban; chmod -R 0777 /opt/data 2>/dev/null; exit 0'
echo "    .hermes tree set to 0777 (gateway runtime-writable in rootless mode)."
echo "    (Hermes stage2 'chown /opt/data failed' warning is expected/harmless.)"

# -------------------------------------------------------------------------
# PHASE 8: Launch the Stack
# -------------------------------------------------------------------------
echo "--> Phase 8: Starting the Docker Compose stack..."

# Pre-flight: flush Telegram long-poll sessions before starting the gateway.
# A previous gateway process (e.g. from a prior run, or `setup` wizard) can
# leave a lingering getUpdates long-poll open on Telegram's side. If we start
# a new gateway immediately, both instances fight over getUpdates and Telegram
# returns "Conflict: terminated by other getUpdates request". Calling
# getUpdates with offset=-1 drains the pending update queue and lets the old
# session expire, so the new gateway starts cleanly.
TG_TOKEN_PRE="${TELEGRAM_BOT_TOKEN:-}"
if [ -n "$TG_TOKEN_PRE" ]; then
  echo "    Flushing prior Telegram getUpdates session (offset=-1)..."
  curl -fsS --max-time 15 \
    "https://api.telegram.org/bot${TG_TOKEN_PRE}/getUpdates?offset=-1&timeout=0" \
    >/dev/null 2>&1 || true
  # Give Telegram a moment to release the previous long-poll handle.
  sleep 3
else
  echo "    [INFO] No TELEGRAM_BOT_TOKEN set; skipping Telegram session flush."
  echo "           If you see 'Conflict: terminated by other getUpdates request'"
  echo "           in gateway logs, either wait ~20s or set TELEGRAM_BOT_TOKEN"
  echo "           and re-run (idempotent) so the script can flush it for you."
fi

$RUN_AGENT sh -c "cd $HERMES_BASE_PATH/hermes-compose && docker compose up -d"

echo "--> Waiting for services to settle..."
sleep 10

echo "--> Stack status:"
$RUN_AGENT sh -c "cd $HERMES_BASE_PATH/hermes-compose && docker compose ps"

# Verify the gateway actually acquired its Telegram platform (not just running).
# Catches the permission-denied-on-lockfile failure mode early so it surfaces
# at install time instead of silently in logs.
echo "--> Checking gateway platform status..."
sleep 8  # give the gateway time to attempt platform init
GW_LOGS="$($RUN_AGENT docker logs hermes-gateway --since 1m 2>&1 || true)"
if echo "$GW_LOGS" | grep -q "Permission denied"; then
  echo "    [FAIL] Gateway hit a permission-denied error:"
  echo "$GW_LOGS" | grep -i "permission denied" | sed 's/^/      /' | head -n5
  echo "      -> The runtime UID can't write to /opt/data. Verify HERMES_RUN_UID"
  echo "         matches the gateway's dropped user, and that the lock dirs are 0777."
elif echo "$GW_LOGS" | grep -q "no connected platforms"; then
  echo "    [WARN] Gateway started with no connected platforms. Recent log:"
  echo "$GW_LOGS" | grep -iE "platform|telegram|error" | sed 's/^/      /' | tail -n5
else
  echo "    [OK] Gateway started without lock/permission errors."
fi

# -------------------------------------------------------------------------
# PHASE 9: Verify Inter-Container Connectivity on hermes-net
# -------------------------------------------------------------------------
echo "--> Phase 9: Verifying inter-container connectivity on hermes-net..."
NET_NAME="$($RUN_AGENT docker network ls --format '{{.Name}}' | grep -E 'hermes[-_]net' | head -n1 || true)"
if [ -z "$NET_NAME" ]; then
  echo "    [WARN] Could not locate the hermes-net network; skipping connectivity test."
else
  echo "    Using network: $NET_NAME"

  # --- Gateway & SearXNG (single-shot, with HTTP status codes) ---
  $RUN_AGENT docker run --rm --network "$NET_NAME" alpine sh -c 'echo "    - hermes (gateway):"; code=$(wget -S -O /dev/null "http://hermes:8642/" 2>&1 | sed -n "s/.*HTTP\/[0-9.]* \([0-9]*\).*/\1/p" | head -1); [ -n "$code" ] && echo "      reachable (HTTP $code)" || echo "      no-health-endpoint (non-fatal)"; echo "    - searxng:"; code=$(wget -S -O /dev/null "http://searxng:8081/" 2>&1 | sed -n "s/.*HTTP\/[0-9.]* \([0-9]*\).*/\1/p" | head -1); case "$code" in 200|301|302|403) echo "      OK (HTTP $code)";; *) echo "      FAIL (HTTP ${code:-none})";; esac'

  # --- Chromium CDP (retry loop: headless-shell can take 15-30s to bind) ---
  echo "    - chromium (CDP): probing http://chromium:9222/json/version (up to 5 tries)..."
  CDP_OK=0
  for attempt in 1 2 3 4 5; do
    CDP_CODE="$($RUN_AGENT docker run --rm --network "$NET_NAME" alpine sh -c 'code=$(wget -S -O /dev/null "http://chromium:9222/json/version" 2>&1 | sed -n "s/.*HTTP\/[0-9.]* \([0-9]*\).*/\1/p" | head -1); echo "${code:-none}"')"
    if [ "$CDP_CODE" = "200" ]; then
      echo "      OK (HTTP 200 on attempt $attempt)"
      CDP_OK=1
      break
    fi
    echo "      attempt $attempt: HTTP $CDP_CODE — waiting 5s..."
    sleep 5
  done

  if [ "$CDP_OK" -ne 1 ]; then
    echo "      [FAIL] Chromium CDP not reachable after 5 attempts (last HTTP $CDP_CODE)."
    echo "      Diagnostics:"
    echo "        Container state:"
    $RUN_AGENT docker ps -a --filter "name=hermes-chromium" --format '          {{.Names}}: {{.Status}}'
    echo "        Recent chromium logs:"
    $RUN_AGENT docker logs hermes-chromium --tail 15 2>&1 | sed 's/^/          /' || true
    echo "      Possible causes:"
    echo "        - headless-shell still starting (increase wait),"
    echo "        - missing /dev/shm (shm_size set to 1g — verify),"
    echo "        - rootless seccomp/AppArmor blocking the sandbox (--no-sandbox is set)."
  fi
fi

# -------------------------------------------------------------------------
# PHASE 10: Telegram Connectivity Test
# -------------------------------------------------------------------------
echo "--> Phase 10: Testing Telegram API connectivity..."
TG_TOKEN="${TELEGRAM_BOT_TOKEN:-}"

# (1) General HTTPS reachability of the Telegram API from the VPS
TG_CODE="$(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' https://api.telegram.org/ || true)"
if [ -n "$TG_CODE" ] && [ "$TG_CODE" != "000" ]; then
  echo "    [OK]   api.telegram.org reachable (HTTP $TG_CODE)."
else
  echo "    [WARN] Could not reach api.telegram.org — check egress/firewall (TCP 443)."
fi

# (2) Optional bot token validation (getMe) if a token was provided
if [ -n "$TG_TOKEN" ]; then
  if TG_ME="$(curl -fsS --max-time 15 "https://api.telegram.org/bot${TG_TOKEN}/getMe")"; then
    TG_USER="$(printf '%s' "$TG_ME" | jq -r '.result.username // "unknown"')"
    echo "    [OK]   Bot token valid: @${TG_USER}"
  else
    echo "    [FAIL] Bot token rejected by Telegram (getMe failed)."
  fi
else
  echo "    [INFO] No TELEGRAM_BOT_TOKEN set; skipped bot validation."
  echo "           To validate a token, re-run: TELEGRAM_BOT_TOKEN=123:ABC ./\"$(basename "$0")\""
  echo "           (the script is idempotent and safe to re-run)"
fi

# -------------------------------------------------------------------------
# DONE
# -------------------------------------------------------------------------
echo ""
echo "===================================================="
echo " Deployment Complete at $HERMES_BASE_PATH "
echo " Dashboard User: $DASH_USER "
echo " Dashboard Pass: $DASH_PASS "
echo " SearXNG (internal): http://searxng:8081  (JSON: ?format=json)"
echo " Chromium  (internal): ws://chromium:9222 (CDP /devtools)"
echo " Credentials saved to: /root/hermes-dashboard/credentials.txt"
echo " Install log:          $LOG_FILE"
echo "===================================================="
echo ""
echo "NEXT STEPS & OCI VPS RECOMMENDATIONS:"
echo "  1. Open Ports in OCI Console (VCN Security List) - CRITICAL:"
echo "     - Oracle Cloud console -> Networking -> Virtual Cloud Networks -> your VCN."
echo "     - Security Lists -> Default Security List -> Add Ingress Rule:"
echo "         Source CIDR: 0.0.0.0/0"
echo "         IP Protocol: TCP"
echo "         Destination Port Range: 8080,8443"
echo "         Description: Allow HTTP and HTTPS traffic (rootless Docker ports)"
echo ""
echo "  2. Prevent SSH Timeout Disconnects:"
echo "     - OCI routers drop idle TCP connections after 10-15 minutes."
echo "     - In your local ~/.ssh/config:"
echo "         Host *"
echo "           ServerAliveInterval 60"
echo "           ServerAliveCountMax 3"
echo ""
echo "  3. Generate/update a deploy key for GitHub backups:"
echo "          sudo -u $USER_ACCOUNT ssh-keygen -t ed25519 -C 'hermes backup deploy key' \\"
echo "          -f $HERMES_BASE_PATH/hermes-compose/ssh_keys/id_ed25519 -N ''"
echo ""
echo "     Add the public key to your GitHub repo:"
echo "          Settings -> Deploy keys -> Add deploy key (enable 'Allow write access')"
echo ""
echo "     Connect the backup container to your GitHub repo (replace OWNER/REPO):"
echo "          $RUN_AGENT sh -c 'cd $HERMES_BASE_PATH/hermes-compose/backup && git remote add origin git@github.com:OWNER/REPO.git && git push -u origin main'"
echo ""
echo "  4. Access the dashboard:"
echo "     Open your browser and navigate to: https://<your-vps-ip>:8443"
echo "     Dashboard login:"
echo "     Username: $DASH_USER"
echo "     Password: $DASH_PASS"
echo ""
echo "  5. Run 'hermes doctor --fix' from the dashboard terminal to auto-detect and fix common issues."
echo "     *** You must run 'source ~/.bashrc' to apply all hermes doctor fixes"
echo ""
echo "  6. After running 'hermes setup' and configuring a Telegram platform, restart hermes-gateway:"
echo "          $RUN_AGENT sh -c 'cd $HERMES_BASE_PATH/hermes-compose && docker compose restart hermes'"
echo "     Re-test Telegram connectivity (optionally with a bot token):"
echo "          TELEGRAM_BOT_TOKEN=123:ABC sudo -E bash $(basename "$0")"
echo "          (idempotent — safe to re-run any time)"
echo ""
echo "  7. Run health checks:"
echo "     $RUN_AGENT docker exec -it hermes-gateway hermes doctor"
echo "     $RUN_AGENT sh -c 'cd $HERMES_BASE_PATH/hermes-compose && docker compose ps'"
echo "     $RUN_AGENT docker logs hermes-searxng --tail 50"
echo "     $RUN_AGENT docker logs hermes-chromium --tail 50"
echo "     $RUN_AGENT docker logs hermes-gateway --tail 50"
echo "     $RUN_AGENT docker logs hermes-dashboard --tail 50"