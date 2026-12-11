# house

The rooms and devices of this house, named once.

Until December 2026 a room existed in three places that had never been
compared: as a `location` string on eight Emporia plugs in
`labels.json`, as an area in Home Assistant's `.storage`, and as a room
in the Apple Home app. Nothing held them to the same spelling, and one
of them depends on it — the Home app only hides a room name on an
accessory's tile when it matches the room exactly.

| File | What it is |
| --- | --- |
| [`inventory.yaml`](./inventory.yaml) | Floors, rooms, devices and the Homebridge bridges. Encrypted |
| [`private.yaml`](./private.yaml) | People, their phones, serial numbers, the house's position. Encrypted |
| [`photos/`](./photos/) | Photographs of the rooms. Encrypted |
| [`render.py`](./render.py) | Validates the inventory and writes the four files generated from it |
| [`generated/house.md`](./generated/house.md) | The summary `render.py` writes, for people and for agents. Encrypted |
| [`generated/homekit-rooms.json`](./generated/homekit-rooms.json) | Which HomeKit room each plug belongs in, for a Mac to carry out. Encrypted |
| [`tests/inventory.fixture.yaml`](./tests/inventory.fixture.yaml) | A made-up house in the same shape, for the tests and for anyone without the key |

```bash
./render.py --dry-run   # validate, and show what would be rewritten
./render.py             # write the generated files
./render.py --check     # fail if any of them is out of date
```

