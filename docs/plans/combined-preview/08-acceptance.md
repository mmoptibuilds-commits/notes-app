# Combined preview checklist

The [runbook](07-runbook.md) describes the review process. Every row starts **untested**. For each applicable platform, record status, commit, environment, reviewer and evidence in the private task log. Record partial functionality per platform. Each completed row must be reproducible. A simulated phone run counts only as a layout check.

| Area | Minimum observable result |
|---|---|
| First use and capture | Open offline to existing cards. One tap starts writing. Capture from deep within a note and return to the same visible selection with undo intact. A blank capture creates no note. |
| Editor and long notes | Jump to repeated headings. Fold in Read mode. Use Focus, editable-body find and replace, counts, reading time, time insertion, plain paste and code copy. Exercise keyboard shortcuts, composition, Undo and Redo through mixed text and checklists. |
| Library and organization | Search beyond the first page, highlight a match, return without losing position, filter unfinished checklists, move a nested folder, duplicate and copy full text. Undo move, archive and Trash. Opening alone never edits a note. |
| Lists and templates | Tick one of two identically named tasks from its card and undo. Reorder by drag or keyboard. Create and reuse a custom template without sharing check states. |
| Drawing and images | Draw, annotate, resize, copy and save. Recover original bytes after undo, backup restore and sync. Test missing bytes and 20 MiB and 25 MiB boundaries. |
| Linked notes | Create a link from selected text, rename the target, follow it and return to the original selection. Recover after Trash and restore. |
| Reminders | Set an alert, deny permission, enable it, snooze and complete on another device. Check restart and offline duplicates. Identify unsupported background behavior by platform. |
| Recovery and backup | Interrupt local save. Restore the recovered draft, prior revision and encrypted archive into an isolated clean profile. Detect a missing file or a corrupt backup without losing the last good copy. |
| Live editing | Concurrently edit one open document on two devices. Interrupt connectivity, edit both, restart and reconnect. Compare both canonical contents and images. Report any unresolved conflict. Background polling or a manual reload alone cannot pass this row. |
| Android | Create a note or checklist from launcher shortcuts. Share content into Notes. Exercise widget actions, predictive Back, keyboard, power saver, rotation and split screen. No duplicate insertions. |
| Desktop | Test tabs, two resizable panes, sidebar collapse, fullscreen, keyboard, context menus and file drops on Linux and Windows. Resize mid-edit. A failed save must survive closing a pane. |
| Appearance and accessibility | Preview and cancel a theme. Exercise density, type, spacing, width, toolbar, motion, haptics and supported refresh controls. Compare all three themes, large fonts, focus and touch targets. |
| Additional targets | Launch the Windows bundle in a clean account. On desktop web and separately on iPhone Safari and Home Screen, go offline after setup, force-close, reopen, edit, search, export and reconnect. Verify storage recovery limits. |
| Open source | A fresh checkout with no owner secrets runs local-only. Prove absent and empty server settings cannot reach the owner's production endpoint in a generic build. Verify licenses and absence of private data in artifacts. |

If a check fails, preserve the smallest synthetic reproduction, repair it in its owning worktree and repeat affected checks on the integrated revision. Never run a destructive failure test against personal data.
