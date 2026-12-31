#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Wire argcomplete into hermes for shell completion.
# Idempotent: safe to run multiple times.

set -euo pipefail

HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
HERMES_BIN="${HERMES_HOME}/hermes-agent/.hermes/bin/hermes"

# Find the Python interpreter hermes uses (extract from the exec line)
HERMES_PY="$(head -n5 "$HERMES_BIN" | grep 'exec.*python' | sed 's/.*exec \([^ ]*python[^ ]*\).*/\1/')"

if [[ -z "$HERMES_PY" ]]; then
    echo "Error: could not find Python interpreter in $HERMES_BIN" >&2
    exit 1
fi

echo "==> Setting up argcomplete for hermes..."
echo "    Python: $HERMES_PY"

# 1. Install argcomplete if not already present
if ! "$HERMES_PY" -c "import argcomplete" 2>/dev/null; then
    echo "    Installing argcomplete..."
    "$HERMES_PY" -m pip install --user argcomplete >/dev/null 2>&1
else
    echo "    argcomplete already installed"
fi

# 2. Create sitecustomize.py hook in user site-packages
USER_SITE="$("$HERMES_PY" -c 'import site; print(site.getusersitepackages())')"
mkdir -p "$USER_SITE"
SITECUSTOMIZE="$USER_SITE/sitecustomize.py"

if [[ -f "$SITECUSTOMIZE" ]]; then
    echo "    sitecustomize.py already exists"
else
    echo "    Creating sitecustomize.py hook..."
    cat > "$SITECUSTOMIZE" << 'EOF'
"""
sitecustomize.py - Wire argcomplete into hermes automatically.

This hook activates argcomplete only when _ARGCOMPLETE is set in the
environment (i.e., when the user actually hits Tab). Zero overhead during
normal runs.

Installed by: hermes/scripts/setup_argcomplete.sh
"""
import os

if "_ARGCOMPLETE" in os.environ:
    try:
        import argparse
        import argcomplete
        
        # Patch ArgumentParser.parse_args to call argcomplete.autocomplete
        _orig_parse_args = argparse.ArgumentParser.parse_args
        
        def _patched_parse_args(self, *args, **kwargs):
            argcomplete.autocomplete(self)
            return _orig_parse_args(self, *args, **kwargs)
        
        argparse.ArgumentParser.parse_args = _patched_parse_args
    except ImportError:
        # argcomplete not installed - skip silently
        pass
EOF
fi

# 3. Add PYTHON_ARGCOMPLETE_OK marker to the entrypoint script
if head -c 1024 "$HERMES_BIN" | grep -q "PYTHON_ARGCOMPLETE_OK"; then
    echo "    PYTHON_ARGCOMPLETE_OK marker already present"
else
    echo "    Adding PYTHON_ARGCOMPLETE_OK marker..."
    sed -i '2i # PYTHON_ARGCOMPLETE_OK' "$HERMES_BIN"
fi

echo "==> Done. Test with: hermes <TAB>"
echo "    (requires: activate-global-python-argcomplete in your shell)"
