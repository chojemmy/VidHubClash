#!/usr/bin/env bash
set -euo pipefail

DOMAINS=()
RELAY_PORT="8443"
STATE_FILE="/tmp/vidhub_clash_aliases"

usage() {
  cat <<'USAGE'
Usage:
  ./vidhub-clash-pf.sh [--domain example.com ...] [--port 8443] install
  ./vidhub-clash-pf.sh [--domain example.com ...] [--port 8443] uninstall
  ./vidhub-clash-pf.sh [--domain example.com ...] [--port 8443] status

Notes:
  - This does not enable Clash TUN.
  - It makes newly-created connections to resolved domain IPs hit the app relay on the local port.
  - Existing TCP connections are not moved; restart playback or VidHub after install.
  - It needs sudo for ifconfig alias changes.
USAGE
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain)
        [[ $# -ge 2 ]] || { echo "--domain requires a value" >&2; exit 2; }
        DOMAINS+=("$2")
        shift 2
        ;;
      --port)
        [[ $# -ge 2 ]] || { echo "--port requires a value" >&2; exit 2; }
        RELAY_PORT="$2"
        shift 2
        ;;
      install|uninstall|status|-h|--help|help)
        COMMAND="$1"
        shift
        ;;
      *)
        echo "Unknown argument: $1" >&2
        usage
        exit 2
        ;;
    esac
  done

  if [[ ${#DOMAINS[@]} -eq 0 ]]; then
    DOMAINS=("okemby.org" "link01.okemby.org")
  fi
  if ! [[ "$RELAY_PORT" =~ ^[0-9]+$ ]] || (( RELAY_PORT < 1 || RELAY_PORT > 65535 )); then
    echo "Port must be between 1 and 65535." >&2
    exit 2
  fi
  STATE_FILE="/tmp/vidhub_clash_aliases_${RELAY_PORT}"
}

resolve_targets() {
  local ips=()
  local domain ip
  for domain in "${DOMAINS[@]}"; do
    while IFS= read -r ip; do
      [[ -n "$ip" ]] && ips+=("$ip")
    done < <(dig +short A "$domain" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)
  done

  printf "%s\n" "${ips[@]}" | awk '!seen[$0]++'
}

install_rules() {
  local ips
  ips="$(resolve_targets)"
  if [[ -z "$ips" ]]; then
    echo "Could not resolve ${DOMAINS[*]}; refusing to install aliases." >&2
    exit 1
  fi

  : >"$STATE_FILE"
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    sudo ifconfig lo0 -alias "$ip" 2>/dev/null || true
    sudo ifconfig lo0 alias "$ip"/32 2>/dev/null || true
    echo "$ip" >>"$STATE_FILE"
    echo "Added lo0 alias: $ip"
  done <<<"$ips"

  cleanup_old_pf_rules
  echo "Installed local aliases for ${DOMAINS[*]}. Restart playback or the media app to create fresh connections."
  status
}

uninstall_rules() {
  local ips
  ips="$(
    {
      [[ -f "$STATE_FILE" ]] && cat "$STATE_FILE"
      resolve_targets || true
    } | awk 'NF && !seen[$0]++'
  )"

  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    sudo ifconfig lo0 -alias "$ip" 2>/dev/null || true
    echo "Removed lo0 alias: $ip"
  done <<<"$ips"

  rm -f "$STATE_FILE"
  cleanup_old_pf_rules
  echo "Removed local aliases."
}

cleanup_old_pf_rules() {
  local anchor="vidhub_clash"
  local anchor_file="/etc/pf.anchors/${anchor}"

  sudo rm -f "$anchor_file" 2>/dev/null || true
  if [[ -f /etc/pf.conf ]] && sudo grep -q "$anchor" /etc/pf.conf 2>/dev/null; then
    local tmp
    tmp="$(mktemp)"
    sudo awk -v name="$anchor" '
      $0 ~ "# " name ":" { skip=3; next }
      skip > 0 { skip--; next }
      { print }
    ' /etc/pf.conf >"$tmp"
    sudo cp /etc/pf.conf "/etc/pf.conf.bak-${anchor}-cleanup-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
    sudo install -m 0644 "$tmp" /etc/pf.conf
    rm -f "$tmp"
    sudo pfctl -f /etc/pf.conf 2>/dev/null || true
  fi
}

status() {
  echo "== Resolved targets =="
  resolve_targets || true

  echo
  echo "== lo0 aliases =="
  if [[ -f "$STATE_FILE" ]]; then
    while IFS= read -r ip; do
      [[ -n "$ip" ]] && ifconfig lo0 | grep -E "inet ${ip//./\\.}( |$)" || true
    done <"$STATE_FILE"
  else
    echo "No state file yet."
  fi

  echo
  echo "== app relay listener =="
  lsof -nP -iTCP:"$RELAY_PORT" -sTCP:LISTEN 2>/dev/null || echo "Not listening on $RELAY_PORT"

  echo
  echo "== current MediaCenter connections =="
  lsof -nP -a -c MediaCent -iTCP -iUDP 2>/dev/null | sed -n '1,160p' || true
}

main() {
  COMMAND=""
  parse_args "$@"
  case "${COMMAND:-}" in
    install) install_rules ;;
    uninstall) uninstall_rules ;;
    status) status ;;
    -h|--help|help) usage ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"
