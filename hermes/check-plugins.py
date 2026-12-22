#!/usr/bin/env python3
"""Compare the plugins every Hermes agent has against plugins.yaml.

Read-only. It looks at files -- plugins.yaml beside this script, and under
the Hermes home each agent's config.yaml, plugins/ directory and
plugins/.install-metadata.json -- so it runs in CI against fixtures as well
as on the box. deploy.sh runs it on every deploy, dry runs included.

An agent is the default one (the home itself) or a provisioned profile
(<home>/profiles/<name> with a config.yaml). Each has its own plugins/ and
its own plugins.enabled, and plugins.yaml says which plugins each needs.

For every plugin an agent needs it checks that the plugin is installed, is
in plugins.enabled, and is not in plugins.disabled or
plugins.disabled_by_update -- disabled wins over enabled, so a name in both
is off. Any of those failing is a FAIL and the exit status is 1.

It also reports, without failing:

  WARN  a plugin enabled on the box that plugins.yaml does not name --
        nothing would bring it back if plugins.enabled were lost;
        a local plugin whose installed files differ from this repo's;
        a stray key under plugins such as "enabled[3]";
  note  a catalog plugin at a different revision than the one last
        reviewed here. Hermes updates catalog plugins itself, so that is
        information, not an error.

config.yaml is read with duplicate keys rejected, as Hermes reads it. Plain
PyYAML keeps the last of two duplicate keys and says nothing, and Hermes
calls such a file corrupt.

Usage:
    ./check-plugins.py [--home PATH] [--manifest PATH]
                       [--list-json [PROFILE=]FILE ...]
    ./check-plugins.py --local-targets [--home PATH] [--manifest PATH]

--list-json takes the saved output of `hermes [-p PROFILE] plugins list
--json`; with it the check also requires that Hermes itself reports each
needed plugin as enabled. --local-targets prints one line per plugin this
repo carries and agent that needs it -- key, source directory, destination
directory, tab-separated -- for deploy.sh to copy.
"""

import argparse
import json
import pathlib
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.exit("PyYAML is required: pip install pyyaml")

HERE = pathlib.Path(__file__).resolve().parent
DEFAULT_HOME = pathlib.Path.home() / ".hermes"
DEFAULT_MANIFEST = HERE / "plugins.yaml"
STATES = ("enabled", "ignored")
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


def load_manifest(path):
    """plugins.yaml as {key: entry}, or exit saying what is wrong with it."""
    try:
        doc = yaml.load(path.read_text(), Loader=UniqueKeyLoader) or {}
    except (OSError, yaml.YAMLError) as exc:
        sys.exit(f"{path}: {str(exc).splitlines()[0]}")
    plugins = doc.get("plugins") if isinstance(doc, dict) else None
    if not isinstance(plugins, dict) or not plugins:
        sys.exit(f"{path}: no plugins declared")
    for key, entry in plugins.items():
        where = f"{path}: {key}"
        if not isinstance(entry, dict):
            sys.exit(f"{where}: not a mapping")
        if entry.get("state") not in STATES:
            sys.exit(f"{where}: state must be one of {', '.join(STATES)}")
        scope = entry.get("profiles")
        if not (scope is None or scope == "all"
                or (isinstance(scope, list) and all(isinstance(p, str) for p in scope))):
            sys.exit(f"{where}: profiles must be absent, 'all' or a list of names")
        if entry.get("source") not in (None, "local"):
            sys.exit(f"{where}: source must be absent or 'local'")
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


def agent_homes(home):
    """[(name, path)]: the default agent, then every provisioned profile."""
    homes = [("default", home)]
    profiles = home / "profiles"
    if profiles.is_dir():
        homes += [(d.name, d) for d in sorted(profiles.iterdir())
                  if (d / "config.yaml").is_file()]
    return homes


def names(value):
    """The plugin names in a plugins.disabled-style value, whatever its shape."""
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


