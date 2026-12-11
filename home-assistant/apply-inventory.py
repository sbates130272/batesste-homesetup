#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

"""Make Home Assistant's floors and areas match ../house/inventory.yaml.

Areas live in Home Assistant's .storage, which this repo deliberately
does not own (README.md). So this does not write that file. It asks the
running instance, over the same websocket API the UI uses, to create
what is missing and correct what differs:

    floors    created, and their level corrected
    areas     created, moved to their floor, given the inventory's
              spelling of their name, its icon and, with --pictures, a
              photo
    entities  the plug sensors from packages/house.yaml, moved into the
              area of the room the inventory puts the plug in

It only adds and corrects. An area that Home Assistant has and the
inventory does not is reported and left alone, and nothing the
inventory is silent about -- aliases, labels, an icon chosen in the
app, an area's floor while the inventory's floor is still a
placeholder -- is touched.

The one exception is opt-in. --prune-empty deletes areas that are not
in the inventory AND hold no device and no entity: the three areas Home
Assistant creates at onboarding, and the ones an integration suggests,
which otherwise sit beside the real rooms for ever.

Dry-run by default: it prints the plan and stops. --apply carries it
out, then reads the registry back and fails if a second run would
still have something to do.

The token is a long-lived access token, read from HOMEASSISTANT_TOKEN
or from --token-file. It is never taken from the command line, and this
script does not go looking in ~/.hermes/.env for it.

Usage:
    ./apply-inventory.py [--apply] [--pictures] [--prune-empty] [--url WS_URL]
                         [--token-file PATH] [--inventory PATH]
                         [--private PATH] [--photo-dir PATH]
                         [--config-dir PATH] [--registry-file PATH]
"""

import argparse
import base64
import hashlib
import json
import os
import pathlib
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import urllib.parse

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "house"))
import render  # noqa: E402 -- ../house/render.py owns loading and validating the inventory

DEFAULT_URL = "ws://127.0.0.1:8123/api/websocket"
DEFAULT_CONFIG_DIR = pathlib.Path("/var/lib/home-assistant")
# Home Assistant serves <config>/www at /local, without a login.
PICTURE_SUBDIR = "rooms"


class WebSocketError(RuntimeError):
    pass


