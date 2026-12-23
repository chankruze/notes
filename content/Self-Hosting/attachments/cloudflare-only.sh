#!/usr/bin/env bash
# cloudflare-only.sh: let only Cloudflare reach a server's web ports, and only you reach SSH.
#
# For a server whose apps run in Docker behind kamal-proxy (or any container publishing
# 80/443), with Cloudflare proxying every hostname. Docker's published ports go through
# iptables' FORWARD chain, so ufw's usual INPUT rules don't apply to them: this script
# handles both.
#
#   - SSH (and anything else on the host itself): ufw, default deny, SSH only from
#     SSH_ALLOW.
#   - 80/443 to containers: a CF-ONLY chain, jumped to from Docker's DOCKER-USER chain,
#     that accepts new connections to those ports only from Cloudflare's ranges (kept in
#     ipsets), matched on the port the client asked for (before Docker's DNAT).
#
# The rules live in memory: `install` adds a systemd service that re-applies them at boot
# (after Docker), and a daily timer that refreshes Cloudflare's ranges.
#
# Usage (as root):
#   cloudflare-only.sh apply       # fetch Cloudflare's ranges, apply everything
#   cloudflare-only.sh apply --dry-run   # print what it would do, change nothing
#   cloudflare-only.sh install     # copy itself to /usr/local/sbin, add the service + timer, apply
#   cloudflare-only.sh status      # what's in place
#   cloudflare-only.sh uninstall   # remove the web-port rules, the service and the timer (ufw stays)
#
# Settings, in /etc/cloudflare-only.conf or the environment:
#   SSH_ALLOW="198.51.100.7 203.0.113.0/24"   required: who may SSH in (IPs or ranges)
#   SSH_PORT=22                              optional
#   WEB_PORTS="80 443"                       optional
#   IFACE=eth0                               optional: the public interface (default: the default route's)
#
# Needs: curl, ipset, iptables (and ip6tables for IPv6), ufw, systemd for `install`.
set -euo pipefail

CONF=/etc/cloudflare-only.conf
[[ -f $CONF ]] && source "$CONF"

