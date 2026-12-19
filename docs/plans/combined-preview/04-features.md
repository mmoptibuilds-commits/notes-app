# Library, capture and reminders

Keep New note instant. Put secondary actions in the existing long-press, right-click and overflow menus. All actions work locally. Route writes through `lib/data/note_repository.dart`, including those initiated outside Flutter. Scope every lookup, cache, action and navigation target to the active local library. Defaults below are proposals.

## Find and reuse notes

- **Duplicate** opens an independent copy in the same valid folder with a fresh ID, dates and version. Copy the full canonical Delta, including completed tasks, links and immutable attachment references. Reset pin, archive, Trash, conflict state, history and reminders. Use the current editor snapshot if open. Stop on unresolved recovery drafts. **Copy text** shares the formatter behind `EditorSession.plainText()` and includes the title and full body. A truncated card is never the source.
- Extend `lib/ui/library/library_controller.dart` and `library_screen.dart`. Empty search shows recent opens and submitted searches, deduplicated and individually removable. Default to session memory, offer clear all and disable. Never change note timestamps, sync queries or remember partial keystrokes. Filter missing and inaccessible entries.
- Offer folder, pinned, images, archive and unfinished filters with visible chips and Clear. Preserve the existing global search default including clearly labeled archived hits. Keep Trash separate. Apply filters **before** the repository’s 200-result limit, page further hits and fetch excerpts as rows appear. Today only 60 receive snippets. Keep lists body-free.
- Highlight title and body matches. Pass the query to editor Find, recompute against the opened revision and scroll to the first hit with Next, Previous and a count. Map indexed text to actual document positions across embeds, accents, emoji and folded completed tasks. Reveal a folded hit temporarily. If the match disappeared, say so. Back restores query, filters, selection and scroll.

## Organize and check off

Add a nullable, independently versioned parent to folder records. Migrate existing folders to roots. Extend `folder_strip.dart`, `desktop_sidebar.dart` and `move_dialog.dart` with a collapsible tree, path and direct-note counts. Keep one global sort. Reject descendant moves. Resolve orphaned parents and concurrent cycles deterministically across replicas. Before deleting, show subtree counts and offer moving contents to a destination or sending contained notes to recoverable Trash. Commit atomically and retain hierarchy for restore. Test old-client compatibility, migration, sync and backup before enabling nested writes.

Use `tasksTotal > tasksDone` for Unfinished. In `note_card.dart`, replace decorative boxes with accessible controls only for verified task rows. Extend `lib/doc/delta_text.dart` to derive compact task references. Send note ID, revision, exact line anchor, expected state and desired state. Never identify tasks by preview text. Route through the live editor when open. Otherwise check the draft lease, pending edits, revision and task in one guarded transaction. Change only the newline list attribute. On stale state refresh and require a fresh tap. If the target stays ambiguous, offer to open the note. Support Undo even when the last task removes the card from results.

Reorder checklist items by handle or keyboard Move up/down. Move complete formatted lines as one undoable edit and preserve hidden task anchors through `checklist_projection.dart`. Offer a small built-in template picker plus named custom templates with reorder, rename and delete. Clean checklist copies reset ticks and remove dates used as reminder metadata. Preserve authored text and formatting. Keep templates separate from normal notes, include custom definitions and attachments in backup, and create no blank note on cancellation.

## Images and internal links

Extend `lib/ui/editor/embeds.dart`. Sketch on a blank canvas or annotate an image with pen, color, width, eraser and undo/redo. Cancel discards the draft. Save a new PNG attachment, preserving the original. Resize the selected occurrence proportionally with handles or presets. Persist width relative to the text column. Copy PNG via the platform clipboard and save through a file picker. Bound decoded dimensions, handle unavailable bytes, and verify that undo, export, restore and sync retain both versions.

Insert links through note search using stable IDs. Intercept internal links locally. Keep a temporary return stack with source caret and scroll for automatic Back navigation on phone and desktop. Offer Link note on selected text and in the insert menu. Preserve internal destinations through restore, remapping imported IDs when necessary. Omit automatic backlinks and graph views. Handle renames, cycles and unavailable targets without exposing private titles or creating reciprocal edits.

## Reminders and Android entry points

Store due time, zone, recurrence and selected enabled devices. Support once, hourly, daily, weekly and custom intervals or weekdays. Import valid legacy reminders with a conversion report. Schedule locally. Done dismisses that occurrence everywhere, Snooze affects this device or all. Deduplicate by occurrence and reconcile offline actions, reboot, clock changes, daylight saving, Trash and restore. Tap opens the note. Show denied permissions and approximate timing honestly. Verify closed-app Linux delivery through an optional lightweight service.

Wire `AndroidManifest.xml` and `MainActivity.kt` through `lib/platform/`. Provide quick capture, interactive checklist, pinned notes and single-note widgets with explicit content visibility and revocable configuration. Reuse the guarded checkbox command. Add New note, New checklist and Search shortcuts. Accept shared text, images and selected text. Validate size, type and temporary URI access, preview the destination, then create or append exactly once across restarts. Support outgoing plain-text sharing.

## Personalization and quick actions

Keep appearance per device. Preview Light, Charcoal, AMOLED, system following and a chosen accent with Cancel and Reset. Add card density, editor typeface, line spacing, writing width, toolbar position and animation speed. Reduced motion takes priority. Offer optional subtle haptics on selection and checking items. Animate progress only when enabled. Preserve the cursor and list anchor on theme or layout change.

High refresh starts off. On supported Android devices request the highest compatible mode only when enabled. During power saving withdraw the high-rate request and prefer 60 Hz where available. Restore the preference when power saving ends. The OS controls the final mode. Test actual frame timing, resume and battery state changes. Hide unsupported controls.

Give archive, Trash and folder moves an immediate Undo, including batch actions. Restore original IDs, folder and selection where valid. Report any intervening remote changes. Leave permanent deletion explicitly confirmed. Keep visible menu equivalents for gestures. Use clearer timestamps with absolute time available on demand.

## Verification

Extend `test/ui/library/library_actions_test.dart`, `test/data/note_repository_test.dart`, `test/doc/checklist_projection_test.dart` and `integration_test/android_tour_test.dart`. Cover duplicate task labels, concurrent editor saves, widget replay, missing images, canceled shares, link return and offline reminder conflicts. Test actual launchers and closed-app delivery. If background writes are unsafe, open the exact task for confirmation. Record this limitation and keep the interactive widget gate open until verified.

Android references include [alarms](https://developer.android.com/develop/background-work/services/alarms), [widgets](https://developer.android.com/develop/ui/views/appwidgets/overview), [shortcuts](https://developer.android.com/develop/ui/compose/system/shortcuts) and [receiving shares](https://developer.android.com/develop/ui/compose/sharing/receive).
