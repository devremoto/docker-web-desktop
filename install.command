#!/bin/bash
# Docker Web Desktop - macOS installer (double-click in Finder).
cd "$(dirname "$0")" || exit 1
bash ./installer/unix/install.sh "$@"
status=$?
read -r -p "Press Enter to close..." _
exit $status
