#!/usr/bin/env bash
# Docker Web Desktop - guided, idempotent installer for Linux and macOS (no Docker Desktop).
#   Linux : Docker Engine + Compose plugin from Docker's official repositories (systemd service)
#   macOS : Colima (lightweight VM) + docker CLI + compose/buildx plugins from Homebrew
# Then builds/starts the app and adds a launcher. Safe to run again: finished steps are skipped.
#
# Usage: ./install.sh [--yes] [--skip-app] [--no-launch] [--uninstall]

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ENGINE_SCRIPT="$REPO_ROOT/installer/common/install-docker-engine.sh"
APP_NAME="Docker Web Desktop"
FRONTEND_URL="http://localhost:5174"
ASSUME_YES=0
SKIP_APP=0
NO_LAUNCH=0
UNINSTALL=0

for arg in "$@"; do
  case "$arg" in
    -y|--yes|--unattended) ASSUME_YES=1 ;;
    --skip-app) SKIP_APP=1 ;;
    --no-launch) NO_LAUNCH=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [ -t 1 ]; then C_CYAN=$'\033[36m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_OFF=$'\033[0m'
else C_CYAN=''; C_GREEN=''; C_YELLOW=''; C_RED=''; C_OFF=''; fi
STEP=0
TOTAL=4
[ "$(uname -s)" = Darwin ] && TOTAL=5 # macOS has an extra engine-start step
step() { STEP=$((STEP+1)); printf '\n%s[%d/%d] %s%s\n' "$C_CYAN" "$STEP" "$TOTAL" "$*" "$C_OFF"; }
ok() { printf '  %s[OK]%s %s\n' "$C_GREEN" "$C_OFF" "$*"; }
info() { printf '  %s\n' "$*"; }
warn() { printf '  %s[!]%s %s\n' "$C_YELLOW" "$C_OFF" "$*"; }
die() { printf '\n  %s[ERROR]%s %s\n  Fix the problem and run the installer again - it continues where it stopped.\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }

confirm() { # confirm "question" [default y|n]
  local default="${2:-y}" hint answer
  [ "$ASSUME_YES" -eq 1 ] && { [ "$default" = y ]; return; }
  if [ "$default" = y ]; then hint='[Y/n]'; else hint='[y/N]'; fi
  while true; do
    read -r -p "  $1 $hint " answer </dev/tty || answer=''
    answer="$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')"
    case "$answer" in
      '') [ "$default" = y ]; return ;;
      y|yes|s|sim) return 0 ;;
      n|no|nao) return 1 ;;
    esac
  done
}

OS="$(uname -s)"
IS_WSL=0
if [ "$OS" = Linux ] && grep -qi microsoft /proc/version 2>/dev/null; then IS_WSL=1; fi

SUDO=''
if [ "$(id -u)" -ne 0 ]; then
  if [ "$OS" = Linux ]; then
    command -v sudo >/dev/null 2>&1 || die "sudo is required (or run this installer as root)."
    SUDO='sudo'
  fi
fi

DOCKER=(docker)
pick_docker_cmd() {
  # Right after being added to the docker group the current session cannot use the socket yet.
  if docker info >/dev/null 2>&1; then DOCKER=(docker)
  elif [ -n "$SUDO" ] && $SUDO docker info >/dev/null 2>&1; then DOCKER=($SUDO docker)
  else return 1; fi
}

