#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Verify that the kanban dispatcher runs, in the gateway and nowhere else.
#
# The dispatcher is the loop that starts a worker for every ready task.
# Hermes runs it inside the gateway (kanban.dispatch_in_gateway, on by
# default): one, for the board all the agents share, with nothing to
# start. `hermes kanban daemon` is the old standalone form, deprecated,
# and beside the gateway it is a second dispatcher racing the first for
# claims.
#
# Hermes has no command that reports whether the loop is alive. `hermes
# kanban create` warns when no gateway is up or the config key is off,
# and that is all it looks at: a gateway started with the environment
# override, or one that lost the lock to another gateway, passes. What a
# dispatching gateway does have, from before its first tick until it
# gives the job up, is an exclusive flock on <home>/kanban/.dispatcher.lock,
# and the kernel shows a flock in the fdinfo of the descriptor it was
# taken on. That is the first signal read here.
#
# The lock is not the loop. The gateway takes it before the loop starts
# and keeps it when the task that runs the loop dies, so the gateway's log
# is read as well, from the line where it took the lock: the task must not
# have died since, the loop must have logged its start, and the last ten
# minutes must have no failed tick and no standing "stuck" warning. When
# that line is no longer in the log, which rotates, the passing line
# reports the lock alone. Neither signal can say that a tick ran a moment
# ago: an idle tick logs nothing.
#
# A standalone daemon is found by its arguments in /proc/<pid>/cmdline.
# Hermes replaces those with the one word `hermes` when the optional
# setproctitle package is installed, and a daemon started that way would
# not be seen. The package is not installed on this box.
#
# Read-only: it starts, stops and signals nothing. Run it as the user the
# gateway runs as; it reads that process's descriptors and environment.
#
# --wait SECONDS gives a gateway that was just restarted that long to come
# up, take the lock and start the loop; it serves the dashboard before it
# starts the dispatcher.
#
# Exit 0 = the gateway holds the lock, its log has nothing against the
# loop, neither the config nor the gateway's environment turns the
# dispatcher off, and no standalone daemon is running; exit 1 =
# otherwise, one line per problem.

set -euo pipefail

HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
# The board, its lock and the config the gateway reads belong to the root
# home, whichever agent's shell this is run from.
HERMES_HOME="${HERMES_HOME%/profiles/*}"
CONFIG_FILE="${HERMES_CONFIG:-$HERMES_HOME/config.yaml}"
GATEWAY_UNIT="${GATEWAY_UNIT:-hermes-gateway}"
# Overridden by the tests, which have no gateway and build a /proc of
# their own.
GATEWAY_PID="${GATEWAY_PID:-}"
GATEWAY_STARTED="${GATEWAY_STARTED:-}"
PROC_ROOT="${PROC_ROOT:-/proc}"
LOCK_FILE="$HERMES_HOME/kanban/.dispatcher.lock"
GATEWAY_LOG="$HERMES_HOME/logs/gateway.log"
# The loop logs its start five seconds after the lock is taken.
LOOP_GRACE=20
# How far back a failed tick or a stuck warning counts. Hermes repeats
# the warning every five minutes for as long as the queue stays stuck.
RECENT=600

