#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

"""Validate the house inventory and generate the files that repeat it.

inventory.yaml names every room and device once. Two files are written
from it and committed, so that nothing downstream has to learn YAML:

    ../prometheus/emvue-exporter/labels.json   the Emporia plug labels
    generated/house.md                         a summary for people and agents

labels.json keeps its exact shape. emvue-exporter, homebridge's
emporia-names.sh and two CI jobs all read it, and one of those jobs
requires every top-level key to be a plug -- so there is no "generated,
do not edit" marker inside it. `--check` is the marker: it fails when
the committed file is not what the inventory says it should be.

private.yaml is validated when it can be read and skipped when it
cannot. In CI and in any locked checkout it is git-crypt ciphertext,
and that is the correct state for it to be in there.

Usage:
    ./render.py [--check | --dry-run] [--inventory PATH] [--private PATH]
                [--labels PATH] [--summary PATH] [--photo-dir PATH]
                [--homebridge-config PATH]
"""

import argparse
import difflib
import json
import pathlib
import re
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.exit("PyYAML is required: pip install pyyaml")

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parent
DEFAULT_INVENTORY = HERE / "inventory.yaml"
DEFAULT_PRIVATE = HERE / "private.yaml"
DEFAULT_PHOTOS = HERE / "photos"
DEFAULT_SUMMARY = HERE / "generated" / "house.md"
DEFAULT_LABELS = REPO / "prometheus" / "emvue-exporter" / "labels.json"
DEFAULT_HOMEBRIDGE = REPO / "homebridge" / "config.redacted.json"
DEFAULT_HA_PACKAGE = REPO / "home-assistant" / "packages" / "house.yaml"
DEFAULT_HOMEKIT_ROOMS = HERE / "generated" / "homekit-rooms.json"

# emvue-exporter on the Home Assistant host. Home Assistant runs with
# host networking, so loopback is the exporter's loopback.
EXPORTER_METRICS_URL = "http://127.0.0.1:9947/metrics"

ID_RE = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")
MAC_RE = re.compile(r"^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$")
GITCRYPT_MAGIC = b"\x00GITCRYPT"

KINDS = ("host", "plug", "outlet", "speaker", "camera", "sensor", "light", "other")
STATUSES = ("active", "unused", "offline")
# The exporter's dashboard filters on these two and nothing else.
PLUG_STATUSES = ("active", "unused")

FLOOR_KEYS = {"name", "level", "placeholder"}
ROOM_KEYS = {"name", "floor", "icon"}
# Home Assistant takes Material Design Icons by this spelling.
ICON_RE = re.compile(r"^mdi:[a-z0-9]+(-[a-z0-9]+)*$")
DEVICE_KEYS = {"kind", "name", "room", "powers", "bridge", "status"}
BRIDGE_KEYS = {"name", "main", "plugin", "platform", "accessory", "carries"}


class StrictLoader(yaml.SafeLoader):
    """SafeLoader that refuses a repeated key.

    Plain safe_load keeps the last of two identical keys and says
    nothing, which for a file whose keys are ids means a pasted device
    silently replaces the one it was copied from.
    """


def _mapping(loader, node, deep=False):
    seen = set()
    for key_node, _ in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in seen:
            raise yaml.constructor.ConstructorError(
                None, None, f"duplicate key {key!r}", key_node.start_mark)
        seen.add(key)
    return yaml.SafeLoader.construct_mapping(loader, node, deep)


StrictLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _mapping)


def load_yaml(path):
    with open(path, encoding="utf-8") as fh:
        return yaml.load(fh, Loader=StrictLoader) or {}  # noqa: S506 -- a SafeLoader subclass


def is_locked(path):
    """True when path holds git-crypt ciphertext rather than its contents."""
    with open(path, "rb") as fh:
        return fh.read(len(GITCRYPT_MAGIC)) == GITCRYPT_MAGIC


def load_inventory(path=DEFAULT_INVENTORY):
    inv = load_yaml(path)
    for section in ("floors", "rooms", "devices"):
        inv.setdefault(section, {})
        if inv[section] is None:
            inv[section] = {}
    inv.setdefault("homebridge", {})
    return inv


def _check_ids(section, mapping, errors):
    for key in mapping:
        if not isinstance(key, str) or not ID_RE.match(key):
            errors.append(f"{section}: id {key!r} is not lowercase-with-hyphens")


def _check_keys(where, entry, allowed, errors):
    if not isinstance(entry, dict):
        errors.append(f"{where}: expected a mapping")
        return False
    for key in sorted(set(entry) - allowed):
        errors.append(f"{where}: unknown key {key!r}")
    return True


