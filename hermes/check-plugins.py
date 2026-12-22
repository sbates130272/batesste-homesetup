#!/usr/bin/env python3
"""Compare the plugins every Hermes agent has against plugins.yaml.

Read-only. It looks at files -- plugins.yaml and models.yaml beside this
script, and under the Hermes home each agent's config.yaml, plugins/
directory and plugins/.install-metadata.json -- so it runs in CI against
fixtures as well as on the box. deploy.sh runs it on every deploy, dry
runs included.

An agent is the default one (the home itself) or a profile that models.yaml
names under profile_overrides and that is provisioned here
(<home>/profiles/<name>/config.yaml exists). Those are the agents the apply
writes to, so they are the ones checked. Any other directory under
profiles/ that holds a config.yaml gets one WARN and is otherwise left
alone, and a declared profile that is not provisioned gets a note. Each agent has its own plugins/ and its own plugins.enabled, and
plugins.yaml says which plugins each needs.

For every plugin an agent needs it checks that the plugin is installed, is
in plugins.enabled and is not in plugins.disabled -- disabled wins over
enabled, so a name in both is off. Any of those failing is a FAIL and the
exit status is 1. Every FAIL says what puts it right.

It also reports, without failing:

  WARN  a plugin enabled on an agent that plugins.yaml does not give that
        agent -- nothing would bring it back if plugins.enabled were lost;
        a local plugin whose installed files differ from this repo's;
        a stray key under plugins such as "enabled[3]";
        a profile plugins.yaml names that models.yaml does not;
  note  a catalog plugin at a different revision than the one last
        reviewed here. Hermes updates catalog plugins itself, so that is
        information, not an error.

config.yaml is read with duplicate keys rejected, as Hermes reads it. Plain
PyYAML keeps the last of two duplicate keys and says nothing, and Hermes
calls such a file corrupt.

Usage:
    ./check-plugins.py [--home PATH] [--manifest PATH] [--models PATH]
                       [--list-json [PROFILE=]FILE ...]
    ./check-plugins.py --agents [--home PATH] [--models PATH]
    ./check-plugins.py --local-targets [--home PATH] [--manifest PATH] [--models PATH]

--list-json takes the saved output of `hermes [-p PROFILE] plugins list
--json`; with it the check also requires that Hermes itself reports each
needed plugin as enabled and not recalled from the catalog. --agents prints
the name of each agent that is checked, one per line. --local-targets
prints one line per plugin this repo carries and agent that needs it --
key, source directory, destination directory, tab-separated -- for
deploy.sh to copy.
"""

import argparse
import json
import pathlib
import re
import stat
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.exit("PyYAML is required: pip install pyyaml")

HERE = pathlib.Path(__file__).resolve().parent
DEFAULT_HOME = pathlib.Path.home() / ".hermes"
DEFAULT_MANIFEST = HERE / "plugins.yaml"
DEFAULT_MODELS = HERE / "models.yaml"
STATES = ("enabled", "ignored")
ENTRY_KEYS = {"state", "profiles", "catalog", "tier", "reviewed", "source"}
# Any of these makes a directory a plugin to Hermes (pm/plugin_declarations.py).
PLUGIN_FILES = ("plugin.yaml", "plugin.yml", "plugin.json")
# hermes_constants.PROFILE_ID_RE: a profile directory is named by its id.
PROFILE_ID_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}\Z")
# The merge key `<<` and the value key `=`, which PyYAML resolves itself.
SPECIAL_KEY_TAGS = ("tag:yaml.org,2002:merge", "tag:yaml.org,2002:value")


class UniqueKeyLoader(yaml.SafeLoader):
    """SafeLoader that refuses a mapping with the same key twice.

    The check is made in flatten_mapping, the first thing PyYAML does to a
    mapping node whether it is being built itself or merged into another
    with `<<`, and once per node. Flattening rewrites the node in place,
    copying the merged keys in beside the ones that override them; looked
    at afterwards, a legitimate override reads as a duplicate."""

    def flatten_mapping(self, node):
        checked = self.__dict__.setdefault("_checked_nodes", set())
        if id(node) not in checked:
            checked.add(id(node))
            seen = set()
            for key_node, _ in node.value:
                if key_node.tag == SPECIAL_KEY_TAGS[0]:
                    key = (key_node.tag,)   # a second `<<` is a duplicate too
                elif key_node.tag == SPECIAL_KEY_TAGS[1]:
                    key = "="               # and `=` is the same key as "="
                else:
                    try:
                        key = self.construct_object(key_node, deep=True)
                        hash(key)
                    except TypeError:
                        continue
                if key in seen:
                    raise yaml.constructor.ConstructorError(
                        None, None, f"duplicate key {key!r}", key_node.start_mark)
                seen.add(key)
        super().flatten_mapping(node)


