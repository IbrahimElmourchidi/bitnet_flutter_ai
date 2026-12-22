import 'dart:async';
import 'dart:js_interop';

import '../device/device_inspector.dart';
import '../exceptions/bitnet_exception.dart';
import '../model/bitnet_model_info.dart';
import '../session/chat_templates.dart';
import 'bitnet_engine.dart';
import 'generation_options.dart';

// ---------------------------------------------------------------------------
// JS interop — `window.BitNetWasm` is a proxy (bitnet_glue.js) over a Web
// Worker that owns the WASM module, so model loading and generation run off
// the UI thread. Every call is therefore asynchronous (returns a Promise).
// index.html only needs: <script src="bitnet_glue.js"></script>
// ---------------------------------------------------------------------------

@JS('BitNetWasm.bn_init')
external JSPromise<JSAny?> _jsInit(
  JSString modelPath,
  JSNumber nCtx,
  JSNumber nThreads,
);

/// `{ok, error}` from bn_set_sampling.
extension type _OkResult._(JSObject _) implements JSObject {
  external bool get ok;
  external String? get error;
}

/// `{rc, error, promptTokens, reused}` from bn_prompt.
extension type _PromptResult._(JSObject _) implements JSObject {
  external int get rc;
  external String? get error;
  external int? get promptTokens;
  external int? get reused;
}

/// `{done, bytes, logprob, error}` from bn_next_token.
extension type _NextResult._(JSObject _) implements JSObject {
  external bool get done;
  external JSUint8Array? get bytes;
  external double get logprob;
  external String? get error;
}

@JS('BitNetWasm.bn_set_sampling')
external JSPromise<_OkResult> _jsSetSampling(
  JSAny ctx,
  JSNumber temperature,
  JSNumber topK,
  JSNumber topP,
  JSNumber repeatPenalty,
  JSNumber repeatLastN,
  JSNumber seed,
  JSString grammar,
);

@JS('BitNetWasm.bn_prompt')
external JSPromise<_PromptResult> _jsPrompt(
  JSAny ctx,
  JSString prompt,
  JSNumber addBos,
  JSNumber slot,
);

@JS('BitNetWasm.bn_next_token')
external JSPromise<_NextResult> _jsNextToken(JSAny ctx);

@JS('BitNetWasm.bn_token_count')
external JSPromise<JSNumber> _jsTokenCount(
  JSAny ctx,
  JSString text,
  JSNumber addBos,
);

@JS('BitNetWasm.bn_free')
external JSPromise<JSAny?> _jsFree(JSAny ctx);

/// Downloads the GGUF (Cache-API persisted) and streams it into the worker
/// module's in-memory filesystem at [fsPath]; the worker also frees the file
/// after `bn_init`. A download that does not match [sha256] (empty: not
/// checked) is refused and not kept. [onProgress] receives a fraction in
/// [0, 1].
@JS('BitNetWasm.provisionModel')
external JSPromise<JSAny?> _jsProvisionModel(
  JSString url,
  JSString fsPath,
  JSNumber sizeBytes,
  JSString sha256,
  JSFunction onProgress,
);

@JS('BitNetWasm')
external JSAny? get _bitNetWasm;

/// Resolves once the async Emscripten module finishes instantiating and
/// `window.BitNetWasm` is defined; rejects when the worker cannot start. May
/// be `null` if the glue script never ran.
@JS('BitNetWasmReady')
external JSPromise<JSAny?>? get _bitNetWasmReady;

// ---------------------------------------------------------------------------
// WebEngine
// ---------------------------------------------------------------------------

/// Web WASM implementation of [BitNetEngine].
///
/// Requires `bitnet_glue.js` in the consumer's `index.html`, which spawns a Web
/// Worker (`bitnet_worker.js`) that owns the WASM module and defines the async
/// `window.BitNetWasm` proxy. Running in the worker keeps model loading and
/// token generation off the UI thread. The module is single-threaded, so no
/// `SharedArrayBuffer` / cross-origin isolation is required — which also means
/// there is no shared memory to cancel a running prefill through: on web,
/// cancellation takes effect at the next token boundary.
class WebEngine implements BitNetEngine {
  @override
  final BitNetModelInfo model;

  WebEngine(this.model);

  JSAny? _ctx;
  bool _loaded = false;
  Future<void>? _loading;
  GenerationOptions? _sampler;

  /// Generations run one at a time, in call order (see [BitNetEngine]).
  Future<void> _tail = Future<void>.value();

  /// The running generation's cancel switch, checked between tokens.
  _WebRun? _active;

