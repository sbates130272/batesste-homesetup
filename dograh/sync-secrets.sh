#!/usr/bin/env bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Keep the Dograh stack's seven secrets in the dotfiles, and the two files
# on this box that hold them in step with that copy.
#
# ~/.secrets.env (a symlink into the dotfiles, git-crypt encrypted there)
# is where they are kept, so that a rebuilt box gets the values the old
# one had and a restored database volume or a Dograh backup still opens.
# The two files on the box stay, as projections, because Compose and the
# voice bridge read them:
#
#   in the dotfiles             on the box           in     kind
#   DOGRAH_OSS_JWT_SECRET       OSS_JWT_SECRET       .env   read at start
#   DOGRAH_POSTGRES_PASSWORD    POSTGRES_PASSWORD    .env   bound to data
#   DOGRAH_REDIS_PASSWORD       REDIS_PASSWORD       .env   read at start
#   DOGRAH_MINIO_ROOT_PASSWORD  MINIO_ROOT_PASSWORD  .env   read at start
#   DOGRAH_TURN_SECRET          TURN_SECRET          .env   read at start
#   DOGRAH_VOICE_BRIDGE_TOKEN   BRIDGE_TOKEN         voice  bound to data
#   DOGRAH_API_KEY              DOGRAH_API_KEY       voice  bound to data
#
# (.env is dograh/.env; voice is
# ~/.config/batesste-dograh/hermes-voice.secrets.)
#
# The kind, as read out of the compose files and the code in the running
# images on 2026-12-23:
#
#   POSTGRES_PASSWORD    The image's entrypoint gives it to initdb only
#       while the data directory is empty. From then on the volume keeps
#       its own copy and the variable is only what the api says
#       (DATABASE_URL), so another value here locks the api out of its
#       own database. To change it, change it inside Postgres first.
#   BRIDGE_TOKEN         The bridge reads it once, at start. Dograh's
#       database holds a copy, unencrypted, in the credential
#       hermes-voice-provision.py stores, and sends that copy with every
#       tool call. A change has to reach both.
#   DOGRAH_API_KEY       Dograh made it and keeps only its sha256
#       (api_keys.key_hash). Another value is not a key at all, and a key
#       means nothing to a database made or restored without it.
#   OSS_JWT_SECRET       The api signs logins with it and uses it for
#       nothing else: passwords are bcrypt hashes and nothing in the
#       database is sealed with it. A change ends every login (they last
#       30 days) and loses no data.
#   REDIS_PASSWORD       redis takes it on its command line and the api
#       in REDIS_URL. redis runs without a config file, so its volume
#       holds no copy.
#   MINIO_ROOT_PASSWORD  MinIO and the api (MINIO_SECRET_KEY) both take it
#       from .env at start. What MinIO keeps in its volume (its config
#       and IAM files) is plain text, not sealed with it.
#   TURN_SECRET          The relay and the api both take it from .env at
#       start, and work each call's credential out of it.
#
# Hermes' sync (../hermes/sync-secrets.sh) lets the dotfiles win, because
# a stale API key is only ever wrong. Here the box can be right and the
# dotfiles wrong, and for the three bound to data the box usually is. So
# the one rule: a value that is on the box is never replaced by a
# different one from the dotfiles, in any mode but the one that names the
# secret. Where the two differ this stops, before writing anything, and
# says which side to believe.
#
#   sync-secrets.sh [--dry-run]
#       What deploy.sh runs first, on every deploy. For each secret: the
#       same on both sides, say so; in the dotfiles and not on the box (a
#       rebuilt box, or a new secret), write it to its file; on the box
#       and not in the dotfiles, note that the box's copy is the only
#       one; different, stop.
#   sync-secrets.sh --to-dotfiles [--dry-run]
#       The migration, run by hand: append to the dotfiles' file each
#       secret that is on the box and not there. It changes no line that
#       is there, refuses if one of these names is there with another
#       value, and ends with the git commands for the dotfiles repo. It
#       runs no git itself.
#   sync-secrets.sh --check
#       Compare and write nothing. Exit 0 when every secret that either
#       side has is the same on both, 1 otherwise. deploy.sh ends with it.
#   sync-secrets.sh --take-from-dotfiles NAME [--dry-run]
#       A rotation the owner has decided on: the box takes the dotfiles'
#       value of that one secret, and this says what else has to follow.
#
# A first install has nothing to take from the dotfiles: deploy.sh
# generates the five in .env, hermes-voice-bridge.py --init-secrets makes
# BRIDGE_TOKEN, the Dograh UI makes the API key, which is pasted into the
# voice file by hand, and --to-dotfiles then copies them all.
#
# Each file is read the way its own reader reads it. Compose and a shell
# drop one pair of quotes around a value; the bridge does not, so a
# quoted BRIDGE_TOKEN is another token. A line with an empty value counts
# as no line. A name that is there twice with two values is refused: this
# will not guess which one is read.
#
# No value is ever printed, put on a command line or exported: only its
# length and the first eight characters of its sha256, which is enough to
# compare both ends. A value is written bare, so one that holds a space,
# a quote, "$", "#" or a backslash is refused and left for a person to
# place. Nothing is backed up, because a backup is one more copy of a
# secret and each of the seven can be made again. The box's files are
# written by temp file and rename and keep their mode. The dotfiles' file
# is only ever appended to, in place, so its symlink and every line of it
# stay exactly as they were.
#
# The bridge's token is DOGRAH_VOICE_BRIDGE_TOKEN in the dotfiles and not
# DOGRAH_BRIDGE_TOKEN, because that name is taken: the hermes-talk
# plugin's pair for Phone mode, entered with `hermes plugins config
# hermes-talk` into ~/.hermes/.env, is DOGRAH_API_KEY and
# DOGRAH_BRIDGE_TOKEN, and its bridge token is the Phone bridge's secret,
# another thing altogether. Nothing here reads or writes that file.
#
# The three paths can be given in SECRETS_ENV, STACK_ENV and
# VOICE_SECRETS; the tests do.