wait_for_url() { # wait_for_url url seconds
  local deadline=$(( $(date +%s) + $2 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    curl -fsS -o /dev/null --max-time 3 "$1" 2>/dev/null && return 0
    sleep 3
  done
  return 1
}

open_url() {
  if [ "$OS" = Darwin ]; then open "$1"
  elif [ "$IS_WSL" -eq 1 ] && command -v cmd.exe >/dev/null 2>&1; then cmd.exe /c start "" "$1" >/dev/null 2>&1 || true
  elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$1" >/dev/null 2>&1 || true
  fi
}

LINUX_DESKTOP_FILE="$HOME/.local/share/applications/docker-web-desktop.desktop"
MAC_LAUNCHER="$HOME/Applications/$APP_NAME.command"

# ---------------------------------------------------------------- uninstall
if [ "$UNINSTALL" -eq 1 ]; then
  printf '%s%s - uninstall%s\n' "$C_CYAN" "$APP_NAME" "$C_OFF"
  info "Stops the app containers and removes the launcher. Docker itself is kept."
  confirm "Continue?" y || exit 0
  if pick_docker_cmd; then (cd "$REPO_ROOT" && "${DOCKER[@]}" compose down --remove-orphans) || true; fi
  rm -f "$LINUX_DESKTOP_FILE" "$MAC_LAUNCHER"
  ok "$APP_NAME was removed (the project folder was not deleted)."
  exit 0
fi

printf '\n%s  ==============================================\n     %s - setup (%s)\n  ==============================================%s\n' \
  "$C_CYAN" "$APP_NAME" "$OS" "$C_OFF"
info "Installs Docker Engine + Docker Compose (no Docker Desktop) and starts the app."
info "Safe to run again: steps that are already done are skipped."
confirm "Continue?" y || exit 0

# ---------------------------------------------------------------- 1. checks
step "Checking this computer"
case "$OS" in
  Linux)
    [ -r /etc/os-release ] && ok "$(. /etc/os-release; echo "${PRETTY_NAME:-Linux}") ($(uname -m))"
    if [ "$IS_WSL" -eq 1 ]; then
      warn "Running inside WSL. On Windows, prefer install.cmd: it also wires up Windows terminals and autostart."
    fi
    ;;
  Darwin)
    ok "macOS $(sw_vers -productVersion) ($(uname -m))"
    if [ -d "/Applications/Docker.app" ]; then
      warn "Docker Desktop is installed. It is not needed; Colima will become the active docker context."
    fi
    ;;
  *) die "Unsupported system: $OS. Use install.cmd on Windows." ;;
esac
command -v curl >/dev/null 2>&1 || { [ "$OS" = Linux ] && { $SUDO apt-get install -y curl 2>/dev/null || $SUDO dnf install -y curl 2>/dev/null || true; }; }
command -v curl >/dev/null 2>&1 || die "curl is required."

# ---------------------------------------------------------------- 2. docker engine
if [ "$OS" = Linux ]; then
  step "Installing Docker Engine and Docker Compose"
  engine_args=(--user "$(id -un)")
  [ "$IS_WSL" -eq 1 ] && engine_args+=(--wsl)
  set +e
  $SUDO bash "$ENGINE_SCRIPT" "${engine_args[@]}"
  rc=$?
  set -e
  if [ "$rc" -eq 10 ]; then
    warn "systemd was enabled for this WSL distro. From Windows run:  wsl --shutdown  then run this installer again."
    exit 0
  fi
  [ "$rc" -eq 0 ] || die "Docker installation failed (exit code $rc)."
else
  step "Installing Colima, docker CLI and Docker Compose (Homebrew)"
  if ! command -v brew >/dev/null 2>&1; then
    for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
      [ -x "$candidate" ] && eval "$("$candidate" shellenv)" && break
    done
  fi
  if ! command -v brew >/dev/null 2>&1; then
    info "Homebrew (https://brew.sh) is needed to install the Docker tools."
    confirm "Install Homebrew now?" y || die "Homebrew is required on macOS."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
      [ -x "$candidate" ] && eval "$("$candidate" shellenv)" && break
    done
    command -v brew >/dev/null 2>&1 || die "Homebrew installation did not finish."
  fi
  ok "Homebrew $(brew --version | head -n1 | awk '{print $2}')"

  for formula in colima docker docker-compose docker-buildx; do
    if brew list --formula "$formula" >/dev/null 2>&1; then ok "$formula already installed"
    else info "Installing $formula..."; brew install "$formula" >/dev/null; ok "$formula installed"; fi
  done

  # Make `docker compose` / `docker buildx` (plugin form) work with the Homebrew binaries.
  mkdir -p "$HOME/.docker/cli-plugins"
  ln -sfn "$(brew --prefix)/opt/docker-compose/bin/docker-compose" "$HOME/.docker/cli-plugins/docker-compose"
  ln -sfn "$(brew --prefix)/opt/docker-buildx/bin/docker-buildx" "$HOME/.docker/cli-plugins/docker-buildx"

  step "Starting the Docker engine (Colima) and enabling it at login"
  if colima status >/dev/null 2>&1; then
    ok "Colima is already running"
  else
    # brew services starts Colima now and again at every login (launchd), like Docker Desktop.
    brew services start colima >/dev/null 2>&1 || true
    info "Waiting for the Colima VM to boot (first start downloads it)..."
    for _ in $(seq 1 60); do colima status >/dev/null 2>&1 && break; sleep 3; done
    if ! colima status >/dev/null 2>&1; then
      warn "Background service did not come up; starting Colima directly."
      colima start --cpu 2 --memory 4 --disk 60
    fi
    ok "Colima is running"
  fi
  docker context use colima >/dev/null 2>&1 || true
