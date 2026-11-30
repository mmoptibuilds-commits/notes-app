import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../core/ids.dart';
import '../../data/note_repository.dart';
import '../../data/models.dart';
import '../../importer/notes_export.dart';
import '../../platform/cloud_login.dart';
import 'cloud_api.dart';
import 'cloud_sync_engine.dart';
import 'record_digest.dart';

enum CloudPhase {
  unavailable,
  off,
  signedOut,
  signedIn,
  uploading,
  libraryMissing,
  ready,
  paused,
}

class CloudStatus {
  const CloudStatus({
    required this.phase,
    this.syncing = false,
    this.lastSyncAt,
    this.lastError,
    this.pendingRows = 0,
    this.uploadProgress = const CloudSyncProgress(),
    this.joinProgress = const CloudSyncProgress(),
    this.needsAttention = false,
    this.oversizedRows = 0,
    this.oversizedAttachments = 0,
    this.quarantinedRows = 0,
  });
  final CloudPhase phase;
  final bool syncing;
  final DateTime? lastSyncAt;
  final String? lastError;
  final int pendingRows;
  final CloudSyncProgress uploadProgress, joinProgress;
  final bool needsAttention;
  final int oversizedRows, oversizedAttachments, quarantinedRows;
}

/// After a local save the push waits for this long without another save.
const cloudSaveDelay = Duration(seconds: 2);

/// A run of saves is pushed at the latest this long after the first.
const cloudSaveMaxWait = Duration(seconds: 10);

/// Head poll interval while the window is visible and while it is not. The poll
/// is one small request to the Durable Object (never to Neon).
const cloudPollVisible = Duration(seconds: 10);
const cloudPollHidden = Duration(seconds: 30);
const _cloudLibraryMismatchMeta = 'cloud.library_mismatch';
const _cloudLibraryMissingMeta = 'cloud.library_missing';
const _cloudUploadPreviousPhaseMeta = 'cloud.upload_previous_phase';

typedef CloudTimerFactory = Timer Function(Duration, void Function());
typedef CloudPeriodicTimerFactory = Timer Function(Duration, void Function());

class VerifiedBackup {
  const VerifiedBackup(this.path, this.notes, this.folders, this.attachments);
  final String path;
  final int notes, folders, attachments;
}

class CloudBackupException implements Exception {
  const CloudBackupException(this.message);
  final String message;
  @override
  String toString() => message;
}

bool _sameMap(Map<String, String> a, Map<String, String> b) =>
    a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

class JoinReport {
  const JoinReport({
    required this.identical,
    required this.onlyHere,
    required this.onlyThere,
    required this.differing,
    required this.missingAttachments,
    required this.folderReferenceErrors,
  });
  final int identical,
      onlyHere,
      onlyThere,
      differing,
      missingAttachments,
      folderReferenceErrors;
  bool get exact =>
      onlyHere == 0 &&
      onlyThere == 0 &&
      differing == 0 &&
      missingAttachments == 0 &&
      folderReferenceErrors == 0;
}

class CloudRelinkReport {
  const CloudRelinkReport({
    required this.previousLibraryId,
    required this.libraryId,
    required this.seq,
    required this.libraryReady,
    required this.matchingRows,
    required this.pendingEdits,
    required this.localOnlyRows,
    required this.unresolvedRows,
    required this.unavailableAttachments,
  });
  final String previousLibraryId, libraryId;
  final int seq;
  final bool libraryReady;
  final int matchingRows,
      pendingEdits,
      localOnlyRows,
      unresolvedRows,
      unavailableAttachments;
  bool get compatible =>
      libraryReady && unresolvedRows == 0 && unavailableAttachments == 0;
}

typedef _CloudRelinkLocal = ({int seq, Object record, String digest});

class _CloudRelinkInspection {
  const _CloudRelinkInspection({
    required this.report,
    required this.library,
    required this.local,
    required this.remote,
    required this.exactRows,
    required this.pendingRows,
    required this.pendingSeqs,
  });
  final CloudRelinkReport report;
  final CloudLibraryInfo library;
  final Map<String, _CloudRelinkLocal> local;
  final Map<String, CloudManifestItem> remote;
  final Set<String> exactRows;
  final Set<String> pendingRows;
  final Set<int> pendingSeqs;
}

/// Cloud sync surface for the UI: [status], [signIn], [signOut], [setEnabled],
/// [libraryInfo], [createVerifiedBackup], [uploadLibrary], [inspectForJoin],
/// [join], [syncNow], [devices], [revokeDevice], and [localSummary]. Status
/// contains the phase, syncing flag, last sync/error, pending count, upload and
/// join progress, and attention state. Account identifiers and email are never
/// retained. Sync errors never affect local saves.
class CloudService extends ChangeNotifier {
  CloudService({
    required this.repo,
    required this.api,
    required this.sessions,
    required this.dataDir,
    required this.deviceName,
    required this.loginLauncher,
    required this.unavailable,
    DateTime Function()? clock,
    CloudTimerFactory? timerFactory,
    CloudPeriodicTimerFactory? periodicTimerFactory,
    bool Function()? platformIsAndroid,
  }) : clock = clock ?? DateTime.now,
       timerFactory = timerFactory ?? Timer.new,
       periodicTimerFactory =
           periodicTimerFactory ??
           ((duration, callback) =>
               Timer.periodic(duration, (_) => callback())),
       platformIsAndroid = platformIsAndroid ?? (() => Platform.isAndroid),
       engine = CloudSyncEngine(repo, api) {
    _enabled =
        repo.db.getMeta('cloud.enabled') == 'on' ||
        (repo.db.getMeta('cloud.enabled') == null &&
            repo.db.getMeta('cloud.state') == 'on');
    final savedSync = int.tryParse(repo.db.getMeta('cloud.last_sync_at') ?? '');
    if (savedSync != null) {
      _lastSync = DateTime.fromMillisecondsSinceEpoch(savedSync);
    }
    engine.progress = CloudSyncProgress(
      uploaded:
          int.tryParse(repo.db.getMeta('cloud.upload_progress') ?? '') ?? 0,
      total: _pendingCount,
    );
    _joinProgress = CloudSyncProgress(
      uploaded: int.tryParse(repo.db.getMeta('cloud.join_progress') ?? '') ?? 0,
    );
  }
  final NoteRepository repo;
  final CloudApi api;
  final CloudSessionStore sessions;
  final String dataDir, deviceName;
  final CloudLoginLauncher? loginLauncher;
  final bool unavailable;
  final CloudSyncEngine engine;
  final DateTime Function() clock;
  final CloudTimerFactory timerFactory;
  final CloudPeriodicTimerFactory periodicTimerFactory;
  final bool Function() platformIsAndroid;
  Timer? _poll, _debounce, _retry;
  DateTime? _retryAt;
  Duration? _pollEvery;
  // True while the window is visible (focused or not); minimised or
  // backgrounded apps poll less often.
  bool _visible = true;
  // The first unsynced local edit, for the debounce's maximum wait.
  DateTime? _pendingSince;
  bool _unsyncedEdit = false;
  int _failures = 0;
  DateTime? _lastNeonBackstop;
  bool _running = false, _syncing = false, _enabled = false, _uploading = false;
  bool _syncAgain = false, _manualSyncAgain = false;
  Completer<void>? _syncCompleter;
  bool _signedIn = false;
  DateTime? _lastSync;
  String? _lastError;
  CloudSyncProgress _joinProgress = const CloudSyncProgress();
  bool _needsAttention = false;
  bool _libraryMismatch = false;
  bool _libraryMissing = false;
  bool get needsRelink =>
      _libraryMismatch || repo.db.getMeta(_cloudLibraryMismatchMeta) == 'on';
  bool get libraryMissing =>
      _libraryMissing || repo.db.getMeta(_cloudLibraryMissingMeta) == 'on';
  bool get _uploadRecoveryPending =>
      repo.db.getMeta('cloud.phase') == 'uploading' && _signedIn;