def check_home(profile, path, manifest, listing, repo_plugins):
    """[(level, message)] for one agent."""
    out = []

    def add(level, message):
        out.append((level, f"{profile}: {message}"))

    cli = "hermes" if profile == "default" else f"hermes -p {profile}"
    config_path = path / "config.yaml"
    try:
        config = yaml.load(config_path.read_text(), Loader=UniqueKeyLoader)
    except (OSError, yaml.YAMLError) as exc:
        add("FAIL", f"{config_path} cannot be read the way Hermes reads it "
                    f"({str(exc).splitlines()[0]}); nothing else checked")
        return out
    if not isinstance(config, dict):
        add("FAIL", f"{config_path} is empty or not a mapping; nothing else checked")
        return out

    section = config.get("plugins") if isinstance(config.get("plugins"), dict) else {}
    enabled = section.get("enabled")
    if enabled is None:
        enabled = []
    if not isinstance(enabled, list):
        add("FAIL", "plugins.enabled is not a list; nothing else checked")
        return out
    disabled = names(section.get("disabled"))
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
    good = 0
    for key in want:
        entry = manifest[key]
        local = entry.get("source") == "local"
        failures = len([1 for level, _ in out if level == "FAIL"])
        tree = path / "plugins" / key
        if not (tree / "plugin.yaml").is_file():
            if local:
                add("FAIL", f"{key} is not installed -- ./deploy.sh copies it from "
                            f"plugins/{key}/")
            else:
                add("FAIL", f"{key} is not installed -- restore it with: {cli} plugins "
                            f"install {entry['catalog']} --enable --yes-deps < /dev/null")
            continue
        if key not in enabled:
            add("FAIL", f"{key} is not in plugins.enabled -- ./deploy.sh adds it back")
        if key in disabled:
            add("FAIL", f"{key} is in plugins.disabled, which wins over enabled -- "
                        f"{cli} plugins enable {key}")
        if key in evicted:
            add("FAIL", f"{key} was switched off by a Hermes update "
                        f"(plugins.disabled_by_update) -- {cli} plugins enable {key}")
        if listing is not None and listing.get(key) != "enabled":
            add("FAIL", f"Hermes itself reports {key} as "
                        f"{listing.get(key) or 'not listed'}")
        if local:
            if local_differs(repo_plugins / key, tree):
                add("WARN", f"{key} differs from the copy in this repo; ./deploy.sh "
                            f"replaces it and keeps the old files")
        else:
            record = records.get(key) if isinstance(records.get(key), dict) else None
            catalog = (record or {}).get("catalog") or {}
            if record is None:
                add("WARN", f"{key} has no install record: it was not installed from "
                            f"the catalog")
            else:
                if catalog.get("name") and catalog["name"] != entry["catalog"]:
                    add("WARN", f"{key} was installed as {catalog['name']}, "
                                f"plugins.yaml says {entry['catalog']}")
                sha, reviewed = catalog.get("sha") or "", entry.get("reviewed") or ""
                if sha and reviewed and sha != reviewed:
                    add("note", f"{key} is at {sha[:8]}; this repo last reviewed "
                                f"{reviewed[:8]} (Hermes updates catalog plugins itself)")
        if len([1 for level, _ in out if level == "FAIL"]) == failures:
            good += 1

    for key in enabled:
        if isinstance(key, str) and key not in manifest:
            add("WARN", f"{key} is enabled but not in plugins.yaml: nothing would "
                        f"bring it back if plugins.enabled were lost")

    add("ok" if good == len(want) else "FAIL",
        f"{good} of {len(want)} needed plugins installed and enabled")
    return out


def read_listing(spec):
    """(profile, {name: status}) from a --list-json argument, or (profile, None)."""
    profile, _, file = spec.rpartition("=")
    profile = profile or "default"
    try:
        rows = json.loads(pathlib.Path(file).read_text())
        return profile, {str(r.get("name")): str(r.get("status")) for r in rows
                         if isinstance(r, dict)}
    except (OSError, ValueError, AttributeError):
        return profile, None


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--home", type=pathlib.Path, default=DEFAULT_HOME)
    parser.add_argument("--manifest", type=pathlib.Path, default=DEFAULT_MANIFEST)
    parser.add_argument("--list-json", action="append", default=[], metavar="[PROFILE=]FILE",
                        help="saved `hermes plugins list --json` output; repeatable")
    parser.add_argument("--local-targets", action="store_true",
                        help="print key, source and destination of each plugin this "
                             "repo carries, per agent that needs it, and exit")
    args = parser.parse_args()

    manifest = load_manifest(args.manifest)
    repo_plugins = args.manifest.resolve().parent / "plugins"
    homes = agent_homes(args.home)

    if args.local_targets:
        for profile, path in homes:
            for key in wanted(manifest, profile):
                if manifest[key].get("source") == "local":
                    print(f"{key}\t{repo_plugins / key}\t{path / 'plugins' / key}")
        return 0

    listings = dict(read_listing(spec) for spec in args.list_json)
    failed = False
    for profile, path in homes:
        if profile in listings and listings[profile] is None:
            print(f"[WARN] {profile}: Hermes' own plugin listing could not be read; "
                  f"checked from files only")
        for level, message in check_home(profile, path, manifest,
                                         listings.get(profile), repo_plugins):
            failed |= level == "FAIL"
            print(f"[{level:^4}] {message}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
