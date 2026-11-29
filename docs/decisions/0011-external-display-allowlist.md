---
# SPDX-FileCopyrightText: Copyright 2026 Todd Schulman
#
# SPDX-License-Identifier: GPL-3.0-or-later

number: 11
title: Restrict blackout to an allowlist of external displays
status: proposed
date: 2026-11-29
decision-makers:
  - toobuntu
---

# Restrict blackout to an allowlist of external displays

## Context and Problem Statement

Every hardware-backed external display counts as "external" for the
blackout decision. That is right for a desk monitor but wrong for a
projector or conference-room TV: plugging in to present blacks out the
built-in, which removes presenter view and mirroring. The user then has to
remember `blackoutd auto off` under time pressure before connecting, and
`auto on` afterwards.

Users need a way to say "black out only for these displays" that requires
no action at the moment of connecting.

## Decision Drivers

- No action required when connecting an unknown display.
- Default behavior unchanged for existing users.
- The safety invariant (built-in restored when no external is present)
  must hold, and must never get weaker.
- Identify a display by data the daemon already reads, with no new
  private API.
- A mistyped or hand-edited preference must not widen the set of
  displays that trigger a blackout.

## Considered Options

- Allowlist of display keys in NSUserDefaults (chosen)
- Denylist of display keys
- Filter by connection type (e.g. HDMI vs USB-C)
- Status quo: document `auto off` before presenting

## Decision Outcome

Chosen option: an optional `allowedExternals` array in the `blackoutd`
suite. Keys are `vendor:model` (every unit of a model) or
`vendor:model:serial` (one unit), built from `CGDisplayVendorNumber`,
`CGDisplayModelNumber` and `CGDisplaySerialNumber` and canonicalized
(lowercase 4-digit hex, decimal serial without leading zeros).

- Unset: every hardware external counts, as before.
- Set: only listed displays count as external, in
  `hasActiveExternalDisplay` and therefore in every decision: auto
  blackout, `blackoutd on`, wake settle and the safety invariant.
- Any value that is not an array of valid keys fails closed: invalid
  entries are dropped, so the worst case is that nothing triggers.

`blackoutd displays` prints each connected external with its key;
`blackoutd allow add|remove|any` edits the list and sends SIGHUP. On
SIGHUP the daemon compares the reloaded list with the previous one and,
if it changed, re-evaluates: restore if blacked out with no listed
display, black out if auto-blackout is on and a listed display is
present. User intent from `on`/`off` is otherwise left alone (see P14).

### Consequences

- Good, because presenting on an unknown display needs no action.
- Good, because the invariant only gets stricter: with a list set, an
  unlisted display can neither cause nor sustain a blackout, and
  unplugging the last listed display restores the built-in even if an
  unlisted one stays connected.
- Good, because the default is unchanged; no migration.
- Bad, because displays that report serial 0 cannot be told apart by
  unit, only by model.
- Bad, because `allow` is another SIGHUP-dispatched command to migrate
  when P4 (Mach IPC) lands.
- Neutral: at startup with the built-in already offline and a list set
  but no listed display present, the daemon does not adopt a blacked-out
  state. That avoids later "restore" attempts on a lid-closed panel.

### Confirmation

- `spec/integration/cli_spec.rb` covers parsing, canonicalization,
  fail-closed reads and the isolated-suite write path.
- `spec/manual/TESTING.md` "Display Allowlist" covers live behavior.

## Pros and Cons of the Options

### Allowlist of display keys (chosen)

- Good, because unknown displays are safe by default once configured.
- Bad, because each new desk monitor must be added once.

### Denylist of display keys

- Good, because nothing changes for a single desk monitor.
- Bad, because the risky display is by definition one not seen before,
  so it cannot be listed in advance.

### Filter by connection type

- Bad, because desk monitors and projectors use the same connectors, and
  adapters hide the type.

### Status quo: document `auto off`

- Bad, because it depends on the user remembering at the worst moment.

## More Information

- P14 in `docs/technical-debt.md` (user-disabled vs system-disabled
  blackout) is unchanged by this decision.
- P4 in `docs/technical-debt.md` lists `allow` for migration to Mach IPC.