# An xtrace inherited from the caller would print every value handled here.
set +x
set -euo pipefail
LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="${HERE}/$(basename "${BASH_SOURCE[0]}")"
SECRETS="${SECRETS_ENV:-$HOME/.secrets.env}"
STACK="${STACK_ENV:-$HERE/.env}"
VOICE="${VOICE_SECRETS:-$HOME/.config/batesste-dograh/hermes-voice.secrets}"

STACK_NAMES=(OSS_JWT_SECRET POSTGRES_PASSWORD REDIS_PASSWORD MINIO_ROOT_PASSWORD TURN_SECRET)
VOICE_NAMES=(BRIDGE_TOKEN DOGRAH_API_KEY)
NAMES=("${STACK_NAMES[@]}" "${VOICE_NAMES[@]}")
declare -A IN_DOTFILES=()
for name in "${NAMES[@]}"; do IN_DOTFILES[$name]="DOGRAH_${name#DOGRAH_}"; done
IN_DOTFILES[BRIDGE_TOKEN]=DOGRAH_VOICE_BRIDGE_TOKEN

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run]
       $(basename "$0") --to-dotfiles [--dry-run]
       $(basename "$0") --check
       $(basename "$0") --take-from-dotfiles NAME [--dry-run]

Keep the Dograh stack's seven secrets in the dotfiles, and the two files
on this box that hold them in step with that copy. No value is printed:
a length and a sha256 prefix stand in for it.

  (no option)                Compare. Write to the box what only the
                             dotfiles have; stop where a value differs.
                             deploy.sh runs this first.
  --to-dotfiles              The migration: append to the dotfiles what
                             only the box has. Prints the git commands
                             for the dotfiles repo and runs none.
  --check                    Compare and write nothing. Exit 1 unless the
                             two sides agree.
  --take-from-dotfiles NAME  A rotation: the box takes the dotfiles' value
                             of one secret. Says what has to follow.
  --dry-run                  Show what would be written; write nothing.
  -h, --help                 Show this help message.

NAME is one of: ${NAMES[*]}
EOF
    exit "${1:-0}"
}

die() { echo "error: $*" >&2; exit 1; }

MODE=""
DRY_RUN=0
TAKE=""
set_mode() {
    [[ -z "$MODE" ]] || die "one thing at a time: $1 was given as well as another mode"
    MODE="$2"
}
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)      DRY_RUN=1 ;;
        --check)        set_mode "$1" check ;;
        --to-dotfiles)  set_mode "$1" to-dotfiles ;;
        --take-from-dotfiles)
            set_mode "$1" take
            [[ $# -ge 2 ]] || die "--take-from-dotfiles needs the name of one secret"
            TAKE="$2"; shift ;;
        -h|--help)      usage ;;
        *) echo "error: unknown option '$1'" >&2; usage 2 >&2 ;;
    esac
    shift
