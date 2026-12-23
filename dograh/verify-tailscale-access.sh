#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# verify-tailscale-access.sh — verify the dograh stack is reachable tailnet-only
# via `tailscale serve` (HTTPS), including the WebSocket voice path.
#
# Checks:
#   1. UI login page via serve (:3010)  -> HTTP 200 after redirect
#   2. API health via serve (:8000)     -> status:ok AND backend_api_endpoint
#                                          points at the tailscale origin
#   3. MinIO health via serve (:19000)  -> HTTP 200
#   4. WS upgrade passes through serve  -> 101 + Sec-WebSocket-Accept + the
#                                          server's WS close frame, all on
#                                          /api/v1/agent-stream/probe/probe
#                                          (this handler accepts the socket
#                                          before validating the provider, so
#                                          an unauthenticated handshake gets a
#                                          real 101; the close-frame payload
#                                          coming back proves the WS channel is
#                                          genuinely proxied, not just the HTTP
#                                          upgrade headers)
#   5. Voice signaling WS route via serve -> 401/403 (auth-gated; proves the
#                                          /api/v1/ws/signaling route reaches
#                                          the app through serve; a real
#                                          browser call appends ?token=<jwt>)
#   6. Same WS upgrade directly on 127.0.0.1:8000 (comparison: isolates
#      serve problems from app problems)
#   7. Voice line's call page, once deploy.sh has installed it (skipped
#      until then):
#        :3010/hermes-line/          -> the installed page, byte for byte
#        :3010/hermes-line/line.json -> names a workflow
#        :3010/                      -> still the UI's login (the path
#                                       handler did not take the port over)
#        :443/ (the short address)   -> forwards to the call page
#
# TLS is verified strictly (ts.net certs are Let's Encrypt); no -k.
# Exit code: 0 if all checks pass, 1 otherwise.

set -u

# The stack's own Tailscale service name (svc:dograh), which is what the
# API advertises. The same ports are still served under the node's name,
# but check 2 would fail there: the API no longer reports that origin.
TS_HOST="dograh.fold-leaffish.ts.net"
UI="https://${TS_HOST}:3010"
API="https://${TS_HOST}:8000"
MINIO="https://${TS_HOST}:19000"
API_LOCAL="http://127.0.0.1:8000"
# The voice line: the short address, the call page it forwards to (a path
# on the UI's port, so that the page can use the Dograh login), and where
# deploy.sh installs that page.
SHORT="https://${TS_HOST}"
CALL="${UI}/hermes-line/"
CALL_FILE="${HOME}/.local/share/batesste-dograh/voice-line/call/index.html"

FAILURES=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILURES=$((FAILURES + 1)); }

# WebSocket handshake via curl; returns status line + headers + initial frames.
# The Sec-WebSocket-Key below is the RFC 6455 sample value: base64 of exactly
# 16 bytes (dograh's API rejects keys that do not decode to 16 bytes).
ws_response() { # $1 = base URL, $2 = path
  curl -s -i --max-time 10 --http1.1 \
    -H 'Connection: Upgrade' \
    -H 'Upgrade: websocket' \
    -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
    -H 'Sec-WebSocket-Version: 13' \
    "$1/$2" 2>/dev/null | head -30
}

echo "== dograh tailscale-serve access verification ($(date -u '+%F %T UTC')) =="

# --- 1. UI login page via serve ---------------------------------------------
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -L "${UI}/" 2>/dev/null)
if [ "$code" = "200" ]; then
  pass "UI login page: ${UI}/ -> 200 (follows redirect to /auth/login)"
else
  fail "UI login page: got HTTP '$code' from ${UI}/ (expected 200 after redirect)"
fi

# --- 2. API health via serve --------------------------------------------------
health=$(curl -s --max-time 15 "${API}/api/v1/health" 2>/dev/null)
if printf '%s' "$health" | grep -q '"status"[[:space:]]*:[[:space:]]*"ok"'; then
  pass "API health: status ok via ${API}/api/v1/health"
else
  fail "API health: no status:ok in response: ${health:0:200}"
fi
if printf '%s' "$health" | grep -q "\"backend_api_endpoint\"[[:space:]]*:[[:space:]]*\"https://${TS_HOST}:8000\""; then
  pass "API backend_api_endpoint points at tailscale origin (:8000)"
else
  fail "API backend_api_endpoint wrong (UI would send traffic elsewhere): $(printf '%s' "$health" | grep -o '"backend_api_endpoint"[^,]*' || echo missing)"
fi

# --- 3. MinIO health via serve -------------------------------------------------
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "${MINIO}/minio/health/live" 2>/dev/null)
if [ "$code" = "200" ]; then
  pass "MinIO health: ${MINIO}/minio/health/live -> 200"
else
  fail "MinIO health: got HTTP '$code' (expected 200)"
fi

