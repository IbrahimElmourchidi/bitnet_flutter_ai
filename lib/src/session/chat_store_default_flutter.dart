import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../device/android/android_device.dart';
import '../device/apple/apple_device.dart';
import '../diagnostics/bitnet_log.dart';
import 'chat_store.dart';
import 'chat_store_file.dart';

/// Flutter on Android / iOS / desktop:
///
/// * the chat in `<application support>/bitnet_chat` — not a cache
///   directory, so the OS does not delete it to free space, and it is part
///   of the device backup (it is small);
/// * the KV snapshot where backups skip it: Android's no-backup files
///   directory, or on iOS / macOS a folder flagged with
///   `NSURLIsExcludedFromBackupKey`. It is large and can be rebuilt.
Future<ChatStore> defaultChatStore() async {
  final support = await getApplicationSupportDirectory();
  final chat = Directory('${support.path}/bitnet_chat');
  Directory snapshots;
  if (Platform.isAndroid) {
    snapshots = Directory('${AndroidDevice.noBackupDir()}/bitnet_chat');
  } else if (Platform.isIOS || Platform.isMacOS) {
    snapshots = Directory('${support.path}/bitnet_chat_cache');
    await snapshots.create(recursive: true);
    if (!AppleDevice.excludeFromBackup(snapshots.path)) {
      BitNetLog.log(
        'session',
        'could not exclude ${snapshots.path} from backup',
      );
    }
  } else {
    snapshots = chat;
  }
  return FileChatStore(chat, snapshotDirectory: snapshots);
}
