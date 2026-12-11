# Room photos

Photographs of the rooms named in [`../inventory.yaml`](../inventory.yaml).
Everything in this directory except this file is encrypted with
git-crypt; see [`../README.md`](../README.md#what-is-encrypted-and-why) for the
rules and the check to run before adding anything.

## Naming

A photo is named for the room id it shows, not for what is in it:

```text
living-room.jpg        the picture Home Assistant shows for the area
living-room-2.jpg      a second angle
```

The file names are the one thing git-crypt does not hide. They are
visible in the public repository, along with each file's size and every
date it changed. A name like `living-room.jpg` gives nothing away. A
name describing the contents of the room would, and so would a room id
that is somebody's first name: the inventory is encrypted, but a photo
named for such a room publishes the name anyway. Give those a neutral
file name and map it under `photos:` in `../private.yaml`.

To use a different file as a room's picture, or to list several, name
them under `photos:` in `../private.yaml`.

## Size

Resize before adding. Git keeps every version of a binary file whole,
and an encrypted one cannot be delta-compressed at all, so a photo that
is replaced three times is stored four times, forever.

```bash
convert original.heic -auto-orient -resize '1600x1600>' -strip \
    -quality 82 living-room.jpg
```

`-strip` matters as much as the size: it removes the EXIF block, which
on a phone photo carries the GPS position of the house. The encryption
would hide that today. It would not hide it from whoever the picture is
shared with later.

Aim for a few hundred kilobytes a photo.

## What encryption does not buy

- The history is permanent. If the git-crypt key ever leaks, every
  photo ever committed is readable, including ones since deleted.
  Removing a file from the tree does not remove it from the repository.
- Anyone without the key, CI included, sees opaque blobs. Nothing in CI
  can look at a photo, and nothing should need to.
- Home Assistant serves an area picture from `/local/`, which it does
  not put behind a login. A photo pushed there with
  `apply-inventory.py --pictures` is readable by anything that can
  reach port 8123, which here means the tailnet. Home Assistant also
  only serves `/local/` if its `www` directory existed when it started,
  so the first picture needs the container restarted once.

If any of that is the wrong trade for a particular picture, leave it
out of git: put it somewhere the backups cover and point
`apply-inventory.py --photo-dir` at it.
