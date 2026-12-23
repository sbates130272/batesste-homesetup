#!/usr/bin/env python3
"""Merge this repo's Hermes config overlays into ~/.hermes/config.yaml.

Eight files, each owning one decision: models.yaml the model routing,
mcp.yaml the MCP servers, computer-use.yaml the computer-use toolset and Bot Screen,
approvals.yaml the permanent approval allowlist, voice.yaml the STT and
TTS providers, gateway.yaml the Webapp listener and the WhatsApp bridge
port, sessions.yaml that old sessions are not deleted, plugins.yaml the
plugins each agent has to have enabled.

The Hermes installer owns config.yaml: it rewrites it on every update and
adds keys as the schema version moves. So this does not template the file,
it merges into it -- only the keys models.yaml actually names are touched,
and everything else is left exactly as the installer left it.

Deletion is explicit. `model.base_url`, `model.api_key` and
`model.context_length` are removed when models.yaml omits them, because
leaving a stale copy of a key or a URL behind is the failure this whole
folder exists to prevent.

`mcp_servers` is the one key that is replaced rather than merged, for the
same reason stated the other way round: a merge can only ever add servers.
Two dead `command: npx` entries survived months of applies because nothing
in this repo was able to remove them. mcp.yaml names the whole set.

`command_allowlist` is replaced for the same reason, and gets it for free:
it is a list, and deep_merge replaces lists.

`plugins.enabled` is the one list that is NOT replaced. Hermes adds its
own default plugins to it, and the owner enables others on the box, so
plugins.yaml names only the ones this deployment needs and they are
appended if missing -- to the default agent's config and, for a plugin
whose `profiles` says so, to that of each provisioned profile models.yaml
declares. What plugins.yaml means is decided in one place,
check-plugins.py, which this loads.

Profiles: `profile_overrides` in models.yaml routes each named profile and
is stripped before the main config is written; `profiles/<name>/overlay.yaml`
beside this file holds everything else a profile needs. Both are merged into
~/.hermes/profiles/<name>/config.yaml -- a profile that was never provisioned
(`hermes profile create`) is skipped, not created here.

What it will not do, checked on every apply and in --dry-run too: rebuild
a live config that is empty or does not parse (it exits; a file caught
mid-rewrite would otherwise come back holding this repo's keys and nothing
else), drop a top-level key or an enabled plugin it does not own, write a
result that does not survive a YAML round trip, or overwrite a config that
changed while it was running. The previous version is kept under
~/.hermes/backups/config/ before any write.

Usage:
    ./apply-model-config.py [--dry-run] [--config PATH] [--models PATH]
                            [--mcp PATH] [--computer-use PATH]
                            [--approvals PATH] [--voice PATH]
                            [--gateway PATH] [--sessions PATH]
                            [--plugins PATH]
                            [--profile NAME] [--profile-overlays PATH]
"""

import argparse
import copy
import difflib
import importlib.util
import os
import pathlib
import sys
import time

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.exit("PyYAML is required: pip install pyyaml")

# Keys under model: that the named provider supplies instead. `hermes
# model` and the dashboard write them back; removed on apply.
MODEL_KEYS_TO_DROP = ("base_url", "api_key", "context_length")

# Dead ways of naming an endpoint, removed on apply. The legacy list is
# still *read* by 0.23.6 alongside providers:, so leaving it behind means
# two definitions of one endpoint. The `custom:`-prefixed keys are what a
# hand-merge of that list into providers: left on 2026-12-05 -- one of
# them pointed the 35B at snoc-gaming.
TOP_LEVEL_KEYS_TO_DROP = ("custom_providers",)
PROVIDER_KEYS_TO_DROP = ("custom:lemonade", "custom:lemonade-gaming")

# Keys found in the live config on 2026-12-10 that nothing reads, as paths.
# `skills.hooks[0]` is a literal key a `hermes config set skills.hooks[0]`
# left behind; `display.whatsapp` is a copy of platforms.whatsapp one level
# off; a timeout under a named provider is never consulted (see
# models.yaml, providers.custom).
DEAD_PATHS = (
    ("skills", "hooks[0]"),
    ("display", "whatsapp"),
    ("providers", "snoc-strix", "request_timeout_seconds"),
    # The retired 4B fallback's per-model timeout block, retired 2026-12-20
    # when the fallback moved to FLM (strix) and MiniCPM5 (gaming). An
    # apply only touches keys an overlay names, so a key dropped from
    # models.yaml survives in the live config unless it is listed here.
    ("providers", "custom", "models", "Qwen3.5-4B-MTP-GGUF"),
)

