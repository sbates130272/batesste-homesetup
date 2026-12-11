#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT

"""Run apply-inventory.py's plan against an in-memory Home Assistant.

The real thing needs an administrator's token and changes a live
registry. This stands in for it with the handful of websocket commands
the script sends, and checks the property that matters: after one
apply, a second finds nothing left to do. Along the way it covers an
entity placed in an area created in the same run, and --prune-empty
deleting an empty stray while leaving one that holds a device.
"""

import contextlib
import importlib.util
import io
import pathlib
import sys

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "apply-inventory.py"
spec = importlib.util.spec_from_file_location("apply_inventory", SCRIPT)
ai = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ai)
render = ai.render
# The made-up house, not the real one: the real inventory is encrypted
# and unreadable wherever this runs without the key.
FIXTURE = SCRIPT.parent.parent / "house" / "tests" / "inventory.fixture.yaml"
inv = render.load_inventory(FIXTURE)
assert not render.validate(inv), render.validate(inv)


class FakeHA:
    """Holds a registry and answers the commands the script sends."""
    def __init__(self):
        blank = {"floor_id": None, "icon": None, "picture": None}
        self.floors = []
        self.areas = [dict(blank, area_id="bedroom", name="Bedroom"), dict(blank, area_id="den", name="Den")]
        self.devices = [{"id": "d1", "area_id": "den"}]
        self.entities = [{"entity_id": f"{e['domain']}.x_{i}", "unique_id": e["unique_id"],
                          "platform": "rest", "area_id": None}
                         for i, e in enumerate(render.ha_entities(inv))]

    def call(self, cmd, **f):
        lists = {"config/floor_registry/list": self.floors, "config/area_registry/list": self.areas,
                 "config/entity_registry/list": self.entities, "config/device_registry/list": self.devices}
        if cmd in lists:
            return lists[cmd]
        if cmd == "config/floor_registry/create":
            floor = {"floor_id": f["name"].lower().replace(" ", "_"), "name": f["name"], "level": f.get("level")}
            self.floors.append(floor); return floor
        if cmd == "config/area_registry/create":
            assert not isinstance(f.get("floor_id"), dict), f
            area = {"area_id": "".join(c if c.isalnum() else "_" for c in f["name"].lower()), "name": f["name"],
                    "floor_id": f.get("floor_id"), "icon": f.get("icon"), "picture": f.get("picture")}
            self.areas.append(area); return area
        if cmd == "config/area_registry/update":
            area = next(a for a in self.areas if a["area_id"] == f.pop("area_id")); area.update(f); return area
        if cmd == "config/entity_registry/update":
            assert isinstance(f["area_id"], str), f
            ent = next(e for e in self.entities if e["entity_id"] == f["entity_id"]); ent["area_id"] = f["area_id"]
            return {"entity_entry": ent}
        if cmd == "config/area_registry/delete":
            self.areas[:] = [a for a in self.areas if a["area_id"] != f["area_id"]]; return None
        raise AssertionError(cmd)


ha = FakeHA()


def plan():
    return ai.build_plan(inv, ha.call("config/floor_registry/list"), ha.call("config/area_registry/list"), {},
                         ha.call("config/entity_registry/list"), ha.call("config/device_registry/list"), True)


actions, untouched, notes = plan()
print("first plan:", len(actions), "actions; left alone:", untouched)
with contextlib.redirect_stdout(io.StringIO()):
    ai.run_plan(ha, actions)
leftover, untouched, notes = plan()
names = {a["area_id"]: a["name"] for a in ha.areas}
print("second plan:", len(leftover), "actions; left alone:", untouched, "| notes:", notes)
print("areas now:", sorted(names.values()))
unplaced = [e["unique_id"] for e in ha.entities if not e["area_id"]]
print("entities placed in:", sorted({names[e["area_id"]] for e in ha.entities if e["area_id"]}),
      "| unplaced:", unplaced)
# The one plug the fixture gives no room keeps its sensors unplaced.
roomless = {e["unique_id"] for e in render.ha_entities(inv) if not e["room"]}
ok = (not leftover and untouched == ["Den"] and "Bedroom" not in names.values()
      and set(unplaced) == roomless and roomless)
print("RESULT:", "ok" if ok else "FAILED")
sys.exit(0 if ok else 1)
