import 'dart:convert';

import 'package:dart_quill_delta/dart_quill_delta.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notes/app.dart';
import 'package:notes/data/app_settings.dart';
import 'package:notes/data/editor_draft.dart';
import 'package:notes/doc/checklist_projection.dart';
import 'package:notes/platform/bootstrap.dart';
import 'package:notes/ui/editor/editor_screen.dart';
import 'package:notes/ui/editor/editor_toolbar.dart';
import 'package:notes/ui/material.dart';
import 'package:notes/ui/theme/app_theme.dart';

import '../../support/screenshot.dart';

Delta sample() => Delta()
  ..insert('Weekend plan')
  ..insert('\n', {'header': 1})
  ..insert('Things to sort out before Monday, written in plain words.\n')
  ..insert('Buy oat milk')
  ..insert('\n', {'list': 'unchecked'})
  ..insert('Call the plumber')
  ..insert('\n', {'list': 'unchecked'})
  ..insert('Book train tickets', {'strike': true})
  ..insert('\n', {'list': 'checked'})
  ..insert('Renew library card')
  ..insert('\n', {'list': 'checked'})
  ..insert('print("hello")')
  ..insert('\n', {'code-block': true})
  ..insert('A quote worth keeping')
  ..insert('\n', {'blockquote': true})
  ..insert('Link text', {'link': 'https://example.org'})
  ..insert('\n');

Future<void> pumpEditor(
  WidgetTester tester,
  AppServices s, {
  String? noteId,
  PendingEditorDraft? recoveredDraft,
  Size size = const Size(412, 915),
  double textScale = 1,
  bool embedded = false,
}) async {
  await setWindow(tester, size);
  await tester.pumpWidget(
    AppScope(
      services: s,
      child: ListenableBuilder(
        listenable: s.settings,
        builder: (context, _) => MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildTheme(s.settings),
          home: Builder(
            builder: (context) {
              final editor = EditorScreen(
                noteId: noteId,
                recoveredDraft: recoveredDraft,
                embedded: embedded,
              );
              return MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(textScale)),
                child: embedded ? Scaffold(body: editor) : editor,
              );
            },
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 50));
}

void expectDialogActionsAtLeast48(WidgetTester tester) {
  final actions = find.descendant(
    of: find.byType(AlertDialog),
    matching: find.byType(TextButton),
  );
  expect(actions, findsWidgets);
  for (var i = 0; i < actions.evaluate().length; i++) {
    expect(
      tester.getSize(actions.at(i)).height,
      greaterThanOrEqualTo(48),
      reason: 'dialog action $i',
    );
  }
}

Future<void> pressControlKey(
  WidgetTester tester,
  LogicalKeyboardKey key,
) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyDownEvent(key);
  await tester.sendKeyUpEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
}

