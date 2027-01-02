#!/usr/bin/env bash
set -euo pipefail

if [ "${1:-}" = "relay-manager" ]; then
  exec awg-forge "$@"
fi

if ! iptables -V | grep nf_tables >/dev/null; then
  echo "error: iptables backend must be nf_tables" >&2
  exit 1
fi

if [ "${1:-}" = "relay" ]; then
  shift
  exec /usr/local/bin/udp-relay.sh "$@"
fi

if [ "${1:-}" = "serve" ]; then
  exec awg-forge serve
fi

exec awg-forge "$@"
