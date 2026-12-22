#!/usr/bin/env python3
"""Write this repo's agent descriptions, names and looks into ~/.hermes.

agents.yaml beside this script says what each agent is for, what it is
called and what it looks like. Hermes keeps those in the agent's own
home -- ~/.hermes for the default agent, ~/.hermes/profiles/<name> for a
profile -- in profile.yaml and assets/avatar.png. `hermes profile create`
writes neither, no Hermes command sets a display name on a named profile,
and none sets a look at all, so this writes the two files itself. Like
apply-model-config.py it merges: only the keys agents.yaml stands for are
touched, and everything else in profile.yaml is left as Hermes and the
apps left it.

The description and the display name are the repo's. They are asserted
on every run, with description_auto false so that Hermes' describer does
not take the text for one of its own. A change made in an app is
replaced, and the line this prints shows what went.

The look is seeded, not owned: imageKind, custom and color under
ui_meta.hermes-bots, and the picture. It is written for an agent that has
no look of its own yet -- no imageKind, shape or color there and no
picture in assets/ -- and an agent whose look was set in an app is left
alone, in one line that says so. So is an older picture from this repo:
nothing on the box records where a look came from, and a changed picture
here needs the force too. `--icons force` writes it regardless;
`--icons skip` leaves looks out. Whenever the look is written
_ui_meta_revisions.hermes-bots goes up by one, as it does when Hermes
writes it: an app that read the old look then loses its next save instead
of putting the old one back, and Hermex, which holds a picture in memory
against that number, fetches the new one.

What it will not do: read past a profile.yaml that does not parse or has
a key twice (Hermes reads such a file as empty, and its next save writes
back only the key it was setting), write any file before every file has
been read and found sound, overwrite one that changed while it was
running, or print a profile.yaml -- ui_meta can hold other plugins' data,
so the output is one "agent.field: old -> new" line per change. A profile
that is not provisioned is skipped, not created. The previous version of
each file it replaces is kept under <agent home>/backups/config/.

--check writes nothing. It exits 1 if a description or a display name on
the box is not the one in agents.yaml, and only notes a look that
differs: an app is a legitimate place to change that.

Usage:
    ./apply-agents.py [--dry-run | --check] [--icons seed|force|skip]
                      [--home PATH] [--agents PATH] [--models PATH]
"""

import argparse
import importlib.util
import json
import os
import pathlib
import re
import stat
import struct
import sys
import time

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.exit("PyYAML is required: pip install pyyaml")

HERE = pathlib.Path(__file__).resolve().parent
DEFAULT_HOME = pathlib.Path.home() / ".hermes"
DEFAULT_AGENTS = HERE / "agents.yaml"
DEFAULT_MODELS = HERE / "models.yaml"

ENTRY_KEYS = ("description", "display_name", "color", "icon")
ICON_MODES = ("seed", "force", "skip")
# Hermes' own limit (hermes_cli/profiles.py, set_profile_display_name).
DISPLAY_NAME_MAX = 64
# Where a teammate's line in a Bot Chat prompt is cut (bots/roster_probe.py).
ROSTER_CUT = 160
# What every client calls the default agent when nothing names it, and
# the Bot Mode title it has on this box.
DEFAULT_TITLE = "Hermes"
COLOR_RE = re.compile(r"#[0-9a-fA-F]{6}\Z")
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
# profiles.set_asset takes no more, so a larger file is one Hermes itself
# would not have stored.
ICON_MAX_BYTES = 2_000_000
# The Webapp uploads a drawing of its own face, at this size, for an agent
# that has no picture. Every client takes a PNG of exactly this size for
# that drawing and does not show it.
PLACEHOLDER = (160, 160)
# The apps' namespace in ui_meta and in _ui_meta_revisions.
BOTS = "hermes-bots"
# Any of these in that namespace means the agent was given a look.
LOOK_KEYS = ("imageKind", "shape", "color")
# How many of this script's own backups to keep per file.
BACKUP_KEEP = 5


