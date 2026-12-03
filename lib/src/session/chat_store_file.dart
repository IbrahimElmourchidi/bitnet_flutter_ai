import 'dart:convert';
import 'dart:io';

import 'chat_store.dart';

/// A [ChatStore] in folders on disk (Android, iOS, desktop, plain Dart):
///
/// * `chat.json` in [directory] — the chat;
/// * `chat.kv` + `chat.kv.json` in [snapshotDirectory] — the KV-cache
///   snapshot and its metadata (`chat.kv.tmp` while one is being written).
///
/// Keep [snapshotDirectory] out of device backups: a snapshot is hundreds of
/// MB and can be rebuilt (Android Auto Backup fails the app's whole backup
/// past 25 MB). `ChatStore.platformDefault()` does that.
///
/// Every file is written to a temporary name and renamed into place, so an
/// app killed mid-write keeps the previous version.
class FileChatStore implements ChatStore {
  /// The folder the chat lives in (created on the first write).
  final Directory directory;

  /// The folder the KV snapshot lives in (default: [directory]).
  final Directory snapshotDirectory;

  FileChatStore(this.directory, {Directory? snapshotDirectory})
      : snapshotDirectory = snapshotDirectory ?? directory;

  File get _chat => File('${directory.path}/chat.json');
  File get _snapshot => File('${snapshotDirectory.path}/chat.kv');
  File get _snapshotMeta => File('${snapshotDirectory.path}/chat.kv.json');
  File get _snapshotTmp => File('${snapshotDirectory.path}/chat.kv.tmp');

  @override
  Future<Map<String, Object?>?> read() => _readJson(_chat);

  @override
  Future<void> write(Map<String, Object?> json) => _writeJson(_chat, json);

  @override
  Future<void> delete() async {
    await deleteSnapshot();
    await _deleteIfExists(_chat);
  }

  @override
  Future<String?> snapshotWritePath() async {
    await snapshotDirectory.create(recursive: true);
    return _snapshotTmp.path;
  }

  @override
  Future<void> commitSnapshot(Map<String, Object?> meta) async {
    // The old metadata goes first, so if the app dies part-way there is
    // either a snapshot whose metadata matches it or no metadata at all
    // (which readSnapshot treats as no snapshot).
    await _deleteIfExists(_snapshotMeta);
    await _deleteIfExists(_snapshot); // rename does not replace on Windows
    await _snapshotTmp.rename(_snapshot.path);
    await _writeJson(_snapshotMeta, meta);
  }

  @override
  Future<StoredSnapshot?> readSnapshot() async {
    if (!await _snapshot.exists()) return null;
    final meta = await _readJson(_snapshotMeta);
    return meta == null ? null : StoredSnapshot(_snapshot.path, meta);
  }

  @override
  Future<void> deleteSnapshot() async {
    await _deleteIfExists(_snapshotMeta);
    await _deleteIfExists(_snapshot);
    await _deleteIfExists(_snapshotTmp);
  }

  static Future<Map<String, Object?>?> _readJson(File f) async {
    if (!await f.exists()) return null;
    try {
      final decoded = jsonDecode(await f.readAsString());
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null; // unreadable: treated as no saved chat
    }
  }

  static Future<void> _writeJson(File f, Map<String, Object?> json) async {
    await f.parent.create(recursive: true);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(json), flush: true);
    if (Platform.isWindows) await _deleteIfExists(f); // rename cannot replace
    await tmp.rename(f.path);
  }

  static Future<void> _deleteIfExists(File f) async {
    if (await f.exists()) await f.delete();
  }
}
