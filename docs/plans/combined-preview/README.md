# Combined preview plan

**Proposed · 19 December 2026.** The [D23 amendment](../../DECISIONS.md#combined-preview-2026-12-19)
defines who coordinates this work. The plan records design targets. It grants
no permission to start development, deploy services or publish builds.
See [current behavior](../../PRODUCT.md) and the [release roadmap](../../ROADMAP.md).

## What changes

Open Notes and your cards are there. Tap **+** and type. Tick an item or copy
text directly from a card. While writing a long note, capture a second thought,
close it and return to the same line. If a photo is waiting for sync, see
whether the text is already safe locally.

Select “shopping list” in a PC build note, choose **Link note** and pick the
list. Follow the link and use Back to return to the original selection.

## Scope

- Keep the library and editor as the two main views. Show Outline when headings
  exist, image tools when an image is selected and the second pane on request.
- Keep reminders attached to notes. Exclude calendar, Kanban and in-app AI.
  Omit flashcards, time budgets, field matrices, automatic backlinks and
  project dashboards from this preview.
- Test one private candidate across Android, Linux, Windows and web, including
  offline use on iPhone after initial setup. Preserve original attachments,
  offline access and compatibility with existing data.
- Keep source and documentation public under [MIT](../../../LICENSE).
  Keep preview artifacts, credentials and operational details private.

## Implementation guides

Start with the [runbook](07-runbook.md). These chapters describe proposed
work and tests. Record evidence against one exact commit before claiming a pass.

1. [Architecture, prior branches and integration](01-architecture.md)
2. [Capture, editing and long documents](02-editor.md)
3. [Library and editor design](03-design.md)
4. [Organization, tasks, media and personalization](04-features.md)
5. [Recovery, backup, sync and live editing](05-reliability.md)
6. [Platforms and desktop workspace](06-platforms.md)
7. [Execution order, devices and acceptance](07-runbook.md)
8. [Combined preview checklist](08-acceptance.md)
