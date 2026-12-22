#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Lemonade server health check -- reachability, an inference probe, and a
# GPU/resource check over SSH to snoc-strix.
#
# The list of models it expects is read out of ~/.hermes/config.yaml rather
# than hardcoded. The previous version of this script carried its own list,
# which went stale the moment the routing changed and then cheerfully
# reported FAIL for a model nothing used any more. Whatever Hermes is
# configured to call is exactly what needs to be resident.
#
# Exit 0 = all checks pass, exit 1 = at least one failure.

set -euo pipefail

LEMONADE_URL="${LEMONADE_URL:-https://snoc-strix.fold-leaffish.ts.net:13305}/v1"
SSH_HOST="${SSH_HOST:-snoc-strix}"
ENV_FILE="${HERMES_ENV:-$HOME/.hermes/.env}"
CONFIG_FILE="${HERMES_CONFIG:-$HOME/.hermes/config.yaml}"
CURL_TIMEOUT=10
# A cold model load on a busy GPU runs past 30s, at which point curl gives
# up and reports HTTP 000. Keep this above worst-case cold start.
INFERENCE_MAX_TIME="${INFERENCE_MAX_TIME:-180}"
SSH_TIMEOUT=10

# The tailnet must not go through the corporate proxy; see
# sync-secrets.sh. Appended rather than defaulted, because the
# inherited NO_PROXY is usually already set to something short like
# "localhost,127.0.0.1" -- a `${NO_PROXY:-...}` default would keep that
# and every request would come back HTTP 000 through tinyproxy.
export NO_PROXY="${NO_PROXY:+$NO_PROXY,}.ts.net,localhost,127.0.0.1"
export no_proxy="$NO_PROXY"

PASS=0
FAIL=0
WARN=0
RESULTS=()

record() {
  local tier="$1" status="$2" detail="$3"
  case "$status" in
    PASS) PASS=$((PASS + 1)) ;;
    WARN) WARN=$((WARN + 1)) ;;
    *)    FAIL=$((FAIL + 1)) ;;
  esac
  RESULTS+=("[$status] $tier: $detail")
}

for dep in curl jq python3; do
  command -v "$dep" >/dev/null || { echo "missing dependency: $dep" >&2; exit 1; }
done

# --- What this deployment actually needs ------------------------------------

EXPECTED_MODELS=()
PROBE_MODEL=""

load_expected_models() {
  if [ ! -r "$CONFIG_FILE" ]; then
    record "Setup" "FAIL" "$CONFIG_FILE not readable"
    return 1
  fi
  # Every distinct model named anywhere in the routing table: the default,
  # the fallbacks, delegation, and each auxiliary task.
  local models
  models=$(python3 - "$CONFIG_FILE" <<'PY' 2>/dev/null || true
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1])) or {}
seen, out = set(), []
def add(m):
    if m and m not in seen:
        seen.add(m); out.append(m)
add((cfg.get("model") or {}).get("default"))
for fb in cfg.get("fallback_providers") or []:
    add((fb or {}).get("model"))
add((cfg.get("delegation") or {}).get("model"))
for task in (cfg.get("auxiliary") or {}).values():
    if isinstance(task, dict):
        add(task.get("model"))
stt = ((cfg.get("stt") or {}).get("openai") or {})
if (cfg.get("stt") or {}).get("enabled") and (cfg.get("stt") or {}).get("provider") == "openai":
    add(stt.get("model"))
print("\n".join(out))
PY
)
  if [ -z "$models" ]; then
    record "Setup" "FAIL" "no models found in $CONFIG_FILE"
    return 1
  fi
  mapfile -t EXPECTED_MODELS <<<"$models"
  PROBE_MODEL="${EXPECTED_MODELS[0]}"
}

load_api_key() {
  [ -r "$ENV_FILE" ] || { record "Setup" "FAIL" "$ENV_FILE not found"; return 1; }
  LEMONADE_API_KEY=$(grep -m1 '^LEMONADE_API_KEY=' "$ENV_FILE" | cut -d= -f2- | tr -d '"'"'"'')
  [ -n "${LEMONADE_API_KEY:-}" ] || {
    record "Setup" "FAIL" "LEMONADE_API_KEY not set in $ENV_FILE"
    return 1
  }
  export LEMONADE_API_KEY
}

