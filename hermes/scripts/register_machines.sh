#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Register the homelan machines in Hermes' machine registry.
# Idempotent: checks if each machine exists before adding.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
HERMES_BIN="${HERMES_HOME}/hermes-agent/.hermes/bin/hermes"

# Machine definitions: label|target|description
# Add new machines here as they join the tailnet.
# Use short names that match ~/.ssh/config entries (not FQDNs).
# If no SSH config entry exists, use explicit user@host format.
# Note: These machines don't run Hermes - they're for additional compute tasks.
MACHINES=(
    "snoc-strix|snoc-strix|AMD Strix Halo Beelink NUC - primary inference host (lemonade, ROCm, Qwen4-35B). Also used for builds when needed."
    "snoc-shannon|batesste@snoc-shannon|macOS Apple M2 machine on tailnet - general compute tasks"
    "snoc-think|snoc-thinkstation|ROCm/QEMU test box - big parallel build tasks, GPU compute and virtualization testing"
)

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
    DRY_RUN=true
    shift
fi

run() {
    if $DRY_RUN; then
        echo "[dry-run] $*"
    else
        "$@"
    fi
}

echo "==> Registering homelan machines..."

existing=$("${HERMES_BIN}" machines list --json 2>/dev/null || echo "[]")

for machine_def in "${MACHINES[@]}"; do
    IFS='|' read -r label target description <<<"${machine_def}"
    
    # Check if machine already exists
    if echo "${existing}" | jq -e ".[] | select(.label == \"${label}\")" >/dev/null 2>&1; then
        echo "    ${label} (already registered)"
        continue
    fi
    
    echo "    ${label} -> ${target}"
    if $DRY_RUN; then
        echo "[dry-run] ${HERMES_BIN} machines add ${label} ${target} --description \"${description}\""
    else
        # Add the machine; --no-test skips the SSH probe (can be slow on first run)
        # Agent access is enabled by default (can be toggled with machines allow/deny)
        if ! output=$("${HERMES_BIN}" machines add "${label}" "${target}" \
            --description "${description}" \
            --no-test 2>&1); then
            # Check if it's just an "already exists" error (race condition)
            if [[ "${output}" == *"already exists"* ]]; then
                echo "    ${label} (already registered)"
                continue
            else
                echo "    ${label}: FAILED to register"
                echo "${output}"
                exit 1
            fi
        fi
    fi
done

echo "==> Machine registry updated."