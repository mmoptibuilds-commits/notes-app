# Notes roadmap

Status (2026-12-01): [v1.3.3](https://github.com/mmoptibuilds-commits/notes-app/releases/tag/v1.3.3) is published (build 20261201, 2026-12-01); A18/H003 destructive attachment cleanup remains deferred because no safe predicate is established, and A19 storage changes are not needed. Later releases remain proposed. Tooling is merged in [PR #8](https://github.com/mmoptibuilds-commits/notes-app/pull/8).

Approved owner decisions, including release priority and execution policy, are recorded in [DECISIONS.md D23](DECISIONS.md#d23-release-priority-scope-and-execution-policy-2026-12-01). Read [REQUIREMENTS.md](REQUIREMENTS.md) for accepted product requirements, [BACKLOG.md](BACKLOG.md) for the complete inventory, and [plans/v1.3.2.md](plans/v1.3.2.md) for the approved application patch. Existing [PRODUCT.md](PRODUCT.md) describes current behavior; future decisions do not retroactively change shipped behavior.

## Release sequence

Releases follow the approved priority order in D23. v1.4.0, v1.5.0 and v1.6.0 keep their scope; version numbers after 1.6.0 are undecided, so later rows are named by priority. December 31, 2026 remains an aspirational stabilization target, not a release deadline or commitment. Dates are aspirational, not promises. Split or defer unfinished scope rather than weaken data safety.

| Release | Candidate window | Purpose and dependencies | Exit gate |
| --- | --- | --- | --- |
| Preparation | Complete | Six skills, four harnesses, isolated worktrees, CI, documentation | PR #8 merged; main CI passed |
| 1.3.2 | Released | Data integrity: Linux sequence allocation, recovery backups, draft persistence, updater and quarantine safeguards | Crash/recovery, encrypted migration, relevant updater and regression checks |
| 1.3.3 | Dec 1–4 | Cloud reliability: pagination, attachment downloads, initial upload recovery, request sizing, legacy IDs, retries and relinking | A07–A17 implementation and regression work recorded in v1.3.3 handovers; A18/H003 cleanup deferred without a safe predicate; A19 storage change not needed |
| 1.4.0 | Dec 4–7 | Editor reliability after safe saves and sync: selection/keyboard, formatting, Undo/Redo, code, find/replace, Markdown shortcuts, bounded history investigation (implementation conditional under D23) | Mouse, keyboard, touch, reopen and sync regression tests |
| 1.5.0 | Dec 7–11 | Everyday UX: desktop controls, organization, templates, links, details, Android toolbar, themes/backgrounds, change log | Responsive, accessibility, keyboard and performance checks |
| 1.6.0 | Dec 11–16 | Open-note updates, concurrent editing, presence, offline merge and recovery; LAN removal only after cloud parity | Prototype proves convergence, replay, old-peer handling and free-tier budget |
| Priority 4 (version undecided) | After 1.6.0 | Reminders, widgets, Android sharing and ABI builds, scheduled/encrypted backups, exports | Reminder restart/timezone, backup restore and supported ABI checks |
| Priority 5 (version undecided) | After priority 4 | Hardening and stabilization; no last-minute major features | Integrated migration/security/recovery/performance checks, signed packages and real updater |
| Priority 6 (version undecided) | After priority 5 | Additional platforms: iPhone online-first web, Windows native, then responsive iPad web | Real Safari and Windows auth/install/edit/attachment tests |
| Priority 7 (version undecided) | After priority 6 | Isolated workspaces, scoped agent identity, shared API, CLI/MCP, chat and queued mentions | Cross-workspace denial tests for all paths, including old clients and attachments |

Synchronized note history (H017) is investigated during 1.4.0; implementation is approved only after the investigation proves data safety, old-client compatibility, acceptable storage and compatibility with the 1.6.0 collaboration architecture. Public distribution is deferred indefinitely (R08); work targets the owner's personal application.

## Architecture and sequencing

Retain Flutter/Dart, native encrypted SQLite, Cloudflare Worker and Neon. Native clients remain offline-first. Browser starts online-first; design its storage and authentication separately from native adapters. Do not rewrite the app or change the document format just to add features.

Prioritize reliable storage and sync before editor collaboration. Prototype Quill Delta operational transformation and authoritative ordering/replay; evaluate an established CRDT only if necessary. Durable Object WebSockets are a candidate for throttled live updates, not a decided deployment. Benchmark resource usage and validate offline convergence before replacing Review edits. Keep recoverable conflicts if automatic merging cannot be demonstrated safe. Object storage is a candidate for attachment performance; do not migrate production blobs without tested recovery and verified free-tier capacity.

Workspace authorization (priority 7) must apply to notes, search, folders, Trash, history, messages, attachment access and every API/CLI/MCP request. Personal workspaces cannot be accessed by agents. Use revocable scoped agent identities, not database credentials. Offline agent messages queue; Notes does not start agent processes.

## Development and release gates

- Each release begins with a current-tree inspection, scoped plan and owner Go. This roadmap PR alone authorizes no application work.
- Use the existing [agent tooling](AGENT_TOOLING.md): independent worktrees, ownership, concise handovers, one integration owner for shared migrations/protocol/editor state. No account details or secrets in Git.
- Execution policy (planner, orchestrator, worker models, spending, delegation) is in D23; operational steps are in [AGENT_TOOLING.md](AGENT_TOOLING.md). Parallel development across releases is allowed in isolated worktrees; integration, verification and publication remain sequential, one release at a time.
- Reproduce defects before changes; add focused regressions and test old databases/peers. Use synthetic data and isolated backend. Run full relevant Flutter and Worker checks, package smoke checks, and independent review on exact candidate SHA. Record actual commands, results and skips.
- Finish all autonomous work before requesting consolidated manual device checks. Owner approval is required for merges, signing/publication and production deployment; preserve existing release procedures. Installing on the owner's personal devices is exclusively the owner's responsibility; agents never do it, with or without approval.
- Update product, architecture, decisions and tests with behavior changes. Do not mark tasks complete without evidence. Keep version numbers and updater trust intact.

## v1.3.3 integration sequence

Candidate code `dd11eb6` on `codex/v133-setup` passed all local gates and independent review (see [handovers/v1.3.3.md](handovers/v1.3.3.md)). The release-completion gates above still apply. Remaining steps, in order, each needing the owner's approval where stated:

1. Done (PR #13): push `codex/v133-setup` and open a draft PR against `main`; GitHub CI must pass on the PR head.
2. Done: owner review and merge into `main` (owner approval).
3. Done 2026-12-01: deploy the Worker to the test Worker, verify, then production (owner approval). No Neon migration is added.
4. Done: Android release build and isolated acceptance on emulator and the owner's phone (test app only).
5. Done 2026-12-01: tagged `v1.3.3` at `f6871d8` and published with the signed manifest. The owner installs it on personal devices; agents do not.

v1.3.3 is complete; v1.4.0 work has not started. The existing `editor/v1.4-toolbar-shortcuts` and `library/v1.5-sort-polish` branches are not part of v1.3.3.

## Later and open placement

Editable tables after editor stabilization; offline iPhone web after online version; Android tablet-specific layout after Windows and iPad; calendar export; recovery keys after backup improvements; advanced agent task assignment; rich link previews on request plus opt-in automation; broader self-hosted sync packaging and public offline distribution (deferred indefinitely). English only. No app lock, screenshot shield, slash commands, Google Keep import, encrypted legacy Notebook import or new LAN features. No automated agent launching under the current requirements.

Auto-trash with fresh grace for existing items and battery-aware Android background sync are accepted; priority 4 is a candidate, exact placement remains open. Optional image compression and performance work require measurements. First-install motion, history retention details, background image storage, notification permissions and dependency choices need release-specific validation. No obligation to ship a feature merely to fill a release.

See the [backlog](BACKLOG.md) for individual inventory decisions, evidence and audit overlap.