def validate(inv):
    """Return a list of problems with the inventory; empty means it is sound."""
    errors = []
    floors, rooms, devices = inv["floors"], inv["rooms"], inv["devices"]
    bridges = (inv.get("homebridge") or {}).get("bridges") or {}

    _check_ids("floors", floors, errors)
    for fid, floor in floors.items():
        if _check_keys(f"floors.{fid}", floor, FLOOR_KEYS, errors) and not floor.get("name"):
            errors.append(f"floors.{fid}: no name")

    _check_ids("rooms", rooms, errors)
    names = {}
    for rid, room in rooms.items():
        if not _check_keys(f"rooms.{rid}", room, ROOM_KEYS, errors):
            continue
        name = room.get("name")
        if not name:
            errors.append(f"rooms.{rid}: no name")
        else:
            # Home Assistant refuses two areas whose names differ only in
            # case or spacing, so the inventory does too.
            folded = re.sub(r"\s+", "", name).casefold()
            if folded in names:
                errors.append(f"rooms.{rid}: name {name!r} collides with rooms.{names[folded]}")
            names[folded] = rid
        if room.get("floor") is not None and room["floor"] not in floors:
            errors.append(f"rooms.{rid}: floor {room['floor']!r} is not in floors")
        if room.get("icon") is not None and not ICON_RE.match(str(room["icon"])):
            errors.append(f"rooms.{rid}: icon {room['icon']!r} is not of the form mdi:name")

    _check_ids("homebridge.bridges", bridges, errors)
    for bid, bridge in bridges.items():
        _check_keys(f"homebridge.bridges.{bid}", bridge, BRIDGE_KEYS, errors)

    _check_ids("devices", devices, errors)
    for did, dev in devices.items():
        where = f"devices.{did}"
        if not _check_keys(where, dev, DEVICE_KEYS, errors):
            continue
        kind = dev.get("kind")
        if kind not in KINDS:
            errors.append(f"{where}: kind {kind!r} is not one of {', '.join(KINDS)}")
        if dev.get("room") is not None and dev["room"] not in rooms:
            errors.append(f"{where}: room {dev['room']!r} is not in rooms")
        if dev.get("status") is not None and dev["status"] not in STATUSES:
            errors.append(f"{where}: status {dev['status']!r} is not one of {', '.join(STATUSES)}")
        if dev.get("bridge") is not None and dev["bridge"] not in bridges:
            errors.append(f"{where}: bridge {dev['bridge']!r} is not in homebridge.bridges")
        target = dev.get("powers")
        if target is not None:
            if kind != "plug":
                errors.append(f"{where}: only a plug can have `powers`")
            if target not in devices:
                errors.append(f"{where}: powers {target!r}, which is not in devices")
            elif devices[target].get("room") != dev.get("room"):
                errors.append(f"{where}: is in {dev.get('room')!r} but powers {target!r}, "
                              f"which is in {devices[target].get('room')!r}")
        if kind == "plug":
            if not dev.get("name"):
                errors.append(f"{where}: a plug needs a name (it is the dashboard legend)")
            if dev.get("status") not in PLUG_STATUSES:
                errors.append(f"{where}: a plug's status must be one of "
                              f"{', '.join(PLUG_STATUSES)}")
    return errors


def load_private(path=DEFAULT_PRIVATE):
    """Return (state, data); state is absent, locked, placeholder or ok."""
    path = pathlib.Path(path)
    if not path.exists():
        return "absent", {}
    if is_locked(path):
        return "locked", {}
    data = load_yaml(path)
    return ("placeholder" if data.get("placeholder") else "ok"), data


def validate_private(inv, priv, photo_dir):
    errors = []
    rooms, devices = inv["rooms"], inv["devices"]
    people = priv.get("people") or {}
    _check_ids("private.people", people, errors)
    for pid, person in people.items():
        where = f"private.people.{pid}"
        if person.get("room") is not None and person["room"] not in rooms:
            errors.append(f"{where}: room {person['room']!r} is not in rooms")
        for n, dev in enumerate(person.get("devices") or []):
            if not dev.get("name"):
                errors.append(f"{where}.devices[{n}]: no name")
            if dev.get("mac") is not None and not MAC_RE.match(str(dev["mac"])):
                errors.append(f"{where}.devices[{n}]: mac is not six colon-separated octets")
    for did in priv.get("serials") or {}:
        if did not in devices:
            errors.append(f"private.serials.{did}: not in devices")
    for rid, files in (priv.get("photos") or {}).items():
        if rid not in rooms:
            errors.append(f"private.photos.{rid}: not in rooms")
        for name in [files] if isinstance(files, str) else (files or []):
            if not (pathlib.Path(photo_dir) / name).is_file():
                errors.append(f"private.photos.{rid}: {name} is not in {photo_dir}")
    return errors