# How many of this script's own backups to keep per config file.
BACKUP_KEEP = 5

# Pushed down into every profile so they route through the same endpoint
# and the same resident model as the main agent.
PROFILE_SHARED_KEYS = ("providers", "agent")

HERE = pathlib.Path(__file__).resolve().parent
DEFAULT_CONFIG = pathlib.Path.home() / ".hermes" / "config.yaml"
DEFAULT_PROFILES = pathlib.Path.home() / ".hermes" / "profiles"
DEFAULT_PROFILE_OVERLAYS = HERE / "profiles"
DEFAULT_MODELS = HERE / "models.yaml"
DEFAULT_MCP = HERE / "mcp.yaml"
DEFAULT_COMPUTER_USE = HERE / "computer-use.yaml"
DEFAULT_APPROVALS = HERE / "approvals.yaml"
DEFAULT_VOICE = HERE / "voice.yaml"
DEFAULT_GATEWAY = HERE / "gateway.yaml"
DEFAULT_SESSIONS = HERE / "sessions.yaml"
DEFAULT_PLUGINS = HERE / "plugins.yaml"


def load_check_plugins():
    """check-plugins.py as a module. It owns what plugins.yaml means, so the
    apply and the check cannot disagree about which agent needs what."""
    spec = importlib.util.spec_from_file_location("check_plugins", HERE / "check-plugins.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def ensure_plugins(config, names):
    """Add names to config's plugins.enabled, keeping what is there. A
    plugins section or an enabled list that is empty in the YAML (null) is
    exactly the state this exists to repair, so it is treated as empty."""
    if names:
        if config.get("plugins") is None:
            config["plugins"] = {}
        if config["plugins"].get("enabled") is None:
            config["plugins"]["enabled"] = []
        wanted = config["plugins"]["enabled"]
        wanted.extend(name for name in names if name not in wanted)


def deep_merge(base, overlay):
    """Recursively merge overlay into base. Lists are replaced, not appended."""
    for key, value in overlay.items():
        if isinstance(value, dict) and isinstance(base.get(key), dict):
            deep_merge(base[key], value)
        else:
            base[key] = copy.deepcopy(value)
    return base


def strip_anchor_helpers(node):
    """Drop the ``_default`` scratch keys that models.yaml uses for YAML anchors."""
    if isinstance(node, dict):
        node.pop("_default", None)
        for value in node.values():
            strip_anchor_helpers(value)
    elif isinstance(node, list):
        for item in node:
            strip_anchor_helpers(item)
    return node


def normalize_profile_override(spec, default_provider):
    """One profile_overrides entry -> (model, provider, fallback).

    The dict form (``{model, provider, fallback}``) is what models.yaml
    writes; the legacy bare string (a model id, provider taken from the
    main agent's route) is still accepted.
    """
    if isinstance(spec, str):
        return spec, default_provider, None
    spec = spec or {}
    return (str(spec.get("model") or ""),
            str(spec.get("provider") or default_provider),
            spec.get("fallback") or None)


def load_live(path):
    """The live config as (text, mapping), or exit without touching it.

    Deliberately not `or {}`. This script is not the only writer: Hermes
    saves this file itself, and on 2026-12-20 an agent's shell commands
    left it truncated, and for a while unparseable. An apply that read
    it empty in such a moment would merge the overlays into nothing and
    write back a config with this repo's keys and no others -- no
    dashboard login, no platforms.
    """
    # Bytes, so that the backup written from them is the file as it was.
    raw = path.read_bytes()
    try:
        # Duplicate keys rejected, as Hermes rejects them. Plain PyYAML keeps
        # the last of two and says nothing, so a block appended twice by a
        # bad edit would be merged and written back without its first copy.
        config = yaml.load(raw, Loader=load_check_plugins().UniqueKeyLoader)
    except (yaml.YAMLError, ValueError) as exc:
        problem = str(exc).splitlines()[0]
        sys.exit(f"{path} does not parse ({problem}) -- nothing written. "
                 f"Fix it or restore one from {path.parent / 'backups' / 'config'}.")
    if not isinstance(config, dict) or not config:
        sys.exit(f"{path} is empty or not a mapping -- nothing written. "
                 f"Refusing to rebuild it from the overlays alone.")
    # Empty (null) is the state the apply repairs. Any other shape is
    # something Hermes refuses to read and this cannot merge into.
    plugins = config.get("plugins")
    if plugins is not None and not isinstance(plugins, dict):
        sys.exit(f"{path}: plugins is not a mapping -- nothing written. Fix it by hand.")
    enabled = plugins.get("enabled") if plugins else None
    if enabled is not None and not (isinstance(enabled, list)
                                    and all(isinstance(name, str) for name in enabled)):
        sys.exit(f"{path}: plugins.enabled is not a list of names -- nothing written. "
                 f"Fix it by hand.")
    return raw, config


def check_nothing_lost(before, after, label):
    """Exit if the merge dropped something this script does not own."""
    lost = [key for key in before if key not in after and key not in TOP_LEVEL_KEYS_TO_DROP]
    was = (before.get("plugins") or {}).get("enabled") or []
    now = (after.get("plugins") or {}).get("enabled") or []
    lost += [f"plugins.enabled:{name}" for name in was if name not in now]
    if lost:
        sys.exit(f"{label}: the merge would drop {', '.join(lost)} -- nothing written")


def print_diff(before, after, label):
    diff = difflib.unified_diff(
        yaml.safe_dump(before, sort_keys=False, allow_unicode=True).splitlines(),
        yaml.safe_dump(after, sort_keys=False, allow_unicode=True).splitlines(),
        fromfile=f"{label} (live)", tofile=f"{label} (merged)", lineterm="")
    # Never echo a secret into a terminal or a CI log. config.yaml carries
    # MCP server credentials inline, and they show up in these diffs as
    # soon as a neighbouring line changes.
    for line in diff:
        if any(s in line.lower() for s in ("api_key:", "password", "token:", "secret",
                                           "authorization:", "bearer ")):
            line = line.split(":")[0] + ": <redacted>"
        print(line)


def render(data, label):
    text = yaml.safe_dump(data, sort_keys=False, default_flow_style=False,
                          width=100, allow_unicode=True)
    if yaml.safe_load(text) != data:
        sys.exit(f"{label}: the merged config does not survive a YAML round trip "
                 f"-- nothing written")
    return text


def write_private(path, data):
    """Write bytes to PATH, created 0600."""
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)


