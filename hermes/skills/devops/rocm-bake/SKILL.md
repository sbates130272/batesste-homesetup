---
name: rocm-bake
description: "Use when bumping rocm-bake pins, kicking off fleet builds, or reviewing recent build activity."
category: devops
version: 2
author: Stephen Bates
license: MIT
metadata:
  hermes:
    tags: [rocm, docker, buildx, homelab, versioning]
    related_skills: [homelab-topology, project-workflow]
---

# rocm-bake operations

## When to Use

- Asked which rocm-bake version tags can be bumped, or to bump them.
- Asked to kick off / run a rocm-bake build on the snoc fleet (snoc-pool or a single node).
- Asked how rocm-bake has been going: what the fleet built recently, whether the
  nightly or VM lanes ran, or whether any refs need bumping.

`~/Projects/rocm-bake` on snoc-strix builds ROCm PyTorch wheels/images across
the snoc fleet via `docker buildx bake`. Three recurring tasks: bumping stale
version pins, kicking off builds, and reviewing recent activity. Run everything
over SSH on snoc-strix — it is the fleet node holding the Zot registry, the
`sccache` store, and the GPG agent.

## Version bumps

Use the project's own tool; never hand-roll GitHub API checks.

- Report: `python3 .builders/versioncheck.py --markdown` — per-component
  upstream-latest vs published-in-Zot vs pinned, with a status column.
- Bump: `python3 .builders/versioncheck.py --bump` — moves every pin that is
  behind upstream into `rocm-bake.hcl`, regenerates the README/docs tables,
  prints a Was/Now table.
- Scrub: `--scrub` / `--scrub-check` regenerate/verify the marker blocks in
  README.md and docs/reference/bake-variables.md (no network).

Why not hand-check GitHub: `versioncheck.py` encodes semantics a raw "latest
release" comparison misses. `BUMP_HOLD` pins are reported but deliberately NOT
moved — `ROCM_VERSION` (new ABI, drops arches), `UCX_REF` (moved by hand
together with NIXL), `SCCACHE_VERSION` (tarball `sha256` pinned in five
Dockerfiles), `BUILDKIT_VERSION` (pinned by digest in shell scripts). `PINNED`
pins are intentionally behind — `TRITON_REF`, `PYTHON_VERSION`, `UCX_REF`,
`LLM_EMU_REF`. Example: `RUST_VERSION` tracks what vLLM pins, not the latest
rust release, so a raw check wrongly proposes bumping it.

After `--bump`, confirm with `git diff rocm-bake.hcl` before building.

## Kicking off a build

- The pool is a sentinel, not a builder: `make push-all BUILDER=snoc-pool`
  routes through `.builders/balance.sh`, which runs one bake per target pinned
  to a node by load and exchanges results via Zot. `build-all` rejects the
  pool — only the `push-*` targets accept it.
- Kick off detached so it survives the SSH session:
  `ssh snoc-strix 'cd ~/Projects/rocm-bake && nohup make push-all BUILDER=snoc-pool </dev/null >/tmp/rocm-pool-build.log 2>&1 & sleep 4; echo pid=$!'`
- Watch progress via `/tmp/rocm-pool-build.log`, `make build-status`,
  `make build-logs`.

## GPG credential preflight (before any registry-touching build over SSH)

The `ci` credential for the Zot registry is in `pass`, GPG-encrypted,
passphrase entered at a TTY — there is no smartcard. A non-interactive SSH
session has no TTY, so `pinentry` cannot prompt and every push dies with
`gpg: public key decryption failed`.

Preflight: `ssh snoc-strix 'echo test | gpg --batch --yes --sign -o /dev/null'`.
If it fails with "Inappropriate ioctl for device", the key is not cached in the
agent — stop and ask the user to cache the passphrase from an interactive
terminal (any signing op; caches for 12h via `default-cache-ttl 43200`). Never
attempt to supply the passphrase yourself.

This gates more than `push-*`: the `buildx` **cache export**
(`exporting cache to registry`, writing the `*-cache` repositories in Zot) uses the
same `ci` credential, so a no-push `build-*` run can compile every layer and
then die at its final `exporting cache to registry` step with
`error writing layer blob: error getting credentials ... gpg: ... decryption
failed`. Run the preflight before any registry-touching build. Two error
spellings, one cause: "Inappropriate ioctl for device" (a direct `gpg` call)
and "No such file or directory" (via the credential-helper path) both mean the
passphrase is not cached and there is no TTY to prompt. Only the user can cache
it.

## Reviewing recent activity

Read-only, and it splits across two agents — neither half needs the other's
output, so dispatch both at once (`delegate_task`) and verify the findings
yourself before acting on them; a subagent reporting "done" is not a pass.

- Fleet half (homelab agent): what landed (`git log --since`,
  `git tag --sort=-creatordate`), `make build-status`, the Zot registry
  (`curl -s http://localhost:8080/v2/_catalog`, the tag list for
  `rocm-pytorch/pytorch`, `df -h /var/lib/zot`), the nightly/perf/VM lane run
  data (newest run date per lane — find the directory from a `data:` commit
  with `git show --stat`), and builder-node reachability
  (`ssh -o BatchMode=yes -o ConnectTimeout=5 <node> hostname`).
- Repo half (coder agent): the worktree and ref checks below.

Hard rule for both halves: read-only. Never run `make push-*` or `make
build-*`, never write to git, never push, from a review.

## Worktree and ref checks

The repo carries in-progress work in git worktrees under `.claude/worktrees/`,
and bumps sometimes land on remote branches that were never merged. Checking
for ref updates is a worktree-first exercise:

1. `git worktree list` — inventory what is checked out where.
2. For each worktree branch:
   - `git log --oneline main..<branch>` — commits the branch carries that
     main does not.
   - `git cherry -v main <branch>` — `=` means the commit is already in main
     as patch-equivalent (the branch was superseded, often by a merge that
     kept the message but changed the SHA); `+` means unique work.
   - `git -C <worktree> status -s` and `git diff --stat` — uncommitted
     changes. Inspect each diff before judging: a dirty worktree can hold
     real in-progress work (a `versioncheck.py` fix, a `Makefile` tweak) that
     no branch or PR carries.
3. Remote branches not in main: `git ls-remote origin`, then
   `git log --oneline main..<sha>` and `git diff main...<sha> -- rocm-bake.hcl`
   for each. A `chore/version-bump` branch that looks like a merged PR may
   still lag main — compare the pins, do not assume.
4. Pin freshness: `python3 .builders/versioncheck.py --markdown` (report mode;
   never `--bump` or `--scrub` from a review). The status column's semantics
   are under "Version bumps" above: `BUMP_HOLD` and `PINNED` pins are
   deliberate — only plain behind/bump items are actionable.

## Pitfalls

- A same-message commit is not necessarily the same patch, in either
  direction. The `bump-pytorch-cupy` worktree (December 2026) carried a
  tip whose message matched a commit already in main, but `git cherry -v`
  marked it `+` — the diffs differ. Diff the patches (`git diff main
  <branch> -- <file>`) before deciding a branch is superseded or unique;
  the message alone settles nothing.
- A dirty worktree is not necessarily abandoned: inspect the uncommitted diffs
  before declaring the branch safe to remove. In-progress tooling fixes can
  live only in the worktree, carried by no branch or PR.
- A remote bump branch can outlive its merged PR and silently lag main: diff
  the pins against main rather than assuming the merge took everything.
- Never hand-check GitHub for pin updates: `versioncheck.py` encodes the
  `BUMP_HOLD`/`PINNED` semantics a raw "latest release" comparison misses
  (see "Version bumps").