WAIT=0
if [ "${1:-}" = "--wait" ] && [[ "${2:-}" =~ ^[0-9]+$ ]] && [ $# -eq 2 ]; then
  WAIT="$2"
elif [ $# -gt 0 ]; then
  echo "usage: $(basename "$0") [--wait SECONDS]" >&2
  exit 2
fi

PROBLEMS=0
problem() { echo "kanban dispatcher: $*"; PROBLEMS=$((PROBLEMS + 1)); }

gateway_pid() {
  if [ -n "$GATEWAY_PID" ]; then
    echo "$GATEWAY_PID"
  else
    systemctl --user show -p MainPID --value "$GATEWAY_UNIT" 2>/dev/null || true
  fi
}

# When the gateway's main process started, stamped the way the log
# stamps its lines, or nothing when systemd does not say.
gateway_started() {
  local at="$GATEWAY_STARTED"
  if [ -z "$at" ] && [ -z "$GATEWAY_PID" ]; then
    at=$(systemctl --user show -p ExecMainStartTimestamp --value --timestamp=unix \
      "$GATEWAY_UNIT" 2>/dev/null) || true
  fi
  [ -z "$at" ] || date -d "$at" '+%F %T' 2>/dev/null || true
}

# True when process $1 has the lock file open and that descriptor carries
# an exclusive flock. Exact: /proc/locks names a lock by inode number
# only, and the device it prints beside it is not the one stat reports
# on btrfs, so a match there could be a file on another filesystem.
holds_lock() {
  local fd
  for fd in "$PROC_ROOT/$1"/fd/*; do
    [ "$fd" -ef "$LOCK_FILE" ] || continue
    grep -Eq '^lock:[[:space:]]+[0-9]+:[[:space:]]+FLOCK[[:space:]]+ADVISORY[[:space:]]+WRITE[[:space:]]' \
      "$PROC_ROOT/$1/fdinfo/${fd##*/}" 2>/dev/null && return 0
  done
  return 1
}

# Who holds it when the gateway does not, for the failure line.
# /proc/locks only says which processes to look at; each is then held to
# the same test as the gateway.
other_holders() {
  local inode pid
  inode=$(stat -c %i "$LOCK_FILE" 2>/dev/null) || return 0
  while read -r pid; do
    ! holds_lock "$pid" || echo "$pid"
  done < <(awk -v inode="$inode" '{ n = split($6, id, ":"); if (id[n] == inode) print $5 }' \
    "$PROC_ROOT/locks" 2>/dev/null | sort -u)
}

# What the config on disk means to a gateway that starts now, read the
# way Hermes reads it. Three lines: on, unset or off; then any, none or
# the names kanban.dispatch_profiles limits the dispatcher to; then any,
# or a kanban.max_spawn that lets nothing start. A dispatch_profiles
# that is there and names nobody means "claim nothing", not "claim
# anything".
config_state() {
  python3 - "$CONFIG_FILE" <<'PY' 2>/dev/null || printf 'unreadable\nany\nany\n'
import sys, yaml
kanban = (yaml.safe_load(open(sys.argv[1])) or {}).get("kanban")
if kanban is None:
    kanban = {}
if not isinstance(kanban, dict):
    sys.exit(1)
if "dispatch_in_gateway" not in kanban:
    print("unset")
else:
    print("on" if kanban["dispatch_in_gateway"] else "off")
if "dispatch_profiles" not in kanban:
    print("any")
else:
    raw = kanban["dispatch_profiles"]
    names = [str(n) for n in raw] if isinstance(raw, (list, tuple)) else str(raw or "").split(",")
    print(",".join(n.strip() for n in names if n.strip()) or "none")
cap = kanban.get("max_spawn")
print(cap if type(cap) is int and cap <= 0 else "any")
PY
}

# Only what the gateway was started with. A value Hermes loads from
# <home>/.env never shows in /proc/<pid>/environ; that case is the lock
# not being held, and the log line printed with it.
env_override() {
  local value
  value=$({ tr '\0' '\n' < "$PROC_ROOT/$1/environ"; } 2>/dev/null \
    | sed -n '/^HERMES_KANBAN_DISPATCH_IN_GATEWAY=/{s///p;q}') || true
  value=$(tr -d '[:space:]' <<<"${value,,}")
  case "$value" in 0|false|no|off) echo "$value" ;; esac
}

# A log line without its milliseconds, level and logger name.
brief() { sed -E 's/^([0-9-]+ [0-9:]+)[^ ]* [A-Z]+ [^ ]+ /\1 /'; }

# The gateway's own last word on starting or declining the dispatcher.
last_start_line() {
  grep -E 'kanban dispatcher: (holding singleton|another gateway|disabled via|advisory lock unavailable|cannot load config|config loader unavailable|kanban_db not importable)' \
    "$GATEWAY_LOG" 2>/dev/null | tail -n 1 | brief || true
}