  @override
  bool get isLoaded => _loaded;

  @override
  Future<void> load({void Function(double progress)? onProgress}) {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load(onProgress).whenComplete(() => _loading = null);
  }

  Future<void> _load(void Function(double progress)? onProgress) async {
    // Web ships only the bitnet.cpp WASM module. The PrismML (Q2_0) backend has
    // no WASM build yet — fail clearly rather than trying to load a model its
    // stack can't handle.
    if (model.engineBackend != EngineBackend.bitnetCpp) {
      throw BitNetUnsupportedPlatformException(
        '${model.displayName} uses the ${model.engineBackend.name} backend, '
        'which is not yet supported on web (native platforms only).',
      );
    }
    if (!model.supportsWeb) {
      throw BitNetUnsupportedPlatformException(
        '${model.displayName} (${model.ggufSizeBytes >> 20} MB) is too large '
        'for a browser, which gives a page at most 4 GB of memory.',
      );
    }

    // 1. Wait for the async Emscripten module, then check it is available.
    if (_bitNetWasm == null && _bitNetWasmReady != null) {
      try {
        await _bitNetWasmReady!.toDart;
      } catch (e) {
        throw BitNetUnsupportedPlatformException(
          'The BitNet web worker could not start: $e. Check that '
          'bitnet_worker.js, bitnet_bridge.js and bitnet_bridge.wasm are next '
          'to index.html (tool/build_web.sh puts them there).',
        );
      }
    }
    if (_bitNetWasm == null) {
      throw const BitNetUnsupportedPlatformException(
        'BitNetWasm is not defined. Add <script src="bitnet_glue.js"></script> '
        'to your index.html (see "Web Setup" in the README).',
      );
    }

    // 2. Device check — gate on the selected model's RAM floor (see the native
    //    engine for rationale). navigator.deviceMemory is coarse, and missing
    //    in Firefox and Safari (0 = unknown): let those try. A model that does
    //    not fit then fails to load with an error.
    final ram = await DeviceInspector.instance.totalPhysicalRamBytes();
    if (ram > 0 && !model.fitsRam(ram)) {
      throw BitNetUnsupportedDeviceException(
        ram,
        requiredRamBytes: model.minimumRamBytes,
        modelName: model.displayName,
      );
    }

    // 3. Download the GGUF (Cache-API persisted) and stream it into the
    //    module's in-memory filesystem. dart:io / path_provider don't exist on
    //    web, so the JS glue owns the download + FS write; we just await it.
    final fsPath = '/models/${model.ggufFileName}';
    final progressShim = ((JSNumber fraction) {
      if (onProgress != null) onProgress(fraction.toDartDouble);
    }).toJS;
    try {
      await _jsProvisionModel(
        model.ggufDownloadUrl.toJS,
        fsPath.toJS,
        model.ggufSizeBytes.toJS,
        (model.hasPinnedHash ? model.ggufSha256 : '').toJS,
        progressShim,
      ).toDart;
    } catch (e) {
      throw BitNetDownloadException('WASM model provisioning failed: $e');
    }

    // 4. Initialise the WASM context from the in-memory GGUF (runs in the
    //    worker; it frees the FS copy afterwards). Single-threaded (nThreads=1):
    //    the shipped module is built without pthreads.
    final ctx = await _jsInit(
      fsPath.toJS,
      model.contextLength.toJS,
      1.toJS,
    ).toDart;

    if (ctx == null) {
      throw const BitNetInitException(
        message: 'bn_init returned null from WASM module (model load failed).',
      );
    }

    _ctx = ctx;
    _loaded = true;
  }

  @override
  Stream<TokenEvent> generateTokens(
    String prompt, {
    GenerationOptions options = const GenerationOptions(),
  }) {
    if (!_loaded || _ctx == null) throw const BitNetNotLoadedException();
    final run = _WebRun();
    final controller = StreamController<TokenEvent>(
      onCancel: () => run.cancelled = true,
    );
    _tail = _tail.then((_) async {
      if (run.cancelled) {
        await controller.close();
        return;
      }
      _active = run;
      try {
        await _generate(prompt, options, run, controller);
      } on BitNetException catch (e) {
        if (!run.cancelled) controller.addError(e);
      } catch (e) {
        if (!run.cancelled) {
          controller.addError(BitNetInferenceException(message: e.toString()));
        }
      } finally {
        if (identical(_active, run)) _active = null;
        await controller.close();
      }
    });
    return controller.stream;
  }

