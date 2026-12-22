import 'dart:io';

import '../exceptions/bitnet_exception.dart';
import '../model/bitnet_model_info.dart';
import 'bitnet_engine.dart';
import 'engine_native.dart';

/// `BitNetEngine(model: ...)` in a plain Dart program (no Flutter): there
/// is no app cache to download into, so the GGUF must already be on disk.
///
/// It is looked up as `model.ggufFileName` in, in order, the directory named
/// by the `BITNET_MODEL_DIR` environment variable and
/// `~/.local/share/bitnet_flutter_ai`. Use `NativeEngine.fromFile` to give
/// the path directly.
///
/// Selected by the conditional import in `bitnet_engine.dart`.
BitNetEngine createEngine({required BitNetModelInfo model, int? threads}) =>
    NativeEngine(
      model,
      resolveModelPath: (m, _) async => _findModel(m),
      threads: threads,
    );

String _findModel(BitNetModelInfo model) {
  final home =
      Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      '.';
  final dirs = [
    ?Platform.environment['BITNET_MODEL_DIR'],
    '$home/.local/share/bitnet_flutter_ai',
  ];
  for (final dir in dirs) {
    final file = File('$dir/${model.ggufFileName}');
    if (file.existsSync()) return file.path;
  }
  throw BitNetInitException(
    message:
        '${model.ggufFileName} not found in ${dirs.join(', ')}. '
        'Download it from ${model.ggufDownloadUrl}, or set BITNET_MODEL_DIR.',
  );
}