fi

pick_docker_cmd || die "Docker is installed but not answering. Check: sudo systemctl status docker (Linux) / colima status (macOS)."
"${DOCKER[@]}" compose version >/dev/null 2>&1 || die "Docker Compose plugin is missing."
ok "$("${DOCKER[@]}" version --format 'Docker Engine {{.Server.Version}}') + $("${DOCKER[@]}" compose version --short | sed 's/^/Compose /')"

# ---------------------------------------------------------------- app
step "Starting $APP_NAME"
if [ "$SKIP_APP" -eq 1 ]; then
  info "Skipped (--skip-app)."
else
  info "Building and starting the containers (the first build takes a few minutes)..."
  (cd "$REPO_ROOT" && "${DOCKER[@]}" compose up -d --build) || die "docker compose up failed. See the messages above."
  info "Waiting for $FRONTEND_URL ..."
  if wait_for_url "$FRONTEND_URL" 180; then ok "$APP_NAME is running at $FRONTEND_URL"
  else warn "The containers started but $FRONTEND_URL is not answering yet. Check: docker compose logs"; fi
fi

# ---------------------------------------------------------------- launcher
step "Creating the launcher"
LAUNCH_CMD="cd \"$REPO_ROOT\" && docker compose up -d"
if [ "$OS" = Linux ] && [ "$IS_WSL" -eq 0 ]; then
  mkdir -p "$(dirname "$LINUX_DESKTOP_FILE")"
  cat > "$LINUX_DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=$APP_NAME
Comment=Manage Docker containers from the browser
Exec=sh -c '$LAUNCH_CMD; xdg-open $FRONTEND_URL'
Icon=$REPO_ROOT/frontend/public/favicon.png
Terminal=false
Categories=Development;
EOF
  ok "Application menu entry: $APP_NAME"
elif [ "$OS" = Darwin ]; then
  mkdir -p "$(dirname "$MAC_LAUNCHER")"
  cat > "$MAC_LAUNCHER" <<EOF
#!/bin/bash
# Starts $APP_NAME. Created by installer/unix/install.sh
export PATH="/opt/homebrew/bin:/usr/local/bin:\$PATH"
colima status >/dev/null 2>&1 || colima start
$LAUNCH_CMD && open $FRONTEND_URL
EOF
  chmod +x "$MAC_LAUNCHER"
  ok "Launcher: $MAC_LAUNCHER"
else
  info "Inside WSL the Windows shortcut created by install.cmd is used instead."
fi

printf '\n%s  ==============================================\n     Setup complete\n  ==============================================%s\n' "$C_GREEN" "$C_OFF"
info "App      : $FRONTEND_URL"
info "Commands : docker, docker compose"
if [ "${DOCKER[0]}" != docker ]; then
  warn "Log out and back in (or run 'newgrp docker') to use docker without sudo."
fi
info "Uninstall: ./install.sh --uninstall"
if [ "$SKIP_APP" -eq 0 ] && [ "$NO_LAUNCH" -eq 0 ] && confirm "Open $APP_NAME now?" y; then
  open_url "$FRONTEND_URL"
  ok "Opening $FRONTEND_URL"
fi