# --- 4. WebSocket upgrade passes through tailscale serve ----------------------
# /api/v1/agent-stream/<provider>/<uuid> accepts the WS before validating the
# provider, then closes with reason "Unknown provider: <name>". An unauthenticated
# probe therefore exercises the full WS path: 101 upgrade, accept header, and a
# server-originated close frame. (The vendor's browser voice path is
# /api/v1/ws/signaling/<wf>/<run>?token=<jwt>, built by the UI as
# backend_api_endpoint with the http->ws scheme swap.)
resp=$(ws_response "$API" "api/v1/agent-stream/probe/probe")
status=$(printf '%s' "$resp" | head -1)
if printf '%s' "$status" | grep -q ' 101 ' \
  && printf '%s' "$resp" | tr -d '\r' | grep -qi '^sec-websocket-accept:' \
  && printf '%s' "$resp" | grep -q 'Unknown provider'; then
  pass "WS upgrade through serve: 101 + Sec-WebSocket-Accept + WS close frame on ${API}/api/v1/agent-stream/probe/probe"
else
  fail "WS upgrade through serve: status='${status:-<none>}' accept-header=$(printf '%s' "$resp" | tr -d '\r' | grep -ci '^sec-websocket-accept:') close-frame=$(printf '%s' "$resp" | grep -c 'Unknown provider')"
fi

# --- 5. Voice signaling WS route reaches the app through serve ----------------
# Unauthenticated: expected 401/403 (auth gate), NOT 404/502 (route broken).
status=$(ws_response "$API" "api/v1/ws/signaling/1/1" | head -1)
if printf '%s' "$status" | grep -Eq ' 40[13] '; then
  pass "Voice signaling route via serve: ${status} (auth-gated as expected; real calls pass ?token=jwt)"
else
  fail "Voice signaling route via serve: got '${status:-<no response>}' (expected 401/403)"
fi

# --- 6. Direct (loopback) WS upgrade, for comparison ---------------------------
resp=$(ws_response "$API_LOCAL" "api/v1/agent-stream/probe/probe")
status=$(printf '%s' "$resp" | head -1)
if printf '%s' "$status" | grep -q ' 101 ' \
  && printf '%s' "$resp" | tr -d '\r' | grep -qi '^sec-websocket-accept:' \
  && printf '%s' "$resp" | grep -q 'Unknown provider'; then
  pass "WS upgrade direct on 127.0.0.1:8000: 101 + accept + close frame (app-side WS healthy)"
else
  fail "WS upgrade direct on 127.0.0.1:8000: status='${status:-<none>}' (expected 101)"
fi

# --- 7. The voice line's call page, on the UI's origin -------------------------
# serve hands ${UI}/hermes-line to the loopback file server's call/ directory
# (mount stripped) and everything else on that port to the UI. Whatever is
# served under that path runs as the UI's origin, so it must be exactly the
# installed page.
if [ -f "$CALL_FILE" ]; then
  if curl -s --max-time 15 "$CALL" 2>/dev/null | cmp -s - "$CALL_FILE"; then
    pass "Call page: ${CALL} -> the installed page, byte for byte"
  else
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$CALL" 2>/dev/null)
    fail "Call page: ${CALL} is not the installed page (HTTP '$code'; is /hermes-line a handler on svc:dograh :3010?)"
  fi
  line=$(curl -s --max-time 15 "${CALL}line.json" 2>/dev/null)
  if printf '%s' "$line" | grep -Eq '"workflow_id"[[:space:]]*:[[:space:]]*[1-9][0-9]*[,}]'; then
    pass "Call page line.json: $(printf '%s' "$line" | grep -Eo '"workflow_id"[[:space:]]*:[[:space:]]*[0-9]+')"
  else
    fail "Call page line.json: no workflow_id at ${CALL}line.json (hermes-voice-provision.py writes it): ${line:0:120}"
  fi
  landed=$(curl -s -o /dev/null -w '%{http_code} %{url_effective}' --max-time 15 -L "${UI}/" 2>/dev/null)
  if [ "$landed" = "200 ${UI}/auth/login" ]; then
    pass "UI beside the call page: ${UI}/ -> still the UI's login"
  else
    fail "UI beside the call page: ${UI}/ ended at '$landed' (expected 200 ${UI}/auth/login)"
  fi
  if curl -s --max-time 15 "${SHORT}/" 2>/dev/null | grep -qF "url=${CALL}\""; then
    pass "Short address: ${SHORT}/ -> forwards to ${CALL}"
  else
    fail "Short address: ${SHORT}/ does not forward to ${CALL} (hermes-voice-provision.py writes the page that does)"
  fi
else
  echo "SKIP  Call page: not installed yet (${CALL_FILE}); deploy.sh installs it"
fi

echo "=========================================================================="
if [ "$FAILURES" -eq 0 ]; then
  echo "RESULT: ALL CHECKS PASSED"
  exit 0
else
  echo "RESULT: ${FAILURES} CHECK(S) FAILED"
  exit 1
fi