def is_plugin(tree):
    return any((tree / name).is_file() for name in PLUGIN_FILES)


def load_manifest(path):
    """plugins.yaml as {key: entry}, or exit saying what is wrong with it."""
    try:
        doc = yaml.load(path.read_text(), Loader=UniqueKeyLoader) or {}
    except (OSError, ValueError, RecursionError, yaml.YAMLError) as exc:
        sys.exit(f"{path}: {(str(exc) or type(exc).__name__).splitlines()[0]}")
    plugins = doc.get("plugins") if isinstance(doc, dict) else None
    if not isinstance(plugins, dict) or not plugins:
        sys.exit(f"{path}: no plugins declared")
    repo_plugins = path.resolve().parent / "plugins"
    for key, entry in plugins.items():
        where = f"{path}: {key}"
        if not isinstance(key, str):
            sys.exit(f"{where}: a plugin key must be a string")
        if not isinstance(entry, dict):
            sys.exit(f"{where}: not a mapping")
        unknown = sorted(str(k) for k in entry if k not in ENTRY_KEYS)
        if unknown:
            sys.exit(f"{where}: unknown key {', '.join(unknown)} "
                     f"(known: {', '.join(sorted(ENTRY_KEYS))})")
        if entry.get("state") not in STATES:
            sys.exit(f"{where}: state must be one of {', '.join(STATES)}")
        scope = entry.get("profiles")
        if isinstance(scope, list):
            bad = [p for p in scope if not isinstance(p, str) or p == "all"
                   or not (p == "default" or PROFILE_ID_RE.match(p))]
            if not scope or bad:
                sys.exit(f"{where}: profiles must be absent, 'all' or a list of agent "
                         f"names ('default' or a lowercase profile id), not {scope!r}")
        elif not (scope is None or scope == "all"):
            sys.exit(f"{where}: profiles must be absent, 'all' or a list of agent names")
        for field in ("catalog", "reviewed"):
            if not isinstance(entry.get(field), (str, type(None))):
                sys.exit(f"{where}: {field} must be a string (quote it)")
        if entry.get("source") not in (None, "local"):
            sys.exit(f"{where}: source must be absent or 'local'")
        if entry.get("source") == "local" and not is_plugin(repo_plugins / key):
            sys.exit(f"{where}: source is local but {repo_plugins / key} holds no plugin")
        if entry["state"] == "enabled" and entry.get("source") != "local" \
                and not entry.get("catalog"):
            sys.exit(f"{where}: an enabled plugin needs a catalog name or source: local")
    return plugins


def in_scope(entry, profile):
    scope = entry.get("profiles")
    if scope is None:
        return profile == "default"
    return scope == "all" or profile in scope


def wanted(manifest, profile):
    """Keys of the plugins the named agent has to have enabled, in file order."""
    return [key for key, entry in manifest.items()
            if entry["state"] == "enabled" and in_scope(entry, profile)]


def declared_profiles(path):
    """The profile names models.yaml declares, in file order. These are the
    profiles the apply writes to. `_default` is not one: models.yaml uses
    that key to hold a YAML anchor, and the apply drops it too."""
    try:
        doc = yaml.safe_load(path.read_text())
    except (OSError, ValueError, RecursionError, yaml.YAMLError) as exc:
        sys.exit(f"{path}: {(str(exc) or type(exc).__name__).splitlines()[0]}")
    overrides = doc.get("profile_overrides") if isinstance(doc, dict) else None
    if not overrides:
        return []
    if not isinstance(overrides, dict):
        sys.exit(f"{path}: profile_overrides is not a mapping")
    names_declared = [name for name in overrides if name != "_default"]
    for name in names_declared:
        if not isinstance(name, str) or not PROFILE_ID_RE.match(name):
            sys.exit(f"{path}: profile_overrides: {name!r} is not a profile id "
                     f"(lowercase letters, digits, - and _)")
    return [name for name in names_declared if name != "default"]


