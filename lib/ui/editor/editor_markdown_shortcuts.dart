import 'package:dart_quill_delta/dart_quill_delta.dart';
import 'package:flutter_quill/flutter_quill.dart';

final editorMarkdownCharacterShortcuts = [
  for (final event in [
    formatDoubleAsterisksToBold,
    formatDoubleUnderscoresToBold,
    formatAsterisksToItalic,
    formatStrikeToStrikethrough,
    formatCodeCharToInlineCode,
  ])
    event.copyWith(
      handler: (controller) {
        if (!_canConvert(controller)) return false;
        return _recordConversion(
          controller,
          () =>
              event.execute(controller) ||
              _formatBoldAtDocumentStart(event, controller),
        );
      },
    ),
];

// Use Quill's space event for dispatch. Its pinned stock handler inserts an
// extra newline and can notify the IME before the caret has been adjusted.
final editorMarkdownSpaceShortcuts = [
  for (final (event, attribute) in [
    (formatHeaderToHeaderStyle, Attribute.h1),
    (formatHeader2ToHeaderStyle, Attribute.h2),
    (formatHeader3ToHeaderStyle, Attribute.h3),
    (formatHyphenToBulletList, Attribute.ul),
    (formatOrderedNumberToList, Attribute.ol),
  ])
    event.copyWith(
      handler: (text, controller) {
        final line = text.parent;
        final start = text.documentOffset;
        if (!_canConvert(controller) ||
            line is! Line ||
            line.style.isNotEmpty ||
            line.parent is Block ||
            line.length != text.length + 1 ||
            controller.selection.extentOffset != start + text.length) {
          return false;
        }
        return _recordConversion(controller, () {
          controller.compose(
            Delta()
              ..retain(start)
              ..delete(text.length)
              ..retain(1, attribute.toJson()),
            controller.selection,
            ChangeSource.local,
          );
          return true;
        });
      },
    ),
];

bool _canConvert(QuillController controller) {
  final selection = controller.selection;
  if (controller.readOnly || !selection.isValid || !selection.isCollapsed) {
    return false;
  }
  final attributes = controller.getSelectionStyle().attributes;
  return !attributes.containsKey(Attribute.codeBlock.key) &&
      !attributes.containsKey(Attribute.inlineCode.key);
}

bool _recordConversion(QuillController controller, bool Function() convert) {
  // Quill coalesces nearby edits. Separate the conversion from the literal
  // marker already typed and from the text typed after it.
  final history = controller.document.history;
  final previousRecording = history.lastRecorded;
  history.lastRecorded = 0;
  final converted = convert();
  history.lastRecorded = converted ? 0 : previousRecording;
  return converted;
}

bool _formatBoldAtDocumentStart(
  // ignore: experimental_member_use
  CharacterShortcutEvent event,
  QuillController controller,
) {
  if (event != formatDoubleAsterisksToBold &&
      event != formatDoubleUnderscoresToBold) {
    return false;
  }

  // The pinned double-marker handler searches offsets greater than zero,
  // so it misses an opening pair at the very start of the document.
  final end = controller.selection.extentOffset;
  if (end < 4) return false;
  final marker = event.character;
  final prefix = controller.document.toPlainText().substring(0, end);
  if (!prefix.startsWith(marker * 2) || !prefix.endsWith(marker)) return false;
  final content = prefix.substring(2, end - 1);
  if (content.trim().isEmpty ||
      content.contains(marker) ||
      content.contains('\n')) {
    return false;
  }

  controller.compose(
    Delta()
      ..delete(2)
      ..retain(content.length, Attribute.bold.toJson())
      ..delete(1),
    controller.selection,
    ChangeSource.local,
  );
  return true;
}
