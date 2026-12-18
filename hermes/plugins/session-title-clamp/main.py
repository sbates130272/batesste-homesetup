import sqlite3
import subprocess
import threading
import time
import random
import requests
from pathlib import Path

MAX_WORDS = 3
MAX_CHARS = 28
DB_PATH = Path.home() / ".hermes" / "state.db"
clamped_sessions = set()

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
        prompt = f"Extract exactly 3 words from this title that best capture its meaning. Return ONLY the 3 words separated by spaces, nothing else. Title: {title}"
        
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
    
    # Join with hyphens
    short = "-".join(words)
    
    # Add random 3-digit number
    random_num = f"{random.randint(0, 999):03d}"
    short = f"{short}-{random_num}"
    
    return short

def check_and_shorten(session_id: str):
    """Wait for auto-title thread, then clamp and rename if needed."""
    time.sleep(3)  # Wait for background auto-title thread to finish
    conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
    row = conn.execute(
        "SELECT title FROM sessions WHERE id = ?", (session_id,)
    ).fetchone()
    conn.close()
    if not row or not row[0]:
        return
    short_title = clamp_title(row[0])
    if short_title and short_title != row[0]:
        subprocess.run(
            ["hermes", "sessions", "rename", session_id, short_title],
            check=False,
        )

def on_session_start(session_id=None, **kwargs):
    """Hook into session_start event to clamp title after first turn."""
    if not session_id or session_id in clamped_sessions:
        return
    clamped_sessions.add(session_id)
    # Wait for first turn to complete, then clamp
    threading.Thread(
        target=check_and_shorten, args=(session_id,), daemon=True
    ).start()

def register(ctx):
    """Register the hook with Hermes."""
    ctx.register_hook("on_session_start", on_session_start)