void main() {
  setUpAll(loadAppFonts);

  testWidgets(
    'shows a note with its completed section collapsed, and reopening writes nothing',
    (tester) async {
      final s = AppServices.inMemory();
      addTearDown(s.close);
      final note = s.notes.createNote(body: jsonEncode(sample().toJson()));
      final seq = s.db.currentSeq;
      await pumpEditor(tester, s, noteId: note.id);
      expect(find.text('2 completed items'), findsOneWidget);
      expect(
        find.text('Book train tickets'),
        findsNothing,
        reason: 'collapsed',
      );
      await screenshot(tester, 'editor_phone_collapsed');
      await tester.tap(find.text('2 completed items'));
      await tester.pumpAndSettle();
      expect(find.text('Book train tickets'), findsOneWidget);
      await screenshot(tester, 'editor_phone_expanded');
      await tester.pumpWidget(const SizedBox());
      expect(s.db.currentSeq, seq);
    },
  );

  testWidgets(
    'stale recovery entry stays read-only without Trash actions across layouts',
    (tester) async {
      final s = AppServices.inMemory();
      addTearDown(s.close);
      final note = s.notes.createNote(title: 'Saved active note');
      final draft = PendingEditorDraft(
        id: 'stale-visible-recovery',
        noteId: note.id,
        folderId: null,
        title: 'Unsaved text',
        body: jsonEncode((Delta()..insert('unsaved text\n')).toJson()),
        baseVv: note.contentVv.encode(),
        updatedAt: 1,
      );
      s.notes.savePendingEditorDraft(draft);
      final selectedFromList = s.notes.pendingEditorDrafts().single;
      s.notes.discardPendingEditorDraft(draft.id);

      const sizes = [
        Size(412, 915),
        Size(915, 412),
        Size(640, 480),
        Size(1280, 800),
      ];
      for (final theme in AppTheme.values) {
        s.settings.theme = theme;
        for (final size in sizes) {
          await pumpEditor(
            tester,
            s,
            recoveredDraft: selectedFromList,
            size: size,
            textScale: 1.4,
          );
          expect(
            find.textContaining('already recovered or discarded'),
            findsOneWidget,
          );
          expect(find.text('Restore'), findsNothing);
          expect(find.text('Delete forever'), findsNothing);
          expect(tester.takeException(), isNull);
          expect(
            tester.widget<TextField>(find.byType(TextField)).readOnly,
            isTrue,
          );
          await tester.pumpWidget(const SizedBox());
        }
      }
      expect(s.notes.getRecord(note.id)!.purged, isFalse);
      expect(s.notes.getNote(note.id)!.title, 'Saved active note');
      expect(s.notes.pendingEditorDrafts(), isEmpty);
    },
  );

  testWidgets('shows a reachable Review edits banner for conflict copies', (
    tester,
  ) async {
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final note = s.notes.createNote(
      title: 'Main',
      body: '[{"insert":"main\\n"}]',
    );
    final copy = s.notes.createNote(
      id: 'banner-copy',
      body: '[{"insert":"other\\n"}]',
    );
    s.db.transaction(
      () => s.notes.writeRecord(
        s.notes.getRecord(copy.id)!.copyWith(conflictOf: note.id),
      ),
    );
    await pumpEditor(tester, s, noteId: note.id);
    final banner = find.text('Review edits (1)');
    expect(banner, findsOneWidget);
    expect(
      tester.getTopLeft(banner).dy,
      lessThan(tester.getTopLeft(find.byType(QuillEditor)).dy),
    );
    expect(
      find.ancestor(of: banner, matching: find.byType(OutlinedButton)),
      findsOneWidget,
    );
  });

  testWidgets('the title field freezes with the editor during update handoff', (
    tester,
  ) async {
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final note = s.notes.createNote(title: 'Before');
    await pumpEditor(tester, s, noteId: note.id);

    await s.prepareForUpdate();
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isTrue);

    await s.abortUpdatePreparation();
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isFalse);
  });

  testWidgets(
    'ticking a checkbox moves it to the completed section; restoring brings it back',
    (tester) async {
      final s = AppServices.inMemory();
      addTearDown(s.close);
      final note = s.notes.createNote(body: jsonEncode(sample().toJson()));
      await pumpEditor(tester, s, noteId: note.id);
      expect(find.byType(QuillCheckboxPoint), findsNWidgets(2));
      await tester.tap(find.byType(QuillCheckboxPoint).first);
      await tester.pumpAndSettle();
      expect(find.byType(QuillCheckboxPoint), findsNWidgets(1));
      expect(find.text('3 completed items'), findsOneWidget);
      // Saved after the autosave delay, in place, never reordered.
      await tester.pump(const Duration(seconds: 2));
      final saved = deltaFromBody(s.notes.getNote(note.id)!.body);
      final text = saved.toList().map((o) => o.data).whereType<String>().join();
      expect(
        text.indexOf('Buy oat milk'),
        lessThan(text.indexOf('Call the plumber')),
      );
      expect(
        saved.toList().where((o) => o.attributes?['list'] == 'checked').length,
        3,
      );
      // Expand and restore one.
      await tester.tap(find.text('3 completed items'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Restore').first);
      await tester.pumpAndSettle();
      expect(find.text('2 completed items'), findsOneWidget);
      expect(find.byType(QuillCheckboxPoint), findsNWidgets(2));
      await tester.tap(find.byTooltip('Uncheck all'));
      await tester.pumpAndSettle();
      expect(find.textContaining('completed'), findsNothing);
      expect(find.byType(QuillCheckboxPoint), findsNWidgets(4));
      await tester.pumpWidget(const SizedBox());
      final after = deltaFromBody(s.notes.getNote(note.id)!.body);
      expect(
        after.toList().where((o) => o.attributes?['list'] == 'checked'),
        isEmpty,
      );
    },
  );

  testWidgets('deleting completed items offers undo', (tester) async {
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final note = s.notes.createNote(body: jsonEncode(sample().toJson()));
    await pumpEditor(tester, s, noteId: note.id);
    await tester.tap(find.byTooltip('Delete completed items'));
    await tester.pumpAndSettle();
    expect(find.textContaining('completed'), findsNothing);
    expect(find.text('Undo'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('2 completed items'), findsOneWidget);
  });

  testWidgets('link dialog actions are touch sized on Android', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final note = s.notes.createNote(
      body: jsonEncode((Delta()..insert('Link text\n')).toJson()),
    );
    s.settings.toolbar = [ToolbarItem.link];
    await pumpEditor(tester, s, noteId: note.id);
    await tester.tap(find.byTooltip('Link'));
    await tester.pumpAndSettle();
    expect(find.text('Apply'), findsOneWidget);
    expectDialogActionsAtLeast48(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('delete forever dialog actions are touch sized on Android', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final note = s.notes.createNote(title: 'Gone');
    s.notes.trash([note.id]);
    await pumpEditor(tester, s, noteId: note.id);
    await tester.tap(find.text('Delete forever'));
    await tester.pumpAndSettle();
    expectDialogActionsAtLeast48(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(s.notes.getRecord(note.id), isNotNull);
  });

  testWidgets(
    'toolbar formats the selection, and follows the toolbar setting',
    (tester) async {
      final s = AppServices.inMemory();
      addTearDown(s.close);
      final note = s.notes.createNote(
        body: jsonEncode((Delta()..insert('hello world\n')).toJson()),
      );
      s.settings.toolbar = [ToolbarItem.bold, ToolbarItem.undo];
      await pumpEditor(tester, s, noteId: note.id);
      final quill = tester
          .widget<QuillEditor>(find.byType(QuillEditor))
          .controller;
      quill.updateSelection(
        const TextSelection(baseOffset: 0, extentOffset: 5),
        ChangeSource.local,
      );
      await tester.pump();
      await tester.tap(find.byTooltip('Bold'));
      await tester.pump();
      expect(quill.document.toDelta().toList().first.attributes, {
        'bold': true,
      });
      await tester.tap(
        find.descendant(
          of: find.byType(EditorToolbar),
          matching: find.byTooltip('Undo'),
        ),
      );
      await tester.pump();
      expect(quill.document.toDelta().toList().first.attributes, isNull);
      s.settings.toolbar = [ToolbarItem.link, ToolbarItem.bold];
      await tester.pump();
      expect(find.byTooltip('Link'), findsOneWidget);
      expect(find.byTooltip('Italic'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final (platform, size, theme, embedded) in [
    (TargetPlatform.android, const Size(320, 640), AppTheme.amoled, false),
    (TargetPlatform.android, const Size(640, 320), AppTheme.light, false),
    (TargetPlatform.linux, const Size(720, 520), AppTheme.charcoal, true),
  ]) {
    testWidgets('top-bar history works at ${size.width} on ${platform.name}', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final s = AppServices.inMemory();
      addTearDown(s.close);
      s.settings.theme = theme;
      s.settings.toolbar = [ToolbarItem.bold];
      final note = s.notes.createNote(title: 'History');
      await pumpEditor(
        tester,
        s,
        noteId: note.id,
        size: size,
        embedded: embedded,
        textScale: 2,
      );
      final editor = tester.widget<QuillEditor>(find.byType(QuillEditor));
      final quill = editor.controller;
      final undo = find.widgetWithIcon(IconButton, Icons.undo_rounded);
      final redo = find.widgetWithIcon(IconButton, Icons.redo_rounded);

      void expectHistory({required bool canUndo, required bool canRedo}) {
        expect(tester.widget<IconButton>(undo).onPressed != null, canUndo);
        expect(tester.widget<IconButton>(redo).onPressed != null, canRedo);
      }

      expectHistory(canUndo: false, canRedo: false);
      if (platform == TargetPlatform.android) {
        for (final button in [undo, redo]) {
          expect(tester.getSize(button).shortestSide, greaterThanOrEqualTo(48));
        }
      }
      await tester.tap(find.byType(QuillEditor));
      await tester.pump();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'typed text\n',
          selection: TextSelection.collapsed(offset: 10),
        ),
      );
      await tester.pump();
      expect(quill.document.toPlainText(), 'typed text\n');
      expectHistory(canUndo: true, canRedo: false);

      await tester.tap(undo);
      await tester.pump();
      expect(quill.document.toPlainText(), '\n');
      expect(quill.selection, const TextSelection.collapsed(offset: 0));
      expect(editor.focusNode.hasFocus, isTrue);
      expectHistory(canUndo: false, canRedo: true);

      await tester.tap(redo);
      await tester.pump();
      expect(quill.document.toPlainText(), 'typed text\n');
      expect(quill.selection, const TextSelection.collapsed(offset: 10));
      expect(editor.focusNode.hasFocus, isTrue);
      expectHistory(canUndo: true, canRedo: false);

      await tester.tap(find.byType(TextField));
      await tester.pump();
      final title = tester.widget<TextField>(find.byType(TextField));
      final titleSelection = title.controller!.selection;
      await tester.tap(undo);
      await tester.pump();
      expect(title.focusNode!.hasFocus, isTrue);
      expect(title.controller!.selection, titleSelection);
      expectHistory(canUndo: false, canRedo: true);
      await tester.tap(redo);
      await tester.pump();
      expect(title.focusNode!.hasFocus, isTrue);
      editor.focusNode.requestFocus();
      await tester.pump();
      expect(editor.focusNode.hasFocus, isTrue);

      await pressControlKey(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expectHistory(canUndo: false, canRedo: true);
      await pressControlKey(tester, LogicalKeyboardKey.keyY);
      await tester.pump();
      expectHistory(canUndo: true, canRedo: false);
      expect(quill.document.toPlainText(), 'typed text\n');
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox());
    });
  }

  Future<void> typeInBody(WidgetTester tester, String text) async {
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: '$text\n',
        selection: TextSelection.collapsed(offset: text.length),
      ),
    );
    await tester.pump();
  }

  for (final (syntax, converted, attribute) in [
    ('# ', '\n', Attribute.h1),
    ('## ', '\n', Attribute.h2),
    ('### ', '\n', Attribute.h3),
    ('- ', '\n', Attribute.ul),
    ('1. ', '\n', Attribute.ol),
    ('*italic*', 'italic', Attribute.italic),
    ('~strike~', 'strike', Attribute.strikeThrough),
    ('`code`', 'code', Attribute.inlineCode),
    ('**bold**', 'bold', Attribute.bold),
    (' __bold__', 'bold', Attribute.bold),
  ]) {
    final platform = syntax == '# '
        ? TargetPlatform.android
        : TargetPlatform.linux;
    final prefix = syntax.substring(0, syntax.length - 1);
    final trigger = syntax[syntax.length - 1];
    final key = switch (trigger) {
      ' ' => LogicalKeyboardKey.space,
      '*' => LogicalKeyboardKey.digit8,
      '_' => LogicalKeyboardKey.minus,
      _ => LogicalKeyboardKey.backquote,
    };
    final expected = Delta()
      ..insert(syntax.startsWith(' ') ? ' ' : '')
      ..insert(converted, attribute.toJson())
      ..insert(attribute.isInline ? '\n' : '');
    testWidgets(
      'Markdown typing converts and undoes "$prefix" on ${platform.name}',
      (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final s = AppServices.inMemory();
        addTearDown(s.close);
        final note = s.notes.createNote(title: 'Shortcut');
        await pumpEditor(tester, s, noteId: note.id);
        final editor = tester.widget<QuillEditor>(find.byType(QuillEditor));
        final quill = editor.controller;
        await tester.tap(find.byType(QuillEditor));
        await tester.pump();
        await typeInBody(tester, prefix);
        expect(quill.document.toPlainText(), '$prefix\n');

        await tester.sendKeyDownEvent(key, character: trigger);
        await tester.sendKeyUpEvent(key);
        await tester.pump();
        expect(quill.document.toDelta(), expected);
        expect(editor.focusNode.hasFocus, isTrue);

        await pressControlKey(tester, LogicalKeyboardKey.keyZ);
        await tester.pump();
        expect(quill.document.toDelta(), Delta()..insert('$prefix\n'));
        expect(quill.selection, TextSelection.collapsed(offset: prefix.length));

        await pressControlKey(tester, LogicalKeyboardKey.keyY);
        await tester.pump();
        expect(quill.document.toDelta(), expected);

        if (prefix == '#') {
          await typeInBody(tester, 'Saved heading');
          await pressControlKey(tester, LogicalKeyboardKey.keyS);
          await tester.pump(const Duration(seconds: 1));
          expect(s.notes.getNote(note.id)!.preview, 'Saved heading');
          await tester.pumpWidget(const SizedBox());
          await pumpEditor(tester, s, noteId: note.id);
          final reopened = tester
              .widget<QuillEditor>(find.byType(QuillEditor))
              .controller;
          expect(
            reopened.document.toDelta(),
            Delta()
              ..insert('Saved heading')
              ..insert('\n', {'header': 1}),
          );
        }
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('Markdown typing stays in the editable note body', (
    tester,
  ) async {
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final note = s.notes.createNote(
      body: jsonEncode((Delta()..insert('#\n')).toJson()),
    );
    s.settings.toolbar = [ToolbarItem.link];
    await pumpEditor(tester, s, noteId: note.id);
    final quill = tester
        .widget<QuillEditor>(find.byType(QuillEditor))
        .controller;

    final title = find.byType(TextField);
    await tester.enterText(title, '# ');
    expect(tester.widget<TextField>(title).controller!.text, '# ');
    await tester.pump(const Duration(seconds: 1));
    expect(quill.document.toDelta(), Delta()..insert('#\n'));

    await tester.tap(find.byType(QuillEditor));
    await tester.pump();
    await typeInBody(tester, '#');
    await tester.tap(find.byTooltip('Link'));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space, character: ' ');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    expect(quill.document.toDelta(), Delta()..insert('#\n'));
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(QuillEditor));
    quill.updateSelection(
      const TextSelection.collapsed(offset: 0),
      ChangeSource.local,
    );
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space, character: ' ');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    expect(quill.document.toDelta(), Delta()..insert('#\n'));

    await tester.pumpWidget(const SizedBox());
    s.notes.trash([note.id]);
    await pumpEditor(tester, s, noteId: note.id);
    final readOnlyEditor = tester.widget<QuillEditor>(find.byType(QuillEditor));
    readOnlyEditor.focusNode.requestFocus();
    readOnlyEditor.controller.moveCursorToEnd();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space, character: ' ');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    expect(
      readOnlyEditor.controller.document.toDelta(),
      Delta()..insert('#\n'),
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Markdown typing leaves code and selected text alone', (
    tester,
  ) async {
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final body = Delta()
      ..insert('*literal')
      ..insert('\n', {'code-block': true})
      ..insert('*selected\n');
    final note = s.notes.createNote(body: jsonEncode(body.toJson()));
    await pumpEditor(tester, s, noteId: note.id);
    final editor = tester.widget<QuillEditor>(find.byType(QuillEditor));
    editor.focusNode.requestFocus();
    await tester.pump();

    for (final selection in [
      const TextSelection.collapsed(offset: 8),
      const TextSelection(baseOffset: 10, extentOffset: 18),
    ]) {
      editor.controller.updateSelection(selection, ChangeSource.local);
      await tester.pump();
      final handled = await tester.sendKeyDownEvent(
        LogicalKeyboardKey.digit8,
        character: '*',
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.digit8);
      expect(handled, isFalse);
      expect(editor.controller.document.toDelta(), body);
      expect(editor.controller.selection, selection);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a note in Trash is read-only with restore and delete-forever', (
    tester,
  ) async {
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final note = s.notes.createNote(
      title: 'Old',
      body: jsonEncode((Delta()..insert('gone\n')).toJson()),
    );
    s.notes.trash([note.id]);
    await pumpEditor(tester, s, noteId: note.id);
    expect(find.text('This note is in Trash'), findsOneWidget);
    expect(
      find.byTooltip('Bold'),
      findsNothing,
      reason: 'no toolbar while read-only',
    );
    await tester.tap(find.text('Restore'));
    await tester.pumpAndSettle();
    expect(find.text('This note is in Trash'), findsNothing);
    expect(find.byTooltip('Bold'), findsOneWidget);
    expect(s.notes.getNote(note.id)!.isTrashed, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a new note appears in the library only after real content', (
    tester,
  ) async {
    final s = AppServices.inMemory();
    addTearDown(s.close);
    await pumpEditor(tester, s);
    await tester.pump(const Duration(seconds: 2));
    expect(s.notes.counts().active, 0);
    final quill = tester
        .widget<QuillEditor>(find.byType(QuillEditor))
        .controller;
    quill.replaceText(
      0,
      0,
      'first thought',
      const TextSelection.collapsed(offset: 13),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(s.notes.listNotes().single.preview, 'first thought');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'copy as Markdown puts the whole note, completed items included, on the clipboard',
    (tester) async {
      final s = AppServices.inMemory();
      addTearDown(s.close);
      final note = s.notes.createNote(
        title: 'Weekend plan',
        body: jsonEncode(sample().toJson()),
      );
      await pumpEditor(tester, s, noteId: note.id);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy as Markdown'));
      await tester.pumpAndSettle();
      expect(copied, startsWith('# Weekend plan\n\n'));
      expect(copied, contains('- [ ] Buy oat milk'));
      expect(
        copied,
        contains('- [x] ~~Book train tickets~~'),
        reason: 'the legacy strike-through is kept',
      );
      expect(copied, contains('- [x] Renew library card'));
      expect(copied, contains('[Link text](https://example.org)'));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Ctrl+C copies selected editor text without changing the note', (
    tester,
  ) async {
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final note = s.notes.createNote(
      title: 'Clipboard',
      body: jsonEncode((Delta()..insert('copy this text\n')).toJson()),
    );
    await pumpEditor(tester, s, noteId: note.id);
    final quill = tester
        .widget<QuillEditor>(find.byType(QuillEditor))
        .controller;
    quill.updateSelection(
      const TextSelection(baseOffset: 0, extentOffset: 9),
      ChangeSource.local,
    );
    await tester.pump();
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await tester.tap(find.byType(QuillEditor));
    quill.updateSelection(
      const TextSelection(baseOffset: 0, extentOffset: 9),
      ChangeSource.local,
    );
    await tester.pump();
    await pressControlKey(tester, LogicalKeyboardKey.keyC);
    await tester.pumpAndSettle();

    expect(copied, 'copy this');
    expect(quill.document.toPlainText(), 'copy this text\n');
    expect(s.notes.getNote(note.id)!.preview, 'copy this text');
  });

  testWidgets('Ctrl+X copies, removes and persists selected editor text', (
    tester,
  ) async {
    final s = AppServices.inMemory();
    addTearDown(s.close);
    final note = s.notes.createNote(
      title: 'Clipboard',
      body: jsonEncode((Delta()..insert('cut this text\n')).toJson()),
    );
    await pumpEditor(tester, s, noteId: note.id);
    final quill = tester
        .widget<QuillEditor>(find.byType(QuillEditor))
        .controller;
    await tester.tap(find.byType(QuillEditor));
    quill.updateSelection(
      const TextSelection(baseOffset: 0, extentOffset: 8),
      ChangeSource.local,
    );
    await tester.pump();
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await pressControlKey(tester, LogicalKeyboardKey.keyX);
    await tester.pumpAndSettle();
    expect(copied, 'cut this');
    expect(quill.document.toPlainText(), ' text\n');

    await tester.pump(const Duration(seconds: 1));
    expect(s.notes.getNote(note.id)!.preview, ' text');
  });

  testWidgets(
    'Ctrl+C and Ctrl+X with no selection leave clipboard and note alone',
    (tester) async {
      final s = AppServices.inMemory();
      addTearDown(s.close);
      final note = s.notes.createNote(
        title: 'Clipboard',
        body: jsonEncode((Delta()..insert('leave this intact\n')).toJson()),
      );
      await pumpEditor(tester, s, noteId: note.id);
      final quill = tester
          .widget<QuillEditor>(find.byType(QuillEditor))
          .controller;
      await tester.tap(find.byType(QuillEditor));
      quill.updateSelection(
        const TextSelection.collapsed(offset: 0),
        ChangeSource.local,
      );
      await tester.pump();
      var clipboardWrites = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') clipboardWrites++;
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await pressControlKey(tester, LogicalKeyboardKey.keyC);
      await tester.pumpAndSettle();
      expect(clipboardWrites, 0);
      expect(quill.document.toPlainText(), 'leave this intact\n');
      expect(s.notes.getNote(note.id)!.preview, 'leave this intact');

      await pressControlKey(tester, LogicalKeyboardKey.keyX);
      await tester.pumpAndSettle();
      expect(clipboardWrites, 0);
      expect(quill.document.toPlainText(), 'leave this intact\n');
      expect(s.notes.getNote(note.id)!.preview, 'leave this intact');
    },
  );

  for (final (theme, name) in [
    (AppTheme.light, 'light'),
    (AppTheme.charcoal, 'charcoal'),
  ]) {
    testWidgets('desktop screenshot, $name', (tester) async {
      final s = AppServices.inMemory();
      addTearDown(s.close);
      s.settings.theme = theme;
      final note = s.notes.createNote(
        title: 'Weekend plan',
        body: jsonEncode(sample().toJson()),
      );
      await pumpEditor(tester, s, noteId: note.id, size: const Size(1280, 800));
      await screenshot(tester, 'editor_desktop_$name');
      await tester.pumpWidget(const SizedBox());
    });
  }
}
