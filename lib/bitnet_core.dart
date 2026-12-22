/// The part of bitnet_flutter_ai that does not need Flutter: engine,
/// sessions (chat, extraction, persistence) and model catalog, for plain
/// Dart programs such as command-line tools and servers.
///
/// ```dart
/// import 'package:bitnet_flutter_ai/bitnet_core.dart';
///
/// // The GGUF must already be on disk: BITNET_MODEL_DIR or
/// // ~/.local/share/bitnet_flutter_ai (see BitNetEngine).
/// final engine = BitNetEngine(model: BitNetCatalog.defaultModel);
/// await engine.load();
/// final session = await BitNetSession.open(engine: engine);
/// await for (final t in session.chat('Hello')) stdout.write(t);
/// await session.persist(); // chat + KV snapshot
/// await engine.dispose();
/// ```
///
/// Run with `dart run`; the native library must be on the loader path
/// (`LD_LIBRARY_PATH` on Linux). Flutter apps import
/// `bitnet_flutter_ai.dart`, which exports all of this too.
library;

export 'src/diagnostics/bitnet_log.dart';
export 'src/engine/benchmark.dart';
export 'src/engine/bitnet_engine.dart'
    hide TurnStopDetector, Utf8StreamDecoder, kBitNetTurnStopMarkers;
export 'src/engine/generation_options.dart';
export 'src/exceptions/bitnet_exception.dart';
export 'src/model/bitnet_model_info.dart';
export 'src/session/bitnet_session.dart';
export 'src/session/chat_store.dart';
export 'src/session/chat_store_file.dart'
    if (dart.library.js_interop) 'src/session/chat_store_web.dart';
export 'src/session/json_shape.dart';
