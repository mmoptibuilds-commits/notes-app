import '../../data/note_repository.dart' show NoteSort;

String noteSortLabel(NoteSort sort) => switch (sort) {
  NoteSort.modified => 'Last edited',
  NoteSort.created => 'Date created',
  NoteSort.title => 'Title',
};
