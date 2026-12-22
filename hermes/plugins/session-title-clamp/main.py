import json
import os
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


def hermes_home() -> Path:
    """The home of the agent profile this call is running for.

    Each profile has its own state.db, config.yaml and logs -- the default
    agent under ~/.hermes, the others under ~/.hermes/profiles/<name> -- and
    one gateway process serves all of them, so the home is not a constant.
    Hermes keeps it in a context-local that a new thread does not inherit:
    read it in the hook and hand it to the worker.
    """
    try:
        from hermes_constants import get_hermes_home
        return Path(get_hermes_home())
    except Exception:
        return Path(os.environ.get("HERMES_HOME") or Path.home() / ".hermes")


def profile_args(home: Path) -> list:
    """What `hermes` needs to act on this home: `-p <name>` for a named
    profile, `-p default` for the default agent. Always explicit: a bare
    `hermes` follows whatever profile was last made sticky with
    `hermes profile use`, and would look for the session in that one."""
    return ["-p", home.name if home.parent.name == "profiles" else "default"]


def _log(home: Path, message: str):
    try:
        with open(home / "logs" / "session-title-clamp-debug.log", "a") as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {message}\n")
    except Exception:
        pass


# Sessions whose rename has succeeded, per home. Only added to on success:
# marking a session done at session start meant one that got no title in
# time, or whose rename failed, was never looked at again.
_clamped = {}
# (home, session id) pairs a thread is working on now.
in_flight = set()


def _clamped_file(home: Path) -> Path:
    return home / "session-title-clamp.json"


def clamped_sessions(home: Path) -> set:
    key = str(home)
    if key not in _clamped:
        try:
            _clamped[key] = set(json.loads(_clamped_file(home).read_text()))
        except Exception:
            _clamped[key] = set()
    return _clamped[key]


def _save_clamped(home: Path):
    try:
        _clamped_file(home).write_text(json.dumps(sorted(clamped_sessions(home))[-500:]))
    except Exception:
        pass


def _api_key(name: str, home: Path) -> str:
    """The value of the key variable: the process environment first, then
    the profile's .env, then the default agent's."""
    if not name:
        return ""
    value = os.environ.get(name, "")
    for env_file in (home / ".env", Path.home() / ".hermes" / ".env"):
        if value:
            break
        try:
            with open(env_file) as f:
                for line in f:
                    if line.strip().startswith(f"{name}="):
                        value = line.split("=", 1)[1].strip()
                        break
        except OSError:
            continue
    return value


def get_llm_title(title: str, home: Path = None) -> str:
    """Use LLM to pick the 3 best words from the title."""
    home = home or hermes_home()
    try:
        _log(home, f"get_llm_title called with: {title}")

        # Read config to get auxiliary model settings
        import yaml
        with open(home / "config.yaml") as f:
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
            _log(home, "ERROR: No base_url or model configured")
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
        actual_key = _api_key(api_key, home)
        _log(home, f"Config: base_url={base_url}, model={model}, api_key={'SET' if actual_key else 'NOT SET'}")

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
        _log(home, f"Response status: {response.status_code}")

        # Check for auth errors (401/403) - treat as failure and fall back
        if response.status_code in [401, 403]:
            # API key not configured, will fall back to simple truncation
            _log(home, "Auth error, falling back")
        elif response.status_code == 200:
            result = response.json()
            content = result['choices'][0]['message']['content'].strip()
            _log(home, f"LLM returned: '{content}'")
            # Handle empty or invalid response
            if not content:
                _log(home, "Empty LLM response, falling back")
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
                _log(home, f"LLM returned prose ({len(words)} words), falling back")
                return None
            if len(words) >= 3:
                return " ".join(words[:3])
            elif words:
                _log(home, f"LLM returned fewer than 3 words ({len(words)}), will clamp in clamp_title")
                return " ".join(words)  # Return what we have for clamp_title to handle
            else:
                # LLM returned empty string
                _log(home, "LLM returned empty string")
                return None
    except Exception as e:
        # Fall back to simple truncation on error
        _log(home, f"Exception: {e}")

    return None


def clamp_title(title: str, home: Path = None) -> str:
    """Truncate title to MAX_WORDS words, lowercased with hyphens, plus random number."""
    # Try LLM first
    llm_result = get_llm_title(title, home)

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
    # No dash at either end: a title that starts with one (the model
    # answered with a bullet, or the first word was a flag like "-v") is
    # read as an option by `hermes sessions rename` and the rename fails.
    short = "-".join(words)[:budget].strip("-")
    if not short:
        return None

    # Add random 3-digit number
    random_num = f"{random.randint(0, 999):03d}"
    short = f"{short}-{random_num}"

    return short


def is_clamped(title: str) -> bool:
    return len(title) <= MAX_CHARS and bool(CLAMPED_RE.match(title))


def check_and_shorten(session_id: str, home: Path = None):
    """Poll for the auto-generated title, then clamp and rename if needed."""
    home = home or hermes_home()
    try:
        title = None
        for _ in range(15):  # poll up to ~30s for the auto-title thread to finish
            time.sleep(2)
            conn = sqlite3.connect(f"file:{home / 'state.db'}?mode=ro", uri=True)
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
            short_title = clamp_title(title, home)
            if short_title and short_title != title:
                done = subprocess.run(
                    ["hermes", *profile_args(home), "sessions", "rename", session_id, short_title],
                    check=False,
                ).returncode == 0
        if done:
            clamped_sessions(home).add(session_id)
            _save_clamped(home)
    except Exception as e:
        # A worker thread has nobody to raise to; say why and stop.
        _log(home, f"Exception while clamping {session_id}: {e}")
    finally:
        in_flight.discard((str(home), session_id))


def on_session_start(session_id=None, **kwargs):
    """Hook into session_start event to clamp title after first turn."""
    if not session_id:
        return
    # Read here, not in the thread: see hermes_home().
    home = hermes_home()
    key = (str(home), session_id)
    if session_id in clamped_sessions(home) or key in in_flight:
        return
    in_flight.add(key)
    # Wait for first turn to complete, then clamp
    threading.Thread(
        target=check_and_shorten, args=(session_id, home), daemon=True
    ).start()


def register(ctx):
    """Register the hook with Hermes."""
    ctx.register_hook("on_session_start", on_session_start)
