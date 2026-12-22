import 'dart:typed_data';

import '../model/bitnet_model_info.dart' show EngineBackend;
import 'generation_options.dart';

/// Synchronous, single-threaded view of one native inference context — the
/// surface the inference isolate drives.
///
/// Production uses `NativeLibrary` (dart:ffi over the bn_* C ABI). Tests
/// substitute a fake via `NativeEngine.withBackend`, which is how the isolate
/// protocol (queueing, cancellation, teardown) is exercised without a model.
abstract interface class InferenceBackend {
  /// Loads the model and creates the context. Throws `BitNetInitException`.
  void init(String modelPath, {required int nCtx, required int nThreads});

  /// Registers the address of a shared `int32` cancellation flag (0 = none).
  /// While it holds a non-zero value, [feedPrompt] returns
  /// [PromptStatus.aborted] and [nextToken] returns `null`.
  void setAbortFlag(int address);

  /// Configures the sampler (and grammar) for the next generation.
  /// Throws `BitNetInferenceException` for an invalid grammar.
  void setSampling(GenerationOptions options);

  /// Tokenizes and prefills [prompt] into cache [slot] (reusing any KV
  /// prefix it shares with that slot's cache).
  /// Throws `BitNetPromptTooLongException` / `BitNetInferenceException`.
  PromptStatus feedPrompt(String prompt, {required bool addBos, int slot = 0});

  /// Produces the next token, or `null` at end-of-turn / context full / abort.
  NextToken? nextToken();

  /// Number of tokens [text] tokenizes to.
  int tokenCount(String text, {required bool addBos});

  /// Leading prompt tokens the last [feedPrompt] reused from the KV cache.
  int get lastPromptReused;

  /// Tokens the last [feedPrompt] occupied in the KV cache (reused + new).
  int get lastPromptTokens;

  /// Writes cache [slot]'s KV cache to the file at [path]. Returns the
  /// number of tokens saved (0 when the slot is empty: no file is written).
  /// Throws `BitNetInferenceException`.
  int saveSlot(int slot, String path);

  /// Replaces cache [slot]'s KV cache with the file [saveSlot] wrote. Returns
  /// the number of tokens restored. Throws `BitNetInferenceException` (the
  /// slot is then empty).
  int loadSlot(int slot, String path);

  /// Empties cache [slot].
  void clearSlot(int slot);

  /// Frees the context. Safe to call more than once.
  void free();
}

/// Outcome of [InferenceBackend.feedPrompt].
enum PromptStatus { ok, aborted }

/// One generated token: its raw UTF-8 bytes (possibly a fragment of a
/// multi-byte character) and the model's log-probability for it.
final class NextToken {
  final Uint8List bytes;
  final double logprob;
  const NextToken(this.bytes, this.logprob);
}

/// Creates the backend inside the inference isolate. Must be a top-level or
/// static function so it can be sent to `Isolate.spawn`.
typedef InferenceBackendFactory = InferenceBackend Function(
  EngineBackend backend,
);
