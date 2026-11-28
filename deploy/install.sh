#!/usr/bin/env bash
set -euo pipefail

PREFIX="${PREFIX:-/usr/local}"
CONFDIR="${CONFDIR:-/etc/oxlify}"
DATADIR="${DATADIR:-/var/lib/oxlify}"
LOGDIR="${LOGDIR:-/var/log/oxlify}"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ "$(id -u)" -ne 0 ]; then
  echo "install.sh must run as root" >&2
  exit 1
fi

if ! command -v crystal >/dev/null 2>&1; then
  echo "crystal compiler not found in PATH" >&2
  exit 1
fi

make -C "$SRC_DIR" release

if command -v cc >/dev/null 2>&1; then
  make -C "$SRC_DIR" sftp || echo "warning: could not build oxlify-sftp (install libssh-dev)" >&2
fi

install -d "$PREFIX/bin"
install -m 0755 "$SRC_DIR/bin/oxlify" "$PREFIX/bin/oxlify"

if [ -f "$SRC_DIR/bin/oxlify-sftp" ]; then
  install -m 0755 "$SRC_DIR/bin/oxlify-sftp" "$PREFIX/bin/oxlify-sftp"
fi

install -d "$CONFDIR"
if [ ! -f "$CONFDIR/config.json" ]; then
  install -m 0640 "$SRC_DIR/config/config.example.json" "$CONFDIR/config.json"
fi

install -d "$DATADIR"
install -d "$DATADIR/volumes"
install -d "$DATADIR/backups"
install -d "$DATADIR/archives"
install -d "$DATADIR/tmp"
install -d "$LOGDIR"

install -d /etc/systemd/system
install -m 0644 "$SRC_DIR/deploy/oxlify.service" /etc/systemd/system/oxlify.service
systemctl daemon-reload

echo "oxlify installed."
echo "edit $CONFDIR/config.json then run: systemctl enable --now oxlify"