def exists(path):
    """Path.exists(), except that a path that cannot be looked at raises.
    From Python 3.14 the pathlib tests answer False for a permission
    error, which would report an unreadable profile as a missing one."""
    try:
        path.stat()
        return True
    except (FileNotFoundError, NotADirectoryError):
        return False


def is_file(path):
    """Path.is_file(), raising where exists() does."""
    try:
        return stat.S_ISREG(path.stat().st_mode)
    except (FileNotFoundError, NotADirectoryError):
        return False


def agent_homes(home, declared):
    """([(name, path)], [(level, message)]): the agents to check -- the
    default one, then every declared profile provisioned here -- and what
    there is to say about the directories that are not checked."""
    homes, remarks = [("default", home)], []
    profiles = home / "profiles"
    for name in declared:
        path = profiles / name
        try:
            if is_file(path / "config.yaml"):
                homes.append((name, path))
            elif exists(path):
                # `hermes profile create` refuses a directory that is
                # already there, so the deploy cannot provision this one.
                remarks.append(("WARN", f"{name}: {path} has no config.yaml, so its "
                                        f"plugins are not checked -- restore config.yaml "
                                        f"from {path / 'backups' / 'config'}, or move the "
                                        f"directory aside and run ./deploy.sh --profile "
                                        f"{name}"))
            else:
                remarks.append(("note", f"{name}: declared in models.yaml but not "
                                        f"provisioned here -- ./deploy.sh --profile {name}"))
        except OSError as exc:
            remarks.append(("FAIL", f"{name}: {path} cannot be read "
                                    f"({exc.strerror or exc}) -- fix its permissions; "
                                    f"its plugins are not checked"))
    try:
        others = sorted(profiles.iterdir()) if exists(profiles) else []
    except NotADirectoryError:
        others = []
    except OSError as exc:
        others = []
        remarks.append(("FAIL", f"{profiles} cannot be listed ({exc.strerror or exc}) "
                                f"-- fix its permissions"))
    for path in others:
        try:
            if path.name in declared or not is_file(path / "config.yaml"):
                continue
        except OSError:
            continue
        if path.name == "default":
            remarks.append(("WARN", f"profiles/default: Hermes never reads this "
                                    f"directory; the default agent is {home} itself"))
        else:
            remarks.append(("WARN", f"profiles/{path.name}: not declared in models.yaml "
                                    f"profile_overrides, so the deploy does not manage "
                                    f"it and its plugins are not checked"))
    return homes, remarks


def names(value):
    """The plugin names in a plugins.disabled_by_update value, whatever its shape."""
    if isinstance(value, dict):
        return {str(k) for k in value}
    if isinstance(value, list):
        return {str(v.get("name")) if isinstance(v, dict) else str(v) for v in value}
    return set()


def local_differs(source, installed):
    """True if any file this repo carries for a plugin differs from the installed one."""
    for src in sorted(source.iterdir()):
        if not src.is_file():
            continue
        dst = installed / src.name
        if not dst.is_file() or dst.read_bytes() != src.read_bytes():
            return True
    return False


def reinstall(cli, entry, force):
    """The command that installs a catalog plugin, over what is there if FORCE."""
    return (f"{cli} plugins install {entry['catalog']}{' --force' if force else ''} "
            f"--enable --yes-deps < /dev/null")