# True when log line $1 was written before the gateway that is up now
# started. Nothing is claimed when the start is not known.
before_start() {
  [[ -n "$started" && "$1" =~ ^[0-9]{4}(-[0-9]{2}){2}\ [0-9:]{8} ]] || return 1
  local at="${1:0:19}"
  [ "${at//[^0-9]/}" -lt "${started//[^0-9]/}" ]
}

# What the log says of the loop since the gateway last took the lock, in
# six lines: started, starting, never, died or unknown; when the lock
# was taken; when the loop started, or the line that reports the death
# of its task; the last stuck warning; how many ticks failed; the last
# of those lines. A new lock line is a new start of the task, so a death
# counts only while none follows it. unknown is a lock line that is not
# in the log, or is from before this start ($1): the absence of the
# loop's line then proves nothing. A stuck warning or a failed tick
# counts for $RECENT seconds, and a tick that spawned ends a stuck
# warning, as it does in Hermes.
loop_log() {
  LC_ALL=C awk -v since="$1" \
      -v young="$(date -d "-${LOOP_GRACE} seconds" '+%F %T')" \
      -v recent="$(date -d "-${RECENT} seconds" '+%F %T')" '
    { at = substr($0, 1, 19) }
    /kanban dispatcher: holding singleton dispatcher lock/ {
      lock = at; loop = died = stuck = failed = ""; failures = 0; next
    }
    at < since { next }
    /kanban dispatcher: embedded in gateway/ { loop = at }
    /Supervised task kanban_dispatcher_watcher died/ { died = $0 }
    at < recent { next }
    /kanban dispatcher stuck/ { stuck = $0 }
    /kanban dispatcher \[.*\]: spawned=/ { stuck = "" }
    /kanban dispatcher: (tick failed on board|unexpected watcher error)/ { failed = $0; failures++ }
    END {
      if (died != "") { state = "died"; loop = died }
      else if (lock == "" || lock < since) state = "unknown"
      else if (loop != "") state = "started"
      else if (lock < young) state = "never"
      else state = "starting"
      print state; print lock; print loop; print stuck; print failures + 0; print failed
    }
  ' "$GATEWAY_LOG" 2>/dev/null | brief
}

