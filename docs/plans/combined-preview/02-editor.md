# Editor and capture

One integrator owns `lib/ui/editor/editor_screen.dart`, the shared route and desktop pane, plus its layout tests. Other contributors deliver helpers and focused tests. The library owner keeps `library_screen.dart` and its pane lifecycle. Integrate in the order below. The [draft plan](https://github.com/mmoptibuilds-commits/notes-app/blob/268eb4a5d8d8a9d95f09bc464ac461f9568f4fc8/docs/plans/v1.4.0.md) describes an older baseline. The [toolbar draft](https://github.com/mmoptibuilds-commits/notes-app/tree/4e657e53c1e863b13d6bf5af96d42b1af64b15a9) was 43 commits behind `main` at review. Port useful handlers and tests selectively. Rerun every check against the combined preview.

## 1. Make edits reversible

The session owner starts with a failing test in `editor_session_test.dart`. Type above two adjacent checklist items, check one, type again, undo through all three actions and redo. Today `EditorSession._applyProjectionChange` clears Quill history. Simply removing that call leaves history pointing at displaced text.

In `editor_session.dart`, `observed_document.dart` and `lib/doc/checklist_projection.dart`, coordinate body history at the session boundary. Group a check and its deferred extraction into one action. Pair reversible text changes with the affected completed lines, original order, anchors, synthetic trailing newline state and selection. Guard replay against duplicate extraction, stale frame callbacks and fresh history entries. Mark the restored document dirty once. Route keyboard, toolbar and Completed actions through the same history. A snackbar must never restore the same deletion twice. Keep ordinary title typing undo scoped to the title.

Compare `canonicalDelta()` after every step and after save/reopen. Repeat with all items checked, restore/delete all, immediate undo before the next frame, a new edit after undo, images, shared anchors and Completed disabled. Keep session undo separate from durable revisions.

## 2. Capture without losing the original line

Add a Capture action that pushes a fresh `openEditor` route above either host, leaving the source session mounted. Reuse folder context and focus the body. Preserve source field, selection direction, scroll, visible line, mode and keyboard state. On Back, Done or Escape, flush capture and return after layout. Blank capture creates no row. On failure keep the warning and recovery options accessible. Block accidental exit if neither save nor recovery succeeded.

Use a bounded, in-memory `editor_view_state.dart` cache keyed by note ID for ordinary reopen. For cross-restart resume, persist offsets only on edits or explicit bookmark actions in protected device-local settings. Never store note text in that cache. Purge on deletion or profile switch. Restore a valid caret and clamped scroll after layout without summoning the keyboard. Explicit search or link destinations take priority. Invalidate stale positions after changed content or purge. Test capture from a filtered list and a scrolled note with reversed selection, rotation and delayed image layout. Verify the original undo stack survives.

## 3. Keep writing controls predictable

In `editor_toolbar.dart`, retain configured item order, surface Undo/Redo once with correct enabled states, and group secondary tools under More. Keep touch controls above the keyboard and desktop formatting near the page. Replace blanket `ExcludeFocus` with visible keyboard traversal while preserving selection and input focus on pointer activation. Keep save failures and Review edits visible even in Focus mode. Explain that choosing a list replaces a quote on that line.

Port `editor_markdown_shortcuts.dart` for headings, bullet and numbered lists, bold, italic, strike and inline code. Undo restores literal markers. Skip code, paste, read-only content and active composition. Enter continues a list with an unchecked task where applicable. Empty Enter outdents or exits. Test indent, outdent and Backspace at boundaries. Exercise Ctrl+Up/Down, Shift selection, mouse drag, touch handles, Ctrl+A/C/X/V, link dialogs and formatting across lines. Verify Android composition, prediction, cancellation and emoji through text-input updates alone and on device. Leave unproven soft-keyboard conversions literal and record the gap.

## 4. Navigate and search long notes

Build a shared line index from Delta operations in `editor_outline.dart`. Track heading levels and UTF-16 offsets, counting each embed once. Jump by position, including repeated headings. Fold to the next equal or shallower heading in a read-only view. Expand ancestors before jumping or returning to edit. Keep folds local and preserve the live editor. Focus hides distractions while editing. Read allows selection and copy while disabling mutation.

In `editor_find.dart`, expose Find from More and Ctrl+F within either editor field. Show current/total, previous/next and wrapping. Escape closes Find first. Search title, body and completed text, revealing hidden hits. Scope replacement to the editable body and show the eligible count before Replace All. Map hits across styled runs without crossing embeds or structural newlines. Preserve surrounding attributes and use the first matched style for inserted text. Apply body replacements as one undoable command. Test repeated Unicode matches, stale results and read-only notes.

## 5. Finish everyday tools and verify together

Use `editor_tools.dart` for local date/time insertion, plain-text paste and copying contiguous code lines with indentation intact. Recheck selection and session after clipboard awaits. Compute details on demand from canonical text including completed items. Count words and grapheme clusters, exclude embeds and terminal newline, and label reading time as an estimate at 200 words/minute.

Run `flutter test test/doc/checklist_projection_test.dart` and `flutter test test/ui/editor`. Profile long mixed notes on Linux and Android. Opening, folding, copying and navigation must cause zero content writes. Reopen synthetic v1.3.3 fixtures offline, force save failure and recovery, edit concurrently on two devices and reconnect. Verify both edits remain accessible, conflict review works, and formatting, completed lines and attachments survive.