done
MODE="${MODE:-sync}"

TMP=""
trap '[[ -z "$TMP" ]] || rm -f -- "$TMP"' EXIT

fingerprint() { printf '%s' "$1" | sha256sum | cut -c1-8; }
describe() { echo "${#1} chars, sha256:$(fingerprint "$1")"; }
say() { printf '%-16s %s\n' "$1" "$2"; }

one_of() {
    local wanted="$1" each
    shift
    for each in "$@"; do
        if [[ "$each" == "$wanted" ]]; then return 0; fi
    done
    return 1
}

trim() {
    TRIMMED="${1#"${1%%[![:space:]]*}"}"
    TRIMMED="${TRIMMED%"${TRIMMED##*[![:space:]]}"}"
}

# The name a line gives a value to, in KEY, the way that file's reader
# takes it: "shell" for Compose and the dotfiles, "bridge" for
# hermes-voice-bridge.py's read_secret.
key_of() {
    trim "${1%%=*}"
    KEY="$TRIMMED"
    if [[ "$2" == shell && "$KEY" =~ ^export[[:space:]]+(.*)$ ]]; then KEY="${BASH_REMATCH[1]}"; fi
}

# FILE and READER for a secret, by the name it has on the box.
place_of() {
    if one_of "$1" "${STACK_NAMES[@]}"; then
        FILE="$STACK" READER=shell
    else
        FILE="$VOICE" READER=bridge
    fi
}

declare -A VAL=()

# read_into <box|dot> <file> <shell|bridge> <name on the box>...
# Only the lines of these names are kept: the dotfiles hold credentials
# this script has no business holding.
read_into() {
    local side="$1" file="$2" reader="$3" line value name wanted
    local -A seen=()
    shift 3
    for name in "$@"; do unset "VAL[$side:$name]"; done
    [[ -e "$file" ]] || return 0
    [[ -f "$file" && -r "$file" ]] || die "$file is there but cannot be read"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *=* ]] || continue
        key_of "$line" "$reader"
        trim "${line#*=}"
        value="$TRIMMED"
        if [[ "$reader" == shell && ${#value} -ge 2 ]] \
           && { [[ "$value" == \"*\" ]] || [[ "$value" == \'*\' ]]; }; then
            value="${value:1:${#value}-2}"
        fi
        for name in "$@"; do
            wanted="$name"
            [[ "$side" == box ]] || wanted="${IN_DOTFILES[$name]}"
            [[ "$KEY" == "$wanted" ]] || continue
            if [[ -n "${seen[$name]:-}" && "$value" != "${VAL[$side:$name]}" ]]; then
                die "$wanted is in $file more than once, with different values." \
                    "This will not guess which one is read: remove all but one by hand."
            fi
            seen[$name]=1
            VAL[$side:$name]="$value"
        done
    done < "$file"
}

read_box() {
    read_into box "$STACK" shell "${STACK_NAMES[@]}"
    read_into box "$VOICE" bridge "${VOICE_NAMES[@]}"
}

declare -A STATE=()
DIFFER=()
BOX_ONLY=()
DOT_ONLY=()
compare() {
    local name box dot
    DIFFER=() BOX_ONLY=() DOT_ONLY=()
    for name in "${NAMES[@]}"; do
        box="${VAL[box:$name]:-}" dot="${VAL[dot:$name]:-}"
        if [[ -z "$box" && -z "$dot" ]]; then
            STATE[$name]="absent"
        elif [[ -z "$dot" ]]; then
            STATE[$name]="box-only"; BOX_ONLY+=("$name")
        elif [[ -z "$box" ]]; then
            STATE[$name]="dotfiles-only"; DOT_ONLY+=("$name")
        elif [[ "$box" == "$dot" ]]; then
            STATE[$name]="same"
        else
            STATE[$name]="differ"; DIFFER+=("$name")
        fi
    done
}

# report <word for a secret the dotfiles lack> <word for one the box lacks>
report() {
    local name
    echo "dotfiles: $SECRETS (each name there begins DOGRAH_)"
    for name in "${NAMES[@]}"; do
        place_of "$name"
        case "${STATE[$name]}" in
            same)
                say same "$name: $(describe "${VAL[box:$name]}")" ;;
            box-only)
                say "$1" "$name: $(describe "${VAL[box:$name]}")" ;;
            dotfiles-only)
                say "$2" "$name: $(describe "${VAL[dot:$name]}"), $FILE" ;;
            absent)
                say absent "$name: in neither place" ;;
            differ)
                say DIFFERS "$name: the box has $(describe "${VAL[box:$name]}"), the dotfiles have $(describe "${VAL[dot:$name]}")" ;;
        esac
    done
}

