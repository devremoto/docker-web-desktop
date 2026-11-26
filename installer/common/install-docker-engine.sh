#!/usr/bin/env bash
# Idempotent Docker Engine + Docker Compose installer for Linux and WSL2 distros.
# Used by installer/unix/install.sh (Linux) and installer/windows/Install-DockerWebDesktop.ps1 (WSL2).
#
# Usage: install-docker-engine.sh [--wsl] [--expose-tcp] [--user NAME] [--purge]
#   --wsl         Configure for WSL2 (enable systemd, install keep-alive helpers)
#   --expose-tcp  Also listen on tcp://127.0.0.1:2375 (reachable from Windows via WSL localhost forwarding)
#   --user NAME   Linux user to add to the docker group
#   --purge       Remove Docker Engine and ALL its data (images, containers, volumes)
#
# Exit codes: 0 = ready, 10 = ready but the WSL distro must be restarted (systemd was just enabled)

set -euo pipefail

WSL=0
EXPOSE_TCP=0
PURGE=0
TARGET_USER="${SUDO_USER:-}"
RESTART_REQUIRED=0

while [ $# -gt 0 ]; do
  case "$1" in
    --wsl) WSL=1 ;;
    --expose-tcp) EXPOSE_TCP=1 ;;
    --purge) PURGE=1 ;;
    --user) TARGET_USER="${2:-}"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

log() { printf '  -> %s\n' "$*"; }
ok() { printf '  [OK] %s\n' "$*"; }
warn() { printf '  [!] %s\n' "$*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
  echo "This script must run as root." >&2
  exit 1
fi

if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
fi
OS_ID="${ID:-unknown}"
OS_LIKE="${ID_LIKE:-}"

has_systemd() { [ -d /run/systemd/system ]; }
docker_ready() { command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; }

# ---------------------------------------------------------------- purge
if [ "$PURGE" -eq 1 ]; then
  log "Stopping and removing Docker Engine"
  if has_systemd; then systemctl stop docker docker.socket containerd >/dev/null 2>&1 || true; else service docker stop >/dev/null 2>&1 || true; fi
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get purge -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin \
      docker-compose-plugin docker-ce-rootless-extras docker.io docker-compose-v2 docker-compose >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y --purge >/dev/null 2>&1 || true
    rm -f /etc/apt/sources.list.d/docker.list /etc/apt/keyrings/docker.asc
  elif command -v dnf >/dev/null 2>&1; then
    dnf remove -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null 2>&1 || true
  elif command -v pacman >/dev/null 2>&1; then
    pacman -Rns --noconfirm docker docker-compose docker-buildx >/dev/null 2>&1 || true
  fi
  rm -rf /var/lib/docker /var/lib/containerd /etc/docker /etc/systemd/system/docker.service.d/dwd-tcp.conf
  rm -f /usr/local/bin/dwd-engine-start /usr/local/bin/dwd-keepalive
  ok "Docker Engine removed"
  exit 0
fi

# ---------------------------------------------------------------- WSL: systemd
if [ "$WSL" -eq 1 ]; then
  if ! grep -Eqs '^[[:space:]]*systemd[[:space:]]*=[[:space:]]*true' /etc/wsl.conf; then
    log "Enabling systemd in /etc/wsl.conf"
    touch /etc/wsl.conf
    if grep -Eq '^\[boot\]' /etc/wsl.conf; then
      sed -i -E '/^[[:space:]]*systemd[[:space:]]*=/d' /etc/wsl.conf
      sed -i -E 's/^\[boot\]/[boot]\nsystemd=true/' /etc/wsl.conf
    else
      printf '\n[boot]\nsystemd=true\n' >> /etc/wsl.conf
    fi
    RESTART_REQUIRED=1
  fi
  ok "systemd is configured for WSL"
fi

# ---------------------------------------------------------------- packages
install_apt() {
  export DEBIAN_FRONTEND=noninteractive
  local dist codename
  case "$OS_ID" in
    ubuntu|debian) dist="$OS_ID"; codename="${VERSION_CODENAME:-}" ;;
    *)
      if [[ "$OS_LIKE" == *ubuntu* ]]; then dist=ubuntu; codename="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
      else dist=debian; codename="${VERSION_CODENAME:-}"; fi ;;
  esac
  [ -n "$codename" ] || { warn "Could not detect the distro codename"; return 1; }

  log "Adding the official Docker apt repository ($dist $codename)"
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl >/dev/null
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/$dist/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$dist $codename stable" \
    > /etc/apt/sources.list.d/docker.list

  # Distro packages conflict with Docker CE; removing them keeps /var/lib/docker (images survive).
  local conflicts=()
  for pkg in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
    dpkg -s "$pkg" >/dev/null 2>&1 && conflicts+=("$pkg")
  done
  if [ "${#conflicts[@]}" -gt 0 ]; then
    log "Replacing distro packages: ${conflicts[*]}"
    apt-get remove -y -qq "${conflicts[@]}" >/dev/null
  fi

  log "Installing docker-ce, buildx and compose plugin"
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
}

if docker_ready; then
  ok "Docker $(docker --version | sed 's/^Docker version //') and Compose already installed"