SSH_ALLOW=${SSH_ALLOW:-}
SSH_PORT=${SSH_PORT:-22}
WEB_PORTS=${WEB_PORTS:-"80 443"}
IFACE=${IFACE:-$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')}
CHAIN=CF-ONLY
SET4=cloudflare-v4
SET6=cloudflare-v6
DRY_RUN=false

say() { printf '%s\n' "$*" >&2; }
die() { say "cloudflare-only: $*"; exit 1; }
run() {
  if $DRY_RUN; then printf '  + %s\n' "$*"; else "$@"; fi
}

need_root() { [[ $EUID -eq 0 ]] || $DRY_RUN || die "run as root (sudo)."; }

need_tools() {
  local missing=()
  for tool in curl ipset iptables ufw; do command -v "$tool" >/dev/null || missing+=("$tool"); done
  ((${#missing[@]} == 0)) || die "missing: ${missing[*]} (apt install ${missing[*]})"
}

has_ipv6_docker() { command -v ip6tables >/dev/null && ip6tables -nL DOCKER-USER >/dev/null 2>&1; }

# Cloudflare's published ranges; refuses an empty or odd-looking list, so a failed download
# can never leave the web ports open to no one (or everyone).
fetch_ranges() {
  local url=$1 family=$2 body
  body=$(curl -fsS --retry 3 --max-time 20 "$url") || die "couldn't fetch $url"
  local count
  count=$(grep -cE '^[0-9a-fA-F:.]+/[0-9]+$' <<<"$body" || true)
  ((count >= 5)) || die "$url gave $count ranges for $family; not changing anything."
  printf '%s\n' "$body"
}

# Builds a fresh set and swaps it in, so the rules never see a half-filled list.
load_set() {
  local name=$1 family=$2 ranges=$3 tmp="${1}-new"
  run ipset create -exist "$name" hash:net family "$family"
  run ipset create -exist "$tmp" hash:net family "$family"
  run ipset flush "$tmp"
  while read -r range; do
    [[ -n $range ]] && run ipset add -exist "$tmp" "$range"
  done <<<"$ranges"
  run ipset swap "$tmp" "$name"
  run ipset destroy "$tmp"
}

# CF-ONLY: established traffic through; new connections to each web port only from the set.
web_chain() {
  local tables=$1 set=$2
  run "$tables" -N "$CHAIN" 2>/dev/null || true
  run "$tables" -F "$CHAIN"
  run "$tables" -A "$CHAIN" -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
  for port in $WEB_PORTS; do
    run "$tables" -A "$CHAIN" -p tcp -m conntrack --ctorigdstport "$port" --ctdir ORIGINAL \
      -m set --match-set "$set" src -j RETURN
    run "$tables" -A "$CHAIN" -p tcp -m conntrack --ctorigdstport "$port" --ctdir ORIGINAL -j DROP
  done
  run "$tables" -A "$CHAIN" -j RETURN
  # Traffic arriving on the public interface goes through CF-ONLY first (added once).
  if ! "$tables" -C DOCKER-USER -i "$IFACE" -j "$CHAIN" 2>/dev/null; then
    run "$tables" -I DOCKER-USER 1 -i "$IFACE" -j "$CHAIN"
  fi
}

host_firewall() {
  run ufw default deny incoming
  run ufw default allow outgoing
  for source in $SSH_ALLOW; do
    run ufw allow from "$source" to any port "$SSH_PORT" proto tcp comment "ssh (cloudflare-only)"
  done
  # For anything serving 80/443 on the host itself rather than in Docker.
  for port in $WEB_PORTS; do
    run ufw allow "$port/tcp" comment "web: filtered to Cloudflare in DOCKER-USER"
  done
  if ufw status | grep -q "Status: active"; then
    run ufw reload
  else
    run ufw --force enable
  fi
}

apply() {
  need_root
  need_tools
  [[ -n $SSH_ALLOW ]] || die "set SSH_ALLOW (in $CONF): who may SSH in. Refusing, so you can't lock yourself out."
  [[ -n $IFACE ]] || die "couldn't find the public interface; set IFACE in $CONF."
  iptables -nL DOCKER-USER >/dev/null 2>&1 || die "no DOCKER-USER chain: is Docker running?"

  $DRY_RUN && say "Dry run: nothing changes. It would run:"
  say "Interface $IFACE; web ports $WEB_PORTS; SSH ($SSH_PORT) from $SSH_ALLOW."
  load_set "$SET4" inet "$(fetch_ranges https://www.cloudflare.com/ips-v4 IPv4)"
  web_chain iptables "$SET4"
  if has_ipv6_docker; then
    load_set "$SET6" inet6 "$(fetch_ranges https://www.cloudflare.com/ips-v6 IPv6)"
    web_chain ip6tables "$SET6"
  else
    say "IPv6: Docker's ip6tables isn't on, so there's nothing to filter there."
  fi
  host_firewall
  $DRY_RUN || say "Applied: 80/443 only from Cloudflare, SSH only from $SSH_ALLOW."
}

install_units() {
  need_root
  local self=/usr/local/sbin/cloudflare-only.sh
  run install -m 755 "$0" "$self"
  if $DRY_RUN; then
    say "  + write /etc/systemd/system/cloudflare-only.service and .timer"
  else
    cat >/etc/systemd/system/cloudflare-only.service <<UNIT
[Unit]
Description=Only Cloudflare reaches the web ports
After=docker.service network-online.target
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
ExecStart=$self apply
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
    cat >/etc/systemd/system/cloudflare-only.timer <<UNIT
[Unit]
Description=Refresh Cloudflare's ranges daily

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  fi
  run systemctl daemon-reload
  run systemctl enable cloudflare-only.service cloudflare-only.timer
  run systemctl start cloudflare-only.timer
  apply
}

status() {
  say "== $CONF"; [[ -f $CONF ]] && grep -v '^\s*#' "$CONF" | sed '/^$/d' || say "(none)"
  say "== ipsets"
  for set in "$SET4" "$SET6"; do
    if ipset list -t "$set" >/dev/null 2>&1; then
      say "$set: $(ipset list "$set" | grep -cE '^[0-9a-fA-F:.]+/') ranges"
    else
      say "$set: not loaded"
    fi
  done
  say "== DOCKER-USER (IPv4)"; iptables -nL DOCKER-USER --line-numbers 2>/dev/null || say "(no chain)"
  say "== $CHAIN (IPv4)"; iptables -nL "$CHAIN" 2>/dev/null || say "(not applied)"
  say "== ufw"; ufw status verbose || true
  say "== systemd"; systemctl list-timers cloudflare-only.timer --no-pager 2>/dev/null || true
}

uninstall() {
  need_root
  for tables in iptables ip6tables; do
    command -v "$tables" >/dev/null || continue
    while "$tables" -C DOCKER-USER -i "$IFACE" -j "$CHAIN" 2>/dev/null; do
      run "$tables" -D DOCKER-USER -i "$IFACE" -j "$CHAIN"
    done
    "$tables" -nL "$CHAIN" >/dev/null 2>&1 && { run "$tables" -F "$CHAIN"; run "$tables" -X "$CHAIN"; }
  done
  for set in "$SET4" "$SET6"; do ipset list -t "$set" >/dev/null 2>&1 && run ipset destroy "$set"; done
  run systemctl disable --now cloudflare-only.timer cloudflare-only.service 2>/dev/null || true
  run rm -f /etc/systemd/system/cloudflare-only.service /etc/systemd/system/cloudflare-only.timer
  run systemctl daemon-reload
  say "Removed the web-port rules, the service and the timer. ufw's rules stay (ufw status)."
}

command=${1:-}
[[ ${2:-} == --dry-run ]] && DRY_RUN=true
case $command in
  apply) apply ;;
  install) install_units ;;
  status) status ;;
  uninstall) uninstall ;;
  *) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
