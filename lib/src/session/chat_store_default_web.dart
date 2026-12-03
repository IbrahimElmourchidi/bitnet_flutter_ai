import 'chat_store.dart';
import 'chat_store_web.dart';

/// Web: [LocalStorageChatStore].
Future<ChatStore> defaultChatStore() async => LocalStorageChatStore();
