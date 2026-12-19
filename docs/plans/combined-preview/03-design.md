# Library and editor design

**Open to the user’s notes. One tap starts writing.** Keep the same two places across targets. The library helps people recognise a note and take a quick action. The editor puts the document first.

## Evidence and judgment

The four [repository screenshots](../../../README.md#screenshots) show Android folder chips, compact cards and a floating plus. Linux shows a sidebar and an editor beside a narrower list. Both editors already show Copy and Pin. The “Weekend list” card shows three boxes and a count. In `lib/ui/library/note_card.dart`, the boxes are preview icons. Turning them into controls requires a reliable link to the original item.

Earlier prototypes placed study decks, daily budgets or several navigation modes
above the first note. Keep the first screen available for notes. Test whether
people can tick a task, copy a note or jump to a heading without first learning
another view. Screenshots alone cannot establish task speed.

## Library

- **Android.** Keep the selected view title, Search and More in the header, then one scrollable row of folders. Leave the active folder visible. Preserve Unfiled, All notes and Last viewed preferences. Keep the lower-right plus labelled “New note” for accessibility and enough end padding to scroll the last card clear of it.
- **Card hierarchy.** Lead with a semibold title or the first meaningful line, shown once. Follow with the user’s chosen preview length, then time, pin state and checklist count as applicable. Retain grid, masonry and list choices. Use one column when text scaling leaves insufficient room for distinct controls. Preserve visible recovery and conflict notices.
- **Quick actions.** Put Copy note at the trailing edge of the card, using the same clipboard behaviour as the editor. Give checklist boxes separate hit areas, leave the text for opening the note and offer Undo after a tick. Show fewer actionable items when space is tight. If a preview is stale or ambiguous, open the source safely. Never guess by matching words. In bulk selection, tapping anywhere on a card changes selection only.
- **Search and return.** Replace the ordinary preview with a highlighted match. Keep the query, folder and scroll anchor when returning. An empty folder should invite a new note. Empty search results should offer Clear search.
- **Linux.** Keep New note in the sidebar. Opening a card narrows the library to a list with a clear selected row. On resize, collapse the sidebar first, then switch to one pane before the editor becomes cramped. Preserve selection and keyboard focus through each change.

## Editor

Open a new note directly in the body with the title optional. Keep Back or Close, Copy, Pin and More in familiar positions. Show one customisable formatting row above the Android keyboard or below the Linux header. Preserve its order. Place overflow actions within reach through a labelled menu. Keep the caret and composing text visible as the keyboard changes height.

Use context to reveal shortcuts. When headings exist, offer **Outline** to jump to a section. On a selected image, show image actions. Keep text selection tools in the native selection menu. Let **Focus** hide the toolbar with a visible exit. Closing a menu returns to the previous selection. Routine offline saves stay quiet. On failure, keep the draft visible and explain what was preserved and how to recover it.

## Appearance and input

Reuse `AppPalette`, `AppMetrics` and `AppMotion` in `lib/ui/theme/app_theme.dart`. Use 8 dp gaps, 14 dp card corners, thin borders and a 760 dp writing width limit as defaults. Reserve the selected accent, indigo by default, for primary actions and current state. Pair state colours with a mark, label or focus ring. Respect font choice, scale and reduced motion. Target 48 dp touch areas. Give each checkbox a spoken name and state. Support keyboard activation and visible focus without hover. Keep editor shortcuts local so typing, composition and standard selection commands work.

## Three acceptance passes

| Configuration | Pass condition |
| --- | --- |
| Android, AMOLED, 320 × 640, 200% text, TalkBack | Browse a long title, tick and undo an item, then copy. Actions announce their results, never overlap and leave the library in place. |
| Android, Light, 412 × 915, software keyboard | Create offline, type with composition, format the final line and rotate. The caret remains visible, text appears once and Back restores the prior folder. |
| Linux, Charcoal, 1440 × 900 down to 800 × 600, keyboard only | Search, open a result, jump by heading, resize and close. Focus remains visible, selections survive resizing and the same result regains focus. |

Extend the existing visual fixtures in `test/visual/review_screens_test.dart`. Verify interactions separately on Android and Linux. Check focus, clipboard contents and saved edits directly.
