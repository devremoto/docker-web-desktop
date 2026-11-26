#!/usr/bin/env bash
# Kept for compatibility - the installer now lives in install.sh.
exec bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install.sh" "$@"