believe() {
    case "$1" in
        POSTGRES_PASSWORD) cat <<EOF
    Bound to stored data: the database volume keeps the password it was
    first started with. Believe the box, unless that volume is being
    replaced by one that was made with the dotfiles' value.
EOF
            ;;
        BRIDGE_TOKEN) cat <<EOF
    Bound to stored data: Dograh's database holds a copy of the box's, in
    the credential hermes-voice-provision.py stores. Believe the box,
    unless this is a rotation.
EOF
            ;;
        DOGRAH_API_KEY) cat <<EOF
    Bound to stored data: Dograh made it and keeps only its hash. Believe
    the box, whose key the provisioning script last worked with, unless a
    new key was made in the Dograh UI and put in the dotfiles.
EOF
            ;;
        OSS_JWT_SECRET) cat <<EOF
    Read at start, and nothing stored is made from it: either would work.
    The box's is the one every signed-in browser holds. Taking the
    dotfiles' signs them all out.
EOF
            ;;
        *) cat <<EOF
    Read at start, and nothing stored is made from it: either would work.
    The box's is the one in use.
EOF
            ;;
    esac
}

explain_differences() {
    local name
    echo
    for name in "${DIFFER[@]}"; do
        echo "$name differs."
        believe "$name"
    done
    cat <<EOF
Nothing was written. For each of them, one of:
  keep the box's value       delete its DOGRAH_ line from $SECRETS
                             by hand, then: $SELF --to-dotfiles
  take the dotfiles' value   $SELF --take-from-dotfiles NAME
                             (it says what else has to follow)
EOF
}

follows() {
    case "$1" in
        OSS_JWT_SECRET) cat <<EOF
What has to follow:
  $HERE/deploy.sh
      starts the api again with the new secret. Every Dograh login ends
      there: sign in again in each browser.
EOF
            ;;
        POSTGRES_PASSWORD) cat <<EOF
What has to follow, in this order and without a pause between the two:
from the first until the second is done the api cannot open its database.
  1. Give Postgres the same password. Start psql in the container,
         docker exec -it dograh-postgres-1 psql -U postgres
     and type \\password postgres there. It asks twice and shows nothing:
     paste the value of ${IN_DOTFILES[$1]} from the dotfiles. A connection
     from inside the container needs no password, so this works whatever
     the old one was.
  2. $HERE/deploy.sh
EOF
            ;;
        REDIS_PASSWORD) cat <<EOF
What has to follow:
  $HERE/deploy.sh
      makes redis and the api again, both with the new value. Nothing is
      stored under the old one.
EOF
            ;;
        MINIO_ROOT_PASSWORD) cat <<EOF
What has to follow:
  $HERE/deploy.sh
      makes MinIO and the api again, both with the new value. What MinIO
      has stored is not sealed with the old one.
EOF
            ;;
        TURN_SECRET) cat <<EOF
What has to follow:
  $HERE/deploy.sh
      makes the relay and the api again, both with the new secret. A
      relay credential handed out before then stops working; they last an
      hour.
EOF
            ;;
        BRIDGE_TOKEN) cat <<EOF
What has to follow, in this order. From the first until the second is
done every tool call of the voice line is refused:
  1. systemctl --user restart batesste-dograh-hermes-voice
     The bridge reads its token once, at start. Not during a call.
  2. $HERE/hermes-voice-provision.py
     puts the new token into the credential Dograh stores.
EOF
            ;;
        DOGRAH_API_KEY) cat <<EOF
What has to follow:
  $HERE/hermes-voice-provision.py
      uses the key. Dograh refuses one it did not make or has archived
      (HTTP 401): then make a new one in the Dograh UI (API keys) and put
      it in both places.
  Then archive the old key in the Dograh UI.
EOF
            ;;
    esac
}

