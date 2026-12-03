import 'dart:convert';

import 'package:web/web.dart' as web;

import 'chat_store.dart';

/// A [ChatStore] in the browser's `localStorage`, under [key].
///
/// Keeps the chat text only: there is no file system for a KV-cache
/// snapshot, so after a page reload the model reads the chat window again
/// on the first reply. Browsers allow about 5 MB per site; set
/// `BitNetSession.maxTranscriptEntries` for very long chats.
class LocalStorageChatStore implements ChatStore {
  final String key;

  LocalStorageChatStore([this.key = 'bitnet_chat']);

  @override
  Future<Map<String, Object?>?> read() async {
    final raw = web.window.localStorage.getItem(key);
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> write(Map<String, Object?> json) async =>
      web.window.localStorage.setItem(key, jsonEncode(json));

  @override
  Future<void> delete() async => web.window.localStorage.removeItem(key);

  @override
  Future<String?> snapshotWritePath() async => null;

  @override
  Future<void> commitSnapshot(Map<String, Object?> meta) async {}

  @override
  Future<StoredSnapshot?> readSnapshot() async => null;

  @override
  Future<void> deleteSnapshot() async {}
}