def room_photo(room_id, priv, photo_dir):
    """The file that pictures a room, or None. Never a locked one."""
    photo_dir = pathlib.Path(photo_dir)
    listed = (priv.get("photos") or {}).get(room_id)
    if isinstance(listed, str):
        listed = [listed]
    candidates = [photo_dir / listed[0]] if listed else []
    candidates += [photo_dir / f"{room_id}{ext}" for ext in (".jpg", ".jpeg", ".png", ".webp")]
    for path in candidates:
        if path.is_file() and not is_locked(path):
            return path
    return None


def plug_labels(inv):
    """The labels.json mapping: one entry per plug, in inventory order."""
    rooms, devices = inv["rooms"], inv["devices"]
    labels = {}
    for did, dev in devices.items():
        if dev.get("kind") != "plug":
            continue
        entry = {"name": dev["name"]}
        if dev.get("room"):
            entry["location"] = rooms[dev["room"]]["name"]
        target = dev.get("powers")
        if target:
            powered = devices[target]
            if powered.get("kind") == "host":
                entry["computer"] = target
            else:
                entry["device"] = powered.get("name") or target
        entry["status"] = dev["status"]
        # The exporter's plug_key(): Emporia's device name with
        # underscores for hyphens.
        labels[did.replace("-", "_")] = entry
    return labels


def render_labels(inv):
    return json.dumps(plug_labels(inv), indent=4, ensure_ascii=False) + "\n"


def homekit_name(inv, did):
    """The accessory name homebridge/emporia-names.sh gives a plug.

    The room is prefixed unless the name already starts with it; the
    Home app hides a prefix that matches the tile's room.
    """
    dev = inv["devices"][did]
    name = dev["name"]
    room = inv["rooms"][dev["room"]]["name"] if dev.get("room") else ""
    if not room or name.casefold().startswith(room.casefold()):
        return name
    return f"{room} {name}"


def render_homekit_rooms(inv):
    """Room assignments for `homeclaw-cli assign-rooms`, one per placed plug.

    HomeKit keeps rooms on the controller side and offers an accessory no
    way to name its own, so this is carried out on a Mac that is a member
    of the home. Only plugs are listed: nothing else in the inventory has
    both a room and a known HomeKit name.
    """
    rows = [{"accessory": homekit_name(inv, did), "room": inv["rooms"][dev["room"]]["name"]}
            for did, dev in inv["devices"].items()
            if dev.get("kind") == "plug" and dev.get("room")]
    return json.dumps(rows, indent=2, ensure_ascii=False) + "\n"


def ha_entities(inv):
    """The Home Assistant entities generated for the inventory's plugs."""
    out = []
    for did, dev in inv["devices"].items():
        if dev.get("kind") != "plug":
            continue
        base = "house_" + did.replace("-", "_")
        out.append({"unique_id": f"{base}_power", "domain": "sensor", "plug": did,
                    "name": f"{dev['name']} power", "room": dev.get("room")})
        out.append({"unique_id": f"{base}_on", "domain": "binary_sensor", "plug": did,
                    "name": f"{dev['name']} outlet", "room": dev.get("room")})
    return out


def _metric_template(metric, plug, result):
    # One line of Prometheus text per plug; the labels are in a fixed
    # order but only `plug` is relied on.
    return ("{% set m = value | regex_findall('" + metric + "\\{[^}]*plug=\"" + plug
            + "\"[^}]*\\} (\\S+)') %}{{ " + result + " }}")


