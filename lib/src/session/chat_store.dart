import 'chat_store_default_dart.dart'
    if (dart.library.js_interop) 'chat_store_default_web.dart'
    if (dart.library.ui) 'chat_store_default_flutter.dart' as platform;

/// A saved KV-cache snapshot: the file the engine reads, and what
/// `BitNetSession` recorded about it when it was written.
final class StoredSnapshot {
  /// Path to pass to `BitNetEngine.loadCache`.
  final String path;

  /// The metadata given to [ChatStore.commitSnapshot].
  final Map<String, Object?> meta;

  const StoredSnapshot(this.path, this.meta);
}

/// Where a `BitNetSession` keeps its chat between app launches.
///
/// It holds two things:
/// * the chat itself, as the JSON map from `BitNetSession.toJson` (small:
///   text only), written by [write];
/// * optionally one KV-cache snapshot (large: hundreds of MB), so a restored
///   chat does not have to be re-read by the model. A store that cannot keep
///   one returns `null` from [snapshotWritePath].
///
/// Implementations: [MemoryChatStore] (tests), `FileChatStore` (native) and
/// `LocalStorageChatStore` (web, no snapshot). [ChatStore.platformDefault]
/// picks one for the current platform. An app can implement this interface
/// to keep the chat in its own database.
abstract interface class ChatStore {
  /// The store for the current platform: a folder in the app's support
  /// directory on Android / iOS / desktop, `~/.local/share/bitnet_flutter_ai`
  /// for a plain Dart program, and `localStorage` on the web.
  static Future<ChatStore> platformDefault() => platform.defaultChatStore();

  /// The saved chat, or `null` when there is none.
  Future<Map<String, Object?>?> read();

  /// Replaces the saved chat with [json]. Must not leave a half-written
  /// chat behind if the app is killed while it runs.
  Future<void> write(Map<String, Object?> json);

  /// Deletes the saved chat and the snapshot.
  Future<void> delete();

  /// Where the engine should write a new snapshot, or `null` when this store
  /// keeps no snapshots. The snapshot becomes the current one only once
  /// [commitSnapshot] is called, so a write cut short never replaces a good
  /// snapshot.
  Future<String?> snapshotWritePath();

  /// Makes the file just written to [snapshotWritePath] the current snapshot,
  /// described by [meta].
  Future<void> commitSnapshot(Map<String, Object?> meta);

  /// The current snapshot, or `null` when there is none.
  Future<StoredSnapshot?> readSnapshot();

  /// Deletes the current snapshot (and a partly written one).
  Future<void> deleteSnapshot();
}

/// A [ChatStore] in memory: nothing survives the process. For tests, and for
/// apps that call `toJson` / `fromJson` themselves.
///
/// [snapshots] enables the snapshot methods; the "file" is just a name the
/// engine is given.
class MemoryChatStore implements ChatStore {
  final bool snapshots;
  Map<String, Object?>? _json;
  Map<String, Object?>? _snapshotMeta;

  /// How many times [write] ran (for tests).
  int writes = 0;

  MemoryChatStore({this.snapshots = true});

  static const _snapshotPath = 'memory://chat.kv';

  @override
  Future<Map<String, Object?>?> read() async => _json;

  @override
  Future<void> write(Map<String, Object?> json) async {
    writes++;
    _json = json;
  }

  @override
  Future<void> delete() async {
    _json = null;
    _snapshotMeta = null;
  }

  @override
  Future<String?> snapshotWritePath() async =>
      snapshots ? _snapshotPath : null;

  @override
  Future<void> commitSnapshot(Map<String, Object?> meta) async {
    if (snapshots) _snapshotMeta = meta;
  }

  @override
  Future<StoredSnapshot?> readSnapshot() async {
    final meta = _snapshotMeta;
    return meta == null ? null : StoredSnapshot(_snapshotPath, meta);
  }

  @override
  Future<void> deleteSnapshot() async => _snapshotMeta = null;
}