  void _recordLibraryMissing({bool linked = true}) {
    _libraryMissing = linked;
    _libraryMismatch = false;
    _lastError = linked
        ? 'The linked cloud library is missing.'
        : 'No cloud library is available to resume.';
    _needsAttention = linked;
    _retryAt = null;
    _retry?.cancel();
    _retry = null;
    repo.db.transaction(() {
      repo.db.setMeta(_cloudLibraryMismatchMeta, 'off');
      repo.db.setMeta(_cloudLibraryMissingMeta, linked ? 'on' : 'off');
    });
  }

  void _recordLibraryMismatch() {
    _libraryMismatch = true;
    _libraryMissing = false;
    _lastError =
        'The linked cloud library has changed. Re-link before syncing.';
    _needsAttention = true;
    _retryAt = null;
    _retry?.cancel();
    _retry = null;
    repo.db.transaction(() {
      repo.db.setMeta(_cloudLibraryMismatchMeta, 'on');
      repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
    });
  }

  bool get active =>
      !unavailable &&
      _signedIn &&
      _enabled &&
      repo.db.getMeta('cloud.library_id') != null;
  CloudPhase get phase {
    if (unavailable) return CloudPhase.unavailable;
    if (!_signedIn) {
      if (_enabled) return CloudPhase.signedOut;
      return repo.db.getMeta('cloud.phase') == 'signedOut'
          ? CloudPhase.signedOut
          : CloudPhase.off;
    }
    if (_uploading) return CloudPhase.uploading;
    if (libraryMissing) return CloudPhase.libraryMissing;
    if (!_enabled) return CloudPhase.paused;
    if (repo.db.getMeta('cloud.phase') == 'uploading') {
      return CloudPhase.uploading;
    }
    if (repo.db.getMeta('cloud.library_id') == null) {
      return CloudPhase.signedIn;
    }
    return _lastSync == null ? CloudPhase.signedIn : CloudPhase.ready;
  }

  CloudStatus get status {
    final oversizedRows = engine.oversizedRows.length;
    final quarantinedRows = engine.quarantinedRows;
    return CloudStatus(
      phase: phase,
      syncing: _syncing,
      lastSyncAt: _lastSync,
      lastError:
          _lastError ??
          (libraryMissing
              ? 'The linked cloud library is missing.'
              : _recordIssueMessage(oversizedRows, quarantinedRows)),
      pendingRows: _pendingCount,
      uploadProgress: engine.progress,
      joinProgress: _joinProgress,
      needsAttention:
          _needsAttention ||
          libraryMissing ||
          oversizedRows > 0 ||
          quarantinedRows > 0,
      oversizedRows: oversizedRows,
      oversizedAttachments: engine.oversizedAttachments.length,
      quarantinedRows: quarantinedRows,
    );
  }