def render_ha_package(inv):
    """A Home Assistant package: power and on/off for every plug.

    Home Assistant cannot pair the Homebridge bridges (Apple Home holds
    them), so the plugs reach it the way they reach Grafana: from
    emvue-exporter. Read-only. A YAML entity is not a device, but with a
    unique_id it is in the registry, which is what lets
    home-assistant/apply-inventory.py put it in its room.
    """
    entities = ha_entities(inv)
    out = [
        "# Generated by house/render.py from house/inventory.yaml. Do not edit;",
        "# change the inventory and run house/render.py.",
        "#",
        "# One power sensor and one on/off sensor per Emporia plug, read from",
        "# emvue-exporter on this host once a minute. Read-only: switching a",
        "# plug still goes through HomeKit.",
        "",
        "rest:",
        f"  - resource: {EXPORTER_METRICS_URL}",
        "    scan_interval: 60",
        "    timeout: 10",
        "    sensor:",
    ]
    for ent in (e for e in entities if e["domain"] == "sensor"):
        out += [
            f"      - name: {json.dumps(ent['name'], ensure_ascii=False)}",
            f"        unique_id: {ent['unique_id']}",
            "        device_class: power",
            "        unit_of_measurement: W",
            "        state_class: measurement",
            "        value_template: >-",
            "          " + _metric_template("emvue_plug_power_watts", ent["plug"],
                                           "m[0] | float | round(1) if m else none"),
        ]
    out.append("    binary_sensor:")
    for ent in (e for e in entities if e["domain"] == "binary_sensor"):
        out += [
            f"      - name: {json.dumps(ent['name'], ensure_ascii=False)}",
            f"        unique_id: {ent['unique_id']}",
            "        device_class: power",
            "        value_template: >-",
            "          " + _metric_template("emvue_plug_on", ent["plug"],
                                           "(m[0] | float) > 0 if m else false"),
        ]
    return "\n".join(out) + "\n"


def _cell(text):
    return str(text).replace("|", "\\|")


def render_summary(inv):
    floors, rooms, devices = inv["floors"], inv["rooms"], inv["devices"]
    bridges = (inv.get("homebridge") or {}).get("bridges") or {}
    out = [
        "# House",
        "",
        "Generated by `house/render.py` from `house/inventory.yaml`. Do not edit;",
        "change the inventory and run `./render.py`.",
        "",
        "## Rooms",
        "",
        "| Room | Id | Floor | Devices |",
        "| --- | --- | --- | --- |",
    ]
    for rid, room in rooms.items():
        floor = floors.get(room.get("floor")) or {}
        floor_name = "not recorded" if (not floor or floor.get("placeholder")) else floor["name"]
        here = [f"`{did}`" for did, dev in devices.items() if dev.get("room") == rid]
        out.append(f"| {_cell(room['name'])} | `{rid}` | {_cell(floor_name)} "
                   f"| {', '.join(here) or 'none'} |")
    out += [
        "",
        "## Devices",
        "",
        "| Id | Kind | Name | Room | Powers | Status |",
        "| --- | --- | --- | --- | --- | --- |",
    ]
    for did, dev in devices.items():
        room = rooms[dev["room"]]["name"] if dev.get("room") else "not recorded"
        powers = f"`{dev['powers']}`" if dev.get("powers") else ""
        # A device with no name of its own is shown by its id, as code.
        name = _cell(dev["name"]) if dev.get("name") else f"`{did}`"
        out.append(f"| `{did}` | {dev['kind']} | {name} "
                   f"| {_cell(room)} | {powers} | {dev.get('status') or ''} |")
    if bridges:
        out += [
            "",
            "## Homebridge bridges",
            "",
            f"All on `{inv['homebridge'].get('host', 'unknown')}`.",
            "",
            "| Bridge | Plugin | Carries |",
            "| --- | --- | --- |",
        ]
        for bid, bridge in bridges.items():
            plugin = f"`{bridge['plugin']}`" if bridge.get("plugin") else "Homebridge itself"
            out.append(f"| `{bid}` | {plugin} | {_cell(bridge.get('carries') or '')} |")
    return "\n".join(out) + "\n"


def check_bridges(inv, config_path):
    """Compare the inventory's bridges with the Homebridge snapshot.

    Only which bridges exist is compared. Ports and identities stay in
    the snapshot alone, so there is one copy of them to get wrong.
    """
    config_path = pathlib.Path(config_path)
    if not config_path.exists():
        return []
    config = json.loads(config_path.read_text(encoding="utf-8"))
    live = {("platform", p.get("platform")) for p in config.get("platforms") or []
            if "_bridge" in p}
    live |= {("accessory", a.get("accessory")) for a in config.get("accessories") or []
             if "_bridge" in a}
    bridges = (inv.get("homebridge") or {}).get("bridges") or {}
    mine = set()
    mains = 0
    for bridge in bridges.values():
        if bridge.get("main"):
            mains += 1
        for key in ("platform", "accessory"):
            if bridge.get(key):
                mine.add((key, bridge[key]))
    errors = [f"homebridge: {kind} {name!r} has a child bridge in {config_path.name} "
              f"but none in the inventory" for kind, name in sorted(live - mine)]
    errors += [f"homebridge: inventory has a bridge for {kind} {name!r}, which "
               f"{config_path.name} does not" for kind, name in sorted(mine - live)]
    if bridges and mains != 1:
        errors.append(f"homebridge: expected exactly one bridge marked `main`, found {mains}")
    return errors


