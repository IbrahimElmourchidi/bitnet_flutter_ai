# bitnet\_flutter\_ai

> **Beta — `0.4.0-beta.1`.**  
> The public API is stable in shape but may change before `1.0.0` (0.4.0 has
> breaking changes — see the [CHANGELOG](CHANGELOG.md) for migration steps).
> The Web WASM artefact is not published to pub.dev — see
> [Building Native Libraries](#building-native-libraries) below.

Run Microsoft's [BitNet b1.58 2B-4T](https://huggingface.co/microsoft/bitnet-b1.58-2B-4T-gguf) — and nine other ternary/1-bit models from TII and PrismML — **fully on-device**, no server, no API key. See [Model catalog](#model-catalog).

| Platform | Status |
|---|---|
| Android (arm64-v8a / x86\_64) | Working — prebuilt `.so` shipped in `jniLibs/`; verified on the emulator |
| iOS (arm64 device + simulator) | Prebuilt `.xcframework` shipped in `ios/Frameworks/` (needs the ABI v4 rebuild on a Mac — see [iOS](#ios)) |
| Linux (x86\_64) | Working — verified end-to-end |
| Web (desktop Chrome / Firefox) | Working — build with `tool/build_web.sh` (single-threaded, ~1–2 tok/s; desktop only; bitnet.cpp backend only) |
| macOS (arm64 / x86\_64) | Planned — native build required |
| Windows (x86\_64) | Planned — native build required |

---

## Table of Contents

- [Requirements](#requirements)
- [Installation](#installation)
- [Quick Start](#quick-start)
- [Persistent chat](#persistent-chat)
- [Command-line chat](#command-line-chat)
- [API Reference](#api-reference)
- [Web Setup](#web-setup)
- [Building Native Libraries](#building-native-libraries)
- [Architecture](#architecture)
- [Beta Limitations](#beta-limitations)
- [Contributing](#contributing)
- [License](#license)

---

## Requirements

### Toolchain

| Tool | Minimum | Notes |
|---|---|---|
| Flutter | **3.50.0** | |
| Dart SDK | **3.14.0** | `environment: sdk: ^3.14.0` |
| Gradle (Android host app) | **9.3.1** | Enforced by Flutter 3.50 (`gradle-wrapper.properties`) |
| Android Gradle Plugin | **9.3.1** recommended | The plugin module is Java-only, so it also builds under AGP 8 |
| JDK | 17 | Gradle 9.5 also runs on JDK 21 / 25 |
| Xcode (iOS / macOS) | 16 | Swift Package Manager or CocoaPods |

### Platforms

| Platform | Minimum OS | ABIs | Notes |
|---|---|---|---|
| Android | **API 24** (Android 7.0) — `minSdk 24` | `arm64-v8a`, `x86_64` | Build with `compileSdk 36`. Thermal status needs API 29+ (reported as `unknown` below). |
| iOS | **14.0** | `arm64` (device), `arm64`/`x86_64` (simulator) | `os_proc_available_memory` (available RAM) needs iOS 13+. |
| macOS | 12.0 | `arm64`, `x86_64` | Bridge must be built from source. |
| Linux | — | `x86_64` | Bridge built from source (CMake; see BUILD_GUIDE.md). |
| Web | Chrome 92+ / Firefox 90+ (desktop) | wasm32 | Requires [COI headers](#web-setup); bitnet.cpp backend only. |

### Device

| Resource | Minimum |
|---|---|
| Physical RAM | per model — `BitNetModelInfo.minimumRamBytes` (2–6 GB), enforced at `load()` |
| Free disk | the model file: 0.46 GB (Bonsai 1.7B) to 4 GB (Falcon3 10B); 1.19 GB for the default BitNet 2B-4T |

---

## Installation

Add to your `pubspec.yaml`:

```yaml
dependencies:
  bitnet_flutter_ai: ^0.4.0-beta.1
```

Then run:

```bash
flutter pub get
```

---

## Quick Start

```dart
import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';

final engine = BitNetEngine(model: BitNetCatalog.defaultModel);
await engine.load(onProgress: (p) => print('Downloading: ${(p * 100).toInt()}%'));

// The app's chat: restored from disk if there is one, saved after every turn.
final session = await BitNetSession.open(
  engine: engine,
  systemPrompt: 'You are a helpful, concise assistant.',
);
session.watchAppLifecycle(); // saves the KV cache when the app is backgrounded

await for (final text in session.chat('Explain ternary quantization')) {
  stdout.write(text);
}

await engine.dispose(); // frees the model and the inference isolate
```

### Structured extraction (e.g. expense parsing)

`extract` returns JSON of exactly the shape you declare — decoding is
grammar-constrained, so it always parses — plus how sure the model was:

```dart
const expense = JsonShape({
  'amount': JsonField.number(description: 'Amount of money spent'),
  'currency': JsonField.enumOf(['EGP', 'USD', 'EUR'],
      description: 'Assume EGP when not stated'),
  'vendor': JsonField.string(nullable: true, description: 'Shop or payee'),
  'category': JsonField.enumOf(['food', 'groceries', 'transport', 'utilities', 'other']),
  'date': JsonField.date(nullable: true),
});

final r = await session.extract(
  'I spent 250 EGP at the supermarket yesterday',
  shape: expense,
  instructions: "Extract the expense from the user's sentence.",
  examples: const [
    ExtractExample('electricity bill 150', {'amount': 150, 'currency': 'EGP',
        'vendor': null, 'category': 'utilities', 'date': null}),
  ],
  today: DateTime.now(),
);

if (r.isConfident(0.5)) {
  save(r.value);                    // {amount: 250.0, currency: EGP, …}
} else {
  askUserToConfirm(r.value, highlight: r.uncertainFields());
}
```

Everything except the input text forms a stable prompt prefix that stays in
the native KV cache, so the second and later extractions only process the new
sentence (3–5× faster prefill in our measurements).

### More helpers

```dart
// Pick a model that fits the device.
final profile = await DeviceProfile.current();
final model = BitNetCatalog.compatibleWith(profile.totalRamBytes).first;

// One-shot helpers (do not touch chat history).
final tldr = await session.summarize(longText, style: SummaryStyle.tldr);
final answer = await session.assist('What is BitNet?', context: snippets);

// On-device RAG over bundled assets.
final rag = BitNetRag(
  session: session,
  source: AssetKnowledgeSource(assetPaths: ['assets/knowledge/faq.md']),
);
final result = await rag.ask('How big is the download?');

// Defer heavy work when the device is hot / saving power / low on memory.
final health = await DeviceInspector.instance.health();
if (health.shouldThrottle) scheduleLater();
```

Several sessions may share one engine (e.g. an extractor and an advisor chat).
Generations are queued in call order and never interleave.

### Cancellation

```dart
final sub = session.chat('Write a long essay').listen(stdout.write);
await session.stop();   // or engine.cancelGeneration(), or sub.cancel()
```

On native platforms cancellation is immediate even during a long prompt
prefill (a shared native flag the C layer polls); on web it takes effect at the
next token.

See the `example/` app for a tabbed demo of every public API.

---

## Persistent chat

A `BitNetSession` is one long-running conversation. It survives the app being
closed and the user switching models.

### What is kept, and what the model sees

| | What | Size |
|---|---|---|
| `transcript` | Every message, with a stable `id` and its time, for your UI. Never compacted. | Text |
| `history` | The window of recent turns the model reads. | Text |
| `facts` | What the user said about themselves in turns that left the window. | Text |
| KV snapshot | The model's processed state of the window, so a restored chat does not have to be read again. | ~75–115 KB per token |

The model has a 4,096-token context. The window is compacted when it gets
too long. The oldest exchanges are dropped **in one block**, and the
facts the user stated in them are added to `facts`. Every later prompt
carries those facts after the system prompt.

Each turn sends the window again, and the engine reuses the part it has
already processed (its KV cache), so a turn only processes the new message.
A compaction changes the start of the prompt, so the whole window has to be
processed again. Compacting in blocks pays that once per block, and by default
it is paid **right after a reply, while the user reads it**: once the window
passes `compactAtFraction` (80%) of the context, it is compacted, its facts
listed, and the shorter window read into the KV cache before the next message
arrives. A message sent meanwhile waits for it; `whenIdle()` completes when it
is done. Facts are listed as the turn after the dropped turns, in the chat's
own cache slot, so the model only reads the request, not those turns again.

With `recallExchanges`, each new message also brings back the earlier
exchanges about the same thing (a keyword match over the transcript) once
they have left the window. The model then knows things the facts do not
keep, including its own earlier answers:

```dart
final session = await BitNetSession.open(engine: engine, recallExchanges: 2);
// Long after "My dog is called Biscuit and he is four years old." left the
// window:
await session.chat('How old is my dog?').join();
// → "Your dog, Biscuit, is four years old."  (without recall: "I can't know")
session.lastRecalled;   // the messages it brought back
```

The recalled text becomes part of that turn in the window, so later turns
reuse it from the cache; it takes window space until it is compacted.

| Setting | Default | Meaning |
|---|---|---|
| `maxHistoryTurns` | 40 | Most window entries (user + assistant messages) |
| `trimHistoryTo` | half of it | Entries left after a count-based compaction |
| `compactToFraction` | 0.5 | When the prompt would not leave room for the reply, drop old exchanges until it is at most this fraction of the budget |
| `summarizeDroppedTurns` | `true` | Keep the facts from dropped turns (one extra generation per compaction) |
| `compactAtFraction` | 0.8 | After a reply, compact a window past this fraction of the budget at once, and read the result into the cache. `null`: only on the turn that does not fit |
| `recallExchanges` | 0 (off) | Earlier exchanges, out of the window, brought back with each message |
| `maxFacts` | 24 | Oldest facts go first |
| `maxTranscriptEntries` | `null` (no limit) | Cap on the stored transcript |

### Saving and restoring

```dart
// Simplest: one call. Reads the chat from the platform's default store
// (Application Support on Android/iOS/desktop, with the KV snapshot kept out
// of device backups; localStorage on the web) and saves every change back
// (autoSave).
final session = await BitNetSession.open(engine: engine);

// Or manage storage yourself:
final json = session.toJson();                    // JSON-encodable map
final again = BitNetSession.fromJson(json, engine: engine);

// Or plug in your own storage: implement ChatStore (read/write/delete, plus
// the snapshot methods), or use FileChatStore(directory) / MemoryChatStore().
final custom = BitNetSession(engine: engine, store: myStore, autoSave: true);
```

`autoSave` writes the chat (text only, small) after every finished turn and
every change. The **KV snapshot is written only when you ask**, because it is
large (BitNet 2B-4T: 77 KB per token, 38 MB for a 500-token chat, about
300 MB for a full window):

```dart
// Flutter: saves the chat + snapshot when the app is hidden, paused or
// detached. The hidden → paused sequence writes the snapshot once.
final watch = session.watchAppLifecycle();
// ... watch.dispose() when the session is no longer used.

// Or yourself, from your own lifecycle handling / before exit:
await session.persist();          // save() + saveSnapshot()
await session.handleAppLifecycle(state);
```

A save while a reply is being generated (the app going to the background
mid-reply) stores the reply so far with `ChatMessage.interrupted` set; if no
word was generated yet, the message itself is marked and left out of the
model's window. Show it, e.g. with a retry button (`regenerate()` asks it
again).

`attachEngine` (and `open` with an engine) restores the snapshot when it was
saved for the same model file. Measured on Linux, BitNet 2B-4T, a restored
8-turn chat (502 tokens): the first reply started after **0.37 s with the
snapshot, 9.0 s without**.

### Switching models

The conversation outlives the engine:

```dart
await session.saveSnapshot();              // optional: fast switch back
final old = await session.detachEngine();  // stops a running reply first
await old?.dispose();
final engine = BitNetEngine(model: otherModel);
await engine.load();
await session.attachEngine(engine);        // same chat, new model's template
```

Past replies are rendered in the new model's chat template, and the window is
re-fitted to its context: right after `attachEngine` when it is over
`compactAtFraction` of the new model's budget. A snapshot is only loaded for
the model that wrote it. `attachEngine(engine, prewarm: true)` also reads the
window into the cache when no snapshot was restored, so the first reply does
not wait for it.

### Clearing and editing

```dart
await session.clear();                  // transcript, window, facts, KV cache, stored copy
await session.clear(keepFacts: true);   // start over but keep what it knows
await session.undoLastExchange();       // remove the last message + reply
session.regenerate();                   // ask the last message again (a Stream)
session.addFact('Prefers short answers');
session.removeFact('...');
await session.compact();                // compact now, and read the window into the cache
await session.whenIdle();               // wait for queued work (e.g. compaction after a reply)
session.contextUsage;                   // ContextUsage(1840 / 3584 tokens), after each reply
session.lastPromptStats;                // PromptStats(241 tokens, 227 reused)
session.transcript.last.id;             // stable key for a list item
```

### Web

On the web the chat is kept in `localStorage` (`LocalStorageChatStore`). There
is **no KV snapshot**, because the browser has no file system for it, so after a
page reload the first reply re-reads the chat window (a few seconds per hundred
tokens with the single-threaded WASM build). Browsers allow about **5 MB of
localStorage per site**. For very long chats, set `maxTranscriptEntries` or
provide your own `ChatStore` (e.g. IndexedDB).

---

## Command-line chat

`bin/bitnet_chat.dart` is a terminal chat over the same session, written in
plain Dart. It imports `package:bitnet_flutter_ai/bitnet_core.dart`, the
part of the package without Flutter. Use it to test long-running chats
without the app. On Linux, after building the native libraries:

```bash
./tool/chat_cli.sh                                  # interactive; /help lists commands
./tool/chat_cli.sh --say "My name is Sam."          # one turn, saved, exit
./tool/chat_cli.sh --say "What is my name?"         # a new process continues the chat
./tool/chat_cli.sh --show                           # print the saved conversation
./tool/chat_cli.sh --model tiiuae/Falcon3-1B-Instruct-1.58bit
```

It saves the chat after every turn and the KV snapshot on exit, and prints
how much of each prompt was reused and when it compacted between turns.
`--recall <n>` turns on recall, `--compact-at <fraction|off>` sets
`compactAtFraction`. Commands include `/history`, `/window`, `/facts`,
`/undo`, `/retry`, `/compact`, `/clear`, `/stats`, `/recalled`, and
`/model <id>` for switching models mid-chat. It finds the GGUF in `$BITNET_MODEL_DIR`,
`~/.local/share/bitnet_flutter_ai`, or where the example app downloaded it.
`--model-file` overrides that.

---

## API Reference

### `BitNetEngine`

| Member | Description |
|---|---|
| `BitNetEngine({BitNetModelInfo model})` | Native isolate engine, or WASM worker engine on web. |
| `BitNetModelInfo get model` | The model it runs (sessions take their chat template from it). |
| `Future<void> load({onProgress})` | Downloads (if needed), verifies SHA-256 and loads. Concurrent calls share one load. |
| `Stream<TokenEvent> generateTokens(String prompt, {GenerationOptions options})` | Raw completion of a templated prompt: text chunks + per-token log-probabilities. |
| `Stream<String> generate(String prompt, {GenerationOptions options})` | Text-only convenience. |
| `Future<int> countTokens(String text, {bool addBos})` | Tokens the text occupies in the context window. |
| `Future<void> cancelGeneration()` | Stops the running generation; its stream completes with what was produced. |
| `saveCache(slot, path)` / `loadCache(slot, path)` / `clearCache(slot)` | Write / read / empty one cache slot's KV cache (native only: `supportsCacheFiles`). Sessions use these for snapshots. |
| `Future<void> dispose()` | Frees the model and the isolate / WASM context. |

### `GenerationOptions`

`GenerationOptions()` — light sampling (temperature 0.7, top-k 40, top-p 0.95,
repetition penalty 1.3) for chat. `GenerationOptions.precise()` — greedy, no
penalty, for structured or reproducible output. Both accept `maxNewTokens`, a
GBNF `grammar` (root rule `root`), extra `stop` strings and a `cacheSlot`: the
engine keeps a separate KV cache per slot (up to 8), so calls that alternate
between unrelated prompts don't evict each other. `BitNetSession` picks its
own slots. The first `TokenEvent` of a generation carries `PromptStats`
(prompt size and how many tokens were reused).

### `BitNetSession`

| Member | Description |
|---|---|
| `BitNetSession.open({engine, store, autoSave: true, ...})` | The app's chat, restored from `store` (default: `ChatStore.platformDefault()`). |
| `BitNetSession({engine, store, autoSave, ...})` / `.fromJson(json, ...)` / `toJson()` | New / restored session; JSON of the conversation. |
| `chat(message)` | Streams a reply; the window is compacted in blocks, right after a reply by default (`compactAtFraction`, `compactToFraction`, `maxHistoryTurns`). |
| `extract(text, shape:, instructions:, examples:, today:)` | Grammar-constrained JSON + `ExtractResult.confidence` / `fieldConfidence`. |
| `summarize(text, style:)` / `assist(question, context:)` | Stateless one-shots. |
| `stop()` | Cancels the running generation. |
| `engine`, `attachEngine(engine, {prewarm})`, `detachEngine()` | Switch models without losing the conversation. |
| `transcript`, `history`, `facts` / `memory` | Everything said (`ChatMessage`: `id`, `interrupted`); what the model sees; what it remembers. |
| `recallExchanges`, `lastRecalled` | Bring back earlier exchanges that left the window. |
| `whenIdle()` | Completes when queued turns and compaction are done. |
| `clear({keepFacts})`, `undoLastExchange()`, `regenerate()`, `compact()` | Edit the conversation. |
| `addFact()`, `removeFact()`, `setSystemPrompt()` | Edit what the model is told. |
| `save()`, `persist()`, `saveSnapshot()`, `restoreSnapshot()` | Write the chat / the KV snapshot. |
| `watchAppLifecycle()`, `handleAppLifecycle(state)` | Persist when the app goes to the background (Flutter). |
| `lastPromptStats`, `contextUsage` | Cache reuse of the last turn; context use after the last reply or compaction. |

### Model catalog

`BitNetCatalog.all` lists the curated, SHA-256-pinned models. Pick one with
`BitNetCatalog.compatibleWith(ramBytes)` (best fit first) or by id, and pass it
to `BitNetEngine(model: ...)`.

| Model | Params | Quant | Backend | Min RAM | License |
|---|---|---|---|---|---|
| `microsoft/bitnet-b1.58-2B-4T` | 2.0B | I2_S | bitnet.cpp | 3 GB | MIT |
| `tiiuae/Falcon3-1B-Instruct-1.58bit` | 1.7B | I2_S | bitnet.cpp | 3 GB | Falcon LLM |
| `tiiuae/Falcon3-3B-Instruct-1.58bit` | 3.2B | I2_S | bitnet.cpp | 4 GB | Falcon LLM |
| `tiiuae/Falcon3-7B-Instruct-1.58bit` | 7.5B | I2_S | bitnet.cpp | 5 GB | Falcon LLM |
| `tiiuae/Falcon3-10B-Instruct-1.58bit` | 10.3B | I2_S | bitnet.cpp | 6 GB | Falcon LLM |
| `tiiuae/Falcon-E-1B-Instruct` | 1.7B | I2_S | bitnet.cpp | 2 GB | Falcon LLM |
| `tiiuae/Falcon-E-3B-Instruct` | 3.1B | I2_S | bitnet.cpp | 3 GB | Falcon LLM |
| `prism-ml/Ternary-Bonsai-1.7B` | 1.7B | Q2_0 | prismQ2† | 2 GB | Apache-2.0 |
| `prism-ml/Ternary-Bonsai-4B` | 4.0B | Q2_0 | prismQ2† | 3 GB | Apache-2.0 |
| `prism-ml/Ternary-Bonsai-8B` | 8.2B | Q2_0 | prismQ2† | 5 GB | Apache-2.0 |

**Languages:** BitNet 2B-4T and Falcon3 are English-centric. For other
languages (e.g. Arabic input) prefer the Qwen3-based Ternary Bonsai models.

† **PrismML "Ternary Bonsai"** uses an incompatible `qwen3`/`Q2_0` format, so it
runs on a **second native library** (`libprism_bridge.so`, built from PrismML's
llama.cpp fork `prism` branch — see [Building Native Libraries](#building-native-libraries)).
Both backends share the `bn_*` C ABI; the engine picks the right library from
`model.engineBackend`. Bonsai is native-only (no WASM build yet).

### `ModelCache`

Static utility — the engine calls it internally. Models are stored outside
device backups: Android `getNoBackupFilesDir()`, iOS/macOS Application Support
flagged `NSURLIsExcludedFromBackupKey`.

```dart
final cached = await ModelCache.isCached(BitNetCatalog.defaultModel);
await ModelCache.clearModel(BitNetCatalog.defaultModel);
```

### `DeviceInspector`

```dart
final health = await DeviceInspector.instance.health();
// DeviceHealth(total, available RAM, lowMemory, thermal, lowPowerMode)
```

Uses Dart 3.14 direct native interop — JNIgen bindings on Android
(`jnigen.yaml`), Foundation via `package:objective_c` on iOS/macOS — so it
works from any isolate (no platform channel).

### Exceptions

All exceptions extend `BitNetException implements Exception`.

| Exception | Thrown when |
|---|---|
| `BitNetUnsupportedDeviceException` | Physical RAM below the model's minimum |
| `BitNetUnsupportedPlatformException` | Platform / backend not supported (e.g. Bonsai on web) |
| `BitNetLibraryLoadException` | Native library missing, or built for another bn ABI version (this release needs v3) |
| `BitNetInitException` | Model could not be loaded |
| `BitNetInferenceException` | Prefill / decode / sampler (e.g. invalid grammar) error |
| `BitNetPromptTooLongException` | Prompt does not fit in the context window |
| `BitNetExtractionException` | `extract` output was cut short (e.g. `maxNewTokens`) |
| `BitNetHashMismatchException` | SHA-256 of downloaded file does not match |
| `BitNetDownloadException` | Network error / incomplete download (resumes next call) |
| `BitNetNotLoadedException` | Generation requested before `load()` / after `dispose()` |
| `BitNetIsolateException` | Inference isolate died, or engine disposed while loading |

---

## Web Setup

WASM inference requires `SharedArrayBuffer`, which is gated behind Cross-Origin
Isolation (COI) headers. The bundled `coi_service_worker.js` handles this automatically.

### 1. Register the service worker

Add this snippet **before** any other `<script>` tags in `web/index.html`:

```html
<script>
  if (typeof SharedArrayBuffer === 'undefined') {
    const reloaded = sessionStorage.getItem('coi-reload');
    if (!reloaded) {
      sessionStorage.setItem('coi-reload', '1');
      navigator.serviceWorker.register('/coi_service_worker.js')
        .then(() => location.reload());
    } else {
      sessionStorage.removeItem('coi-reload');
    }
  }
</script>
```

### 2. Load the glue script

```html
<!-- Spawns bitnet_worker.js (owns the WASM module, off the UI thread) and
     defines the async window.BitNetWasm. Only this one tag is needed. -->
<script src="bitnet_glue.js"></script>
```

`tool/build_web.sh` produces four artefacts and stages them into `example/web/`:
`bitnet_bridge.js` + `bitnet_bridge.wasm` (Emscripten module), `bitnet_worker.js`
(the Web Worker that owns the module), and `bitnet_glue.js` (the main-thread
proxy). Copy all four into your own app's `web/` folder; only `bitnet_glue.js`
is referenced from `index.html` — the worker loads the bridge itself via
`importScripts`. `web/bitnet_worker.js` and `web/bitnet_glue.js` ship with the
package.

> **Web is desktop-browser only.** The model is ~1.1 GB and lives in the WASM
> heap during inference, so a tab needs multi-GB of memory — fine on desktop
> Chrome/Firefox, not on mobile browsers. Inference runs in a Web Worker (off
> the UI thread), single-threaded scalar (**~1–2 tok/s** for the 2B model).
> Multi-threading (`-pthread` + `SharedArrayBuffer`, which the bundled COI
> service worker already enables) and a hand-written `wasm_simd128` i2_s kernel
> are the two speed follow-ups — see the comments in `tool/build_web.sh` and
> `src/ggml-bitnet-mad.cpp`.

---

## Building Native Libraries

> **Note:** Pre-built binaries will be distributed via GitHub Releases in a future beta.
> For now, you must compile the C++ bridge yourself.

### Prerequisites

- CMake 3.22+
- A C++17 compiler (Clang on Apple, MSVC or Clang on Windows, GCC/Clang on Linux)
- [llama.cpp](https://github.com/ggerganov/llama.cpp) source (or the BitNet fork: [bitnet.cpp](https://github.com/microsoft/BitNet))

### Steps (Desktop)

```bash
# 1. Clone llama.cpp alongside this package.
git clone https://github.com/ggerganov/llama.cpp ../llama.cpp

# 2. Build the bridge as a shared library.
mkdir build && cd build
cmake .. \
  -DLLAMA_DIR=../../llama.cpp \
  -DCMAKE_BUILD_TYPE=Release
cmake --build . --config Release

# 3. Copy the output to the right location.
# macOS:  cp libbitnet_bridge.dylib <your_app>/macos/
# Linux:  cp libbitnet_bridge.so    <your_app>/linux/
# Windows: copy bitnet_bridge.dll   <your_app>\windows\
```

### Android

Cross-compile with the Android NDK using `CMakeLists.txt` in `native/`.
The output `libbitnet_bridge.so` must be placed in
`android/app/src/main/jniLibs/arm64-v8a/`.

### iOS

Prebuilt `.xcframework`s already ship in `ios/Frameworks/` (device `arm64` +
simulator `arm64`/`x86_64`) and are wired up via `vendored_frameworks` in the
podspec. `bitnet_bridge.xcframework`
is a static archive merged with llama/ggml, resolved at runtime through
`DynamicLibrary.process()`; `prism_bridge.xcframework` is a self-contained
dynamic framework, resolved through `DynamicLibrary.open(path)`. Rebuild them
whenever the C ABI changes — **this version (ABI v4) needs a rebuild**; until
then the engine refuses the old frameworks with a `BitNetLibraryLoadException`. Requires
macOS with Xcode + cmake + ninja + libtool/lipo:

```bash
BITNET_CPP=../bitnet.cpp ./tool/build_ios.sh              # bitnet_bridge.xcframework
PRISM_LLAMA_CPP=../prism-llama.cpp ./tool/build_ios_prism.sh  # prism_bridge.xcframework
```

### Web (WASM)

```bash
# Requires Emscripten (emsdk) on PATH.
source ~/emsdk/emsdk_env.sh
./tool/build_web.sh
# Produces (staged into example/web/):
#   bitnet_bridge.js + bitnet_bridge.wasm   (Emscripten module)
#   bitnet_glue.js                          (window.BitNetWasm glue, from web/)
```

`tool/build_web.sh` applies `native/patches/0001-i2s-portable-kernels.patch`
(the WASM path uses the portable scalar i2\_s kernels — no AVX2/NEON), builds
static `libllama.a` + `libggml.a` for wasm32 with `-fexceptions`, then links the
embind bridge (`native/bitnet_bridge_wasm.cc`) with a 32 MB stack and a 4 GB
memory ceiling. Copy the three artefacts into your app's `web/` folder and add
the two `<script>` tags from [Web Setup](#web-setup).

### PrismML (Ternary Bonsai) backend

Only needed if you use a `Ternary-Bonsai-*` model. It builds a **separate**
self-contained library from PrismML's llama.cpp fork (a different ggml ABI
than bitnet.cpp — the two libraries never share symbols). The fork checkout
must be **recent enough to define `GGML_TYPE_Q2_0`** (the `prism` branch as of
late 2026 does; an older checkout builds fine but fails to load any Bonsai
GGUF with "tensor ... has offset ..., expected ..."). Check with
`grep GGML_TYPE_Q2_0 <fork>/ggml/include/ggml.h`.

```bash
git clone --branch prism https://github.com/PrismML-Eng/llama.cpp.git ../prism-llama.cpp
./tool/build_linux_prism.sh                                             # Linux desktop / host tests
ANDROID_NDK=$HOME/Android/Sdk/ndk/<ver> ./tool/build_android_prism.sh   # arm64-v8a + x86_64
./tool/build_ios_prism.sh                                               # prism_bridge.xcframework
```

Every script — bitnet and prism — must be re-run after changing the C ABI
(currently v3; the Dart side refuses libraries of another version with a
clear error).

All three scripts drive `native/prism/CMakeLists.txt`, which links the fork
static and version-scripts the output down to just the `bn_*` C ABI. The
Android script drops `libprism_bridge.so` into `jniLibs/<abi>/`; the iOS
script produces `prism_bridge.xcframework` in `ios/Frameworks/`. No web build
yet.

---

## Architecture

```
BitNetSession              — chat / extract / summarize / assist (prompt templates,
 │                           token-budget history, JSON grammars, confidence)
 └── BitNetEngine (interface; generations are queued, never interleaved)
      ├── NativeEngine     — Android / iOS / desktop
      │    ├── Isolate      background worker (UI never blocks)
      │    └── NativeLibrary  dart:ffi → bn_* C ABI v4 (ffigen bindings)
      │         ├── bitnet_bridge.cc ─┐  shared core: native/bn_core.inc
      │         └── prism_bridge.cc  ─┘  (sampling, grammar, KV reuse per
      │                                    cache slot, abort)
      └── WebEngine        — Web: dart:js_interop → Web Worker → WASM

ModelCache                 — resumable download, SHA-256, backup-excluded storage
DeviceInspector            — RAM / thermal / power via JNIgen (Android) and
                             Objective-C interop (iOS/macOS); no platform channel
```

**Inference flow:**

1. `engine.load()` — RAM gate → download / verify → spawn isolate → `bn_init`
   → `bn_abi_version` check.
2. `generateTokens(prompt, options)` — `bn_set_sampling` (only when options
   change) → `bn_prompt_slot` (re-uses the longest prefix of the slot's KV
   cache, matched by token and then by text) →
   `bn_next_token_ex` loop (token bytes + log-probability) → UTF-8 reassembly
   → stop-marker detection → stream.
3. `cancelGeneration()` sets a shared native flag that the C layer polls during
   prefill and before every token.

---

## Beta Limitations

- Prebuilt libraries ship for Android (`arm64-v8a`, `x86_64`) and iOS (device
  `arm64` + simulator). macOS and Windows require building the bridge from
  source; web is built with `tool/build_web.sh`.
- iOS has been verified in the **simulator only**, not yet on a physical device.
- **The bundled iOS xcframeworks are out of date** (they predate ABI v2) and
  must be rebuilt on a Mac before iOS can load a model: see
  [ios/WORK_LEFT.md](ios/WORK_LEFT.md).
- The PrismML (`Ternary-Bonsai-*`, Q2\_0) backend is **native-only**, and the
  bundled Android/Linux PrismML libraries must be rebuilt from a recent
  `prism` branch of the fork to load Bonsai models (see
  [PrismML backend](#prismml-ternary-bonsai-backend)).
- Web is **desktop-browser only** and **single-threaded scalar** (~1–2 tok/s for
  the 2B model). The ~1.1 GB model lives in the WASM heap, so mobile browsers
  will run out of memory. Cancellation on web takes effect at the next token.
- macOS and Windows are untested.
- Chat persistence on the web keeps text only (no KV snapshot): see
  [Persistent chat → Web](#web).
- BitNet 2B-4T and Falcon3 are English-centric; use a Bonsai model for other
  languages.

---

## Contributing

Issues and PRs are welcome at
[github.com/IbrahimElmourchidi/bitnet_flutter_ai](https://github.com/IbrahimElmourchidi/bitnet_flutter_ai).

Please open an issue before sending a large PR so we can align on scope.

---

## License

MIT — see [LICENSE](LICENSE).

Published by [utanium.org](https://pub.dev/publishers/utanium.org/packages).
