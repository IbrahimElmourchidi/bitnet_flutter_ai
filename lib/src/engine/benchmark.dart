import 'package:meta/meta.dart';

import '../exceptions/bitnet_exception.dart';
import 'bitnet_engine.dart';
import 'generation_options.dart';

/// Real speed of a loaded model on this device (see [BitNetBenchmark]).
@immutable
final class SpeedResult {
  /// `BitNetModelInfo.id` of the measured model.
  final String modelId;

  /// Tokens generated per second: how fast a reply appears.
  final double tokensPerSecond;

  /// Prompt tokens read per second: how long a reply takes to start. `null`
  /// when the engine does not report how many it read.
  final double? promptTokensPerSecond;

  /// How many tokens were generated to measure this.
  final int tokens;

  const SpeedResult({
    required this.modelId,
    required this.tokensPerSecond,
    this.promptTokensPerSecond,
    required this.tokens,
  });

  @override
  String toString() =>
      'SpeedResult(${tokensPerSecond.toStringAsFixed(1)} tok/s'
      '${promptTokensPerSecond == null ? '' : ', prompt ${promptTokensPerSecond!.toStringAsFixed(1)} tok/s'})';
}

/// Measures how fast a loaded engine really is.
extension BitNetBenchmark on BitNetEngine {
  /// Generates [tokens] tokens and times them. The engine must be loaded.
  /// Takes a few seconds; generations already queued finish first, and chats
  /// are not affected.
  ///
  /// ```dart
  /// final speed = await engine.benchmark();
  /// print('${speed.tokensPerSecond.toStringAsFixed(1)} tok/s');
  /// ```
  Future<SpeedResult> benchmark({int tokens = 24}) async {
    if (tokens < 2) throw ArgumentError.value(tokens, 'tokens', 'must be >= 2');
    await clearCache(_slot); // or the prompt would not be read again
    final clock = Stopwatch()..start();
    int? firstAt, lastAt;
    var firstTokens = 0;
    var count = 0;
    PromptStats? prompt;
    // Plain text (no chat template), which models continue for longer than
    // the measurement needs.
    await for (final e in generateTokens(
      _prompt,
      options: GenerationOptions(
        maxNewTokens: tokens,
        temperature: 0,
        cacheSlot: _slot,
      ),
    )) {
      prompt ??= e.prompt;
      count += e.logprobs.isEmpty ? 1 : e.logprobs.length;
      lastAt = clock.elapsedMicroseconds;
      if (firstAt == null) {
        firstAt = lastAt;
        firstTokens = count;
      }
    }
    await clearCache(_slot);
    if (firstAt == null || lastAt == null || count <= firstTokens) {
      throw const BitNetInferenceException(
        message: 'The model stopped too early to measure its speed.',
      );
    }
    return SpeedResult(
      modelId: model.id,
      tokensPerSecond: (count - firstTokens) * 1e6 / (lastAt - firstAt),
      promptTokensPerSecond: prompt == null
          ? null
          : prompt.prefilled * 1e6 / firstAt,
      tokens: count,
    );
  }

  /// Its own cache slot, so a chat's is not replaced.
  static const _slot = 1 << 30;

  static const _prompt =
      'The history of the city goes back more than two thousand years. It '
      'started as a small village next to the river, where farmers and '
      'fishermen traded their goods. Over the centuries it grew, and';
}
