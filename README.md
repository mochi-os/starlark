# Mochi shared Starlark libraries

Reusable Starlark modules vendored into Mochi apps. Each app symlinks the module
it needs into `apps/<app>/lib/` (gitignored) and lists it first in `app.json`
`execute`; release zips materialise the symlink into a real file, so published
apps stay self-contained and pin the version they shipped with.

## Modules

- `attachments.star` — app-owned file attachments (storage, serving, P2P
  byte-pull, image variants, migration off core's built-in attachment store).
  See `claude/plans/starlark-libraries.md` in the umbrella.
- `assets.star` - relays an entity's asset (a person's avatar or style) from
  the service that owns it, held in cache space for the response's max-age.
- `recommendations.star` - the recommendations service's list for a type and
  language, held in cache space for an hour.
- `content.star` - reads values a peer or client supplied without aborting
  the handler: each field as the type the caller is about to use, or the
  fallback.
- `games.star` - the turn-based games' shared protocol (chess, go, words):
  version-tuple ordering over complete snapshots, reconciliation, the inbound
  event gate, and the chat and message-list actions. Each app passes its own
  spec (columns, terminal statuses, players, snapshot validator).
- `duels.star` - resignation and draw offers for the two-player games (chess,
  go), loaded after `games.star`.

## Checks

`make check` runs what a standalone checkout can verify: syntax (Starlark is
syntactically a Python subset and this file stays inside the overlap), no name
defined twice, and no module-level constant used above its definition. It then
runs the unit tests in `tools/test_*.py`, which execute a module as Python
against a scripted `mochi` to reach interleavings and core answers no request
can be timed or made to produce (two adopters racing, a copy the quota
refuses). The
behavioural suite needs a running server and lives with the platform: the
`test` app drives every function, and `claude/scripts/p2p-test.py` drives the
P2P paths end to end. Run both there before shipping a library change.