else
  if command -v apt-get >/dev/null 2>&1; then
    install_apt
  elif command -v pacman >/dev/null 2>&1; then
    log "Installing docker with pacman"
    pacman -Sy --noconfirm --needed docker docker-compose docker-buildx >/dev/null
  else
    # Fedora, RHEL, CentOS, SLES, ... : Docker's official convenience script handles the repositories.
    log "Installing Docker with the official get.docker.com script"
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh
    rm -f /tmp/get-docker.sh
  fi
  docker_ready || { warn "Docker or the compose plugin is still missing after installation"; exit 1; }
  ok "Installed $(docker --version)"
fi

# ---------------------------------------------------------------- daemon configuration
OVERRIDE=/etc/systemd/system/docker.service.d/dwd-tcp.conf
DAEMON_CHANGED=0
if [ "$EXPOSE_TCP" -eq 1 ]; then
  if [ -d /etc/systemd/system ] && { has_systemd || [ "$WSL" -eq 1 ]; }; then
    mkdir -p "$(dirname "$OVERRIDE")"
    DESIRED=$'[Service]\nExecStart=\nExecStart=/usr/bin/dockerd -H fd:// -H tcp://127.0.0.1:2375 --containerd=/run/containerd/containerd.sock\n'
    if [ "$(cat "$OVERRIDE" 2>/dev/null)" != "${DESIRED%$'\n'}" ]; then
      printf '%s' "$DESIRED" > "$OVERRIDE"
      DAEMON_CHANGED=1
      log "Docker API will also listen on tcp://127.0.0.1:2375"
    fi
  elif [ ! -f /etc/docker/daemon.json ]; then
    mkdir -p /etc/docker
    printf '{\n  "hosts": ["unix:///var/run/docker.sock", "tcp://127.0.0.1:2375"]\n}\n' > /etc/docker/daemon.json
    DAEMON_CHANGED=1
    log "Docker API will also listen on tcp://127.0.0.1:2375"
  elif ! grep -q '127.0.0.1:2375' /etc/docker/daemon.json; then
    warn "/etc/docker/daemon.json already exists; add tcp://127.0.0.1:2375 to \"hosts\" yourself to expose the API"
  fi
elif [ -f "$OVERRIDE" ]; then
  rm -f "$OVERRIDE"
  DAEMON_CHANGED=1
fi

if [ "$DAEMON_CHANGED" -eq 1 ] && docker info >/dev/null 2>&1; then
  log "Restarting Docker Engine to apply the new configuration"
  if has_systemd; then systemctl daemon-reload && systemctl restart docker; else service docker restart >/dev/null 2>&1 || true; fi
fi

# ---------------------------------------------------------------- docker group
groupadd -f docker
if [ -z "$TARGET_USER" ] && [ "$WSL" -eq 1 ]; then
  TARGET_USER="$(awk -F: '$3==1000 {print $1; exit}' /etc/passwd)"
fi
if [ -n "$TARGET_USER" ] && [ "$TARGET_USER" != "root" ] && id "$TARGET_USER" >/dev/null 2>&1; then
  if id -nG "$TARGET_USER" | tr ' ' '\n' | grep -qx docker; then
    ok "User $TARGET_USER is already in the docker group"
  else
    usermod -aG docker "$TARGET_USER"
    ok "Added $TARGET_USER to the docker group"
  fi
fi

# ---------------------------------------------------------------- helpers
cat > /usr/local/bin/dwd-engine-start <<'EOF'
#!/bin/sh
# Starts Docker Engine (systemd or SysV) and waits until it answers. Installed by Docker Web Desktop.
if docker info >/dev/null 2>&1; then exit 0; fi
if [ -d /run/systemd/system ]; then
  # Give systemd a moment to finish booting right after the distro starts.
  i=0
  while [ $i -lt 20 ]; do
    case "$(systemctl is-system-running 2>/dev/null)" in running|degraded) break ;; esac
    i=$((i+1)); sleep 1
  done
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now containerd docker >/dev/null 2>&1 || systemctl restart docker >/dev/null 2>&1 || true
else
  service docker start >/dev/null 2>&1 || true
fi
i=0
while [ $i -lt 60 ]; do
  docker info >/dev/null 2>&1 && exit 0
  i=$((i+1)); sleep 1
done
echo "Docker Engine did not become ready in 60s" >&2
exit 1
EOF
chmod 0755 /usr/local/bin/dwd-engine-start

if [ "$WSL" -eq 1 ]; then
  cat > /usr/local/bin/dwd-keepalive <<'EOF'
#!/bin/sh
# Keeps this WSL distro (and Docker Engine) running in the background. Installed by Docker Web Desktop.
/usr/local/bin/dwd-engine-start
exec flock -n /run/dwd-keepalive.lock sleep infinity
EOF
  chmod 0755 /usr/local/bin/dwd-keepalive
fi

if [ "$RESTART_REQUIRED" -eq 1 ]; then
  log "The distro must be restarted to boot with systemd"
  exit 10
fi

/usr/local/bin/dwd-engine-start
ok "Docker Engine is running"