def check_home(profile, path, manifest, listing, repo_plugins):
    """[(level, message)] for one agent."""
    out = []

    def add(level, message):
        out.append((level, f"{profile}: {message}"))

    # Always by name: a bare `hermes` acts on whichever profile
    # `hermes profile use` last made the sticky one.
    cli = f"hermes -p {profile}"
    config_path = path / "config.yaml"
    try:
        config = yaml.load(config_path.read_text(), Loader=UniqueKeyLoader)
    except (OSError, ValueError, RecursionError, yaml.YAMLError) as exc:
        add("FAIL", f"{config_path} cannot be read or has a duplicate key "
                    f"({(str(exc) or type(exc).__name__).splitlines()[0]}) -- fix the "
                    f"file or restore it from {path / 'backups' / 'config'}; nothing "
                    f"else checked")
        return out
    if not isinstance(config, dict):
        add("FAIL", f"{config_path} is empty or not a mapping -- restore it from "
                    f"{path / 'backups' / 'config'}; nothing else checked")
        return out

    section = config.get("plugins")
    if section is None:
        section = {}
    if not isinstance(section, dict):
        add("FAIL", f"plugins is not a mapping, which Hermes refuses to read -- "
                    f"the deploy stops on it too; fix {config_path} by hand; "
                    f"nothing else checked")
        return out
    # Hermes' own reader of the selection (pm/plugins_state.py) rejects
    # anything but a list of names here, and its other readers then
    # disagree about what such a value means.
    for field in ("enabled", "disabled"):
        value = section.get(field)
        if value is not None and not (isinstance(value, list)
                                      and all(isinstance(v, str) for v in value)):
            add("FAIL", f"plugins.{field} is not a list of names, which Hermes "
                        f"rejects -- make it a plain list in {config_path}; "
                        f"nothing else checked")
            return out
    enabled = section.get("enabled") or []
    disabled = set(section.get("disabled") or [])
    evicted = names(section.get("disabled_by_update"))
    for key in section:
        if isinstance(key, str) and any(c in key for c in "[]:"):
            add("WARN", f"plugins has a stray key {key!r}: not a setting Hermes reads "
                        f"(a mistyped `hermes config set`?)")

    try:
        records = json.loads((path / "plugins" / ".install-metadata.json").read_text())
    except (OSError, ValueError):
        records = {}
    if not isinstance(records, dict):
        records = {}

    want = wanted(manifest, profile)
    good = []
    for key in want:
        entry = manifest[key]
        local = entry.get("source") == "local"
        failures = len([1 for level, _ in out if level == "FAIL"])
        tree = path / "plugins" / key
        if not is_plugin(tree):
            if local:
                add("FAIL", f"{key} is not installed -- ./deploy.sh copies it from "
                            f"plugins/{key}/")
            elif tree.is_symlink():
                # Hermes refuses to install where a link is, forced or not.
                add("FAIL", f"{key} is not installed: {tree} is a link -- delete the "
                            f"link, then: {reinstall(cli, entry, force=False)}")
            else:
                # Hermes will not install over a directory that is already
                # there, whatever is in it, without --force.
                add("FAIL", f"{key} is not installed -- restore it with: "
                            f"{reinstall(cli, entry, force=tree.exists())}")
            continue
        if key not in enabled:
            add("FAIL", f"{key} is not in plugins.enabled -- ./deploy.sh adds it back")
        if key in disabled:
            why = (" (a Hermes update switched it off: plugins.disabled_by_update)"
                   if key in evicted else "")
            add("FAIL", f"{key} is in plugins.disabled, which wins over enabled{why} "
                        f"-- {cli} plugins enable {key}")
        if listing is not None:
            rows = listing.get(key, [])
            recalled = [r for r in rows if r.get("removed") is not None]
            if recalled:
                add("FAIL", f"Hermes reports {key} as recalled from the catalog "
                            f"({str(recalled[0]['removed'])[:120]}) and will not load "
                            f"it -- set it to ignored in plugins.yaml and run "
                            f"`{cli} plugins remove {key}`; or, only if you trust it, "
                            f"`{cli} plugins install {entry.get('catalog') or key} "
                            f"--force --allow-removed`")
            elif not any(r.get("status") == "enabled" for r in rows):
                said = sorted({str(r.get("status")) for r in rows})
                if said and set(said) <= {"disabled", "not enabled"}:
                    remedy = f"{cli} plugins enable {key}"
                elif local:
                    remedy = "./deploy.sh copies it again; then look at " \
                             f"`{cli} plugins list`"
                else:
                    remedy = reinstall(cli, entry, force=True)
                add("FAIL", f"Hermes itself reports {key} as "
                            f"{', '.join(said) or 'not listed'} -- {remedy}")
        if local:
            try:
                differs = local_differs(repo_plugins / key, tree)
            except OSError as exc:
                add("WARN", f"{key} could not be compared with the copy in this repo "
                            f"({exc.strerror or exc})")
            else:
                if differs:
                    add("WARN", f"{key} differs from the copy in this repo; ./deploy.sh "
                                f"replaces it and keeps the old files")
        else:
            record = records.get(key) if isinstance(records.get(key), dict) else None
            if record is None:
                add("WARN", f"{key} has no install record: it was not installed from "
                            f"the catalog")
            else:
                catalog = record.get("catalog")
                if not isinstance(catalog, dict):
                    catalog = {}
                if catalog.get("name") and str(catalog["name"]) != entry["catalog"]:
                    add("WARN", f"{key} was installed as {catalog['name']}, "
                                f"plugins.yaml says {entry['catalog']}")
                sha, reviewed = str(catalog.get("sha") or ""), entry.get("reviewed") or ""
                if sha and reviewed and sha != reviewed:
                    add("note", f"{key} is at {sha[:8]}; this repo last reviewed "
                                f"{reviewed[:8]} (Hermes updates catalog plugins itself)")
        if len([1 for level, _ in out if level == "FAIL"]) == failures:
            good.append(key)

    for key in dict.fromkeys(enabled):
        if key not in manifest:
            add("WARN", f"{key} is enabled but not in plugins.yaml: nothing would "
                        f"bring it back if plugins.enabled were lost")
        elif manifest[key]["state"] == "enabled" and key not in want:
            add("WARN", f"{key} is enabled here but plugins.yaml gives it to other "
                        f"agents only: nothing would bring it back here if "
                        f"plugins.enabled were lost")

    summary = f"{len(good)} of {len(want)} needed plugins installed and enabled"
    if len(good) == len(want):
        add("ok", summary + (": " + ", ".join(good) if good else ""))
    else:
        add("FAIL", summary + " -- see the lines above")
    return out