def write_yaml(path, text, raw):
    # Beside Hermes' own config backups, not beside config.yaml: thirty of
    # these had piled up at the top of ~/.hermes by December 2026 because
    # nothing ever removed one.
    backup_dir = path.parent / "backups" / "config"
    backup_dir.mkdir(parents=True, exist_ok=True)
    backup = backup_dir / f"{path.name}.deploy.{time.strftime('%Y%m%d-%H%M%S')}"
    # Both files are written first, under names nothing else reads: the
    # backup from what was read and merged, not from a second look at the
    # file, and under a name the pruning below does not match.
    pending = backup_dir / f".{path.name}.pending"
    tmp = path.with_suffix(".yaml.tmp")
    try:
        write_private(pending, raw)
        write_private(tmp, text.encode())
        # Hermes saves this file too (an approval answered "always", a
        # plugin enabled from the dashboard). Replacing it with a merge of
        # what was read a moment ago would silently undo that save. All
        # that follows this check is two renames, and a run that stops
        # here has not rotated a good backup out to make room for a copy
        # of a file it then refuses to touch.
        if path.read_bytes() != raw:
            sys.exit(f"{path} changed while this was running -- nothing written, "
                     f"run it again")
        pending.replace(backup)
        tmp.replace(path)
    finally:
        pending.unlink(missing_ok=True)
        tmp.unlink(missing_ok=True)
    for old in sorted(backup_dir.glob(f"{path.name}.deploy.*"))[:-BACKUP_KEEP]:
        old.unlink()
    return backup