def load_check_plugins():
    """check-plugins.py as a module. It owns which directories are agents,
    and the loader that refuses the same key twice."""
    spec = importlib.util.spec_from_file_location("check_plugins", HERE / "check-plugins.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def png_size(data):
    """(width, height) from a PNG's header, or None if DATA is not a PNG."""
    if data is None or len(data) < 24 or data[:8] != PNG_MAGIC:
        return None
    return struct.unpack(">II", data[16:24])


def read_or_none(path):
    try:
        return path.read_bytes()
    except (FileNotFoundError, NotADirectoryError):
        return None


def roster_line(folder, display, title, description):
    """One agent's line in a teammate's Bot Chat prompt, before Hermes cuts
    it at ROSTER_CUT: display name, Bot Mode title and description joined
    by an em dash, the display name left out when it repeats the folder
    name or the title (bots/roster_probe.py, _profile_role)."""
    if display.lower() in (folder.lower(), title.lower()):
        display = ""
    return " ".join(" \u2014 ".join(p for p in (display, title, description) if p).split())


def load_manifest(path, declared, loader):
    """agents.yaml as {agent: entry}, the icon's bytes added to each entry
    as icon_bytes, or exit saying what is wrong with it."""
    try:
        doc = yaml.load(path.read_text(), Loader=loader)
    except (OSError, ValueError, RecursionError, yaml.YAMLError) as exc:
        sys.exit(f"{path}: {(str(exc) or type(exc).__name__).splitlines()[0]}")
    agents = doc.get("agents") if isinstance(doc, dict) else None
    if not isinstance(agents, dict) or not agents:
        sys.exit(f"{path}: no agents declared")
    known = ["default", *declared]
    unknown = [str(name) for name in agents if name not in known]
    if unknown:
        sys.exit(f"{path}: {', '.join(unknown)}: not an agent -- an agent is `default` "
                 f"or a profile models.yaml declares under profile_overrides")
    missing = [name for name in known if name not in agents]
    if missing:
        sys.exit(f"{path}: no entry for {', '.join(missing)}")

    manifest = {}
    for name, raw in agents.items():
        where = f"{path}: {name}"
        if not isinstance(raw, dict):
            sys.exit(f"{where}: not a mapping")
        unknown = sorted(str(key) for key in raw if key not in ENTRY_KEYS)
        if unknown:
            sys.exit(f"{where}: unknown key {', '.join(unknown)} "
                     f"(known: {', '.join(ENTRY_KEYS)})")
        entry = {}
        for key in ENTRY_KEYS:
            if key == "display_name" and key not in raw:
                continue
            value = raw.get(key)
            if not isinstance(value, str) or not value.strip():
                sys.exit(f"{where}: {key} is missing or is not a string"
                         + (" -- quote it, or YAML reads it as a comment"
                            if key == "color" else ""))
            # This repo is public, and an "@" is how an address gets into
            # it. The dash is the one Hermes joins a roster line with.
            if "@" in value or "\u2014" in value:
                sys.exit(f"{where}: {key} holds an \"@\" or an em dash")
            entry[key] = value.strip()

        display = entry.get("display_name", "")
        if display and name == "default":
            sys.exit(f"{where}: display_name is not for the default agent, which goes "
                     f"by its Bot Mode title")
        if len(display) > DISPLAY_NAME_MAX:
            sys.exit(f"{where}: display_name is {len(display)} characters, Hermes "
                     f"allows {DISPLAY_NAME_MAX}")
        # With the name an app would put in front of it: the display name,
        # which an app saves as the title too.
        title = display or (DEFAULT_TITLE if name == "default" else "")
        line = roster_line(name, "", title, entry["description"])
        if len(line) > ROSTER_CUT:
            sys.exit(f"{where}: the description makes a roster line of {len(line)} "
                     f"characters and teammates are shown {ROSTER_CUT} -- "
                     f"{line[ROSTER_CUT:]!r} would be cut")
        if not COLOR_RE.match(entry["color"]):
            sys.exit(f"{where}: color must be '#rrggbb', not {entry['color']!r}")

        icon = path.parent / entry["icon"]
        try:
            data = icon.read_bytes()
        except OSError as exc:
            sys.exit(f"{where}: icon {icon} cannot be read ({exc.strerror or exc})")
        if png_size(data) is None:
            sys.exit(f"{where}: icon {icon} is not a PNG")
        if len(data) > ICON_MAX_BYTES:
            sys.exit(f"{where}: icon {icon} is {len(data)} bytes, Hermes stores at "
                     f"most {ICON_MAX_BYTES}")
        if png_size(data) == PLACEHOLDER:
            sys.exit(f"{where}: icon {icon} is 160x160, the size every client takes "
                     f"for a placeholder and does not show -- render it at 256x256")
        entry["icon_bytes"] = data
        manifest[name] = entry
    return manifest


def load_live(path, loader):
    """An agent's profile.yaml as (bytes, mapping), (None, {}) when it has
    none yet, or exit without touching anything.

    Hermes reads a profile.yaml it cannot parse as empty, and its next save
    then writes back the one key it was setting and nothing else. Merging
    into such a file here would do the same to it.
    """
    raw = read_or_none(path)
    if raw is None:
        return None, {}
    try:
        doc = yaml.load(raw, Loader=loader)
    except (ValueError, RecursionError, yaml.YAMLError) as exc:
        problem = (str(exc) or type(exc).__name__).splitlines()[0]
        sys.exit(f"{path} does not parse ({problem}) -- nothing written. "
                 f"Fix it or restore one from {path.parent / 'backups' / 'config'}.")
    if doc is None:
        doc = {}
    if not isinstance(doc, dict):
        sys.exit(f"{path} is not a mapping -- nothing written. Fix it by hand.")
    ui_meta = doc.get("ui_meta")
    bots = ui_meta.get(BOTS) if isinstance(ui_meta, dict) else None
    for label, node in (("ui_meta", ui_meta), (f"ui_meta.{BOTS}", bots),
                        ("_ui_meta_revisions", doc.get("_ui_meta_revisions"))):
        if node is not None and not isinstance(node, dict):
            sys.exit(f"{path}: {label} is not a mapping -- nothing written. Fix it by hand.")
    return raw, doc


def show(value):
    """A value as the output quotes it."""
    return "(unset)" if value is None else json.dumps(value, ensure_ascii=False, default=str)


def same(old, new):
    # 0 and False are equal in Python and not the same thing in YAML.
    return type(old) is type(new) and old == new


class Plan:
    """What an apply would do to one agent, worked out without writing."""

    def __init__(self, name, home, entry, icons, loader):
        self.name, self.home = name, home
        self.path = home / "profile.yaml"
        self.avatar = home / "assets" / "avatar.png"
        self.raw, doc = load_live(self.path, loader)
        self.live_picture = read_or_none(self.avatar)
        self.changes, self.notes, self.picture = [], [], None

        wanted = {"description": entry["description"], "description_auto": False}
        if "display_name" in entry:
            wanted["display_name"] = entry["display_name"]
        for key, value in wanted.items():
            if not same(doc.get(key), value):
                self.changes.append((f"{name}.{key}", show(doc.get(key)), show(value)))
                doc[key] = value

        ui_meta = doc.get("ui_meta") or {}
        bots = ui_meta.get(BOTS) or {}
        look = {"imageKind": "photo", "custom": True, "color": entry["color"]}
        # same: the declared look. none: no look of its own yet. own: one
        # that was set in an app. skip: not looked at.
        if icons == "skip":
            self.look = "skip"
        elif all(same(bots.get(key), value) for key, value in look.items()) \
                and self.live_picture == entry["icon_bytes"]:
            self.look = "same"
        elif any(bots.get(key) for key in LOOK_KEYS) \
                or (self.has_picture() and self.live_picture != entry["icon_bytes"]):
            # The repo's picture with none of the keys is an apply that
            # stopped between the two files, not a look set in an app.
            self.look = "own"
        else:
            self.look = "none"

        if self.look == "none" or (self.look == "own" and icons == "force"):
            for key, value in look.items():
                if not same(bots.get(key), value):
                    self.changes.append((f"{name}.look.{key}", show(bots.get(key)), show(value)))
                    bots[key] = value
            if self.live_picture != entry["icon_bytes"]:
                if self.live_picture is None:
                    was = "(none)"
                elif png_size(self.live_picture) == PLACEHOLDER:
                    was = "a 160x160 placeholder"
                else:
                    was = "another picture"
                self.changes.append((f"{name}.look.picture", was, entry["icon"]))
                self.picture = entry["icon_bytes"]
            revisions = doc.get("_ui_meta_revisions") or {}
            revision = revisions.get(BOTS)
            if not isinstance(revision, int) or isinstance(revision, bool) or revision < 0:
                revision = 0
            self.changes.append((f"{name}.look.revision", str(revision), str(revision + 1)))
            revisions[BOTS] = revision + 1
            ui_meta[BOTS] = bots
            doc["ui_meta"], doc["_ui_meta_revisions"] = ui_meta, revisions

        # The loader counted the line with the name it knows. A title given
        # in an app is only on the box.
        line = roster_line(home.name, str(doc.get("display_name") or "").strip(),
                           str(bots.get("title") or "").strip(), entry["description"])
        if len(line) > ROSTER_CUT:
            self.notes.append(f"{name}: with the title set in an app the roster line is "
                              f"{len(line)} characters, and teammates are shown {ROSTER_CUT}")

        if self.changes:
            # The layout Hermes writes this file in.
            self.text = yaml.safe_dump(doc, sort_keys=False, default_flow_style=False,
                                       width=80, allow_unicode=True).encode()
            if yaml.safe_load(self.text) != doc:
                sys.exit(f"{self.path}: the result does not survive a YAML round trip "
                         f"-- nothing written")

    def has_picture(self):
        """True if assets/ holds a picture a client would show."""
        if self.live_picture is not None and png_size(self.live_picture) != PLACEHOLDER:
            return True
        return any(self.avatar.with_suffix(f".{ext}").is_file() for ext in ("jpg", "webp"))

    def owned_changes(self):
        """The changes to what the repo owns: everything but the look."""
        return [change for change in self.changes
                if not change[0].startswith(f"{self.name}.look.")]


def write_private(path, data):
    """Write bytes to PATH, created 0600."""
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)


