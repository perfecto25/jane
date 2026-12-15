#!/bin/sh
# Stop the service on removal, but not on upgrade (deb: remove/purge, rpm: $1 = 0).
case "$1" in
    remove|purge|0)
        if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
            systemctl disable --now jane.service || true
        fi
        ;;
esac
exit 0
