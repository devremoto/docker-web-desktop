#!/usr/bin/env bash
# Docker Web Desktop - installer for Linux and macOS (on Windows, double-click install.cmd).
# Options: --yes  --skip-app  --uninstall
exec bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/installer/unix/install.sh" "$@"
