#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Verify that the running gateway serves every profile in the fleet.
#
# The desktop app's SSH connections (hermes gateway attach / hermes
# gateway tickets) bind every single-use ticket to one agent, and the
# gateway refuses agents it does not serve: an agent that is stopped,
# or that has a gateway of its own, gets profile_not_served on the
# ticket channel. One gateway serving the whole fleet is therefore the
# precondition for every profile to be reachable over SSH -- and it is
# a precondition nothing else in the deploy stack asserted. This check
# fails closed: a profile whose name does not appear on a served line
# (the check mark) of `hermes gateway list` is reported, not excused.
#
# Read-only: it lists gateways and changes nothing. It never mints a
# ticket (those are credentials); the ticket channel itself was verified by hand on 2026-12-26 (tickets minted for interactive and native-http across default/coder/homelab/life; unknown profiles rejected with unknown_profile).
#
# Usage: gateway_fleet_check.sh [profile ...]
#   With no arguments, checks "default" plus the space-separated names
#   in $FLEET_PROFILES. deploy.sh passes the fleet explicitly.
#
# Known limitation: a profile that grew its own gateway would still
# show a check mark here while the SSH ticket channel refused it;
# `hermes gateway list` does not distinguish that case. The ticket
# channel is the ground truth if this check ever passes yet SSH fails.
#
# Exit 0 = every profile is served; exit 1 = otherwise.

set -euo pipefail

profiles=("$@")
if [ "${#profiles[@]}" -eq 0 ]; then
    read -r -a profiles <<<"${FLEET_PROFILES:-default}"
fi

gw_list="$(hermes gateway list 2>/dev/null || true)"

status=0
for name in "${profiles[@]}"; do
    # A served profile appears as a line like:
    #   "  ✓ homelab                    — PID 2876033"
    # with an optional "(current)" suffix on the default agent. Profile
    # names are [a-z]+ in this fleet, so no regex escaping is needed.
    if grep -Eq "^[[:space:]]*✓[[:space:]]+${name}([[:space:]]|\(|$)" <<<"${gw_list}"; then
        echo "[PASS] gateway serves ${name}"
    else
        echo "[FAIL] ${name}: not served by the running gateway -- SSH"
        echo "       ticket clients will get profile_not_served for it"
        status=1
    fi
done

exit "${status}"