# A standalone daemon by its arguments: the hermes launcher, `kanban`, an
# optional --board, `daemon`, and after it the hidden --force. Whole
# arguments, so a chat whose prompt has the words in it does not match.
# Without --force the command prints a notice and exits within two
# seconds; it dispatches nothing and is not reported.
standalone_daemons() {
  local dir args i next hermes arg
  for dir in "$PROC_ROOT"/[0-9]*; do
    args=()
    { mapfile -d '' -t args < "$dir/cmdline"; } 2>/dev/null || continue
    hermes=false
    for ((i = 0; i < ${#args[@]}; i++)); do
      if [[ "${args[i]}" != kanban ]]; then
        [[ "${args[i]}" != *hermes* ]] || hermes=true
        continue
      fi
      $hermes || break
      next=$((i + 1))
      while [[ "${args[next]:-}" == --board* ]]; do
        [[ "${args[next]}" != --board ]] || next=$((next + 1))
        next=$((next + 1))
      done
      if [[ "${args[next]:-}" == daemon ]]; then
        for arg in "${args[@]:next + 1}"; do
          # argparse takes a shortened option name while it is unambiguous
          if [[ "$arg" == --fo* && --force == "$arg"* ]]; then
            echo "${dir##*/}"
            break
          fi
        done
      fi
      break
    done
  done
}

{ read -r dispatch; read -r claims; read -r spawn; } <<<"$(config_state)"
case "$dispatch" in
  off)
    problem "kanban.dispatch_in_gateway is false in $CONFIG_FILE, so a gateway that starts now runs no dispatcher. Run ./deploy.sh to re-assert models.yaml." ;;
  unreadable)
    problem "could not read the kanban settings from $CONFIG_FILE" ;;
esac
if [ "$claims" = none ]; then
  problem "kanban.dispatch_profiles is set in $CONFIG_FILE and names no profile, so the dispatcher claims no task. Remove the key."
fi

# 10#: a count written 08 is eight, not a bad octal number.
deadline=$((SECONDS + 10#$WAIT))
# The wait is for a gateway on its way up: no main process yet, the lock
# not taken yet, the loop not started yet. A failed tick does not get
# better by waiting.
while :; do
  pid=$(gateway_pid)
  started=$(gateway_started)
  held=false
  log=()
  if [ "${pid:-0}" != 0 ] && holds_lock "$pid"; then
    held=true
    mapfile -t log < <(loop_log "$started")
  fi
  loop="${log[0]:-unknown}"
  if [[ "$held $loop" =~ ^true\ (started|unknown)$ ]] || [ "$SECONDS" -ge "$deadline" ]; then
    break
  fi
  sleep 1
done

if [ "${pid:-0}" = 0 ]; then
  problem "the gateway is not running (systemd reports no main process for $GATEWAY_UNIT), so nothing starts a ready task"
elif $held; then
  # Worded as what was seen: the lock, and what the log has after it.
  seen="the gateway (pid ${pid}) holds the dispatcher lock"
  stuck="${log[3]:-}"
  failures="${log[4]:-0}"
  minutes=$((RECENT / 60))
  case "$loop" in
    started)
      [ -n "$stuck" ] || [ "$failures" != 0 ] \
        || seen+="; its log has the loop started at ${log[2]}, no dead watcher since, and no stuck or failed tick in the last ${minutes} minutes" ;;
    starting)
      seen+="; it took the lock at ${log[1]} and the loop has not logged its start yet" ;;
  esac
  [ "$dispatch" != unset ] || seen+="; kanban.dispatch_in_gateway is not in the config, which means on"
  [ "$claims" = any ] || [ "$claims" = none ] || seen+="; claims tasks only for ${claims} (kanban.dispatch_profiles)"
  [ "$spawn" = any ] || seen+="; kanban.max_spawn is ${spawn}, so no task starts until it is raised or removed"
  [ ! -e "$HERMES_HOME/ESTOP" ] || seen+="; PAUSED by \`hermes pause\`, no task starts until \`hermes resume\`"
  echo "kanban dispatcher: ${seen}"
  case "$loop" in
    never)
      problem "the loop did not start: the gateway took the lock at ${log[1]} and its log has no \"embedded in gateway\" line after it. Look in ${GATEWAY_LOG} from that time." ;;
    died)
      problem "the task that runs the loop died and the log has no new start after it, so nothing dispatches: ${log[2]}. The traceback is under that line in ${GATEWAY_LOG}; restart the gateway when the cause is fixed." ;;
  esac
  [ -z "$stuck" ] || problem "the gateway reports the queue stuck: ${stuck}"
  [ "$failures" = 0 ] || problem "failed ticks in the gateway's log, ${failures} in the last ${minutes} minutes, the last: ${log[5]:-}"
else
  others=$(other_holders)
  if [ -n "$others" ]; then
    problem "pid $(paste -sd ' ' <<<"$others") holds the dispatcher lock, not the gateway (pid ${pid}): another gateway dispatches in its place"
  else
    problem "NOT running in the gateway (pid ${pid} does not hold ${LOCK_FILE})"
  fi
  said=$(last_start_line)
  if [ -n "$said" ]; then
    when=""
    ! before_start "$said" || when=", before this start"
    echo "kanban dispatcher: the last the gateway log says about starting it${when}: ${said}"
  fi
fi

if [ "${pid:-0}" != 0 ]; then
  override=$(env_override "$pid")
  [ -z "$override" ] || problem "the gateway was started with HERMES_KANBAN_DISPATCH_IN_GATEWAY=${override}, which turns the dispatcher off. Take it out of the unit's environment and restart the gateway."
fi

for daemon in $(standalone_daemons); do
  problem "a standalone \`hermes kanban daemon\` is running (pid ${daemon}). It is deprecated and races the gateway's dispatcher for claims. Stop it: kill ${daemon} (the workers it started keep running)."
done

[ "$PROBLEMS" -eq 0 ]
