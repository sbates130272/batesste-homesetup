import json
import re
import sqlite3
import subprocess
import threading
import time
import random
import requests
from pathlib import Path

MAX_WORDS = 3
MAX_CHARS = 28
SUFFIX_CHARS = 4  # "-NNN"
# What this plugin writes: hyphenated lowercase words and a 3-digit suffix.
CLAMPED_RE = re.compile(r"^[^\sA-Z]+-\d{3}$")
DB_PATH = Path.home() / ".hermes" / "state.db"
CLAMPED_FILE = Path.home() / ".hermes" / "session-title-clamp.json"

def _load_clamped():
    try:
        return set(json.loads(CLAMPED_FILE.read_text()))
    except Exception:
        return set()

def _save_clamped():
    try:
        CLAMPED_FILE.write_text(json.dumps(sorted(clamped_sessions)[-500:]))
    except Exception:
        pass

clamped_sessions = _load_clamped()
# Sessions a thread is working on now. Kept apart from clamped_sessions,
# which is only added to once a rename has succeeded: marking a session
# done at session start meant one that got no title in time, or whose
# rename failed, was never looked at again.
in_flight = set()

def get_llm_title(title: str) -> str:
    """Use LLM to pick the 3 best words from the title."""
    try:
        # Log to a file to see if this is being called
        log_file = Path.home() / ".hermes" / "logs" / "session-title-clamp-debug.log"
        with open(log_file, 'a') as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] get_llm_title called with: {title}\n")
        
        # Read config to get auxiliary model settings
        import yaml
        with open(Path.home() / ".hermes" / "config.yaml") as f:
            config = yaml.safe_load(f)
        
        aux_config = config.get('auxiliary', {}).get('title_generation', {})
        provider = aux_config.get('provider', 'auto')
        model = aux_config.get('model', '')
        base_url = aux_config.get('base_url', '')
        api_key = aux_config.get('api_key', '')
        extra_body = aux_config.get('extra_body') or {}
        
        # If provider is 'auto' or not configured, use the default provider from model config
        if not base_url or provider == 'auto':
            # Get the default provider from model config
            model_config = config.get('model', {})
            default_provider = model_config.get('provider', '')
            
            if default_provider:
                provider_config = config.get('providers', {}).get(default_provider, {})
                base_url = provider_config.get('api', '')
                model = model or provider_config.get('default_model', '')
                api_key = provider_config.get('key_env', '')
        
        if not base_url or not model:
            with open(log_file, 'a') as f:
                f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] ERROR: No base_url or model configured\n")
            return None
        
        # Make API call to get best 3 words
        prompt = (
            f"Extract exactly 3 words from this session title that capture its core "
            f"subject or gist — what the session is fundamentally about. Prefer "
            f"concrete nouns, technical terms, and proper names that are central to "
            f"the topic. Avoid generic words and stopwords (e.g. can, you, the, a, "
            f"issue, problem, help, seems, continue, take, look, make, get, use, new, "
            f"good, bad, way, thing). Return ONLY the 3 words, lowercase, separated "
            f"by spaces, nothing else. Title: {title}"
        )
        
        headers = {"Content-Type": "application/json"}
        import os
        
        # Try environment variable first, then fall back to .env file
        actual_key = os.environ.get(api_key, '') if api_key else ''
        
        if not actual_key and api_key:
            # Try to read from .env file
            env_file = Path.home() / ".hermes" / ".env"
            if env_file.exists():
                with open(env_file) as f:
                    for line in f:
                        if line.strip().startswith(f"{api_key}="):
                            actual_key = line.split("=", 1)[1].strip()
                            break
        
        with open(log_file, 'a') as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] Config: base_url={base_url}, model={model}, api_key={'SET' if actual_key else 'NOT SET'}\n")
        
        # Only add API key if it's actually set
        if actual_key:
            headers["Authorization"] = f"Bearer {actual_key}"
        
        payload = {
            "model": model,
            "messages": [{"role": "user", "content": prompt}],
            "max_tokens": 512,
            "temperature": 0.3
        }
        if extra_body:
            payload.update(extra_body)  # e.g. chat_template_kwargs.enable_thinking=false
        response = requests.post(
            f"{base_url}/chat/completions",
            json=payload,
            headers=headers,
            timeout=(5, 120)  # (connect, read) — Loom prefill can exceed 10s
        )
        
        with open(log_file, 'a') as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] Response status: {response.status_code}\n")
        
        # Check for auth errors (401/403) - treat as failure and fall back
        if response.status_code in [401, 403]:
            # API key not configured, will fall back to simple truncation
            with open(log_file, 'a') as f:
                f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] Auth error, falling back\n")
            pass
        elif response.status_code == 200:
            result = response.json()
            content = result['choices'][0]['message']['content'].strip()
            with open(log_file, 'a') as f:
                f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] LLM returned: '{content}'\n")
            # Handle empty or invalid response
            if not content:
                with open(log_file, 'a') as f:
                    f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] Empty LLM response, falling back\n")
                return None
            words = content.split()
            # Detect prose/explanation (model explaining itself instead of returning a
            # keyword list): sentence punctuation, quotes, newlines, or excessive length.
            # A short space-separated keyword list (even 4-8 words) is NOT prose.
            is_prose = (
                len(words) > 10
                or '\n' in content
                or '"' in content
                or '. ' in content
            )
            if is_prose:
                with open(log_file, 'a') as f:
                    f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] LLM returned prose ({len(words)} words), falling back\n")
                return None
            if len(words) >= 3:
                return " ".join(words[:3])
            elif words:
                with open(log_file, 'a') as f:
                    f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] LLM returned fewer than 3 words ({len(words)}), will clamp in clamp_title\n")
                return " ".join(words)  # Return what we have for clamp_title to handle
            else:
                # LLM returned empty string
                with open(log_file, 'a') as f:
                    f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] LLM returned empty string\n")
                return None
    except Exception as e:
        # Fall back to simple truncation on error
        log_file = Path.home() / ".hermes" / "logs" / "session-title-clamp-debug.log"
        with open(log_file, 'a') as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] Exception: {e}\n")
        pass
    
    return None