class WebSocket:
    """Just enough of RFC 6455 to talk to Home Assistant.

    The host Python has no websocket library, and adding one to a box
    whose Python belongs to the distribution is a worse trade than
    eighty lines. Text frames only, no extensions, client frames masked
    as the RFC requires.
    """

    def __init__(self, url, timeout=20):
        parts = urllib.parse.urlsplit(url)
        if parts.scheme not in ("ws", "wss"):
            raise WebSocketError(f"{url}: expected a ws:// or wss:// URL")
        port = parts.port or (443 if parts.scheme == "wss" else 80)
        sock = socket.create_connection((parts.hostname, port), timeout=timeout)
        if parts.scheme == "wss":
            sock = ssl.create_default_context().wrap_socket(sock, server_hostname=parts.hostname)
        self._sock = sock
        self._in = sock.makefile("rb")

        key = base64.b64encode(os.urandom(16)).decode()
        path = parts.path or "/"
        if parts.query:
            path += "?" + parts.query
        sock.sendall((
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {parts.hostname}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n").encode())
        status = self._in.readline().decode("latin-1").strip()
        headers = {}
        while True:
            line = self._in.readline().decode("latin-1").strip()
            if not line:
                break
            name, _, value = line.partition(":")
            headers[name.strip().lower()] = value.strip()
        if " 101 " not in f"{status} ":
            raise WebSocketError(f"{url}: no websocket upgrade ({status or 'no response'})")
        accept = base64.b64encode(hashlib.sha1(
            (key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
        if headers.get("sec-websocket-accept") != accept:
            raise WebSocketError(f"{url}: bad Sec-WebSocket-Accept")

    def _frame(self, opcode, payload):
        head = bytes([0x80 | opcode])
        size = len(payload)
        if size < 126:
            head += bytes([0x80 | size])
        elif size < 1 << 16:
            head += bytes([0x80 | 126]) + struct.pack("!H", size)
        else:
            head += bytes([0x80 | 127]) + struct.pack("!Q", size)
        mask = os.urandom(4)
        self._sock.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def _read(self, count):
        data = self._in.read(count)
        if data is None or len(data) != count:
            raise WebSocketError("connection closed mid-frame")
        return data

    def send(self, text):
        self._frame(0x1, text.encode())

    def recv(self):
        message = b""
        while True:
            first, second = self._read(2)
            opcode, size = first & 0x0F, second & 0x7F
            if size == 126:
                size = struct.unpack("!H", self._read(2))[0]
            elif size == 127:
                size = struct.unpack("!Q", self._read(8))[0]
            mask = self._read(4) if second & 0x80 else None
            payload = self._read(size)
            if mask:
                payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
            if opcode == 0x9:
                self._frame(0xA, payload)
            elif opcode == 0x8:
                raise WebSocketError("server closed the connection")
            elif opcode in (0x0, 0x1, 0x2):
                message += payload
                if first & 0x80:
                    return message.decode()

    def close(self):
        try:
            self._frame(0x8, b"")
        except OSError:
            pass
        self._sock.close()


class HomeAssistant:
    def __init__(self, url, token):
        self._ws = WebSocket(url)
        self._id = 0
        hello = json.loads(self._ws.recv())
        if hello.get("type") != "auth_required":
            raise WebSocketError(f"expected auth_required, got {hello.get('type')!r}")
        self._ws.send(json.dumps({"type": "auth", "access_token": token}))
        answer = json.loads(self._ws.recv())
        if answer.get("type") != "auth_ok":
            raise WebSocketError(f"authentication refused: {answer.get('message', answer)}")
        self.version = answer.get("ha_version", "unknown")

    def call(self, command, **fields):
        self._id += 1
        self._ws.send(json.dumps({"id": self._id, "type": command, **fields}))
        while True:
            reply = json.loads(self._ws.recv())
            if reply.get("id") != self._id or reply.get("type") != "result":
                continue
            if not reply.get("success"):
                error = reply.get("error") or {}
                raise WebSocketError(f"{command}: {error.get('message', error)}")
            return reply.get("result")

    def close(self):
        self._ws.close()


def fold(name):
    """Home Assistant's own test for "the same name": case and spaces ignored."""
    return "".join(str(name).split()).casefold()


def build_plan(inv, floors_now, areas_now, pictures, entities_now=(), devices_now=(),
               prune=False):
    """Return (actions, untouched, notes).

    Each action is a dict: op, a human `what`, and the `fields` to send.
    A floor that does not exist yet is referred to as {"floor_ref": id}
    and resolved when the action runs, because its floor_id is whatever
    Home Assistant assigns on creation.
    """
    actions = []
    floor_by_name = {fold(f["name"]): f for f in floors_now}
    area_by_name = {fold(a["name"]): a for a in areas_now}

    real_floors = {fid: f for fid, f in inv["floors"].items() if not f.get("placeholder")}
    for fid, floor in real_floors.items():
        have = floor_by_name.get(fold(floor["name"]))
        if have is None:
            fields = {"name": floor["name"]}
            if floor.get("level") is not None:
                fields["level"] = floor["level"]
            actions.append({"op": "create_floor", "ref": fid, "fields": fields,
                            "what": f"create floor {floor['name']!r}"})
            continue
        fields = {}
        if have["name"] != floor["name"]:
            fields["name"] = floor["name"]
        if floor.get("level") is not None and have.get("level") != floor["level"]:
            fields["level"] = floor["level"]
        if fields:
            actions.append({"op": "update_floor", "floor_id": have["floor_id"], "fields": fields,
                            "what": f"update floor {have['name']!r}: {_describe(fields)}"})

    def floor_target(room):
        fid = room.get("floor")
        if fid not in real_floors:
            return None
        have = floor_by_name.get(fold(real_floors[fid]["name"]))
        return have["floor_id"] if have else {"floor_ref": fid}

    wanted = set()
    for rid, room in inv["rooms"].items():
        wanted.add(fold(room["name"]))
        target = floor_target(room)
        picture = pictures.get(rid)
        have = area_by_name.get(fold(room["name"]))
        if have is None:
            fields = {"name": room["name"]}
            if target is not None:
                fields["floor_id"] = target
            if room.get("icon"):
                fields["icon"] = room["icon"]
            if picture:
                fields["picture"] = picture
            actions.append({"op": "create_area", "fields": fields,
                            "what": f"create area {room['name']!r}"
                                    + (f" ({_describe(fields, skip='name')})"
                                       if len(fields) > 1 else "")})
            continue
        fields = {}
        if have["name"] != room["name"]:
            fields["name"] = room["name"]
        if target is not None and have.get("floor_id") != target:
            fields["floor_id"] = target
        # Only when the inventory names one: an icon chosen in the app for a
        # room the inventory is silent about is left as it is.
        if room.get("icon") and have.get("icon") != room["icon"]:
            fields["icon"] = room["icon"]
        if picture and have.get("picture") != picture:
            fields["picture"] = picture
        if fields:
            actions.append({"op": "update_area", "area_id": have["area_id"], "fields": fields,
                            "what": f"update area {have['name']!r}: {_describe(fields)}"})

    # Entities. Matched by the unique_id the generated package gives them,
    # so a rename in the app does not lose one.
    notes = []
    by_uid = {e.get("unique_id"): e for e in entities_now if e.get("platform") == "rest"}
    absent = []
    for ent in render.ha_entities(inv):
        have = by_uid.get(ent["unique_id"])
        if have is None:
            absent.append(ent["name"])
            continue
        if not ent["room"]:
            continue
        room_name = inv["rooms"][ent["room"]]["name"]
        area = area_by_name.get(fold(room_name))
        target = area["area_id"] if area else {"area_ref": fold(room_name)}
        if have.get("area_id") != target:
            where = room_name if area else f"{room_name}, once created"
            actions.append({"op": "update_entity", "entity_id": have["entity_id"],
                            "fields": {"area_id": target},
                            "what": f"move {have['entity_id']} to {where}"})
    if absent:
        notes.append(f"{len(absent)} plug sensor(s) are not in Home Assistant yet "
                     "(deploy packages/house.yaml and restart): " + ", ".join(absent[:3])
                     + (", ..." if len(absent) > 3 else ""))

    strays = [a for a in areas_now if fold(a["name"]) not in wanted]
    used = {d.get("area_id") for d in devices_now} | {e.get("area_id") for e in entities_now}
    empty = [a for a in strays if a["area_id"] not in used]
    if prune:
        for area in empty:
            actions.append({"op": "delete_area", "area_id": area["area_id"], "fields": {},
                            "what": f"delete empty area {area['name']!r}"})
        strays = [a for a in strays if a not in empty]
    elif empty:
        notes.append("empty, and removable with --prune-empty: "
                     + ", ".join(sorted(a["name"] for a in empty)))
    return actions, [a["name"] for a in strays], notes


def _describe(fields, skip=None):
    parts = []
    for key, value in fields.items():
        if key == skip:
            continue
        if isinstance(value, dict) and "floor_ref" in value:
            value = f"floor {value['floor_ref']!r}, once created"
        parts.append(f"{key} -> {value}")
    return ", ".join(parts)


def run_plan(ha, actions):
    created, created_areas = {}, {}
    for action in actions:
        fields = dict(action["fields"])
        ref = fields.get("floor_id")
        if isinstance(ref, dict):
            fields["floor_id"] = created[ref["floor_ref"]]
        ref = fields.get("area_id")
        if isinstance(ref, dict):
            fields["area_id"] = created_areas[ref["area_ref"]]
        if action["op"] == "create_floor":
            created[action["ref"]] = ha.call("config/floor_registry/create", **fields)["floor_id"]
        elif action["op"] == "update_floor":
            ha.call("config/floor_registry/update", floor_id=action["floor_id"], **fields)
        elif action["op"] == "create_area":
            area = ha.call("config/area_registry/create", **fields)
            created_areas[fold(fields["name"])] = area["area_id"]
        elif action["op"] == "update_entity":
            ha.call("config/entity_registry/update", entity_id=action["entity_id"], **fields)
        elif action["op"] == "delete_area":
            ha.call("config/area_registry/delete", area_id=action["area_id"])
        elif action["op"] == "update_area":
            ha.call("config/area_registry/update", area_id=action["area_id"], **fields)
        print(f"    done: {action['what']}")


def find_pictures(inv, priv, photo_dir):
    """{room id: (source file, /local URL)} for every room with a usable photo."""
    found = {}
    for rid in inv["rooms"]:
        src = render.room_photo(rid, priv, photo_dir)
        if src is not None:
            found[rid] = (src, f"/local/{PICTURE_SUBDIR}/{rid}{src.suffix.lower()}")
    return found


def install_pictures(found, config_dir, apply):
    dest_dir = pathlib.Path(config_dir) / "www" / PICTURE_SUBDIR
    stale = [(src, dest_dir / pathlib.Path(url).name) for src, url in found.values()]
    stale = [(src, dest) for src, dest in stale
             if not (dest.is_file() and dest.read_bytes() == src.read_bytes())]
    if not stale:
        print(f"    {len(found)} photo(s) already in {dest_dir}")
    for src, dest in stale:
        print(f"    {'copy' if apply else 'would copy'} {src.name} -> {dest}")
        if not apply:
            continue
        try:
            dest_dir.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, dest)
            dest.chmod(0o644)
        except PermissionError:
            # The config directory is the container's, and usually root's.
            subprocess.run(["sudo", "install", "-D", "-m", "0644", str(src), str(dest)],
                           check=True)


def read_token(token_file):
    if token_file is not None:
        return token_file.read_text(encoding="utf-8").strip()
    return os.environ.get("HOMEASSISTANT_TOKEN", "").strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--apply", action="store_true",
                        help="carry the plan out; without this it is only printed")
    parser.add_argument("--pictures", action="store_true",
                        help="also set area pictures from the room photos. They are served "
                             "from /local, which Home Assistant does not put behind a login")
    parser.add_argument("--prune-empty", action="store_true",
                        help="also delete areas that are not in the inventory and hold no "
                             "device and no entity")
    parser.add_argument("--url", default=DEFAULT_URL,
                        help=f"Home Assistant websocket URL (default {DEFAULT_URL})")
    parser.add_argument("--token-file", type=pathlib.Path,
                        help="file holding the access token; default is $HOMEASSISTANT_TOKEN")
    parser.add_argument("--inventory", type=pathlib.Path, default=render.DEFAULT_INVENTORY)
    parser.add_argument("--private", type=pathlib.Path, default=render.DEFAULT_PRIVATE)
    parser.add_argument("--photo-dir", type=pathlib.Path, default=render.DEFAULT_PHOTOS)
    parser.add_argument("--config-dir", type=pathlib.Path, default=DEFAULT_CONFIG_DIR,
                        help="Home Assistant's config directory on this host, for --pictures")
    parser.add_argument("--registry-file", type=pathlib.Path,
                        help='plan against a JSON file {"floors": [...], "areas": [...], '
                             '"entities": [...], "devices": [...]} instead of a running '
                             "Home Assistant. Dry-run only")
    args = parser.parse_args()
    if args.apply and args.registry_file:
        parser.error("--registry-file is for planning offline; it cannot be combined with --apply")

    if args.inventory.exists() and render.is_locked(args.inventory):
        sys.exit(f"{args.inventory}: git-crypt ciphertext -- unlock the repository first")
    inv = render.load_inventory(args.inventory)
    errors = render.validate(inv)
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    found = {}
    if args.pictures:
        state, priv = render.load_private(args.private)
        found = find_pictures(inv, priv if state == "ok" else {}, args.photo_dir)
        if not found:
            print("--pictures: no readable room photos (none added, or the checkout is locked)")
    pictures = {rid: url for rid, (_, url) in found.items()}

    ha = None
    if args.registry_file:
        registry = json.loads(args.registry_file.read_text(encoding="utf-8"))
        floors_now, areas_now = registry.get("floors") or [], registry.get("areas") or []
        entities_now = registry.get("entities") or []
        devices_now = registry.get("devices") or []
        print(f"==> Planning against {args.registry_file}")
    else:
        token = read_token(args.token_file)
        if not token:
            sys.exit("no token: set HOMEASSISTANT_TOKEN or pass --token-file")
        try:
            ha = HomeAssistant(args.url, token)
            floors_now = ha.call("config/floor_registry/list")
            areas_now = ha.call("config/area_registry/list")
            entities_now = ha.call("config/entity_registry/list")
            devices_now = ha.call("config/device_registry/list")
        except (OSError, WebSocketError) as exc:
            sys.exit(f"{args.url}: {exc}")
        print(f"==> Home Assistant {ha.version} at {args.url}: "
              f"{len(floors_now)} floor(s), {len(areas_now)} area(s)")

    actions, untouched, notes = build_plan(inv, floors_now, areas_now, pictures,
                                           entities_now, devices_now, args.prune_empty)

    placeholders = [f["name"] for f in inv["floors"].values() if f.get("placeholder")]
    if placeholders:
        print(f"    floor {', '.join(placeholders)} is a placeholder in the inventory: "
              "no floors are pushed and no area is moved")
    if untouched:
        print(f"    not in the inventory, left alone: {', '.join(sorted(untouched))}")
    for note in notes:
        print(f"    {note}")

    if found:
        print("==> Pictures")
        install_pictures(found, args.config_dir, args.apply)

    if not actions:
        print("==> Already matches the inventory.")
    else:
        print(f"==> {'Applying' if args.apply else 'Plan'} ({len(actions)} change(s)):")
        if args.apply:
            try:
                run_plan(ha, actions)
                leftover, _, _ = build_plan(
                    inv, ha.call("config/floor_registry/list"),
                    ha.call("config/area_registry/list"), pictures,
                    ha.call("config/entity_registry/list"),
                    ha.call("config/device_registry/list"), args.prune_empty)
            except WebSocketError as exc:
                sys.exit(f"error: {exc}")
            if leftover:
                for action in leftover:
                    print(f"    still pending: {action['what']}", file=sys.stderr)
                return 1
            print("==> Applied; a second run would change nothing.")
        else:
            for action in actions:
                print(f"    {action['what']}")
            print("==> Dry run. Re-run with --apply to make these changes.")

    if ha is not None:
        ha.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
