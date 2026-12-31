#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Set up hermes shell completion using the built-in completion command.
# Generates and caches the completion script for fast shell startup.

set -euo pipefail

HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
HERMES_BIN="${HERMES_HOME}/hermes-agent/.hermes/bin/hermes"
CACHE_DIR="${HERMES_HOME}/cache/completion"
CACHE_FILE="${CACHE_DIR}/hermes-completion.bash"

echo "==> Setting up hermes shell completion..."

# Create cache directory
mkdir -p "${CACHE_DIR}"

# Generate completion script if it doesn't exist or is older than the hermes binary
if [[ ! -f "${CACHE_FILE}" ]] || [[ "${HERMES_BIN}" -nt "${CACHE_FILE}" ]]; then
    echo "    Generating completion script..."
    "${HERMES_BIN}" completion bash > "${CACHE_FILE}"
    echo "    Cached at: ${CACHE_FILE}"
else
    echo "    Using cached completion script"
fi

# Add to .bashrc if not already present
BASHRC="${HOME}/.bashrc"
MARKER="# hermes completion (managed by homesetup)"

if grep -q "${MARKER}" "${BASHRC}" 2>/dev/null; then
    echo "    .bashrc already configured"
else
    echo "    Adding to .bashrc..."
    cat >> "${BASHRC}" << EOF

${MARKER}
if [ -f "${CACHE_FILE}" ]; then
    source "${CACHE_FILE}"
fi
EOF
    echo "    Added completion sourcing to .bashrc"
fi

echo "==> Done. Restart your shell or run: source ~/.bashrc"
echo "    Test with: hermes <TAB>"