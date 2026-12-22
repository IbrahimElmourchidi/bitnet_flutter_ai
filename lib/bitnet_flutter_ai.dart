/// bitnet_flutter_ai — run Microsoft BitNet b1.58 2B-4T locally on device.
///
/// Quick start:
/// ```dart
/// import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
///
/// // Picks a model for this device, downloads it once, opens the chat.
/// final ai = await BitNet.start(
///   onProgress: (p) => print('${(p * 100).round()}%'),
/// );
/// await for (final text in ai.chat('Explain ternary quantization')) {
///   stdout.write(text);
/// }
/// await ai.dispose();
/// ```
///
/// For control over each step, see `BitNetEngine`, `BitNetSession` and
/// `DeviceProfile`.
///
/// Plain Dart programs (no Flutter) import `bitnet_core.dart` instead.
library;

export 'src/bitnet.dart';
export 'src/cache/model_cache.dart';
export 'src/device/device_inspector.dart';
export 'src/device/device_profile.dart';
export 'src/device/speed_store.dart';
export 'src/diagnostics/bitnet_log.dart';
export 'src/engine/benchmark.dart';
export 'src/engine/bitnet_engine.dart'
    hide TurnStopDetector, Utf8StreamDecoder, kBitNetTurnStopMarkers;
export 'src/engine/generation_options.dart';
export 'src/exceptions/bitnet_exception.dart';
export 'src/model/bitnet_model_info.dart';
export 'src/rag/asset_knowledge_source.dart';
export 'src/rag/bitnet_rag.dart';
export 'src/rag/bm25.dart';
export 'src/rag/knowledge_source.dart';
export 'src/rag/text_chunker.dart';
export 'src/session/bitnet_session.dart';
export 'src/session/chat_store.dart';
export 'src/session/chat_store_file.dart'
    if (dart.library.js_interop) 'src/session/chat_store_web.dart';
export 'src/session/json_shape.dart';
export 'src/session/session_lifecycle.dart';