def read_listing(spec):
    """(profile, {name: [row, ...]}) from a --list-json argument, or
    (profile, None) if the file is not a plugin listing. Names repeat in a
    listing: Hermes lists a bundled provider once per kind."""
    left, sep, right = spec.partition("=")
    if sep and (left == "default" or PROFILE_ID_RE.match(left)):
        profile, file = left, right
    else:
        profile, file = "default", spec
    try:
        rows = json.loads(pathlib.Path(file).read_text())
    except (OSError, ValueError, RecursionError):
        return profile, None
    if not isinstance(rows, list):
        return profile, None
    listing = {}
    for row in rows:
        if isinstance(row, dict):
            listing.setdefault(str(row.get("name")), []).append(row)
    return profile, listing


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--home", type=pathlib.Path, default=DEFAULT_HOME)
    parser.add_argument("--manifest", type=pathlib.Path, default=DEFAULT_MANIFEST)
    parser.add_argument("--models", type=pathlib.Path, default=DEFAULT_MODELS,
                        help="models.yaml; its profile_overrides names the profiles "
                             "that are agents")
    parser.add_argument("--list-json", action="append", default=[], metavar="[PROFILE=]FILE",
                        help="saved `hermes plugins list --json` output; repeatable")
    parser.add_argument("--agents", action="store_true",
                        help="print the name of each agent that is checked and exit")
    parser.add_argument("--local-targets", action="store_true",
                        help="print key, source and destination of each plugin this "
                             "repo carries, per agent that needs it, and exit")
    args = parser.parse_args()

    declared = declared_profiles(args.models)
    homes, remarks = agent_homes(args.home, declared)
    if args.agents:
        print("\n".join(name for name, _ in homes))
        return 0

    manifest = load_manifest(args.manifest)
    repo_plugins = args.manifest.resolve().parent / "plugins"

    if args.local_targets:
        for profile, path in homes:
            for key in wanted(manifest, profile):
                if manifest[key].get("source") == "local":
                    print(f"{key}\t{repo_plugins / key}\t{path / 'plugins' / key}")
        return 0

    for key, entry in manifest.items():
        scope = entry.get("profiles")
        for name in scope if isinstance(scope, list) else []:
            if name != "default" and name not in declared:
                remarks.append(("WARN", f"plugins.yaml gives {key} to profile {name}, "
                                        f"which models.yaml does not declare: no agent "
                                        f"gets it from that"))
    listings = dict(read_listing(spec) for spec in args.list_json)
    agents = {name for name, _ in homes}
    for profile in listings:
        if profile not in agents:
            remarks.append(("WARN", f"{profile}: a plugin listing was given for it, but "
                                    f"it is not an agent here; ignored"))

    failed = False
    for level, message in remarks:
        failed |= level == "FAIL"
        print(f"[{level:^4}] {message}")
    for profile, path in homes:
        if profile in listings and listings[profile] is None:
            print(f"[WARN] {profile}: Hermes' own plugin listing could not be read; "
                  f"checked from files only")
        try:
            lines = check_home(profile, path, manifest, listings.get(profile), repo_plugins)
        except Exception as exc:  # one agent's oddity must not hide the others
            lines = [("FAIL", f"{profile}: the check itself stopped "
                              f"({type(exc).__name__}: {exc}) -- report this; "
                              f"nothing else checked for this agent")]
        for level, message in lines:
            failed |= level == "FAIL"
            print(f"[{level:^4}] {message}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
