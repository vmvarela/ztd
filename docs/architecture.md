# Architecture

ZTD is one local binary around one SQLite database per profile. The CLI and
stdio MCP server use the same application layer.

## Source map

```
src/main.zig → cli.zig ┬→ cli/<command group>.zig ───┐
                       └→ mcp.zig → mcp/tools.zig ──┴→ store/<capability>.zig
                                                        └→ store/store.zig → sqlite.zig
```

For a behavior change, start in `src/store/`. Each capability owns validation,
SQL and transaction boundaries. For example, `cli/sources.zig` and
`mcp/tools.zig` both call `recordSourceReview` in `store/sources.zig`.

| Behavior | CLI file under `src/cli/` | Files under `src/store/` |
|---|---|---|
| Profiles, scopes, contexts and projects | `setup.zig` | `registry.zig` |
| Capture, process, move and trace | `tasks.zig` | `inbox.zig`, `work.zig`, `trace.zig` |
| Goals and plans | `planning.zig` | `goals.zig`, `planning.zig` |
| Focus, reviews and routines | `planning.zig` | `focus.zig`, `reviews.zig`, `routines.zig` |
| Documents and links | `documents.zig` | `documents.zig` |
| Source reviews and directory scans | `sources.zig` | `sources.zig`, `directory.zig` |
| Integrity, export and restore | `maintenance.zig` | `check.zig`, `backup.zig` |

Within `src/`:

- `cli/flags.zig` parses command flags. `cli/context.zig` opens the store,
  resolves the binding and writes the CLI envelope.
- `mcp.zig` owns stdio, sessions and cancellation. `mcp/tools.zig` maps tool
  arguments and results. Tool schemas and prompts live in `mcp/assets/`.
- Each entity in `domain.zig` owns its `fields`. Their order determines JSON
  output; `json_key` overrides a name and `column` indexes the SQL projection.
  `schema.zig` checks these mappings at compile time and writes entity JSON.
  `json.zig` handles canonical request hashes. `compact.zig` bounds responses.
- `store/history.zig` records events, links and idempotency results.
  `store/records.zig` decodes rows and stored JSON. `store/store.zig` owns
  connections, migrations and ID sequences. `sqlite.zig` wraps the vendored
  SQLite amalgamation compiled with FTS5 and JSON1.
- `docs.zig` builds the document graph and lint report. `install.zig` publishes
  the assets that the root `install_assets.zig` embeds directly from
  `method/templates/` and `integrations/opencode/skills/`.

To trace `process_capture` through its tests, start in `src/store/inbox.zig`
for validation and replay, `test/integration/mcp_tests.zig` for the stdio
exchange and `test/corpus/golden/journey.json` for CLI and database expectations.
Register new unit-test modules in `src/tests.zig` and integration cases in
`test/integration/main.zig`.

The Markdown legacy importer is not part of this tree: `migrate import|verify|
documents` lives in the Go implementation kept at the `v2-go-final` tag and runs
against a quiescent copy when needed.

## Storage

SQLite is canonical. Markdown is not a second writable copy.

- `foreign_keys=on`, WAL, `synchronous=FULL`, bounded `busy_timeout`.
- Every write uses `BEGIN IMMEDIATE` and short transactions.
- One mutation writes current state, an append-only `history_events` row and an
  `idempotency_records` row in the same transaction.
- Migrations are embedded SQL files applied in order under `PRAGMA user_version`.
  An unknown or newer schema is rejected, never guessed.
- No transaction is held open across an LLM call, network request or user
  prompt.

## Identity and revisions

IDs are stable and opaque:

- `C-YYYYMMDD-NNN` captures
- `T-YYYYMMDD-NNN` work items (the legacy ID shape is preserved on import)
- `P-`, `F-`, `CP-`, `R-`, `K-` for plans, focus sessions, checkpoints,
  reviews and knowledge
- Source IDs are operator-chosen slugs matching `[a-z][a-z0-9_-]{1,63}` —
  they name configuration, they are not generated

A work item changes lifecycle without moving to another file. Revision numbers
guard optimistic concurrency: a stale `expected` value fails with
`stale_revision` and writes nothing.

Retries are idempotent by `(command, idempotency_key)`. The same key and payload
returns the stored result; the same key with different payload fails with
`idempotency_conflict` before any write.

## Scopes and the planning view

