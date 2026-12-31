#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Whole-box health check for snoc-beelink, run by the Hermes heartbeat cron
# and reachable as a tool from a chat session ("check the services").
#
# Prints HEARTBEAT_OK on the last line when everything passes; the heartbeat
# job greps for that, so do not reword it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LEMONADE_HEALTH="${LEMONADE_HEALTH:-$SCRIPT_DIR/lemonade_health.sh}"
FALLBACK_CHECK="${FALLBACK_CHECK:-$SCRIPT_DIR/fallback_check.sh}"
DISPATCHER_CHECK="${DISPATCHER_CHECK:-$SCRIPT_DIR/kanban_dispatcher_check.sh}"
FAILURES=0

fail() { echo "[FAIL] $*"; FAILURES=$((FAILURES + 1)); }

# Firefly III left Docker for the host on 2026-12-20: nginx, PHP-FPM and
# MariaDB, with the three old containers kept but stopped. Its /health
# counts the users before it answers, so a 200 means all three work.
check_firefly() {
  local code
  code=$(curl -s --noproxy '*' -m 10 -o /dev/null -w '%{http_code}' \
    http://127.0.0.1:1080/health 2>/dev/null) || true
  if [ "$code" = "200" ]; then
    echo "[PASS] Firefly III answers on 127.0.0.1:1080 (nginx, PHP-FPM and MariaDB on the host)"
  else
    fail "Firefly III on 127.0.0.1:1080 returned HTTP ${code:-000} (systemctl status nginx 'php*-fpm' mariadb)"
  fi
}

check_systemd() {
  local svc="$1"
  if systemctl is-active --quiet "$svc"; then
    echo "[PASS] systemd $svc: active"
  else
    fail "systemd $svc: $(systemctl is-active "$svc" 2>&1 || true)"
  fi
}

# Hermes runs as user units under a lingering session, not system units, so
# these need --user and will not show up in a `systemctl status` sweep.
check_user_systemd() {
  local svc="$1"
  if systemctl --user is-active --quiet "$svc"; then
    local restarts
    restarts=$(systemctl --user show -p NRestarts --value "$svc" 2>/dev/null || echo 0)
    # A duplicate unit once restart-looped 140,989 times while still
    # reporting "active" on every sample. Active is not the same as healthy.
    if [ "${restarts:-0}" -gt 20 ]; then
      fail "user unit $svc: active but has restarted ${restarts} times"
    else
      echo "[PASS] user unit $svc: active (${restarts} restarts)"
    fi
  else
    fail "user unit $svc: $(systemctl --user is-active "$svc" 2>&1 || true)"
  fi
}

# The dashboard is not a unit any more. `hermes gateway migrate --backends`
# (2026-12-06) moved it into the gateway process and left
# hermes-dashboard.service disabled, so "is the unit active" now fails on a
# healthy box. What is left to check is that the gateway answers on the port.
check_dashboard() {
  local code
  code=$(curl -s --noproxy '*' -m 5 -o /dev/null -w '%{http_code}' \
    http://127.0.0.1:9119/api/status 2>/dev/null) || true
  if [ "$code" = "200" ]; then
    echo "[PASS] dashboard answers on 127.0.0.1:9119 (served by hermes-gateway)"
  else
    fail "dashboard on 127.0.0.1:9119 returned HTTP ${code:-000}"
  fi
}

# An active gateway is not a dispatching one, and between deploys this is
# what would notice a `hermes kanban daemon` started by hand beside it.
# The wait is for a gateway caught in the middle of a restart, which
# takes half a minute to reach the dispatcher; it costs nothing on a box
# where the dispatcher runs.
check_kanban_dispatcher() {
  if [ -x "$DISPATCHER_CHECK" ]; then
    if out=$(bash "$DISPATCHER_CHECK" --wait 60 2>&1); then
      echo "[PASS] $out"
    else
      fail "$out"
    fi
  else
    fail "kanban dispatcher check script not found: $DISPATCHER_CHECK"
  fi
}

check_disk() {
  local pct
  pct=$(df --output=pcent / | tail -1 | tr -d ' %')
  echo "[INFO] root filesystem: ${pct}% used"
  [ "$pct" -gt 85 ] && fail "root filesystem usage above 85%"
  return 0
}

check_lemonade() {
  if [ -x "$LEMONADE_HEALTH" ]; then
    echo "[INFO] running Lemonade health check"
    if bash "$LEMONADE_HEALTH"; then
      echo "[PASS] Lemonade health checks passed"
    else
      fail "Lemonade health checks failed"
    fi
  else
    echo "[WARN] Lemonade health script not found: $LEMONADE_HEALTH"
  fi
}

check_fallback() {
  if [ -x "$FALLBACK_CHECK" ]; then
    if out=$(bash "$FALLBACK_CHECK" 2>&1); then
      echo "[PASS] $out"
    else
      fail "$out"
    fi
  else
    fail "fallback check script not found: $FALLBACK_CHECK"
  fi
}

# `hermes mcp list` reports the config, not a connection: two servers sat
# dead for months showing as enabled. `mcp test` actually connects, and
# exits non-zero when it cannot. The names come from the live config so
# this cannot drift from mcp.yaml.
check_mcp() {
  local config="${HERMES_CONFIG:-${HERMES_HOME:-$HOME/.hermes}/config.yaml}"
  local hermes_bin names name
  hermes_bin="$(command -v hermes || true)"
  [ -n "$hermes_bin" ] || hermes_bin="${HERMES_HOME:-$HOME/.hermes}/hermes-agent/.hermes/bin/hermes"
  if [ ! -x "$hermes_bin" ]; then
    fail "MCP: hermes CLI not found"
    return 0
  fi
  names=$(python3 -c 'import sys, yaml
print(" ".join((yaml.safe_load(open(sys.argv[1])) or {}).get("mcp_servers") or {}))' \
    "$config" 2>/dev/null || true)
  if [ -z "$names" ]; then
    fail "MCP: no servers in $config (a config rewrite dropped them once before)"
    return 0
  fi
  for name in $names; do
    if timeout 60 "$hermes_bin" mcp test "$name" >/dev/null 2>&1; then
      echo "[PASS] MCP server ${name} connects"
    else
      fail "MCP server ${name} did not connect (hermes mcp test ${name})"
    fi
  done
}

# The iCloud keepalive timer (icloud/deploy.sh) probes both auth layers
# every 6 h and records the result in the state file. What matters here
# is that the mechanism itself lives: an enabled timer, a state file
# that is not stale, and a last run that was healthy. A non-zero
# exit_code means a layer is down and only Stephen can fix it (web
# session: interactive `icloudctl.py auth`; CalDAV: regenerate the app
# password). The state file carries the Apple ID email, so never cat
# it into the log -- report the exit code and the file path only.
check_icloud_keepalive() {
  local timer=batesste-icloud-keepalive.timer
  local state="${HERMES_HOME:-$HOME/.hermes}/cache/icloud-keepalive.json"
  local uptime_s age_h exit_code

  if ! systemctl --user is-enabled --quiet "$timer" 2>/dev/null; then
    fail "iCloud keepalive timer $timer not enabled (run icloud/deploy.sh)"
    return
  fi
  if [ ! -f "$state" ]; then
    fail "iCloud keepalive: no state file $state (timer enabled but never ran)"
    return
  fi

  uptime_s=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)
  age_h=$(( ( $(date +%s) - $(stat -c %Y "$state") ) / 3600 ))
  exit_code=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("exit_code","?"))' \
    "$state" 2>/dev/null || echo "?")

  if [ "$exit_code" = "?" ]; then
    fail "iCloud keepalive: state file unreadable: $state"
  elif [ "$exit_code" = "0" ]; then
    echo "[PASS] iCloud keepalive: both auth layers healthy (state ${age_h}h old)"
  elif [ "$age_h" -gt 13 ] && [ "$uptime_s" -gt 900 ]; then
    # Up more than 15 min with state older than two missed intervals:
    # the boot+5min trigger should have refreshed it. (A just-booted
    # box legitimately has stale state until the first trigger.)
    fail "iCloud keepalive: state is ${age_h}h old though the box is up (timer stuck? journalctl --user -u $timer)"
  else
    case "$exit_code" in
      2) fail "iCloud keepalive: web session down -- run icloudctl.py auth (interactive; details: $state)" ;;
      3) fail "iCloud keepalive: CalDAV down -- regenerate the app password at appleid.apple.com (details: $state)" ;;
      *) fail "iCloud keepalive: degraded (exit $exit_code; details: $state)" ;;
    esac
  fi
}

check_firefly

check_systemd "grafana-server"
check_systemd "prometheus"
check_systemd "homebridge"

check_user_systemd "hermes-gateway"
check_dashboard
check_kanban_dispatcher

check_disk
check_lemonade
check_fallback
check_icloud_keepalive
check_mcp

if [ "$FAILURES" -gt 0 ]; then
  echo "Service health: FAIL ($FAILURES issues)"
  exit 1
fi
echo "Service health: OK"
echo "HEARTBEAT_OK"