def show_diff(path, before, after):
    try:
        label = str(pathlib.Path(path).resolve().relative_to(REPO))
    except ValueError:
        label = str(path)
    sys.stdout.writelines(difflib.unified_diff(
        before.splitlines(keepends=True), after.splitlines(keepends=True),
        fromfile=f"{label} (on disk)", tofile=f"{label} (from inventory)"))


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true",
                      help="write nothing; exit 1 if a generated file is out of date")
    mode.add_argument("--dry-run", action="store_true",
                      help="show what would change and exit without writing")
    parser.add_argument("--inventory", type=pathlib.Path, default=DEFAULT_INVENTORY)
    parser.add_argument("--private", type=pathlib.Path, default=DEFAULT_PRIVATE)
    parser.add_argument("--photo-dir", type=pathlib.Path, default=DEFAULT_PHOTOS)
    parser.add_argument("--labels", type=pathlib.Path, default=DEFAULT_LABELS)
    parser.add_argument("--summary", type=pathlib.Path, default=DEFAULT_SUMMARY)
    parser.add_argument("--ha-package", type=pathlib.Path, default=DEFAULT_HA_PACKAGE)
    parser.add_argument("--homekit-rooms", type=pathlib.Path, default=DEFAULT_HOMEKIT_ROOMS)
    parser.add_argument("--homebridge-config", type=pathlib.Path, default=DEFAULT_HOMEBRIDGE,
                        help="redacted Homebridge snapshot to check the bridges against; "
                             "skipped if the file is absent")
    args = parser.parse_args()

    # On a clone without the git-crypt key, CI included, the inventory is
    # ciphertext. There is then nothing to validate or compare, and saying
    # so is the honest result: a failure here would only teach people to
    # ignore the job.
    if args.inventory.exists() and is_locked(args.inventory):
        print(f"{args.inventory.name}: git-crypt ciphertext (locked checkout or CI)")
        if args.check:
            print("nothing can be checked without the key; skipped")
            return 0
        print("error: unlock the repository (git-crypt unlock) before rendering",
              file=sys.stderr)
        return 1

    try:
        inv = load_inventory(args.inventory)
    except (OSError, yaml.YAMLError) as exc:
        sys.exit(f"{args.inventory}: {exc}")

    errors = validate(inv)
    if not errors:
        errors += check_bridges(inv, args.homebridge_config)

    try:
        state, priv = load_private(args.private)
    except yaml.YAMLError as exc:
        state, priv = "ok", {}
        errors.append(f"{args.private}: {exc}")
    notes = {
        "absent": "not present, skipped",
        "locked": "git-crypt ciphertext (locked checkout or CI), skipped",
        "placeholder": "placeholder values, skipped",
        "ok": "validated",
    }
    if state == "ok" and not errors:
        errors += validate_private(inv, priv, args.photo_dir)
    print(f"{args.private.name}: {notes[state]}")

    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    plugs = sum(1 for d in inv["devices"].values() if d.get("kind") == "plug")
    print(f"{args.inventory.name}: {len(inv['rooms'])} rooms, {len(inv['devices'])} devices "
          f"({plugs} plugs), {len((inv['homebridge'] or {}).get('bridges') or {})} bridges")

    stale = False
    for path, wanted in ((args.labels, render_labels(inv)),
                         (args.summary, render_summary(inv)),
                         (args.ha_package, render_ha_package(inv)),
                         (args.homekit_rooms, render_homekit_rooms(inv))):
        current = path.read_text(encoding="utf-8") if path.exists() else ""
        if current == wanted:
            print(f"{path.name}: up to date")
            continue
        stale = True
        show_diff(path, current, wanted)
        if args.check:
            print(f"{path.name}: out of date -- run house/render.py and commit the result",
                  file=sys.stderr)
        elif args.dry_run:
            print(f"{path.name}: would be rewritten")
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(wanted, encoding="utf-8")
            print(f"{path.name}: written")

    if args.dry_run:
        print("--dry-run: nothing written")
    return 1 if (args.check and stale) else 0


if __name__ == "__main__":
    sys.exit(main())