  Future<void> _generate(
    String prompt,
    GenerationOptions o,
    _WebRun run,
    StreamController<TokenEvent> out,
  ) async {
    final ctx = _ctx;
    if (!_loaded || ctx == null) throw const BitNetNotLoadedException();

    if (_sampler == null || !_sampler!.samplerEquals(o)) {
      _sampler = null;
      final r = await _jsSetSampling(
        ctx,
        o.temperature.toJS,
        o.topK.toJS,
        o.topP.toJS,
        o.repeatPenalty.toJS,
        o.repeatLastN.toJS,
        (o.seed & 0xFFFFFFFF).toJS,
        (o.grammar ?? '').toJS,
      ).toDart;
      if (!r.ok) {
        throw BitNetInferenceException(
          message: 'bn_set_sampling failed',
          nativeError: r.error,
        );
      }
      _sampler = o;
    }

    final p = await _jsPrompt(
      ctx,
      prompt.toJS,
      (o.addBos ? 1 : 0).toJS,
      o.cacheSlot.toJS,
    ).toDart;
    if (p.rc != 0) {
      final err = p.error;
      if (err != null && err.startsWith('prompt_too_long:')) {
        throw BitNetPromptTooLongException(
          err.substring('prompt_too_long:'.length).trim(),
        );
      }
      throw BitNetInferenceException(
        message: 'bn_prompt failed',
        nativeError: err,
      );
    }

    final utf8 = Utf8StreamDecoder();
    final stop = TurnStopDetector([
      ...chatTemplateFor(model.chatTemplate).stopMarkers,
      ...o.stop,
    ]);
    final tokens = p.promptTokens;
    final reused = p.reused;
    PromptStats? unsent = tokens == null || reused == null
        ? null
        : PromptStats(tokens: tokens, reused: reused);
    var pendingLp = <double>[];
    void emit(String text) {
      if (text.isEmpty || run.cancelled) return;
      out.add(TokenEvent(text, pendingLp, unsent));
      pendingLp = <double>[];
      unsent = null;
    }

    var count = 0;
    while (o.maxNewTokens == 0 || count < o.maxNewTokens) {
      if (run.cancelled || _ctx == null) break;
      final r = await _jsNextToken(ctx).toDart;
      final bytes = r.bytes;
      if (bytes == null) {
        if (r.done) break;
        throw BitNetInferenceException(
          message: 'bn_next_token failed',
          nativeError: r.error,
        );
      }
      count++;
      pendingLp.add(r.logprob);
      final text = utf8.add(bytes.toDart);
      if (text.isEmpty) continue;
      emit(stop.feed(text));
      if (stop.stopped) break;
    }
    if (!stop.stopped) {
      final tail = utf8.flush();
      if (tail.isNotEmpty) emit(stop.feed(tail));
      if (!stop.stopped) emit(stop.flush());
    }
  }

  @override
  Future<int> countTokens(String text, {bool addBos = false}) async {
    final ctx = _ctx;
    if (!_loaded || ctx == null) throw const BitNetNotLoadedException();
    final n = (await _jsTokenCount(
      ctx,
      text.toJS,
      (addBos ? 1 : 0).toJS,
    ).toDart).toDartInt;
    if (n < 0) {
      throw const BitNetInferenceException(message: 'bn_token_count failed');
    }
    return n;
  }

  @override
  Future<void> cancelGeneration() async {
    _active?.cancelled = true;
  }

  // The browser has no file system to keep a KV cache in.
  @override
  bool get supportsCacheFiles => false;

  @override
  Future<int> saveCache(int slot, String path) async => -1;

  @override
  Future<int> loadCache(int slot, String path) async => -1;

  /// No-op: the WASM module keeps a slot's cache until a prompt replaces it.
  /// A stale cache is harmless (a prompt reuses only the prefix it matches
  /// exactly); it is just memory held a little longer.
  @override
  Future<void> clearCache(int slot) async {}

  @override
  Future<void> dispose() async {
    _loaded = false;
    _active?.cancelled = true;
    // Let the running generation reach its next token boundary before the
    // context it is using is freed.
    await _tail;
    final ctx = _ctx;
    _ctx = null;
    _sampler = null;
    if (ctx != null) await _jsFree(ctx).toDart;
  }
}

class _WebRun {
  bool cancelled = false;
}

/// Factory function resolved by the conditional import in [bitnet_engine.dart].
///
/// [threads] is ignored: the WASM module is single-threaded.
BitNetEngine createEngine({required BitNetModelInfo model, int? threads}) =>
    WebEngine(model);