All three need the repository unlocked. On a clone without the key the
inventory is ciphertext; `--check` says so and passes, and the other two
refuse. See [what is encrypted](#what-is-encrypted-and-why).

## What it feeds

| Consumer | How | Automatic |
| --- | --- | --- |
| Prometheus and Grafana | `render.py` writes [`labels.json`](../prometheus/emvue-exporter/labels.json) | Generated here, installed by `../prometheus/emvue-exporter/deploy.sh` |
| Homebridge | [`emporia-names.sh`](../homebridge/emporia-names.sh) reads that `labels.json` | Plug names only |
| Home Assistant, entities | `render.py` writes [`packages/house.yaml`](../home-assistant/packages/house.yaml): a power sensor and an on/off sensor per plug | Generated here, installed by `../home-assistant/deploy.sh` |
| Home Assistant, rooms | [`apply-inventory.py`](../home-assistant/apply-inventory.py) creates floors and areas, sets icons, and puts those sensors in their rooms | By `../home-assistant/deploy.sh` when it is given a token |
| HomeKit rooms | `render.py` writes [`generated/homekit-rooms.json`](./generated/homekit-rooms.json) | No. Run by hand on a Mac; see below |
| Hermes | `generated/house.md` | Installed into the agent's reference skill by `../hermes/deploy.sh` |

`labels.json` is a generated file that stays committed, in the clear.
It has to: the exporter's deploy script installs it from the checkout,
two CI jobs read it, and one of them requires every top-level key to be
a plug, so there is nowhere inside it to say "do not edit". `render.py
--check` is what says so instead. `packages/house.yaml` is in the clear
for the same reason: Home Assistant's deploy validates it.

Both therefore publish what they always published: the plugs' names,
and for `labels.json` the room each plug is in. That was already public
before this folder existed, in `labels.json` itself and in the Grafana
dashboards that colour by plug name. Encrypting the inventory does not
take it back.

## What it cannot reach

Worth being exact about, because "single source of truth" promises more
than two of these allow.

- **HomeKit rooms, from this box.** HomeKit keeps rooms on the
  controller side. An accessory cannot say which room it is in, a bridge
  cannot say it for it, and no Homebridge plugin can change that: a plug
  that appears on a bridge lands in the bridge's room and stays there
  until something with access to the home moves it. Nothing on Linux has
  that access.

  A Mac in the home does. [HomeClaw][ref-homeclaw] is a free menu-bar
  app that holds HomeKit access and takes a list of assignments:

  ```bash
  homeclaw-cli assign-rooms generated/homekit-rooms.json --dry-run
  homeclaw-cli assign-rooms generated/homekit-rooms.json
  ```

  The file names each plug as `emporia-names.sh` names it, which was
  checked against Homebridge's accessory cache on 2026-12-10, and the
  room from the inventory. **The command itself has not been run from
  here**: it needs macOS 26 and the app, and it gives that app full
  access to the home. A tile renamed in the Home app no longer matches
  by name and is skipped, not guessed at.
- **Home Assistant devices.** The plugs reach Home Assistant as
  entities read from the exporter, not as devices: Home Assistant cannot
  pair the Homebridge bridges
  ([why](../home-assistant/README.md#getting-devices-in)), and YAML
  cannot create a device. They are read-only. Nothing else in the
  inventory has a Home Assistant entity yet.
- **The Homebridge config.** Ports, pairings and the MAC-shaped bridge
  identities stay in Homebridge's own `config.json`, with a redacted
  snapshot in [`config.redacted.json`](../homebridge/config.redacted.json). The
  inventory lists which bridges exist and what each carries, and
  `render.py` fails if the two disagree about the list. It does not
  write that file.
- **The presence plugin's phones.** They belong in `private.yaml`, and
  the skeleton has a place for them, but nothing pushes them into
  Homebridge. That plugin derives its accessories from the device list,
  so a wrong list removes sensors that are paired into Apple Home; it
  wants real data and a dry run against the live config before it is
  automated.

## Adding things

**A room.** Add it under `rooms:` with an id and a `name`. The name is
the one string that must match everywhere, so spell it as it is, or
will be, in the Home app. An `icon` is optional and is the area's icon
in Home Assistant, spelled `mdi:bed`. Then:

```bash
./render.py
../home-assistant/apply-inventory.py          # dry run: shows the area it would create
../home-assistant/apply-inventory.py --apply
```

and create the room in the Home app by hand.

**A device.** Add it under `devices:` with a `kind`, and a `room` if it
has one. A plug also needs a `name`, a `status` of `active` or
`unused`, and `powers:` naming what is plugged into it. Its id is the
plug's device name in the Emporia account; `labels.json` keys the same
plug with underscores, and that spelling is derived. Then:

```bash
./render.py
../prometheus/emvue-exporter/deploy.sh        # the exporter reads labels once, at startup
../homebridge/emporia-names.sh --dry-run
```

A plug renamed here keeps its Grafana colour only if the dashboards are
updated too; the Grafana CI job fails until they are.

**A floor.** The house has one, `main-floor`, and every room is on it.
A second would be a new entry under `floors:` with its own `level`, and
a changed `floor` on each room that moves.

**A photo.** See [`photos/README.md`](./photos/README.md), after reading
the next section.

## What is encrypted, and why

This repository is public. Encrypted with git-crypt, by the rules at
the bottom of [`.gitattributes`](../.gitattributes):

- `inventory.yaml`. Room names carry family first names, and a list of
  rooms with what is plugged in where describes the inside of the house.
- `generated/`, which is that inventory again in other shapes.
- `private.yaml`, and everything under `photos/` except its README.

In the clear: the code, this README, the fixture, and the two generated
files above that other jobs must read.

The cost is that CI cannot check the real inventory. It checks that
every encrypted file really is encrypted, that `render.py --check`
recognises ciphertext and skips, and then runs the same code on the
made-up house in `tests/`. Whether `labels.json` and
`packages/house.yaml` still match the real inventory is only checked
where the key is: by hand, and by `../home-assistant/deploy.sh` before
it installs anything.

git-crypt encrypts when a file is staged. A file staged before its rule
exists, or from a path the rule does not match, is committed in the
clear and stays in the history. So before the first `git add` of
anything real, every time:

```console
$ git check-attr filter -- house/inventory.yaml house/private.yaml house/photos/living-room.jpg
house/inventory.yaml: filter: git-crypt
house/private.yaml: filter: git-crypt
house/photos/living-room.jpg: filter: git-crypt
$ git-crypt status house/
    encrypted: house/generated/house.md
    encrypted: house/inventory.yaml
    encrypted: house/photos/living-room.jpg
    encrypted: house/private.yaml
not encrypted: house/photos/README.md
…
```

CI checks the same thing from the other side: on a runner there is no
key, so an encrypted file is an opaque blob, and the house workflow
fails if the inventory, a generated file, `private.yaml` or a photo is
anything else.

`private.yaml` ships as a skeleton. Every value in it is a placeholder,
and `placeholder: true` at the top makes the tools skip it; delete that
line when the values are real.

What the encryption leaves visible is each file's name, its size and
every date it changed. A photo is named for its room id by default, and
a room id can be somebody's name. For those rooms, give the photo a
neutral file name and map it under `photos:` in `private.yaml`. And the
history is permanent: a leaked key exposes everything ever committed,
including what has since been deleted. Anything that trade is wrong for
should stay out of git altogether.

## Known gaps

- Three Govee leak sensors, two Eufy cameras and the Wemo outlet have no
  room recorded, and the sensors and cameras have no ids at all. They
  are counted under `homebridge.bridges` and marked `TODO`.
- `living-room-desk`, a name Homebridge's log once used for one of the
  eight plugs, is not tied to a plug anywhere in the repository. The
  inventory guesses and says that it is guessing.

[ref-homeclaw]: https://github.com/omarshahine/HomeClaw