  int get _pendingCount => repo
      .cloudRecordsSince(
        int.tryParse(repo.db.getMeta('cloud.push_seq') ?? '') ?? 0,
        limit: 10000,
      )
      .length;

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    repo.db.transaction(() {
      repo.db.setMeta('cloud.enabled', value ? 'on' : 'off');
      repo.db.setMeta(
        'cloud.phase',
        value ? (_signedIn ? 'signedIn' : 'signedOut') : 'paused',
      );
    });
    if (value) {
      await start();
    } else {
      await stop();
    }
    notifyListeners();
  }

  Future<void> signIn() async {
    if (unavailable) {
      throw const CloudApiException(
        CloudErrorKind.network,
        'Cloud sync is unavailable in this build.',
      );
    }
    final launcher = loginLauncher;
    if (launcher == null) {
      throw const CloudApiException(
        CloudErrorKind.network,
        'Sign-in is unavailable on this platform.',
      );
    }
    final verifier = _base64Url(randomBytes(32));
    final challenge = _base64Url(sha256.convert(utf8.encode(verifier)).bytes);
    final state = _base64Url(randomBytes(24));
    final result = await launcher.login(
      (redirect) => Uri.parse('$_baseUrl/v1/auth/start').replace(
        queryParameters: {
          'challenge': challenge,
          'redirect': redirect,
          'state': state,
          'name': deviceName,
        },
      ),
    );
    if (result.state != state) {
      throw const CloudApiException(
        CloudErrorKind.malformed,
        'Sign-in state did not match.',
      );
    }
    await api.authToken(result.code, verifier);
    _signedIn = true;
    repo.db.transaction(() => repo.db.setMeta('cloud.phase', 'signedIn'));
    notifyListeners();
  }

  String get _baseUrl =>
      api is HttpCloudApi ? (api as HttpCloudApi).baseUrl.toString() : '';

  Future<void> signOut() async {
    try {
      await api.logout();
    } on Object {
      // A failed logout still clears local credentials below.
    }
    await sessions.write(null);
    _signedIn = false;
    await stop();
    repo.db.transaction(() {
      repo.db.setMeta('cloud.phase', 'signedOut');
      repo.db.setMeta('cloud.enabled', 'off');
      repo.db.setMeta(_cloudLibraryMismatchMeta, 'off');
      repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
    });
    _enabled = false;
    _libraryMismatch = false;
    _libraryMissing = false;
    notifyListeners();
  }

  Future<Map<String, Object?>> devices() => api.devices();
  Future<void> revokeDevice(String id) => api.revokeDevice(id);

  /// Counts only; safe for the upload confirmation screen.
  Map<String, int> localSummary() => {
    'notes':
        (repo.db.select('SELECT count(*) AS n FROM notes').first['n'] as int),
    'folders':
        (repo.db.select('SELECT count(*) AS n FROM folders').first['n'] as int),
    'images':
        (repo.db
                .select(
                  'SELECT count(*) AS n FROM attachments WHERE data IS NOT NULL',
                )
                .first['n']
            as int),
    'bytes':
        (repo.db
                .select(
                  'SELECT coalesce(sum(size),0) AS n FROM attachments WHERE data IS NOT NULL',
                )
                .first['n']
            as int),
  };

  String _fallbackUploadPreviousPhase() {
    if (repo.db.getMeta('cloud.library_id') != null &&
        repo.db.getMeta('cloud.last_sync_at') != null) {
      return 'ready';
    }
    return repo.db.getMeta('cloud.enabled') == 'off' ? 'paused' : 'signedIn';
  }

  String _uploadPreviousPhase() {
    final saved = repo.db.getMeta(_cloudUploadPreviousPhaseMeta);
    if (saved != null && saved != 'uploading') return saved;
    return _fallbackUploadPreviousPhase();
  }

  void _restoreUploadPhaseInTransaction(String previousPhase) {
    repo.db.setMeta('cloud.phase', previousPhase);
    repo.db.execute('DELETE FROM local_meta WHERE key = ?', [
      _cloudUploadPreviousPhaseMeta,
    ]);
  }

  Future<CloudLibraryInfo> libraryInfo() => api.library();

  static const _blobCheckBatchSize = 100;

  Future<({Set<String> missing, Map<String, int> partial})>
  _checkBlobsInBatches(
    Iterable<String> hashes, {
    Map<String, int> expectedSizes = const {},
  }) async {
    final unique = hashes.toSet().toList();
    final requested = unique.toSet();
    final missing = <String>{};
    final partial = <String, int>{};
    for (var start = 0; start < unique.length; start += _blobCheckBatchSize) {
      final batch = unique.skip(start).take(_blobCheckBatchSize).toList();
      final batchSet = batch.toSet();
      late final ({Set<String> missing, Map<String, int> partial}) result;
      try {
        result = await api.checkBlobs(batch);
      } on TypeError {
        throw const CloudApiException(
          CloudErrorKind.malformed,
          'Cloud returned invalid attachment check results.',
        );
      }
      if (!batchSet.containsAll(result.missing) ||
          !batchSet.containsAll(result.partial.keys) ||
          result.missing.any(result.partial.containsKey)) {
        throw const CloudApiException(
          CloudErrorKind.malformed,
          'Cloud returned invalid attachment check results.',
        );
      }
      for (final entry in result.partial.entries) {
        final size = expectedSizes[entry.key];
        if (entry.value < 0 ||
            (size == null
                ? entry.value >= 20 * 1024 * 1024
                : entry.value >= size)) {
          throw const CloudApiException(
            CloudErrorKind.malformed,
            'Cloud returned an invalid attachment upload offset.',
          );
        }
      }
      missing.addAll(result.missing);
      partial.addAll(result.partial);
    }
    if (!requested.containsAll(missing) ||
        !requested.containsAll(partial.keys)) {
      throw const CloudApiException(
        CloudErrorKind.malformed,
        'Cloud returned invalid attachment check results.',
      );
    }
    return (missing: missing, partial: partial);
  }

  Future<Map<String, CloudManifestItem>> _readManifest() async {
    final remote = <String, CloudManifestItem>{};
    String? after;
    var pages = 0;
    while (true) {
      final page = await api.manifest(after: after);
      if (++pages > 10000 ||
          page.items.length > 500 ||
          remote.length + page.items.length > 100000 ||
          (page.more && (page.next.isEmpty || page.next == after)) ||
          (page.items.isNotEmpty &&
              page.next != '${page.items.last.kind}:${page.items.last.id}')) {
        throw const CloudApiException(
          CloudErrorKind.malformed,
          'Cloud manifest is too large.',
        );
      }
      var previous = after ?? '';
      for (final item in page.items) {
        final key = '${item.kind}:${item.id}';
        if ((item.kind != 'note' && item.kind != 'folder') ||
            !isCloudV1Id(item.id) ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(item.digest) ||
            item.rev < 1 ||
            item.rev > 2147483647 ||
            key.compareTo(previous) <= 0 ||
            remote.containsKey(key)) {
          throw const CloudApiException(
            CloudErrorKind.malformed,
            'Cloud manifest is invalid.',
          );
        }
        remote[key] = item;
        previous = key;
      }
      if (!page.more) return remote;
      after = page.next;
    }
  }

  Future<void> _verifyExistingUpload(
    CloudLibraryInfo library,
    List<({int seq, String kind, Object record})> records,
  ) async {
    final local = {
      for (final record in records)
        '${record.kind}:${cloudRecordJson(record.record)['id']}': recordDigest(
          record.record,
        ),
    };
    final remote = await _readManifest();
    if (remote.entries.any((entry) => local[entry.key] != entry.value.digest)) {
      throw const CloudApiException(
        CloudErrorKind.conflict,
        'The cloud upload does not match this verified backup. Resolve the differences before resuming.',
      );
    }
    final current = await api.library();
    if (current.libraryId != library.libraryId ||
        current.state != library.state ||
        current.seq != library.seq ||
        current.uploaderDeviceId != library.uploaderDeviceId) {
      throw const CloudApiException(
        CloudErrorKind.conflict,
        'The cloud upload changed during verification. Check it again before resuming.',
      );
    }
  }

  Future<VerifiedBackup> createVerifiedBackup() async {
    final json = repo.db.transaction(() => exportAll(repo));
    final parsed = parseExport(json);
    if (parsed.notes.length != repo.db.select('SELECT id FROM notes').length ||
        parsed.folders.length !=
            repo.db.select('SELECT id FROM folders').length ||
        parsed.attachments.length !=
            repo.db
                .select('SELECT hash FROM attachments WHERE data IS NOT NULL')
                .length) {
      throw StateError('Backup verification failed.');
    }
    for (final n in parsed.notes) {
      final current = repo.getRecord(n.id);
      if (current == null || recordDigest(current) != recordDigest(n)) {
        throw StateError('Backup verification failed.');
      }
    }
    for (final f in parsed.folders) {
      final current = repo.getFolderRecord(f.id);
      if (current == null || recordDigest(current) != recordDigest(f)) {
        throw StateError('Backup verification failed.');
      }
    }
    for (final a in parsed.attachments) {
      final stored = repo.attachmentBytes(a.hash);
      if (sha256.convert(a.data).toString() != a.hash ||
          stored == null ||
          sha256.convert(stored).toString() != a.hash) {
        throw const CloudBackupException('Backup verification failed.');
      }
    }
    final dir = Directory(p.join(dataDir, 'backups'));
    await dir.create(recursive: true);
    final file = File(
      p.join(
        dir.path,
        'cloud-${clock().toUtc().millisecondsSinceEpoch}.notes-export',
      ),
    );
    final tmp = File('${file.path}.tmp');
    try {
      await tmp.writeAsString(json, flush: true);
      await tmp.rename(file.path);
      final read = parseExport(await file.readAsString());
      final expectedNotes = {
        for (final n in parsed.notes) n.id: recordDigest(n),
      };
      final expectedFolders = {
        for (final f in parsed.folders) f.id: recordDigest(f),
      };
      final actualNotes = {for (final n in read.notes) n.id: recordDigest(n)};
      final actualFolders = {
        for (final f in read.folders) f.id: recordDigest(f),
      };
      final expectedAttachments = {
        for (final a in parsed.attachments)
          a.hash: sha256.convert(a.data).toString(),
      };
      final actualAttachments = {
        for (final a in read.attachments)
          a.hash: sha256.convert(a.data).toString(),
      };
      if (!_sameMap(expectedNotes, actualNotes) ||
          !_sameMap(expectedFolders, actualFolders) ||
          !_sameMap(expectedAttachments, actualAttachments)) {
        await file.delete();
        throw const CloudBackupException(
          'Backup verification failed after writing.',
        );
      }
      // Directory fsync is not available through dart:io on every platform.
    } on Object {
      if (await tmp.exists()) await tmp.delete();
      if (await file.exists()) await file.delete();
      rethrow;
    }
    return VerifiedBackup(
      file.path,
      parsed.notes.length,
      parsed.folders.length,
      parsed.attachments.length,
    );
  }

  Future<void> uploadLibrary(
    VerifiedBackup backup, {
    void Function(CloudSyncProgress)? onProgress,
    bool reuploadMissingLibrary = false,
  }) async {
    if (!File(backup.path).existsSync()) {
      throw StateError('A verified backup is required.');
    }
    final retryAt = _retryAt;
    if (retryAt != null && clock().isBefore(retryAt)) {
      throw CloudApiException(
        CloudErrorKind.rateLimited,
        'Cloud asked Notes to wait before trying again.',
        retryAfter: retryAt.difference(clock()),
      );
    }
    if (retryAt != null) {
      _retryAt = null;
      _retry?.cancel();
      _retry = null;
    }
    if (libraryMissing &&
        repo.db.getMeta('cloud.library_id') != null &&
        !reuploadMissingLibrary) {
      throw StateError('Confirm a re-upload to create a new cloud library.');
    }
    final storedPhase = repo.db.getMeta('cloud.phase') ?? 'signedIn';
    final resumingUpload = storedPhase == 'uploading';
    final previousPhase = resumingUpload ? _uploadPreviousPhase() : storedPhase;
    var linkedLibraryMissing =
        repo.db.getMeta('cloud.library_id') != null &&
        libraryMissing &&
        reuploadMissingLibrary;
    final snapshot = repo.db.transaction(
      () => (
        seq: repo.db.currentSeq,
        export: exportAll(repo, now: clock()),
        records: repo.cloudRecordsSince(0, limit: 1000000),
        missingAttachments: repo.db.select('''
        SELECT DISTINCT na.hash FROM note_attachments na
        LEFT JOIN attachments a ON a.hash=na.hash
        WHERE a.data IS NULL
      '''),
      ),
    );
    if (snapshot.missingAttachments.isNotEmpty) {
      throw const CloudBackupException(
        'Some note attachments are missing locally.',
      );
    }
    final currentSnapshot = parseExport(snapshot.export);
    final verified = parseExport(await File(backup.path).readAsString());
    if (verified.notes.length != backup.notes ||
        verified.folders.length != backup.folders ||
        verified.attachments.length != backup.attachments) {
      throw StateError('The verified backup has changed.');
    }
    final backupNotes = {for (final n in verified.notes) n.id: recordDigest(n)};
    final snapshotNotes = {
      for (final n in currentSnapshot.notes) n.id: recordDigest(n),
    };
    final backupFolders = {
      for (final f in verified.folders) f.id: recordDigest(f),
    };
    final snapshotFolders = {
      for (final f in currentSnapshot.folders) f.id: recordDigest(f),
    };
    final backupAttachments = {
      for (final a in verified.attachments)
        a.hash: sha256.convert(a.data).toString(),
    };
    final snapshotAttachments = {
      for (final a in currentSnapshot.attachments)
        a.hash: sha256.convert(a.data).toString(),
    };
    if (!_sameMap(backupNotes, snapshotNotes) ||
        !_sameMap(backupFolders, snapshotFolders) ||
        !_sameMap(backupAttachments, snapshotAttachments)) {
      throw const CloudBackupException(
        'The library changed after backup verification.',
      );
    }
    _uploading = true;
    engine.resume();
    repo.db.transaction(() {
      if (!resumingUpload) {
        repo.db.setMeta(_cloudUploadPreviousPhaseMeta, previousPhase);
      }
      repo.db.setMeta('cloud.phase', 'uploading');
    });
    if (!resumingUpload) {
      repo.db.transaction(() => repo.db.setMeta('cloud.upload_progress', '0'));
      engine.progress = CloudSyncProgress(total: _pendingCount);
    }
    notifyListeners();
    try {
      final session = await sessions.read();
      if (session == null) {
        throw const CloudApiException(
          CloudErrorKind.unauthorized,
          'You are signed out of cloud sync.',
        );
      }
      _signedIn = true;
      final linkedLibraryId = repo.db.getMeta('cloud.library_id');
      CloudLibraryInfo? existing;
      if (linkedLibraryId != null) {
        try {
          existing = await api.library();
        } on CloudApiException catch (e) {
          if (e.kind != CloudErrorKind.libraryMissing) rethrow;
          _recordLibraryMissing();
          if (!reuploadMissingLibrary) {
            throw const CloudApiException(
              CloudErrorKind.libraryMissing,
              'The linked cloud library is missing. Confirm a re-upload to create a new one.',
            );
          }
          linkedLibraryMissing = true;
        }
      }
      if (existing == null) {
        try {
          final init = await api.initLibrary();
          if (init['deviceId'] != session.deviceId) {
            throw const CloudApiException(
              CloudErrorKind.unauthorized,
              'Cloud did not recognize this signed-in device.',
            );
          }
          if (init['libraryId'] is! String) {
            throw const CloudApiException(
              CloudErrorKind.malformed,
              'Cloud returned an invalid upload response.',
            );
          }
          existing = CloudLibraryInfo(
            libraryId: init['libraryId'] as String,
            state: 'uploading',
            seq: 0,
            notes: 0,
            folders: 0,
            blobs: 0,
            uploaderDeviceId: session.deviceId,
          );
        } on CloudApiException catch (e) {
          if (e.kind != CloudErrorKind.conflict &&
              e.kind != CloudErrorKind.libraryMismatch &&
              e.kind != CloudErrorKind.libraryUploading) {
            rethrow;
          }
          existing = await api.library();
        }
      }
      var uploadLibrary = existing;
      if (linkedLibraryId != null &&
          uploadLibrary.libraryId != linkedLibraryId &&
          !linkedLibraryMissing) {
        _libraryMismatch = true;
        _libraryMissing = false;
        _lastError = 'The linked cloud library has changed.';
        _needsAttention = true;
        repo.db.transaction(() {
          _restoreUploadPhaseInTransaction(previousPhase);
          repo.db.setMeta(_cloudLibraryMismatchMeta, 'on');
          repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
        });
        await stop();
        throw const CloudApiException(
          CloudErrorKind.libraryMismatch,
          'The linked cloud library has changed. Re-link before uploading.',
        );
      }
      if (uploadLibrary.state == 'ready') {
        if (linkedLibraryId == null ||
            uploadLibrary.libraryId != linkedLibraryId) {
          repo.db.transaction(
            () => _restoreUploadPhaseInTransaction(previousPhase),
          );
          throw const CloudApiException(
            CloudErrorKind.libraryMismatch,
            'A ready cloud library must be checked before linking or uploading.',
          );
        }
        if (uploadLibrary.uploaderDeviceId != session.deviceId) {
          throw const CloudApiException(
            CloudErrorKind.libraryMismatch,
            'A ready cloud library cannot transfer upload ownership.',
          );
        }
        repo.db.transaction(() {
          repo.db.setMeta('cloud.library_id', uploadLibrary.libraryId);
          repo.db.setMeta('cloud.phase', 'ready');
          repo.db.setMeta(_cloudLibraryMismatchMeta, 'off');
          repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
          repo.db.execute('DELETE FROM local_meta WHERE key = ?', [
            _cloudUploadPreviousPhaseMeta,
          ]);
          repo.db.setMeta('cloud.enabled', 'on');
        });
        _libraryMismatch = false;
        _libraryMissing = false;
        _lastSync = clock();
        _lastError = null;
        _needsAttention = false;
        _enabled = true;
        await start();
        return;
      } else if (uploadLibrary.state != 'uploading') {
        throw const CloudApiException(
          CloudErrorKind.libraryMismatch,
          'The cloud library is not available for upload recovery.',
        );
      } else {
        await _verifyExistingUpload(uploadLibrary, snapshot.records);
        if (uploadLibrary.uploaderDeviceId != session.deviceId) {
          final previousUploader = uploadLibrary.uploaderDeviceId;
          if (previousUploader == null) {
            throw const CloudApiException(
              CloudErrorKind.libraryMismatch,
              'The interrupted upload has no recoverable owner.',
            );
          }
          final recovered = await api.recoverUpload(
            uploadLibrary.libraryId,
            uploadLibrary.seq,
            previousUploader,
          );
          if (recovered['libraryId'] != uploadLibrary.libraryId ||
              recovered['deviceId'] != session.deviceId) {
            throw const CloudApiException(
              CloudErrorKind.malformed,
              'Cloud returned an invalid upload recovery response.',
            );
          }
          final refreshed = await api.library();
          if (refreshed.libraryId != uploadLibrary.libraryId ||
              refreshed.state != 'uploading' ||
              refreshed.seq != uploadLibrary.seq ||
              refreshed.uploaderDeviceId != session.deviceId) {
            throw const CloudApiException(
              CloudErrorKind.libraryMismatch,
              'The cloud upload changed during recovery.',
            );
          }
          uploadLibrary = refreshed;
        }
      }
      final id = uploadLibrary.libraryId;
      repo.db.transaction(() {
        if (linkedLibraryId != id || linkedLibraryMissing) {
          repo.db.execute('DELETE FROM cloud_notes');
          repo.db.setMeta('cloud.pull_seq', '0');
          repo.db.setMeta('cloud.push_seq', '0');
        }
        repo.db.setMeta('cloud.library_id', id);
        repo.db.setMeta(_cloudLibraryMismatchMeta, 'off');
        repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
      });
      _libraryMismatch = false;
      _libraryMissing = false;
      final uniqueAttachments = <String, ExportAttachment>{};
      for (final attachment in currentSnapshot.attachments) {
        if (attachment.size <= 20 * 1024 * 1024) {
          uniqueAttachments.putIfAbsent(attachment.hash, () => attachment);
        }
      }
      final uploadAttachments = uniqueAttachments.values.toList();
      engine.oversizedAttachments
        ..clear()
        ..addAll(
          currentSnapshot.attachments
              .where((a) => a.size > 20 * 1024 * 1024)
              .map((a) => a.hash),
        );
      final hashes = uploadAttachments.map((a) => a.hash).toList();
      final blobState = await _checkBlobsInBatches(
        hashes,
        expectedSizes: {for (final a in uploadAttachments) a.hash: a.size},
      );
      for (final attachment in uploadAttachments) {
        if (!blobState.missing.contains(attachment.hash) &&
            !blobState.partial.containsKey(attachment.hash)) {
          continue;
        }
        var offset = blobState.partial[attachment.hash] ?? 0;
        while (offset < attachment.size) {
          final end = (offset + 96 * 1024).clamp(0, attachment.size);
          final bytes = Uint8List.fromList(
            attachment.data.sublist(offset, end),
          );
          final next = await api.putBlobChunk(
            attachment.hash,
            offset,
            attachment.size,
            attachment.mime,
            bytes,
          );
          if (next <= offset || next > attachment.size) {
            throw const CloudApiException(
              CloudErrorKind.malformed,
              'Cloud returned an invalid attachment upload offset.',
            );
          }
          offset = next;
        }
      }
      final total = _pendingCount;
      final uploadSnapshotSeq = snapshot.seq;
      var done = resumingUpload
          ? int.tryParse(repo.db.getMeta('cloud.upload_progress') ?? '') ?? 0
          : 0;
      var uploadCursor = uploadSnapshotSeq;
      String batchId(int seq) => 'upload-${repo.db.deviceId}-$seq';
      for (final kind in ['folder', 'note']) {
        final eligible = <CloudPushCandidate>[];
        for (final row in snapshot.records) {
          if (row.seq > uploadSnapshotSeq || row.kind != kind) continue;
          final item = engine.pendingPush(kind, cloudRecordJson(row.record));
          if (item == null) continue;
          if (engine.deferIncompatiblePush(item)) {
            if (row.seq <= uploadCursor) uploadCursor = row.seq - 1;
            continue;
          }
          eligible.add((seq: row.seq, item: item));
        }
        for (final batch in cloudPushBatches(id, batchId, eligible)) {
          final completed = await engine.sendUploadBatch(id, batch, batchId);
          done += completed.length;
          for (final row in batch.rows) {
            if (!completed.contains(row.seq) && row.seq <= uploadCursor) {
              uploadCursor = row.seq - 1;
            }
          }
          engine.progress = CloudSyncProgress(uploaded: done, total: total);
          repo.db.transaction(
            () => repo.db.setMeta('cloud.upload_progress', '$done'),
          );
          onProgress?.call(engine.progress);
          notifyListeners();
        }
      }
      repo.db.transaction(
        () => repo.db.setMeta('cloud.push_seq', '$uploadCursor'),
      );
      await api.markReady(id);
      _lastSync = clock();
      _lastError = null;
      repo.db.transaction(() {
        repo.db.setMeta('cloud.phase', 'ready');
        repo.db.setMeta(_cloudLibraryMismatchMeta, 'off');
        repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
        repo.db.execute('DELETE FROM local_meta WHERE key = ?', [
          _cloudUploadPreviousPhaseMeta,
        ]);
        repo.db.setMeta(
          'cloud.last_sync_at',
          '${_lastSync!.millisecondsSinceEpoch}',
        );
      });
      _libraryMismatch = false;
      _libraryMissing = false;
      _enabled = true;
      repo.db.transaction(() => repo.db.setMeta('cloud.enabled', 'on'));
      await start();
    } catch (e) {
      if (e is CloudApiException) {
        if (e.kind == CloudErrorKind.libraryMissing) {
          _recordLibraryMissing();
        } else if (e.kind == CloudErrorKind.libraryMismatch) {
          _recordLibraryMismatch();
        }
      }
      _lastError = e is CloudBackupException
          ? e.message
          : e is CloudApiException
          ? e.message
          : e is StateError
          ? e.message
          : 'Upload could not finish.';
      _needsAttention = true;
      if (libraryMissing) {
        repo.db.transaction(
          () => _restoreUploadPhaseInTransaction(previousPhase),
        );
        await stop();
      } else if (_libraryMismatch) {
        repo.db.transaction(
          () => _restoreUploadPhaseInTransaction(previousPhase),
        );
        await stop();
      } else if (e is CloudApiException &&
          (e.kind == CloudErrorKind.libraryUploading || e.retryAfter != null)) {
        _scheduleRetry(e.retryAfter);
      }
      rethrow;
    } finally {
      _uploading = false;
      notifyListeners();
    }
  }

  Future<JoinReport> inspectForJoin() async {
    final library = await api.library();
    final totalRecords = library.notes + library.folders;
    final remoteItems = await _readManifest();
    final remote = {
      for (final entry in remoteItems.entries) entry.key: entry.value.digest,
    };
    _joinProgress = CloudSyncProgress(
      uploaded: remote.length,
      total: totalRecords,
    );
    repo.db.transaction(
      () => repo.db.setMeta('cloud.join_progress', '${remote.length}'),
    );
    notifyListeners();
    final local = <String, String>{};
    var localCursor = -1;
    while (true) {
      final page = repo.cloudRecordsSince(localCursor, limit: 300);
      if (page.isEmpty) break;
      for (final r in page) {
        final id = switch (r.record) {
          NoteRecord note => note.id,
          FolderRecord folder => folder.id,
          _ => throw StateError('Unexpected local cloud record.'),
        };
        local['${r.kind}:$id'] = recordDigest(r.record);
      }
      localCursor = page.last.seq;
      if (page.length < 300) break;
    }
    var same = 0, different = 0, here = 0, there = 0;
    for (final e in local.entries) {
      if (!remote.containsKey(e.key)) {
        here++;
      } else if (remote[e.key] == e.value) {
        same++;
      } else {
        different++;
      }
    }
    for (final key in remote.keys) {
      if (!local.containsKey(key)) there++;
    }
    final badFolders =
        repo.db.select(
              '''SELECT count(*) AS n FROM notes n LEFT JOIN folders f ON f.id=n.folder_id WHERE n.folder_id IS NOT NULL AND f.id IS NULL''',
            ).first['n']
            as int;
    final attachmentRows = repo.db.select('''
      SELECT na.hash, max(a.size) AS size
      FROM note_attachments na
      LEFT JOIN attachments a ON a.hash=na.hash
      GROUP BY na.hash
    ''');
    final hashes = [for (final row in attachmentRows) row['hash'] as String];
    final sizes = {
      for (final row in attachmentRows)
        if (row['size'] case final int size) row['hash'] as String: size,
    };
    final blobState = await _checkBlobsInBatches(hashes, expectedSizes: sizes);
    return JoinReport(
      identical: same,
      onlyHere: here,
      onlyThere: there,
      differing: different,
      missingAttachments: blobState.missing.length + blobState.partial.length,
      folderReferenceErrors: badFolders,
    );
  }

  Future<void> join(JoinReport report) async {
    // Re-run the dry run at the point of action so stale UI state cannot
    // authorize a join after either local or remote rows changed.
    report = await inspectForJoin();
    final isEmpty = repo.cloudRecordsSince(-1, limit: 1).isEmpty;
    if (!report.exact && !isEmpty) {
      throw StateError('The libraries do not match exactly.');
    }
    final library = await api.library();
    final id = library.libraryId;
    final head = await api.head();
    if (head['libraryId'] != id) {
      throw const CloudApiException(
        CloudErrorKind.libraryMismatch,
        'Cloud library changed.',
      );
    }
    // Link only after both endpoints agree on the same library. A stale link
    // has different row bases and cursors, so reset them with the new ID.
    repo.db.transaction(() {
      if (repo.db.getMeta('cloud.library_id') != id) {
        repo.db.execute('DELETE FROM cloud_notes');
        repo.db.setMeta('cloud.pull_seq', '0');
        repo.db.setMeta('cloud.push_seq', '0');
      }
      repo.db.setMeta('cloud.library_id', id);
      repo.db.setMeta('cloud.phase', 'signedIn');
      repo.db.setMeta(_cloudLibraryMismatchMeta, 'off');
      repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
      repo.db.setMeta('cloud.enabled', 'on');
    });
    _enabled = true;
    _libraryMismatch = false;
    _libraryMissing = false;
    await start();
  }

  Future<CloudRelinkReport> inspectForRelink() async {
    _throwIfRetryBlocked();
    try {
      return (await _inspectRelink()).report;
    } on CloudApiException catch (e) {
      _rememberRetryAfter(e);
      rethrow;
    }
  }

  Future<_CloudRelinkInspection> _inspectRelink() async {
    final previousLibraryId = repo.db.getMeta('cloud.library_id');
    if (previousLibraryId == null) {
      throw StateError('This device has no cloud library to re-link.');
    }
    final library = await api.library();
    if (library.libraryId == previousLibraryId) {
      throw StateError('The linked cloud library has not changed.');
    }
    final remote = await _readManifest();
    final confirmed = await api.library();
    if (confirmed.libraryId != library.libraryId ||
        confirmed.state != library.state ||
        confirmed.seq != library.seq ||
        confirmed.uploaderDeviceId != library.uploaderDeviceId) {
      throw const CloudApiException(
        CloudErrorKind.conflict,
        'The cloud library changed during the check. Check again before re-linking.',
      );
    }
    final head = await api.head();
    if (head['libraryId'] != library.libraryId) {
      throw const CloudApiException(
        CloudErrorKind.libraryMismatch,
        'The cloud library changed during the check. Check again before re-linking.',
      );
    }

    final snapshotSeq = repo.db.currentSeq;
    final local = <String, _CloudRelinkLocal>{};
    var cursor = -1;
    while (true) {
      final page = repo.cloudRecordsSince(cursor, limit: 300);
      if (page.isEmpty) break;
      for (final row in page) {
        final json = cloudRecordJson(row.record);
        final key = '${row.kind}:${json['id']}';
        local[key] = (
          seq: row.seq,
          record: row.record,
          digest: recordDigest(row.record),
        );
      }
      cursor = page.last.seq;
      if (page.length < 300) break;
    }
    final savedBases = {
      for (final row in repo.db.select(
        'SELECT kind,id,rev,digest FROM cloud_notes',
      ))
        '${row['kind']}:${row['id']}': (
          rev: row['rev'] as int,
          digest: row['digest'] as String,
        ),
    };
    final exactRows = <String>{};
    final pendingRows = <String>{};
    final pendingSeqs = <int>{};
    var matching = 0, pending = 0, localOnly = 0, unresolved = 0;
    for (final entry in local.entries) {
      final cloud = remote[entry.key];
      final base = savedBases[entry.key];
      if (cloud == null) {
        if (base == null) {
          localOnly++;
          pendingSeqs.add(entry.value.seq);
        } else {
          unresolved++;
        }
      } else if (entry.value.digest == cloud.digest) {
        matching++;
        exactRows.add(entry.key);
      } else if (base != null &&
          base.rev == cloud.rev &&
          base.digest == cloud.digest) {
        pending++;
        pendingRows.add(entry.key);
        pendingSeqs.add(entry.value.seq);
      } else {
        unresolved++;
      }
    }
    for (final key in remote.keys) {
      if (!local.containsKey(key)) unresolved++;
    }
    final badFolders =
        repo.db.select('''
                  SELECT count(*) AS n FROM notes n
                  LEFT JOIN folders f ON f.id=n.folder_id
                  WHERE n.folder_id IS NOT NULL AND f.id IS NULL
                ''').single['n']
            as int;
    unresolved += badFolders;

    final attachmentRows = repo.db.select('''
      SELECT na.hash, max(a.size) AS size
      FROM note_attachments na
      LEFT JOIN attachments a ON a.hash=na.hash
      GROUP BY na.hash
    ''');
    final hashes = [for (final row in attachmentRows) row['hash'] as String];
    final sizes = {
      for (final row in attachmentRows)
        if (row['size'] case final int size) row['hash'] as String: size,
    };
    final blobState = await _checkBlobsInBatches(hashes, expectedSizes: sizes);
    final unavailableAttachments = {
      ...blobState.missing,
      ...blobState.partial.keys,
    }.where((hash) => repo.attachmentBytes(hash) == null).length;
    final finalLibrary = await api.library();
    if (finalLibrary.libraryId != library.libraryId ||
        finalLibrary.state != library.state ||
        finalLibrary.seq != library.seq ||
        finalLibrary.uploaderDeviceId != library.uploaderDeviceId) {
      throw const CloudApiException(
        CloudErrorKind.conflict,
        'The cloud library changed during the check. Check again before re-linking.',
      );
    }
    if (repo.db.currentSeq != snapshotSeq) {
      throw StateError(
        'Local notes changed during the check. Check again before re-linking.',
      );
    }
    final report = CloudRelinkReport(
      previousLibraryId: previousLibraryId,
      libraryId: library.libraryId,
      seq: library.seq,
      libraryReady: library.state == 'ready',
      matchingRows: matching,
      pendingEdits: pending,
      localOnlyRows: localOnly,
      unresolvedRows: unresolved,
      unavailableAttachments: unavailableAttachments,
    );
    return _CloudRelinkInspection(
      report: report,
      library: library,
      local: local,
      remote: remote,
      exactRows: exactRows,
      pendingRows: pendingRows,
      pendingSeqs: pendingSeqs,
    );
  }

  Future<void> relink(CloudRelinkReport report) async {
    _throwIfRetryBlocked();
    if (!report.compatible) {
      throw StateError('The cloud library cannot be safely re-linked.');
    }
    late final _CloudRelinkInspection inspection;
    try {
      inspection = await _inspectRelink();
    } on CloudApiException catch (e) {
      _rememberRetryAfter(e);
      rethrow;
    }
    if (!inspection.report.compatible ||
        report.previousLibraryId != inspection.report.previousLibraryId ||
        report.libraryId != inspection.report.libraryId ||
        report.seq != inspection.report.seq ||
        report.matchingRows != inspection.report.matchingRows ||
        report.pendingEdits != inspection.report.pendingEdits ||
        report.localOnlyRows != inspection.report.localOnlyRows ||
        report.unresolvedRows != inspection.report.unresolvedRows ||
        report.unavailableAttachments !=
            inspection.report.unavailableAttachments) {
      throw StateError(
        'The cloud library changed after this check. Check again before re-linking.',
      );
    }
    if (repo.db.getMeta('cloud.library_id') !=
        inspection.report.previousLibraryId) {
      throw StateError(
        'The linked library changed after this check. Check again before re-linking.',
      );
    }
    final pushSeq = int.tryParse(repo.db.getMeta('cloud.push_seq') ?? '') ?? 0;
    final earliestPending = inspection.pendingSeqs.isEmpty
        ? null
        : inspection.pendingSeqs.reduce((a, b) => a < b ? a : b);
    final nextPushSeq = earliestPending != null && earliestPending <= pushSeq
        ? earliestPending - 1
        : pushSeq;
    repo.db.transaction(() {
      final retainedBases = {
        ...inspection.exactRows,
        ...inspection.pendingRows,
      };
      for (final row in repo.db.select('SELECT kind,id FROM cloud_notes')) {
        final key = '${row['kind']}:${row['id']}';
        if (!retainedBases.contains(key)) {
          repo.db.execute('DELETE FROM cloud_notes WHERE kind=? AND id=?', [
            row['kind'],
            row['id'],
          ]);
        }
      }
      for (final key in inspection.exactRows) {
        final local = inspection.local[key]!;
        final remote = inspection.remote[key]!;
        final row = cloudRecordJson(local.record);
        final kind = key.substring(0, key.indexOf(':'));
        final isNote = kind == 'note';
        repo.db.execute(
          '''INSERT INTO cloud_notes(kind,id,rev,digest,base_title,base_body,base_vv,base_hlc)
             VALUES(?,?,?,?,?,?,?,?)
             ON CONFLICT(kind,id) DO UPDATE SET rev=excluded.rev,digest=excluded.digest,
               base_title=excluded.base_title,base_body=excluded.base_body,
               base_vv=excluded.base_vv,base_hlc=excluded.base_hlc''',
          [
            kind,
            row['id'],
            remote.rev,
            remote.digest,
            row[isNote ? 'title' : 'name'],
            isNote ? row['body'] : null,
            isNote ? jsonEncode(row['contentVv']) : null,
            isNote ? row['contentHlc'] : null,
          ],
        );
      }
      repo.db.setMeta('cloud.library_id', inspection.library.libraryId);
      repo.db.setMeta('cloud.pull_seq', '${inspection.library.seq}');
      repo.db.setMeta('cloud.push_seq', '$nextPushSeq');
      repo.db.setMeta('cloud.phase', 'signedIn');
      repo.db.setMeta(_cloudLibraryMismatchMeta, 'off');
      repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
    });
    _libraryMismatch = false;
    _libraryMissing = false;
    _needsAttention = false;
    _lastError = null;
    _retryAt = null;
    _retry?.cancel();
    _retry = null;
    engine.resume();
    await start();
  }

  Future<void> syncNow() async {
    _retry?.cancel();
    _retryAt = null;
    _failures = 0;
    await _runSync(manual: true);
  }

  /// Loads secure credentials before LAN auto-sync can be scheduled at app
  /// startup. Also refreshes the in-memory persisted state after a restart.
  Future<void> restoreState() async {
    if (unavailable) return;
    _libraryMismatch = repo.db.getMeta(_cloudLibraryMismatchMeta) == 'on';
    _libraryMissing = repo.db.getMeta(_cloudLibraryMissingMeta) == 'on';
    _signedIn = await sessions.read() != null;
    if (!_signedIn && _enabled) {
      repo.db.transaction(() => repo.db.setMeta('cloud.phase', 'signedOut'));
    }
    notifyListeners();
  }

  /// Runs a sync, or queues exactly one more run if one is already in
  /// progress (a request that arrives mid-sync must not be lost: an edit saved
  /// while a sync runs is pushed by the follow-up run). Callers wait for the
  /// run that covers their request.
  Future<void> _runSync({bool manual = false}) async {
    final deadline = _retryAt;
    if (!manual && deadline != null) {
      if (clock().isBefore(deadline)) return;
      _retryAt = null;
    }
    if (unavailable ||
        !_enabled ||
        needsRelink ||
        libraryMissing ||
        (!_running && !manual) ||
        repo.db.getMeta('cloud.library_id') == null) {
      return;
    }
    final active = _syncCompleter;
    if (active != null) {
      _syncAgain = true;
      _manualSyncAgain = _manualSyncAgain || manual;
      return active.future;
    }
    final done = _syncCompleter = Completer<void>();
    try {
      var nextManual = manual;
      do {
        _syncAgain = false;
        _manualSyncAgain = false;
        await _runSyncOnce();
        nextManual = _manualSyncAgain;
        final activeDeadline = _retryAt;
        if (activeDeadline != null && clock().isBefore(activeDeadline)) {
          _syncAgain = false;
          nextManual = false;
        }
      } while (_syncAgain && (_running || nextManual) && _enabled);
    } finally {
      _syncCompleter = null;
      done.complete();
    }
  }

  Future<void> _runSyncOnce() async {
    _unsyncedEdit = false;
    _pendingSince = null;
    _syncing = true;
    notifyListeners();
    try {
      final session = await sessions.read();
      if (session == null) {
        _signedIn = false;
        _lastError = 'You are signed out of cloud sync.';
        repo.db.transaction(() => repo.db.setMeta('cloud.phase', 'signedOut'));
        return;
      }
      _signedIn = true;
      await engine.sync();
      _failures = 0;
      _retryAt = null;
      _retry?.cancel();
      _retry = null;
      _lastSync = clock();
      _lastNeonBackstop = _lastSync;
      repo.db.transaction(() {
        repo.db.setMeta('cloud.phase', 'ready');
        repo.db.setMeta(_cloudLibraryMismatchMeta, 'off');
        repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
        repo.db.setMeta(
          'cloud.last_sync_at',
          '${_lastSync!.millisecondsSinceEpoch}',
        );
      });
      _libraryMismatch = false;
      _libraryMissing = false;
      if (engine.unavailableBlobs.isNotEmpty ||
          engine.oversizedRows.isNotEmpty ||
          engine.oversizedAttachments.isNotEmpty ||
          engine.quarantinedRows > 0) {
        final messages = <String>[];
        if (engine.unavailableBlobs.isNotEmpty) {
          messages.add('Some attachments could not sync and will be retried.');
        }
        if (engine.oversizedAttachments.isNotEmpty) {
          messages.add('Some attachments are too large to sync.');
        }
        final issue = _recordIssueMessage(
          engine.oversizedRows.length,
          engine.quarantinedRows,
        );
        if (issue != null) messages.add(issue);
        _lastError = messages.join(' ');
        _needsAttention = true;
      } else {
        _lastError = null;
        _needsAttention = false;
      }
    } on CloudApiException catch (e) {
      if (e.kind == CloudErrorKind.unauthorized) {
        await sessions.write(null);
        _signedIn = false;
        _enabled = false;
        _retryAt = null;
        await stop();
        repo.db.transaction(() {
          repo.db.setMeta('cloud.enabled', 'off');
          repo.db.setMeta('cloud.phase', 'signedOut');
        });
        _lastError = 'You are signed out of cloud sync. Sign in again.';
        _needsAttention = true;
      } else if (e.kind == CloudErrorKind.libraryMismatch) {
        _recordLibraryMismatch();
        await stop();
      } else if (e.kind == CloudErrorKind.libraryMissing) {
        _recordLibraryMissing();
        await stop();
      } else {
        _lastError = e.message;
        _needsAttention = true;
        _scheduleRetry(e.retryAfter);
      }
    } on Object {
      _lastError = 'Cloud sync could not complete.';
      _needsAttention = true;
      _scheduleRetry();
    } finally {
      _syncing = false;
      notifyListeners();
    }
  }

  Future<void> start() async {
    if (unavailable) return;
    await restoreState();
    if (needsRelink || libraryMissing) {
      notifyListeners();
      return;
    }
    if (_signedIn && repo.db.getMeta('cloud.phase') == 'uploading') {
      unawaited(_resumeUpload());
      return;
    }
    if (!_signedIn ||
        !_enabled ||
        repo.db.getMeta('cloud.library_id') == null) {
      notifyListeners();
      return;
    }
    engine.resume();
    final wasRunning = _running;
    _running = true;
    if (!wasRunning) repo.changes.addListener(_localChanged);
    await _runSync();
    if (!_running) return;
    _lastNeonBackstop ??= clock();
    _ensurePoll();
    if (_retryAt case final retryAt? when clock().isBefore(retryAt)) {
      _scheduleRetryTimer();
    }
  }

  void _ensurePoll() {
    final every = _visible ? cloudPollVisible : cloudPollHidden;
    if (_poll != null && _pollEvery == every) return;
    _poll?.cancel();
    _pollEvery = every;
    _poll = periodicTimerFactory(every, () => unawaited(_pollHead()));
  }

  /// Called from the app lifecycle. [hidden] is a minimised desktop window;
  /// an unfocused but visible window ("inactive") keeps the fast poll.
  Future<void> lifecycleChanged({
    required bool resumed,
    required bool paused,
    bool hidden = false,
  }) async {
    _visible = !(paused || hidden);
    if (_running) _ensurePoll();
    if (resumed) {
      await start();
    } else if (paused && platformIsAndroid()) {
      // Android may freeze the process right after this: push what is waiting
      // now instead of letting it sit until the app is opened again.
      if (_running && (_unsyncedEdit || _failures > 0)) {
        _debounce?.cancel();
        await _runSync().timeout(const Duration(seconds: 8), onTimeout: () {});
      }
      await stop();
    }
  }

  Future<void> _pollHead() async {
    if (!_running || _syncing) return;
    final retryAt = _retryAt;
    if (retryAt != null && clock().isBefore(retryAt)) return;
    try {
      final h = await api.head();
      if (h['libraryId'] == null) {
        _recordLibraryMissing();
        await stop();
        notifyListeners();
        return;
      }
      if (h['libraryId'] != repo.db.getMeta('cloud.library_id')) {
        _recordLibraryMismatch();
        await stop();
        notifyListeners();
        return;
      }
      if ((h['seq'] as int) >
              (int.tryParse(repo.db.getMeta('cloud.pull_seq') ?? '') ?? 0) ||
          _lastNeonBackstop == null ||
          clock().difference(_lastNeonBackstop!) >= const Duration(hours: 1) ||
          // A healthy head confirms connectivity, but the retry timer remains
          // the gate for automatic network attempts.
          _failures > 0) {
        await _runSync();
      }
    } on CloudApiException catch (error) {
      if (error.kind == CloudErrorKind.libraryMissing) {
        _recordLibraryMissing();
        await stop();
        notifyListeners();
      }
    } on Object {
      // Poll failures are retried on the next interval.
    }
  }

  void _localChanged() {
    // Rows the engine just applied from the cloud are already in sync.
    if (engine.applyingRemote) return;
    _unsyncedEdit = true;
    final first = _pendingSince ??= clock();
    final left = cloudSaveMaxWait - clock().difference(first);
    final wait = left <= Duration.zero
        ? Duration.zero
        : (left < cloudSaveDelay ? left : cloudSaveDelay);
    _debounce?.cancel();
    _debounce = timerFactory(wait, () {
      _pendingSince = null;
      unawaited(_runSync());
    });
  }

  Future<void> stop() async {
    _running = false;
    engine.cancel();
    _poll?.cancel();
    _poll = null;
    _pollEvery = null;
    _debounce?.cancel();
    _debounce = null;
    _retry?.cancel();
    _retry = null;
    _syncAgain = false;
    _manualSyncAgain = false;
    repo.changes.removeListener(_localChanged);
  }

  void _scheduleRetry([Duration? serverDelay]) {
    if (!_running && !_uploadRecoveryPending) return;
    if (_retryAt != null && clock().isBefore(_retryAt!)) return;
    const backoff = [
      Duration(seconds: 30),
      Duration(minutes: 2),
      Duration(minutes: 10),
      Duration(minutes: 30),
    ];
    final wait = serverDelay ?? backoff[_failures.clamp(0, backoff.length - 1)];
    _failures++;
    _retryAt = clock().add(wait);
    _scheduleRetryTimer();
  }

  void _rememberRetryAfter(CloudApiException error) {
    final wait = error.retryAfter;
    if (wait == null) return;
    final deadline = clock().add(wait);
    if (_retryAt == null || deadline.isAfter(_retryAt!)) {
      _retryAt = deadline;
    }
    _failures++;
    _scheduleRetryTimer();
  }

  void _throwIfRetryBlocked() {
    final retryAt = _retryAt;
    if (retryAt == null) return;
    final now = clock();
    if (now.isBefore(retryAt)) {
      throw CloudApiException(
        CloudErrorKind.rateLimited,
        'Cloud asked Notes to wait before trying again.',
        retryAfter: retryAt.difference(now),
      );
    }
    _retryAt = null;
    _retry?.cancel();
    _retry = null;
  }

  void _scheduleRetryTimer() {
    if ((!_running && !_uploadRecoveryPending) || _retryAt == null) return;
    _retry?.cancel();
    final remaining = _retryAt!.difference(clock());
    _retry = timerFactory(remaining.isNegative ? Duration.zero : remaining, () {
      _retry = null;
      final retryAt = _retryAt;
      if (retryAt != null && clock().isBefore(retryAt)) {
        _scheduleRetryTimer();
        return;
      }
      _retryAt = null;
      if (_uploadRecoveryPending) {
        unawaited(_resumeUpload());
      } else {
        unawaited(_runSync());
      }
    });
  }

  Future<void> _resumeUpload() async {
    final previousPhase = _uploadPreviousPhase();
    try {
      final retryAt = _retryAt;
      if (retryAt != null && clock().isBefore(retryAt)) return;
      final session = await sessions.read();
      if (session == null) return;
      final linkedLibraryId = repo.db.getMeta('cloud.library_id');
      CloudLibraryInfo library;
      try {
        library = await api.library();
      } on CloudApiException catch (e) {
        if (e.kind != CloudErrorKind.libraryMissing) rethrow;
        _recordLibraryMissing(linked: linkedLibraryId != null);
        repo.db.transaction(() {
          _restoreUploadPhaseInTransaction(previousPhase);
        });
        await stop();
        notifyListeners();
        return;
      }
      if (linkedLibraryId != null && linkedLibraryId != library.libraryId) {
        _recordLibraryMismatch();
        repo.db.transaction(() {
          _restoreUploadPhaseInTransaction(previousPhase);
        });
        await stop();
        notifyListeners();
        return;
      }
      if (linkedLibraryId == null && library.state == 'ready') {
        _lastError =
            'Check the ready cloud library before linking this device.';
        _needsAttention = true;
        repo.db.transaction(() => _restoreUploadPhaseInTransaction('signedIn'));
        notifyListeners();
        return;
      }
      if (library.state == 'ready') {
        repo.db.transaction(() {
          repo.db.setMeta('cloud.phase', 'ready');
          repo.db.setMeta(_cloudLibraryMismatchMeta, 'off');
          repo.db.setMeta(_cloudLibraryMissingMeta, 'off');
          repo.db.execute('DELETE FROM local_meta WHERE key = ?', [
            _cloudUploadPreviousPhaseMeta,
          ]);
        });
        _libraryMismatch = false;
        _libraryMissing = false;
        _enabled = true;
        repo.db.transaction(() => repo.db.setMeta('cloud.enabled', 'on'));
        await start();
        return;
      }
      await uploadLibrary(await createVerifiedBackup());
    } on CloudApiException catch (error) {
      if (error.kind == CloudErrorKind.libraryMissing) {
        _recordLibraryMissing(
          linked: repo.db.getMeta('cloud.library_id') != null,
        );
        repo.db.transaction(
          () => _restoreUploadPhaseInTransaction(previousPhase),
        );
        await stop();
      } else if (error.kind == CloudErrorKind.libraryMismatch) {
        _recordLibraryMismatch();
        repo.db.transaction(
          () => _restoreUploadPhaseInTransaction(previousPhase),
        );
        await stop();
      } else {
        _lastError = error.message;
        _needsAttention = true;
        if (error.kind == CloudErrorKind.libraryUploading ||
            error.retryAfter != null) {
          _scheduleRetry(error.retryAfter);
        }
      }
      _needsAttention = true;
      notifyListeners();
    } on Object {
      _lastError = 'The interrupted upload could not resume.';
      _needsAttention = true;
      _scheduleRetry();
      notifyListeners();
    }
  }

  @override
  void dispose() {
    unawaited(stop());
    loginLauncher?.cancel();
    if (api is HttpCloudApi) (api as HttpCloudApi).close();
    super.dispose();
  }
}

String _base64Url(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

String? _recordIssueMessage(int oversized, int quarantined) {
  final messages = [
    if (oversized > 0) 'Some records are too large to sync.',
    if (quarantined == 1) '1 cloud record needs attention.',
    if (quarantined > 1) '$quarantined cloud records need attention.',
  ];
  return messages.isEmpty ? null : messages.join(' ');
}