# --- Tier 1: reachability ---------------------------------------------------

# Maps each expected model to the endpoint that serves it, read from the
# live config's providers table: the default, each fallback, delegation
# and each auxiliary task that names a model are paired with their own
# provider's endpoint; the STT model rides the primary.
# Checking every model against the primary endpoint alone flagged the
# cross-host fallback -- a gaming model that can never be on strix -- as
# missing on every run (seen 2026-12-21: MiniCPM5 "not served" while it
# sat fine on snoc-gaming).
model_endpoints() {
  python3 - "$CONFIG_FILE" "$LEMONADE_URL" <<'PY' 2>/dev/null || true
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1])) or {}
primary = sys.argv[2]
providers = cfg.get("providers") or {}

def api_for(name):
    return ((providers.get(name) or {}).get("api")) or primary

pairs = []
m = cfg.get("model") or {}
if m.get("default"):
    pairs.append((m["default"], api_for(m.get("provider"))))
for fb in cfg.get("fallback_providers") or []:
    if (fb or {}).get("model"):
        pairs.append((fb["model"], api_for(fb.get("provider"))))
d = cfg.get("delegation") or {}
if d.get("model"):
    pairs.append((d["model"], api_for(d.get("provider"))))
# An auxiliary task that names a model, on the provider it names; one
# left on `auto` uses the main agent's. A provider that is not in this
# config's table (a hosted one, say) has no endpoint here to ask: "-".
for task in (cfg.get("auxiliary") or {}).values():
    if isinstance(task, dict) and task.get("model"):
        name = task.get("provider")
        if name in providers:
            pairs.append((task["model"], api_for(name)))
        elif name in (None, "", "auto"):
            pairs.append((task["model"], api_for(m.get("provider"))))
        else:
            pairs.append((task["model"], "-"))
stt_cfg = cfg.get("stt") or {}
stt = stt_cfg.get("openai") or {}
if stt_cfg.get("enabled") and stt_cfg.get("provider") == "openai" and stt.get("model"):
    # STT rides the primary Lemonade host via STT_OPENAI_BASE_URL.
    pairs.append((stt["model"], primary))
seen = set()
for model, url in pairs:
    if (model, url) not in seen:
        seen.add((model, url))
        print(f"{model}\t{url}")
PY
}

# Fetch one endpoint's model list into OUT_FILE. Sets ENDPOINT_CODE;
# must be called directly, never in a command substitution -- the first
# cut of this function set the global from inside $(...), where the
# assignment died with the subshell and every check read HTTP ?.
fetch_models() {
  local url="$1" out="$2" resp http_code
  resp=$(curl -sk -w "\n%{http_code}" \
    --connect-timeout "$CURL_TIMEOUT" --max-time "$CURL_TIMEOUT" \
    -H "Authorization: Bearer $LEMONADE_API_KEY" \
    "${url%/}/models" 2>&1) || true
  http_code=$(echo "$resp" | tail -n1)
  echo "$resp" | sed '$d' > "$out"
  ENDPOINT_CODE="$http_code"
  return 0
}

