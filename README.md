# ZTD

ZTD is a local task system for one person working with an AI agent. It keeps
commitments, plans and continuity in one SQLite database so an agent can resume
work without replaying a conversation, and it keeps the Zen To Done method
visible instead of turning into a generic issue tracker.

This repository is the Zig implementation (Zig 0.17): a clean rewrite of the
earlier Go tool, which stays available at the `v2-go-final` tag. The Markdown
store remains supported only as a read-only import source, through that tagged
binary (`ztd migrate import|verify|documents`).

## Attribution

ZTD is an independent implementation inspired by [Zen To Done](https://zenhabits.net/zen-to-done/)
by Leo Babauta. It is not affiliated with, endorsed by, or an official product
of Zen Habits or Leo Babauta.

## Status

Working today: capture, process, list and move work items, prepare, daily
plans, focus sessions, reviews, routines, source registration with reported
batch ingestion, legacy import, export/restore, snapshots, integrity checks,
knowledge search, lint and archive over the document layer, a local stdio MCP
server and a `status` report of the environment.

The v3 rewrite adds provenance: every capture records the source review that
produced it, `trace` walks the links between a review, its captures, the work
items and plans they feed, the focus sessions and checkpoints that followed and
the reviews and knowledge that closed the loop. Decisions are knowledge records
with rationale, options, evidence and a human approver; `review --derive`
computes the period's metrics instead of asking for them; `learn propose` turns
a review into draft knowledge cards. Reads carry byte caps so an agent session
stays cheap, and a `directory` source can be scanned as observed input.

Not built yet: provider connectors, calendars, external focus blocks and the
LLM Wiki. Nothing contacts a network service; those are separate stages, not
implicit features of the CLI.

## Backup

The approved backup path is `ztd snapshot` to an iCloud-synced directory
(approved 2026-11-22). Restic is optional, and remote backup automation is
not built.

## Install

Release binaries ship on the
[releases page](https://github.com/vmvarela/ztd/releases) with a
`sha256sums.txt` manifest:

```sh
# macOS / Linux
curl -fsSL https://raw.githubusercontent.com/vmvarela/ztd/master/install.sh | sh
```

```powershell
# Windows PowerShell
irm https://raw.githubusercontent.com/vmvarela/ztd/master/install.ps1 | iex
```

```sh
# Homebrew (macOS / Linux)
brew install vmvarela/tap/ztd
```

Each release also ships the `ztd.1.gz` man page, `.deb`/`.rpm`/`.apk`
packages, the `@vmvarela/ztd` npm package (the first publish is manual;
later releases publish from CI), a Homebrew formula, Scoop, WinGet, AUR,
Nix and the APT/RPM/APK channels — see
[packaging/README.md](packaging/README.md).

Or build from source (requires Zig 0.17):

```sh
zig build --release=fast
./zig-out/bin/ztd version
```

Then publish the embedded assets — the OpenCode skills to
`~/.config/opencode/skills` and the method templates to
`<store-root>/templates/`:

```sh
./ztd install opencode
./ztd install templates
```

Both preflight the complete bundle before writing and refuse to overwrite a
file you edited; `--dry-run` reports what would happen without writing.

## Quick start

```sh
./ztd --db ~/.ztd/ztd.db init --actor victor \
  --scope id=personal,kind=personal
./ztd --db ~/.ztd/ztd.db capture "call the plumber on Monday"
./ztd --db ~/.ztd/ztd.db inbox next
./ztd --db ~/.ztd/ztd.db process \
  --outcome work_items --title "call the plumber" C-20261119-001
./ztd --db ~/.ztd/ztd.db prepare
```

`init` needs at least one `--scope`; it uses `$USER` as the actor by default,
or you can choose one with `--actor`. It does not prompt interactively. Start
with one personal scope and add others only when useful.

For a first habit, try one note from capture through action. Replace the
example IDs below with the IDs printed by the preceding commands:

```sh
./ztd capture "renew the passport"
./ztd inbox next
./ztd process --outcome work_items --title "book the passport appointment" C-...
./ztd plan commit --period YYYY-MM-DD --item T-...:mit
./ztd prepare
```

You can stop after capture and process the note later. `prepare` shows the
committed plan; it does not choose or commit priorities for you.

Every command accepts `--json` and returns an envelope:

```json
{"ok": true, "command": "capture", "data": {"id": "C-20261119-001", "processing_state": "pending"}}
```

Errors use stable families such as `invalid_input`, `stale_revision` and
`scope_denied`.

An agent can use the same core over stdio:

```sh
./ztd mcp
```

See [MCP](docs/mcp.md) for registration, tools and approval rules.

## Data

The database is the only authority. Default path: `ZTD_DB` or
`~/.ztd/ztd.db`. Pass `--db` to choose another file. Nothing reads
`~/.ztd` unless you explicitly import a copy.

Scopes separate personal, open-source and client work inside one file. They
are user configuration: `init` and `scope add` declare them, nothing is seeded
behind your back, and a `ScopeBinding` is fixed before a command runs — queries
and mutations cannot widen it from model-controlled arguments. There is one
planning view over every declared scope; its default binding excludes
`client:*` and `work` scopes, and a client scope is selected explicitly with
`--scope`, `ZTD_SCOPES` or a `.ztd.json` hint. `--scope` narrows a command to
one of them and is rejected when it is outside that view.

## Commands

| Command | Purpose |
| --- | --- |
| `init` | Declare the database's scopes with one or more `--scope` flags (optional `--actor`) |
| `install opencode\|templates` | Publish the embedded OpenCode skills and the method templates, without clobbering files you edited |
| `scope add\|list` | Declare and list scopes |
| `capture` | Store text in the inbox |
| `inbox next` | Return the oldest pending capture |
| `process` | Turn a capture into work items, a reference, an immediate result, a defer or a discard |
| `goal set\|show\|complete\|cancel` | Record or read the active primary goal; close it with `complete` or `cancel` |
| `prepare` | Read-only daily brief: active goal, committed MITs, candidates, checkpoints |
| `plan commit` | Commit a daily or weekly plan |
| `focus start\|checkpoint\|finish` | Run one open focus session |
| `review` | Record a daily or weekly review |
| `source add\|apply\|list\|review` | Register sources in an explicit scope, sync user configuration over the file's scopes, list coverage with `--all`/`--scope`, feed a reported batch |
| `routines due\|done\|add` | Track recurring routines; `add` registers one |
| `context add\|list` | Declare and read GTD context names inside a scope |
| `doc put\|get\|list\|log\|lint\|archive\|search\|related` | Create, read and list documents (knowledge cards, plans, reviews, …) by kind and slug, with a history log, a link lint, full-text search, link relations and an `answers/` Q&A archive |
| `project add\|list\|show` | Declare and read projects, including repository URL and clone path |
| `find`, `show` | Query work items |
| `list` | Show one list: `--list inbox\|next\|waiting\|someday\|archive`, `--context`, `--project` |
| `move` | Move a work item between `next`, `waiting`, `someday` and `archive`, with `--field` custom fields |
| `status` | Report database, profile, actor, scopes and the `.ztd.json` binding hint |
| `due`, `routine done`, `routine add` | Aliases of `routines due`, `routines done` and `routines add` |
| `trace` | Walk the provenance edges around one id |
| `override add` | Record the daily-limit exception a plan needs |
| `learn propose` | Turn a review into a draft knowledge card |
| `doc supersede` | Mark one document as superseded by another |
| `source scan` | Read a directory source as an observed batch |
| `review show`, `review --derive` | Read or derive the metrics of a period |
| `mcp` | Run the local stdio MCP server for an agent |
| `export`, `restore`, `snapshot` | Move and preserve the database |
| `check` | Verify database invariants, or validate the `.ztd.json` routing hint with `--bindings` |

Run `ztd --help` for the command list; each command rejects unknown flags with `invalid_input`.

## Documentation

- [Product specification](docs/spec.md)
- [Architecture](docs/architecture.md)
- [Using ZTD](docs/ztd.md)
- [MCP](docs/mcp.md)
- [Sources](docs/sources.md)
- [Migrating the Markdown store](docs/migration.md)
- [Dependency spikes](docs/specs/spikes.md)
- [Legacy format inventory](docs/specs/legacy-inventory.md)

## Checks

```sh
zig fmt --check src test build.zig
zig build test
zig build --release=fast
zig build corpus
zig build integration
```

`scripts/check.sh` runs the same list. `corpus` replays recorded CLI and
database state against the built binary; `integration` drives the MCP server
over stdio and exercises the installer. Both run the real binary as a
subprocess.

## License

MIT. See [LICENSE](LICENSE).