bare() {
    local safe='^[A-Za-z0-9_.+/=:@%,-]+$'
    [[ "$1" =~ $safe ]]
}

# put <file> <shell|bridge> <name>...: give each NAME the dotfiles' value
# in FILE. A line of that name takes it; a name with no line gets one at
# the end. Every other line goes through as it is.
put() {
    local file="$1" reader="$2" target dir mode=600 line name hit
    local -A placed=()
    shift 2
    target="$file"
    if [[ -L "$file" ]]; then target="$(readlink -f -- "$file")"; fi
    dir="$(dirname -- "$target")"
    [[ -d "$dir" ]] || { mkdir -p -- "$dir"; chmod 700 -- "$dir"; }
    # Named after its target, so that the rule keeping dograh/.env out of
    # git also covers a temp file that a kill leaves behind.
    TMP="$(mktemp -- "$target.XXXXXX")"
    if [[ -f "$target" ]]; then
        mode="$(stat -c %a -- "$target")"
        while IFS= read -r line || [[ -n "$line" ]]; do
            hit=""
            if [[ "$line" == *=* ]]; then
                key_of "$line" "$reader"
                for name in "$@"; do
                    if [[ "$KEY" == "$name" ]]; then hit="$name"; fi
                done
            fi
            if [[ -n "$hit" ]]; then
                printf '%s=%s\n' "$hit" "${VAL[dot:$hit]}"
                placed[$hit]=1
            else
                printf '%s\n' "$line"
            fi
        done < "$target" > "$TMP"
    fi
    for name in "$@"; do
        [[ -n "${placed[$name]:-}" ]] || printf '%s=%s\n' "$name" "${VAL[dot:$name]}" >> "$TMP"
    done
    chmod "$mode" "$TMP"
    mv -f -- "$TMP" "$target"
    TMP=""
}