A `Scope` is a data partition: `personal`, `opensource`, `work`, or
`client:<name>`. A `ScopeBinding` names the actor and the allowed scopes for
one command. It is established by the CLI or host, not by the model and not by
a tool argument.

Goals, plans and reviews share a profile. Standalone commands use `personal`.
In workspace mode `src/config.zig` resolves a trusted profile name to a separate
directory. The store checks the database identity before migration; restore
checks the export identity before inserting rows.

The binding of a command is a view over that one store, not a second copy of
it: it narrows what a command can see and never splits or duplicates tasks.
By default the binding is the profile's scopes without `client:*` and `work`
scopes. `src/binding.zig` never falls back to all scopes. A client scope requires
an explicit selection — `--scope client:<name>`, the host-level `ZTD_SCOPES`
variable, or a standalone `.ztd.json` hint that resolves to it — in that precedence
order, and the profile row plus the per-scope ownership of every record stay
unchanged.

Daily limits are global per actor: one to three MITs per day and at most one
open focus session at a time. A committed plan outside that range requires a
recorded `DailyLimitOverride`. The planning view has at most one primary goal.

## Interfaces

The CLI is the current interface and the fallback for every operation. JSON
output is stable enough for scripts and tests.

The MCP server exposes nineteen tools by default over stdio:
`status`, `trace`, `capture`, `inbox_next`, `process_capture`, `prepare`, `commit_plan`,
`focus_start`, `checkpoint`, `focus_finish`, `record_review`,
`find`, `read`, `sources`, `record_source_review`, `doc_search`, `doc_get`,
`doc_related` and `doc_put`. It does not expose raw SQL, arbitrary updates,
arbitrary scope overrides or provider tools. Document tools may select a
scope only from the fixed session binding.
`sources` returns registry state only; `record_source_review`
ingests `reported` batches and rejects `observed`, which stays reserved for a
trusted host adapter outside model-controlled arguments.
`doc_put` is the only document write: it takes `scope`, `slug`, `title`,
`body` and `expected_revision`, validates the selected scope against the fixed
binding, hardcodes `kind=knowledge` and `status=draft`, and the store refuses
create-only overwrites and any promotion past draft. Reads with duplicate
kind/slug matches require an explicit bound scope rather than choosing one.
The combined slug, title and body input is capped at 512 KiB before persistence
to keep the MCP response within transport limits.

MCP prompts and resources are guidance, not scheduling. A disconnected server
cannot remind anyone; reminders require the operating system scheduler.
`commit_plan` has no model-supplied approval flag; the host must gate the
call with a real human permission prompt.

## Failure model

Errors are values with a stable family and a detail string. The family is part
of the API; the detail is for humans.

| Family | Meaning |
| --- | --- |
| `invalid_input` | Malformed request or missing required field |
| `invalid_transition` | The entity cannot move to that state |
| `not_found` | No such entity in the binding |
| `scope_denied` | The entity exists outside the allowed scopes |
| `stale_revision` | The caller used an outdated revision |
| `idempotency_conflict` | Same key, different payload |
| `focus_conflict` | The actor already has an open focus |
| `human_decision_required` | A human must choose before the operation can proceed |
| `destination_not_empty` | Import, restore or snapshot target already has content |
| `db_incompatible`, `db_busy`, `io_error` | Operational failures |

`check` verifies the invariants that SQL constraints cannot express alone:
required fields, lifecycle rules, capture outcomes, plan membership, duplicate
external identities and the presence of history for mutable entities.

## Deferred layers

- Source connectors that actually retrieve: GitHub, Jira, email, directory
  scanning and calendars — the registry and reported-batch ingestion exist;
  no connector calls a provider yet
- Confirmed external focus blocks and reconciliation (Stage 4)
- Remote backup with Restic (optional, not configured): the approved backup
  path is `ztd snapshot` to an iCloud-synced directory (approved 2026-11-22);
  no encryption or remote verification is claimed for that path
- Knowledge wiki and optional vector search (Stage 5) — search and link
  relations are delivered: `doc search` (FTS5), `doc related`, `doc log`,
  `doc lint` and `doc archive` exist over the document layer, and MCP exposes
  `doc_search`, `doc_get`, `doc_related` and the draft-only `doc_put`. The wiki skill itself, the
  vector search and the LLM Wiki tables remain deferred
- Terminal UI

The delivery order is in the specification, not implied by the presence of a
package.