def replace_file(path, data, was, backup_dir):
    """Put DATA at PATH by temp file and rename. WAS is what the file held
    when it was read, None if there was none: it is kept under BACKUP_DIR
    first, and if the file no longer holds it nothing is written. Returns
    the backup's path, or None when there was nothing to keep."""
    path.parent.mkdir(parents=True, exist_ok=True)
    # Not <name>.tmp: Hermes writes an avatar through a file of that name.
    tmp = path.with_name(f".{path.name}.deploy.tmp")
    pending = backup = None
    try:
        # A new file gets what Hermes would give it, the umask's mode; an
        # existing one keeps its own.
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o666)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        if was is not None:
            backup_dir.mkdir(parents=True, exist_ok=True)
            stamp = time.strftime("%Y%m%d-%H%M%S")
            backup = backup_dir / f"{path.name}.deploy.{stamp}"
            # Two runs inside one second: the first run's backup is the
            # only copy of the file as it was before either.
            count = 0
            while backup.exists():
                count += 1
                backup = backup_dir / f"{path.name}.deploy.{stamp}.{count}"
            pending = backup_dir / f".{path.name}.pending"
            write_private(pending, was)
        # Hermes and the apps save these files too. All that follows this
        # check is two renames.
        if read_or_none(path) != was:
            sys.exit(f"{path} changed while this was running -- not written, "
                     f"run it again")
        if pending is not None:
            os.chmod(tmp, stat.S_IMODE(path.stat().st_mode))
            pending.replace(backup)
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)
        if pending is not None:
            pending.unlink(missing_ok=True)
    if backup is not None:
        for old in sorted(backup_dir.glob(f"{path.name}.deploy.*"))[:-BACKUP_KEEP]:
            old.unlink()
    return backup