def apply_to(path, overlay, label, dry_run, replace_keys=()):
    """Merge overlay into the YAML at path. Returns True if anything changed.

    Keys named in replace_keys are emptied in the live config first, so the
    overlay's version of them lands whole instead of being merged key-by-key.
    That is what lets a server deleted from mcp.yaml actually disappear.
    Emptied rather than popped: assigning to an existing key keeps its
    position in the file, and a key that jumps to the end rewrites every
    line after it in the diff this prints.
    """
    raw, config = load_live(path)
    before = copy.deepcopy(config)
    for key in replace_keys:
        if key in overlay and isinstance(config.get(key), dict):
            config[key] = {}
    overlay = copy.deepcopy(overlay)
    wanted_plugins = (overlay.get("plugins") or {}).pop("enabled", None) or []
    if "plugins" in overlay and not overlay["plugins"]:
        del overlay["plugins"]
    deep_merge(config, overlay)
    ensure_plugins(config, wanted_plugins)

    # Hermes keeps this list sorted and rewrites it whenever an approval is
    # answered "always". Written in approvals.yaml's own order, every apply
    # after that showed forty lines of diff that changed nothing.
    if isinstance(config.get("command_allowlist"), list):
        config["command_allowlist"] = sorted(config["command_allowlist"])

    # The named provider owns the endpoint and credentials now.
    for key in MODEL_KEYS_TO_DROP:
        config.get("model", {}).pop(key, None)
    for key in TOP_LEVEL_KEYS_TO_DROP:
        config.pop(key, None)
    if isinstance(config.get("providers"), dict):
        for key in PROVIDER_KEYS_TO_DROP:
            config["providers"].pop(key, None)
    for *parents, leaf in DEAD_PATHS:
        node = config
        for key in parents:
            node = node.get(key) if isinstance(node, dict) else None
        if isinstance(node, dict):
            node.pop(leaf, None)

    if config == before:
        print(f"{label} already matches the overlays -- nothing to do")
        return False

    check_nothing_lost(before, config, label)
    text = render(config, label)
    print_diff(before, config, label)
    if dry_run:
        return True

    backup = write_yaml(path, text, raw)
    print(f"\nwrote {path} (previous version at {backup})")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dry-run", action="store_true",
                        help="show the diff and exit without writing")
    parser.add_argument("--config", type=pathlib.Path, default=DEFAULT_CONFIG)
    parser.add_argument("--profiles", type=pathlib.Path, default=DEFAULT_PROFILES)
    parser.add_argument("--models", type=pathlib.Path, default=DEFAULT_MODELS)
    parser.add_argument("--mcp", type=pathlib.Path, default=DEFAULT_MCP,
                        help="MCP server definitions; skipped if the file is absent")
    parser.add_argument("--computer-use", type=pathlib.Path, default=DEFAULT_COMPUTER_USE,
                        help="computer-use toolset settings; skipped if the file is absent")
    parser.add_argument("--approvals", type=pathlib.Path, default=DEFAULT_APPROVALS,
                        help="permanent approval allowlist; skipped if the file is absent")
    parser.add_argument("--voice", type=pathlib.Path, default=DEFAULT_VOICE,
                        help="STT and TTS providers; skipped if the file is absent")
    parser.add_argument("--plugins", type=pathlib.Path, default=DEFAULT_PLUGINS,
                        help="plugins each agent has to have enabled; skipped if the "
                             "file is absent")
    parser.add_argument("--gateway", type=pathlib.Path, default=DEFAULT_GATEWAY,
                        help="Webapp listener and bridge port; skipped if the "
                             "file is absent")
    parser.add_argument("--sessions", type=pathlib.Path, default=DEFAULT_SESSIONS,
                        help="whether old sessions are deleted; skipped if the "
                             "file is absent")
    parser.add_argument("--profile", action="append", default=None, metavar="NAME",
                        help="limit the profile loop to NAME; repeatable. Default: "
                             "every profile named in profile_overrides")
    parser.add_argument("--profile-overlays", type=pathlib.Path, default=DEFAULT_PROFILE_OVERLAYS,
                        help="directory of <name>/overlay.yaml profile settings; a profile "
                             "without one gets the shared keys only")
    args = parser.parse_args()

    if not args.config.exists():
        sys.exit(f"no Hermes config at {args.config} -- is Hermes installed?")

    desired = strip_anchor_helpers(yaml.safe_load(args.models.read_text()) or {})
    # Stripped before the main config is written: it routes profiles, and
    # the main config has no such key.
    profile_overrides = desired.pop("profile_overrides", {}) or {}
    # The names become directories. Held to Hermes' own rule for a profile
    # id, the one the plugin check uses, before anything is written.
    profile_id = load_check_plugins().PROFILE_ID_RE
    if not isinstance(profile_overrides, dict):
        sys.exit(f"{args.models}: profile_overrides must be a mapping of profile "
                 f"names -- nothing written")
    for name in profile_overrides:
        if not isinstance(name, str) or not profile_id.match(name):
            sys.exit(f"{args.models}: profile_overrides: {name!r} is not a profile id "
                     f"(lowercase letters, digits, - and _) -- nothing written")

    only_profiles = set(args.profile or ())
    unknown = sorted(only_profiles - set(profile_overrides))
    if unknown:
        sys.exit(f"--profile: not declared in profile_overrides: {', '.join(unknown)}")

    # Profiles never get this: PROFILE_SHARED_KEYS decides what is pushed
    # down, and an MCP server started once per profile is a second process
    # holding the same credential.
    if args.mcp.exists():
        desired["mcp_servers"] = yaml.safe_load(args.mcp.read_text()) or {}

    # Merged, not replaced: unlike mcp_servers there is no set to prune
    # here, and `toolsets` is a list, which deep_merge replaces anyway.
    # Also not pushed down to profiles -- each profile gets a Bot Screen
    # of its own, and whether it should is that profile's decision.
    if args.computer_use.exists():
        deep_merge(desired, yaml.safe_load(args.computer_use.read_text()) or {})

    # Also not pushed down to profiles: approvals are asked of one human at
    # one keyboard, and a profile with its own allowlist is a second answer
    # to the same question.
    if args.approvals.exists():
        deep_merge(desired, yaml.safe_load(args.approvals.read_text()) or {})

    # Not pushed down to profiles either: a profile that picked its own STT
    # provider would be a second whisper model resident for the same microphone.
    if args.voice.exists():
        deep_merge(desired, yaml.safe_load(args.voice.read_text()) or {})

    # Not pushed down either: there is one gateway and one Webapp listener.
    if args.gateway.exists():
        deep_merge(desired, yaml.safe_load(args.gateway.read_text()) or {})

    # Not pushed down either: each profile has a store of its own, and
    # with no sessions key Hermes deletes nothing from it.
    if args.sessions.exists():
        deep_merge(desired, yaml.safe_load(args.sessions.read_text()) or {})

    # The one overlay that reaches profiles by name: every agent has its
    # own plugins.enabled, and plugins.yaml says which plugins each needs.
    plugin_check = plugin_manifest = None
    if args.plugins.exists():
        plugin_check = load_check_plugins()
        plugin_manifest = plugin_check.load_manifest(args.plugins)
        ensure_plugins(desired, plugin_check.wanted(plugin_manifest, "default"))

    changed = apply_to(args.config, desired, "config.yaml", args.dry_run,
                       replace_keys=("mcp_servers",))

    main_provider = (desired.get("model") or {}).get("provider", "snoc-strix")
    for name, spec in profile_overrides.items():
        if only_profiles and name not in only_profiles:
            continue
        if name == "default":
            # The main agent IS the default profile: its routing is the
            # model block applied to config.yaml above, and the name is
            # reserved -- `hermes profile create default` refuses it. A
            # profiles/default/ directory would never be read.
            print("profiles/default: the main agent -- routed by the model block above")
            continue
        model, provider, fallback = normalize_profile_override(spec, main_provider)
        path = args.profiles / name / "config.yaml"
        if not path.exists():
            # Provisioning the skeleton is `hermes profile create`'s job
            # (SOUL.md, skills, identity); this script only re-asserts
            # config into profiles that exist. deploy.sh --profile[-all]
            # drives both, in order.
            if path.parent.exists():
                # `hermes profile create` refuses a directory that is there.
                print(f"profiles/{name}: no config.yaml in an existing directory -- "
                      f"skipped (restore one from {path.parent / 'backups' / 'config'}, "
                      f"or move the directory aside and run ./deploy.sh --profile {name})")
            else:
                print(f"profiles/{name}: no config.yaml -- skipped "
                      f"(provision with: ./deploy.sh --profile {name})")
            continue
        overlay = {k: copy.deepcopy(desired[k]) for k in PROFILE_SHARED_KEYS if k in desired}
        # The repo's overlay.yaml for this profile: everything routing
        # does not already decide. Merged BEFORE the model block below,
        # so an overlay can never reroute a profile -- that decision
        # stays in models.yaml, where one review sees every model choice.
        overlay_path = args.profile_overlays / name / "overlay.yaml"
        if overlay_path.exists():
            deep_merge(overlay, yaml.safe_load(overlay_path.read_text()) or {})
        if plugin_manifest is not None:
            ensure_plugins(overlay, plugin_check.wanted(plugin_manifest, name))
        # supports_vision follows the model the profile actually uses, not
        # the main agent's: claiming vision on a text-only model makes
        # Hermes send image_url parts the endpoint will reject. The lookup
        # is under the profile's OWN provider -- the coder bot routes to
        # snoc-gaming, whose models table is a different one.
        served = ((desired.get("providers") or {}).get(provider) or {}).get("models") or {}
        overlay["model"] = {
            "default": model,
            "provider": provider,
            "supports_vision": bool((served.get(model) or {}).get("supports_vision")),
        }
        # A profile's fallback is the same top-level key the main config
        # uses, written whole: deep_merge replaces lists.
        if fallback:
            overlay["fallback_providers"] = [fallback]
        changed |= apply_to(path, overlay, f"profiles/{name}/config.yaml", args.dry_run)

    if args.dry_run:
        print("\n--dry-run: no changes written")
    elif changed:
        print("restart to pick it up: systemctl --user restart hermes-gateway")
    return 0


if __name__ == "__main__":
    sys.exit(main())
