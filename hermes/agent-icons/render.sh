#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Re-render the agent pictures: every <name>.svg beside this script to
# <name>.png. The PNGs are committed, so a deploy needs no browser. Run
# this only after editing an SVG, and look at each PNG afterwards: a
# picture that is blank or cut off has the right size too.
#
# 256x256 is what the apps make of an uploaded picture. Never 160x160:
# every client takes a PNG of exactly that size for the placeholder the
# Webapp draws of its own face, and does not show it.
#
# google-chrome, not the snap chromium, which cannot read /tmp.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHROME="${CHROME:-google-chrome}"
EDGE=256
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

for svg in "$HERE"/*.svg; do
    name="$(basename "$svg" .svg)"
    { printf '<!doctype html><style>html,body{margin:0}svg{display:block}</style>'
      cat "$svg"; } > "$T/$name.html"
    "$CHROME" --headless=new --no-sandbox --force-device-scale-factor=1 \
        --hide-scrollbars --user-data-dir="$T/chrome" --window-size="$EDGE,$EDGE" \
        --screenshot="$T/$name.png" "file://$T/$name.html" > "$T/chrome.log" 2>&1 \
        || { cat "$T/chrome.log" >&2; exit 1; }
    # Width and height, from the PNG header.
    size="$(od -An -j16 -N8 -tu4 --endian=big "$T/$name.png" | tr -s ' ')"
    if [[ "$size" != " $EDGE $EDGE" ]]; then
        echo "Error: $name.png came out as${size}, not $EDGE $EDGE -- not installed" >&2
        exit 1
    fi
    install -m 0644 "$T/$name.png" "$HERE/$name.png"
    echo "$name.png: ${EDGE}x${EDGE}, $(stat -c %s "$HERE/$name.png") bytes"
done