def unprovisioned(home, name):
    """What to say about a declared profile that is not applied to."""
    path = home / "profiles" / name
    if path.exists():
        return (f"{name}: {path} has no config.yaml -- restore it from "
                f"{path / 'backups' / 'config'}, or move the directory aside and run "
                f"./deploy.sh --profile {name}")
    return f"{name}: declared in models.yaml but not provisioned here -- ./deploy.sh --profile {name}"


LEFT_ALONE = "not the one in agents.yaml (set in an app, or an older one from here) " \
             "-- left alone; ./apply-agents.py --icons force puts the repo's back"


def check(plans, skipped, home):
    """Print how the box compares with agents.yaml. Returns the exit status."""
    failed = False
    for name in skipped:
        print(f"[note] {unprovisioned(home, name)}")
    for plan in plans:
        owned = plan.owned_changes()
        for field, old, new in owned:
            failed = True
            print(f"[FAIL] {field}: {old} on the box, {new} in agents.yaml "
                  f"-- ./deploy.sh puts it back")
        if plan.look == "own":
            print(f"[note] {plan.name}.look: {LEFT_ALONE}")
        elif plan.look == "none":
            print(f"[note] {plan.name}.look: none yet -- ./deploy.sh seeds the one "
                  f"in agents.yaml")
        for note in plan.notes:
            print(f"[note] {note}")
        if not owned:
            print(f"[ ok ] {plan.name}: description and name match agents.yaml")
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dry-run", action="store_true",
                        help="show what would change and exit without writing")
    parser.add_argument("--check", action="store_true",
                        help="compare and write nothing; exit 1 if a description or a "
                             "display name differs")
    parser.add_argument("--icons", choices=ICON_MODES, default="seed",
                        help="seed (default): write the look only where an agent has "
                             "none of its own; force: write it regardless; skip: leave "
                             "looks out")
    parser.add_argument("--home", type=pathlib.Path, default=DEFAULT_HOME)
    parser.add_argument("--agents", type=pathlib.Path, default=DEFAULT_AGENTS)
    parser.add_argument("--models", type=pathlib.Path, default=DEFAULT_MODELS,
                        help="models.yaml; its profile_overrides names the profiles "
                             "that are agents")
    args = parser.parse_args()

    if not args.home.is_dir():
        sys.exit(f"no Hermes home at {args.home} -- is Hermes installed?")

    check_plugins = load_check_plugins()
    declared = check_plugins.declared_profiles(args.models)
    manifest = load_manifest(args.agents, declared, check_plugins.UniqueKeyLoader)
    homes, _ = check_plugins.agent_homes(args.home, declared)
    provisioned = [name for name, _ in homes]
    skipped = [name for name in declared if name not in provisioned]

    # Every file is read and every result built before anything is written:
    # one agent's broken profile.yaml stops the run with the others untouched.
    try:
        plans = [Plan(name, home, manifest[name], args.icons, check_plugins.UniqueKeyLoader)
                 for name, home in homes]
    except OSError as exc:
        sys.exit(f"{exc.filename}: {exc.strerror or exc} -- nothing written")
    if args.check:
        return check(plans, skipped, args.home)

    for name in skipped:
        # Provisioning is `hermes profile create`'s job, as it is for the
        # config apply.
        print(f"{unprovisioned(args.home, name)} (skipped)")
    for plan in plans:
        for field, old, new in plan.changes:
            print(f"{field}: {old} -> {new}")
        if plan.look == "own" and args.icons != "force":
            print(f"{plan.name}.look: {LEFT_ALONE}")
        for note in plan.notes:
            print(note)
        if not plan.changes:
            what = "already matches" if plan.look == "same" \
                else "description and name already match"
            print(f"{plan.name}: {what} agents.yaml -- nothing to do")

    if args.dry_run:
        print("\n--dry-run: no changes written")
        return 0

    done = []
    try:
        for plan in plans:
            if not plan.changes:
                continue
            backup_dir = plan.home / "backups" / "config"
            # The picture first: a client that sees the revision move fetches
            # the picture at once, and must not get the old one.
            if plan.picture is not None:
                kept = replace_file(plan.avatar, plan.picture, plan.live_picture, backup_dir)
                print(f"wrote {plan.avatar}"
                      + (f" (previous picture at {kept})" if kept else ""))
            kept = replace_file(plan.path, plan.text, plan.raw, backup_dir)
            print(f"wrote {plan.path}" + (f" (previous version at {kept})" if kept else ""))
            done.append(plan.name)
    except OSError as exc:
        sys.exit(f"{exc.filename}: {exc.strerror or exc} -- stopped at {plan.name}; "
                 f"finished before it: {', '.join(done) or 'none'}. Run it again once "
                 f"that is fixed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
