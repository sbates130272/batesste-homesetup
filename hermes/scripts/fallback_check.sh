#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Verify the fallback provider chain in the live Hermes config.
#
# Two failure modes, both seen in December 2026, and `hermes fallback
# check` alone only covers the second:
#
#   1. A config rewrite drops `fallback_providers` entirely -- the v56
#      rewrite on 2026-12-05 did, and the daily Homelan check failed
#      outright on 2026-12-07 because the primary was down with no chain
#      to catch it. `hermes fallback check` exits 0 on an EMPTY chain
#      (there is no entry to be "not ready"), so that case needs an
#      explicit non-empty assert here.
#
#   2. An entry is present but misconfigured -- a stale key, a model the
#      endpoint does not serve. `hermes fallback check` catches that and
#      exits 1; this script forwards its verdict.
#
# Static mode only: no inference request is sent, so this costs no GTT and
# cannot evict the resident model. Use `hermes fallback check --live` by
# hand when you need to prove an endpoint actually answers.
#
# Exit 0 = chain present and every entry ready; exit 1 = otherwise.

set -euo pipefail

HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
CONFIG_FILE="${HERMES_CONFIG:-$HERMES_HOME/config.yaml}"

# --- 1. The chain must exist. An empty chain is the failure this exists
# for, and `hermes fallback check` alone does not catch it.
if [ ! -r "$CONFIG_FILE" ]; then
  echo "fallback chain: $CONFIG_FILE not readable"
  exit 1
fi

count=$(python3 - "$CONFIG_FILE" <<'PY' 2>/dev/null || echo "-1"
import sys
try:
    import yaml
    cfg = yaml.safe_load(open(sys.argv[1])) or {}
    fb = cfg.get("fallback_providers") or []
    print(len(fb) if isinstance(fb, list) else -1)
except Exception:
    print(-1)
PY
)

if [ "$count" = "-1" ]; then
  echo "fallback chain: could not read fallback_providers from $CONFIG_FILE"
  exit 1
fi
if [ "$count" -eq 0 ]; then
  echo "fallback chain: chain is EMPTY (a config rewrite dropped it). Run ./deploy.sh to re-assert models.yaml."
  exit 1
fi

# --- 2. The entries must resolve. Static check, no inference.
hermes_bin="$(command -v hermes || true)"
if [ -z "$hermes_bin" ] && [ -x "$HERMES_HOME/hermes-agent/.hermes/bin/hermes" ]; then
  hermes_bin="$HERMES_HOME/hermes-agent/.hermes/bin/hermes"
fi
if [ -z "$hermes_bin" ]; then
  echo "fallback chain: hermes CLI not found, cannot verify the $count-entry chain"
  exit 1
fi

if out=$("$hermes_bin" fallback check 2>&1); then
  echo "fallback chain: $count entries, all ready (static)"
  exit 0
else
  echo "fallback chain: $count entries configured but not all ready:"
  printf '%s\n' "$out" | tail -6 | sed 's/^/    /' || true
  exit 1
fi
