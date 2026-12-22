import 'dart:io';

import 'chat_store.dart';
import 'chat_store_file.dart';

/// Plain Dart (no Flutter): `$BITNET_CHAT_DIR`, or
/// `~/.local/share/bitnet_flutter_ai/chat`.
Future<ChatStore> defaultChatStore() async {
  final env = Platform.environment;
  final dir =
      env['BITNET_CHAT_DIR'] ??
      '${env['HOME'] ?? env['USERPROFILE'] ?? '.'}/.local/share/bitnet_flutter_ai/chat';
  return FileChatStore(Directory(dir));
}