check_reachability() {
  local pairs model url code checked=0 skipped=0 missing=() body_files=()
  local -A served=()   # url -> body file, fetched once per endpoint
  local -A codes=()    # url -> the HTTP status that fetch returned
  pairs=$(model_endpoints)
  if [ -z "$pairs" ]; then
    record "Reachability" "FAIL" "no model/provider pairs resolved from $CONFIG_FILE"
    return
  fi
  while IFS=$'\t' read -r model url; do
    [ -n "$model" ] || continue
    if [ "$url" = "-" ]; then
      record "Reachability" "WARN" \
        "$model not checked: its auxiliary task names a provider with no endpoint in this config"
      skipped=$((skipped + 1))
      continue
    fi
    if [ -z "${served[$url]:-}" ]; then
      local body_file
      body_file=$(mktemp)
      body_files+=("$body_file")
      fetch_models "$url" "$body_file"
      code="${ENDPOINT_CODE:-?}"
      served[$url]="$body_file"
      codes[$url]="$code"
      # Primary-endpoint problems stay hard failures: 401/403 is the
      # September key-rotation outage, named here because that is the
      # fix; anything else means the server Hermes depends on is not
      # answering at all.
      if [ "$url" = "$LEMONADE_URL" ]; then
        if [ "$code" = "401" ] || [ "$code" = "403" ]; then
          record "Reachability" "FAIL" \
            "/v1/models returned HTTP $code -- run hermes/sync-secrets.sh"
          rm -f "${body_files[@]}"
          return
        fi
        if [ "$code" != "200" ]; then
          record "Reachability" "FAIL" "/v1/models returned HTTP $code (expected 200)"
          rm -f "${body_files[@]}"
          return
        fi
      fi
    fi
    # A non-primary host that is not answering is the designed state:
    # snoc-gaming is a gaming PC, off much of the time, and the fallback
    # chain exists precisely to absorb that. Not a failure -- for the
    # first model looked up on that host or for any after it.
    # A host that answers and refuses the key is a different thing: it is
    # up, and its copy of the key has drifted, which is the failure this
    # check exists to catch.
    if [ "${codes[$url]}" = "401" ] || [ "${codes[$url]}" = "403" ]; then
      record "Reachability" "FAIL" \
        "$model on $url: HTTP ${codes[$url]} -- that host is up and refuses the key; its copy is out of date"
      continue
    fi
    if [ "${codes[$url]}" != "200" ]; then
      record "Reachability" "WARN" \
        "$model on $url not checked: HTTP ${codes[$url]} (a powered-off fallback host is normal; the chain absorbs it)"
      skipped=$((skipped + 1))
      continue
    fi
    checked=$((checked + 1))
    jq -e --arg m "$model" \
      '[.data[]?.id] | index($m) != null' < "${served[$url]}" >/dev/null 2>&1 \
      || missing+=("$model")
  done <<<"$pairs"
  rm -f "${body_files[@]}"

  if [ ${#missing[@]} -gt 0 ]; then
    record "Reachability" "FAIL" "HTTP 200 but not served: ${missing[*]}"
  elif [ "$checked" -eq 0 ]; then
    record "Reachability" "FAIL" "no configured model could be checked on any endpoint"
  else
    local note=""
    [ "$skipped" -gt 0 ] && note=" ($skipped not checked, see the warnings)"
    record "Reachability" "PASS" \
      "HTTP 200, all $checked reachable model(s) served on their own endpoint$note"
  fi
}

# --- Tier 2: inference probe ------------------------------------------------

# Best-effort assistant text from an OpenAI-style response: models here
# variously answer with a string, a content-part array, or reasoning fields.
extract_content() {
  jq -r '
    def as_text($x):
      if   $x == null            then ""
      elif ($x | type) == "string" then $x
      elif ($x | type) == "array"  then
        $x | map(if type == "object" then ((.text // "") | tostring) else "" end) | join("")
      else "" end;
    (.choices // [])[0] as $c
    | if $c == null then "" else
        as_text($c.message.content) + as_text($c.message.reasoning_content) + ($c.text // "")
      end' 2>/dev/null | tr -d '\r'
}

probe_model() {
  local model="$1" body_file http_code content
  body_file=$(mktemp)
  http_code=$(curl -sk -o "$body_file" -w "%{http_code}" \
    --connect-timeout "$CURL_TIMEOUT" --max-time "$INFERENCE_MAX_TIME" \
    -H "Authorization: Bearer $LEMONADE_API_KEY" -H "Content-Type: application/json" \
    -d "$(jq -nc --arg m "$model" \
      '{model:$m, messages:[{role:"user",content:"Say OK"}], max_tokens:8, temperature:0}')" \
    "$LEMONADE_URL/chat/completions" | tr -d '\r\n') || true
  content=$(extract_content <"$body_file")
  rm -f "$body_file"
  PROBE_CODE="$http_code"
  PROBE_CHARS="${#content}"
  [ "$http_code" = "200" ] && [ -n "$content" ]
}

check_inference() {
  # Only the default model is probed. Probing every configured model
  # would load the fallback 4B beside the 35B on every health check,
  # which spends the GTT headroom this check exists to protect.
  if probe_model "$PROBE_MODEL"; then
    record "Inference" "PASS" "$PROBE_MODEL responded ($PROBE_CHARS chars)"
    return
  fi
  local first_code="$PROBE_CODE" first_chars="$PROBE_CHARS"

  local alt="${EXPECTED_MODELS[1]:-}"
  if [ -n "$alt" ] && probe_model "$alt"; then
    record "Inference" "FAIL" \
      "$PROBE_MODEL failed (HTTP $first_code, $first_chars chars) but fallback $alt is healthy"
    return
  fi
  record "Inference" "FAIL" \
    "chat/completions: $PROBE_MODEL HTTP ${first_code:-?}, ${alt:-no fallback} HTTP ${PROBE_CODE:-?}"
}

# --- Tier 3: the server host ------------------------------------------------

check_resources() {
  local ssh_cmd="ssh -o ConnectTimeout=$SSH_TIMEOUT -o BatchMode=yes $SSH_HOST"

  # GTT, not VRAM. snoc-strix is a Strix Halo: "VRAM" there is the 512 MB
  # BIOS carve-out and says nothing, while every model lives in GTT. This
  # check read VRAM until December 2026 and reported a healthy 29% while
  # loom-serve was dying of RESOURCE_EXHAUSTED at 98% GTT.
  local mem total used pct
  mem=$($ssh_cmd "rocm-smi --showmeminfo gtt 2>/dev/null" 2>&1) || true
  if echo "$mem" | grep -q "GTT Total Memory"; then
    total=$(echo "$mem" | grep "GTT Total Memory" | awk '{print $NF}')
    used=$(echo "$mem" | grep "GTT Total Used" | awk '{print $NF}')
    if [ -n "$total" ] && [ -n "$used" ] && [ "$total" -gt 0 ] 2>/dev/null; then
      pct=$(( used * 100 / total ))
      # Not a failure on its own: resident models are *meant* to fill it.
      # Past 90% the next long context exhausts the driver, and loom-serve
      # does not degrade when that happens, it exits mid-stream.
      if [ "$pct" -gt 90 ]; then
        record "GPU-GTT" "FAIL" "${pct}% used -- one long context from RESOURCE_EXHAUSTED"
      else
        record "GPU-GTT" "PASS" "${pct}% used"
      fi
    else
      record "GPU-GTT" "FAIL" "could not parse rocm-smi GTT values"
    fi
  else
    record "GPU-GTT" "FAIL" "rocm-smi unreachable or no output"
  fi

  local lemond_status
  lemond_status=$($ssh_cmd "systemctl is-active lemond.service 2>/dev/null" 2>&1) || true
  if [ "$lemond_status" = "active" ]; then
    record "Service-lemond" "PASS" "active"
  else
    record "Service-lemond" "FAIL" "${lemond_status:-unreachable}"
  fi

  # Any backend, not llama-server by name: the main model is served by
  # loom-serve, and a box running only that used to fail this check.
  local backend_count
  backend_count=$($ssh_cmd "pgrep -c -x 'llama-server|loom-serve' 2>/dev/null" 2>&1) || true
  if [ -n "$backend_count" ] && [ "$backend_count" -ge 1 ] 2>/dev/null; then
    record "Backends" "PASS" "$backend_count llama-server/loom-serve process(es)"
  else
    record "Backends" "FAIL" "no llama-server or loom-serve process"
  fi

  local disk_pct
  disk_pct=$($ssh_cmd "df / --output=pcent | tail -1 | tr -d ' %'" 2>&1) || true
  if [ -n "$disk_pct" ] && [ "$disk_pct" -ge 0 ] 2>/dev/null; then
    if [ "$disk_pct" -gt 85 ]; then
      record "Disk" "FAIL" "${disk_pct}% used (threshold 85%)"
    else
      record "Disk" "PASS" "${disk_pct}% used"
    fi
  else
    record "Disk" "FAIL" "could not read disk usage"
  fi
}

# --- Main -------------------------------------------------------------------

if load_expected_models && load_api_key; then
  check_reachability
  check_inference
fi
check_resources

echo "=== Lemonade Health Check ==="
[ ${#EXPECTED_MODELS[@]} -gt 0 ] && echo "  models from $CONFIG_FILE: ${EXPECTED_MODELS[*]}"
for r in "${RESULTS[@]}"; do echo "  $r"; done
summary="$PASS passed, $FAIL failed"
[ "$WARN" -gt 0 ] && summary="$summary, $WARN warned"
echo "=== Summary: $summary ==="

[ "$FAIL" -gt 0 ] && exit 1
exit 0
