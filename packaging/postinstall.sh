#!/bin/sh
# Runs after install/upgrade (deb: configure, rpm: post). Never overwrites an existing config.
set -e

mkdir -p /etc/jane

if [ ! -f /etc/jane/jane.conf ]; then
    /usr/bin/jane --generate > /etc/jane/jane.conf.tmp && mv /etc/jane/jane.conf.tmp /etc/jane/jane.conf
    echo "jane: generated /etc/jane/jane.conf"
fi

if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl daemon-reload || true
    echo "jane: edit /etc/jane/jane.conf (set hq or set mailserver/alert), then: systemctl enable --now jane"
fi
exit 0
