#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Report which of the variables this deployment needs are present in
# ~/.hermes/.env. Names only: no value is read into a variable, compared
# or printed.
#
# sync-secrets.sh keeps two credentials in step with the dotfiles. The
# rest were placed by hand, and a hand-placed credential fails the way the
# GitHub PAT did: revoked, unnoticed, with nothing that even knew it was
# supposed to be there. This is the list of what is supposed to be there.
#
# Exit 0 when every required name is present, 1 otherwise.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERMES_ENV="${HERMES_ENV:-$HOME/.hermes/.env}"
MANIFEST="${MANIFEST:-$HERE/env.manifest}"

[[ -r "$HERMES_ENV" ]] || { echo "error: $HERMES_ENV not readable" >&2; exit 1; }

present() { grep -q "^$1=." "$HERMES_ENV"; }

# What the overlays reference, so a server added to mcp.yaml cannot be
# forgotten here.
derived=$(
    { grep -vE '^\s*#' "$HERE"/mcp.yaml | grep -oE '\$\{[A-Z_][A-Z0-9_]*\}' | tr -d '${}'
      grep -ohE '^\s*key_env:\s*[A-Z_][A-Z0-9_]*' "$HERE"/*.yaml | awk '{print $2}'
    } | sort -u
)

MISSING=0
report() {  # report <level> <name>
    if present "$2"; then
        printf '  present   %s\n' "$2"
    elif [[ "$1" == required ]]; then
        printf '  MISSING   %s\n' "$2"; MISSING=$((MISSING + 1))
    elif [[ "$1" == expected ]]; then
        printf '  absent    %s (expected)\n' "$2"
    else
        printf '  absent    %s (optional)\n' "$2"
    fi
}

for name in $derived; do report required "$name"; done
while read -r level name _; do
    [[ "$level" =~ ^(required|expected|optional)$ ]] || continue
    grep -qx "$name" <<<"$derived" || report "$level" "$name"
done < "$MANIFEST"

# See sync-secrets.sh: a key `hermes model` or the dashboard minted for a
# custom endpoint is a copy of the Lemonade key nothing rotates.
if generated=$(grep -oE '^HERMES_(CUSTOM|PROVIDER)_[A-Z0-9_]+_API_KEY' "$HERMES_ENV"); then
    while IFS= read -r name; do
        printf '  stray     %s (Hermes-generated endpoint key; nothing here rotates it)\n' "$name"
    done <<<"$generated"
fi

if [[ "$MISSING" -gt 0 ]]; then
    echo "environment: $MISSING required variable(s) missing from $HERMES_ENV"
    exit 1
fi
echo "environment: every required variable is present"