def clamp_title(title: str) -> str:
    """Truncate title to MAX_WORDS words, lowercased with hyphens, plus random number."""
    # Try LLM first
    llm_result = get_llm_title(title)
    
    if llm_result:
        words = llm_result.lower().split()
    else:
        # Fallback: take first MAX_WORDS words
        words = title.strip().lower().split()[:MAX_WORDS]
    
    # Join with hyphens, inside the budget the suffix leaves. Three long
    # words used to run to 38 characters: drop words from the end first,
    # and cut the last one only if a single word is still too long.
    words = words[:MAX_WORDS]
    budget = MAX_CHARS - SUFFIX_CHARS
    while len(words) > 1 and len("-".join(words)) > budget:
        words.pop()
    short = "-".join(words)[:budget].rstrip("-")
    if not short:
        return None

    # Add random 3-digit number
    random_num = f"{random.randint(0, 999):03d}"
    short = f"{short}-{random_num}"

    return short

def is_clamped(title: str) -> bool:
    return len(title) <= MAX_CHARS and bool(CLAMPED_RE.match(title))

def check_and_shorten(session_id: str):
    """Poll for the auto-generated title, then clamp and rename if needed."""
    try:
        title = None
        for _ in range(15):  # poll up to ~30s for the auto-title thread to finish
            time.sleep(2)
            conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
            row = conn.execute(
                "SELECT title FROM sessions WHERE id = ?", (session_id,)
            ).fetchone()
            conn.close()
            if row and row[0]:
                title = row[0]
                break
        if not title:
            return
        done = is_clamped(title)
        if not done:
            short_title = clamp_title(title)
            if short_title and short_title != title:
                done = subprocess.run(
                    ["hermes", "sessions", "rename", session_id, short_title],
                    check=False,
                ).returncode == 0
        if done:
            clamped_sessions.add(session_id)
            _save_clamped()
    finally:
        in_flight.discard(session_id)

def on_session_start(session_id=None, **kwargs):
    """Hook into session_start event to clamp title after first turn."""
    if not session_id or session_id in clamped_sessions or session_id in in_flight:
        return
    in_flight.add(session_id)
    # Wait for first turn to complete, then clamp
    threading.Thread(
        target=check_and_shorten, args=(session_id,), daemon=True
    ).start()

def register(ctx):
    """Register the hook with Hermes."""
    ctx.register_hook("on_session_start", on_session_start)