# write_box <name>...: the dotfiles' value of each, into the file it
# belongs in, read back afterwards the way that file's reader will.
write_box() {
    local name stack=() voice=()
    for name in "$@"; do
        bare "${VAL[dot:$name]}" || die "${IN_DOTFILES[$name]} in $SECRETS holds a character" \
            "that Compose, a shell and the bridge do not read alike. Nothing was written:" \
            "place $name by hand."
        place_of "$name"
        if [[ "$READER" == shell ]]; then stack+=("$name"); else voice+=("$name"); fi
    done
    if (( DRY_RUN )); then return 0; fi
    (( ${#stack[@]} == 0 )) || put "$STACK" shell "${stack[@]}"
    (( ${#voice[@]} == 0 )) || put "$VOICE" bridge "${voice[@]}"
    read_box
    for name in "$@"; do
        [[ "${VAL[box:$name]:-}" == "${VAL[dot:$name]}" ]] \
            || die "$name was written but does not read back the same: look at its file by hand"
    done
}

# Locked, git-crypt leaves its ciphertext where the file is, and a line
# appended to that would be committed as it stands.
if [[ ! -f "$SECRETS" || ! -r "$SECRETS" ]]; then
    why="$SECRETS cannot be read"
elif [[ "$(head -c 10 -- "$SECRETS" | tr -d '\0')" == GITCRYPT ]]; then
    why="$SECRETS is git-crypt ciphertext"
else
    why=""
fi
if [[ -n "$why" ]]; then
    if (( DRY_RUN )) && [[ "$MODE" != check ]]; then
        echo "note: $why. Are the dotfiles unlocked? A real run stops here."
        echo "--dry-run: nothing compared, nothing written"
        exit 0
    fi
    die "$why. Unlock the dotfiles (git-crypt unlock) and run this again."
fi

read_into dot "$SECRETS" shell "${NAMES[@]}"
read_box
compare

case "$MODE" in
    check)
        report "box only" "dotfiles only"
        if (( ${#DIFFER[@]} )); then explain_differences; fi
        if (( ${#BOX_ONLY[@]} )); then
            echo "on this box and nowhere else: ${BOX_ONLY[*]}"
            echo "    put them in the dotfiles: $SELF --to-dotfiles"
        fi
        if (( ${#DOT_ONLY[@]} )); then
            echo "in the dotfiles and not on this box: ${DOT_ONLY[*]}"
            echo "    the next deploy writes them, or: $SELF"
        fi
        if (( ${#DIFFER[@]} + ${#BOX_ONLY[@]} + ${#DOT_ONLY[@]} )); then
            echo "secrets: the box and the dotfiles are not in step"
            exit 1
        fi
        echo "secrets: the box and the dotfiles agree"
        ;;

    sync)
        if (( ${#DIFFER[@]} )); then
            report "box only" "not written"
            explain_differences >&2
            exit 1
        fi
        if (( ${#DOT_ONLY[@]} )); then write_box "${DOT_ONLY[@]}"; fi
        if (( DRY_RUN )); then report "box only" "would write"; else report "box only" "written"; fi
        if (( ${#BOX_ONLY[@]} )); then
            echo "note: on this box and nowhere else: ${BOX_ONLY[*]}"
            echo "      The copy on the box is the only one. Put them in the dotfiles:"
            echo "      $SELF --to-dotfiles"
        fi
        if (( DRY_RUN )); then echo "--dry-run: nothing written"; fi
        ;;

    to-dotfiles)
        if (( ${#DIFFER[@]} )); then
            report "not copied" "dotfiles only"
            explain_differences >&2
            exit 1
        fi
        for name in "${BOX_ONLY[@]}"; do
            bare "${VAL[box:$name]}" || die "$name on this box holds a character that Compose," \
                "a shell and the bridge do not read alike. Nothing was written: put" \
                "${IN_DOTFILES[$name]} in $SECRETS by hand, quoted as a shell needs."
        done
        if (( ${#BOX_ONLY[@]} == 0 )); then
            report "not copied" "dotfiles only"
            echo "nothing to copy: the dotfiles hold every one of these that is on this box"
            exit 0
        fi
        if (( DRY_RUN )); then
            report "would copy" "dotfiles only"
            echo "--dry-run: nothing written"
            exit 0
        fi
        block=""
        if [[ -s "$SECRETS" && -n "$(tail -c 1 -- "$SECRETS")" ]]; then block=$'\n'; fi
        block+="# The Dograh stack. dograh/sync-secrets.sh in batesste-homesetup keeps the box in step."$'\n'
        for name in "${BOX_ONLY[@]}"; do
            block+="${IN_DOTFILES[$name]}=${VAL[box:$name]}"$'\n'
        done
        printf '%s' "$block" >> "$SECRETS"
        block=""
        read_into dot "$SECRETS" shell "${NAMES[@]}"
        for name in "${BOX_ONLY[@]}"; do
            [[ "${VAL[dot:$name]:-}" == "${VAL[box:$name]}" ]] \
                || die "${IN_DOTFILES[$name]} was appended to $SECRETS but does not read back" \
                       "the same: look at the end of that file by hand"
        done
        report "copied" "dotfiles only"
        real="$(readlink -f -- "$SECRETS")"
        repo="$(dirname -- "$real")"
        file="$(basename -- "$real")"
        cat <<EOF
Now commit it in the dotfiles. git-crypt encrypts the file on the way
in: the first command has to answer "filter: git-crypt".
  git -C $repo check-attr filter -- $file
  git -C $repo add -- $file
  git -C $repo commit -s -S -m 'secrets: add the Dograh stack'
  git -C $repo push
EOF
        ;;

    take)
        name=""
        for each in "${NAMES[@]}"; do
            if [[ "$TAKE" == "$each" || "$TAKE" == "${IN_DOTFILES[$each]}" ]]; then name="$each"; fi
        done
        [[ -n "$name" ]] || die "'$TAKE' is not one of: ${NAMES[*]}"
        [[ -n "${VAL[dot:$name]:-}" ]] \
            || die "${IN_DOTFILES[$name]} is not in $SECRETS: there is nothing to take"
        place_of "$name"
        case "${STATE[$name]}" in
            same)
                say same "$name: $(describe "${VAL[box:$name]}")"
                echo "nothing to take: the box has the dotfiles' value"
                exit 0 ;;
            differ)
                say "on the box" "$name: $(describe "${VAL[box:$name]}")" ;;
            *)
                say "on the box" "$name: nothing" ;;
        esac
        say "in the dotfiles" "$name: $(describe "${VAL[dot:$name]}")"
        write_box "$name"
        if (( DRY_RUN )); then
            echo "--dry-run: nothing written. A real run puts the dotfiles' value in $FILE."
        else
            echo "written: $name in $FILE now has the dotfiles' value"
        fi
        follows "$name"
        ;;
esac
