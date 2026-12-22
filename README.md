# bitnet\_flutter\_ai

> **Beta — `0.5.0-beta.1`.**  
> The public API is stable in shape but may change before `1.0.0`. Upgrading?
> See "Upgrading" in the [CHANGELOG](CHANGELOG.md).

Run Microsoft's [BitNet b1.58 2B-4T](https://huggingface.co/microsoft/bitnet-b1.58-2B-4T-gguf) — and nine other ternary/1-bit models from TII and PrismML — **fully on-device**, no server, no API key. Seven of the ten are BitNet models, and each is marked: see [Model catalog](#model-catalog).

```dart
final ai = await BitNet.start();            // picks, downloads and loads a model
await for (final text in ai.chat('Hello!')) {
  stdout.write(text);
}
```

| Platform | Status |
|---|---|
| Android (arm64-v8a / x86\_64) | Working — libraries included, for new and old 64-bit CPUs; verified on the emulator |
| iOS (arm64 device + simulator) | Beta — libraries included; tested in the simulator |
| Linux (x86\_64) | Working — libraries included; verified end-to-end |
| Web (desktop Chrome / Firefox) | Working — copy four files into your app ([Web Setup](#web-setup)); single-threaded, ~1–2 tok/s; desktop only; bitnet.cpp backend only |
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
| iOS | **15.0** | `arm64` (device), `arm64`/`x86_64` (simulator) | Flutter 3.50 sets this minimum. |
| macOS | 12.0 | `arm64`, `x86_64` | Bridge must be built from source. |
| Linux | glibc 2.34 (Ubuntu 22.04, Debian 12, Fedora 35) | `x86_64` with AVX2 (2013 and later) | Prebuilt libraries included; needs `libgomp1`, which nearly every desktop has. |
| Web | Chrome 92+ / Firefox 90+ (desktop) | wasm32 | Requires [COI headers](#web-setup); smaller BitNet models only (`supportsWeb`). |

**CPUs.** On Android the package ships two builds for `arm64-v8a` and picks the
right one when it loads: one for CPUs with the ARM dot product instructions
(most phones since 2018) and one for every older 64-bit CPU, such as the
Cortex-A53 in budget phones, which is slower. 32-bit phones
(`armeabi-v7a`) are not supported. On iOS an A13 chip or later is needed
(iPhone 11 or SE 2 and later).

### Device

| Resource | Minimum |
|---|---|
| Physical RAM | per model — `BitNetModelInfo.minimumRamBytes` (2–6 GB), enforced at `load()`. A phone sold as "4 GB" reports about 3.6 GB; that is taken into account (`ramTolerance`). |
| Free disk | the model file: 0.46 GB (Bonsai 1.7B) to 4 GB (Falcon3 10B); 1.19 GB for the default BitNet 2B-4T |

---

## Installation

Add to your `pubspec.yaml`:

```yaml
dependencies:
  bitnet_flutter_ai: ^0.5.0-beta.1
```

Then run:

```bash
flutter pub get
```

---

## Quick Start

```dart
import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';

final ai = await BitNet.start(
  onProgress: (p) => print('Downloading: ${(p * 100).round()}%'),
);
await for (final text in ai.chat('Explain ternary quantization')) {
  stdout.write(text);
}
```

That is all. `BitNet.start()` picks a BitNet model that suits the device,
downloads it the first time, loads it, and opens the app's chat. The chat is
saved after every turn and continues on the next launch. Call `ai.dispose()`
when the app no longer needs the model.

`ai.session` and `ai.engine` give access to everything below.

### Tell the user what to expect

```dart
final model = await BitNet.chooseModel();      // what start() would use
model.displayName;                             // "BitNet b1.58 2B-4T"
model.isBitNet;                                // true
model.ggufSizeBytes;                           // the download

final speed = await BitNet.expectedSpeed(model);
print('${speed.measured ? '' : 'about '}'
    '${speed.tokensPerSecond.toStringAsFixed(1)} tokens per second');

// Once it is loaded: the real speed on this device, in a few seconds.
// Remembered, so expectedSpeed() returns it from then on.
final real = await ai.measureSpeed();
```

Before a model was measured, the figure is an **estimate** from the CPU cores,
a short speed test and the model's size. It is calibrated on one laptop and has
not been checked on phones yet, so treat it as "slow, fine or fast" and call
`measureSpeed()` for a number you can rely on. A token is about three quarters
of an English word, and 4 tokens per second is about reading speed.

### Choosing the model yourself

The automatic choice is only a default. Pass `model:` and `BitNet.start()` uses
exactly that one:

```dart
final ai = await BitNet.start(model: BitNetCatalog.falconE_1bInstruct);
```

It can be any model from the catalog, one the user picked from a list, or
[your own](#model-catalog). To choose by your own rules, ask the device:

```dart
final device = await DeviceProfile.current();

for (final m in BitNetCatalog.all) {
  device.supports(m);                 // does this platform run it at all?
  device.canRun(m);                   // ...and is there enough RAM?
  device.isComfortableFor(m);         // ...and is it fast enough?
  device.estimateTokensPerSecond(m);
}

device.recommendedModel();                    // a BitNet model
device.recommendedModel(bitNetOnly: false);   // or any model in the catalog
device.recommendedModel(                      // or the best of your own list
  from: [BitNetCatalog.bitnet2B4T, BitNetCatalog.falconE_1bInstruct],
  minTokensPerSecond: 6,
);
```

A model that the platform or the device's RAM cannot run is still refused, with
an exception, before anything is downloaded.

### Without the shortcut

`BitNet.start()` is these steps:

```dart
final engine = BitNetEngine(model: BitNetCatalog.defaultModel);
await engine.load(onProgress: (p) => print('${(p * 100).round()}%'));

final session = await BitNetSession.open(
  engine: engine,
  systemPrompt: 'You are a helpful, concise assistant.',
);
session.watchAppLifecycle(); // saves the KV cache when the app is backgrounded

await for (final text in session.chat('Hello')) {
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
// One-shot helpers (do not touch chat history).
final tldr = await session.summarize(longText, style: SummaryStyle.tldr);
final answer = await session.assist('What is BitNet?', context: snippets);

// On-device RAG over bundled assets.
final rag = BitNetRag(
  session: session,
  source: AssetKnowledgeSource(assetPaths: ['assets/knowledge/faq.md']),
);
final result = await rag.ask('How big is the download?');
// Works for any script; Arabic is normalised (أ/إ/آ, ة/ه, tashkeel). Pass
// `tokenize:` for your own word splitting.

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
without the app. On Linux:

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

### `BitNet`

| Member | Description |
|---|---|
| `BitNet.start({model, bitNetOnly, systemPrompt, onProgress, options, store, threads})` | Chooses, downloads and loads a model, and opens the chat. |
| `BitNet.chooseModel({bitNetOnly})` | The model `start` would use. Prefers a suitable one that is already downloaded. |
| `BitNet.expectedSpeed(model)` | `(tokensPerSecond, measured)`: the measured speed, else an estimate. |
| `chat(message)`, `stop()`, `dispose()` | Talk, interrupt, save and free. |
| `measureSpeed()` | Real tokens per second; remembered on the device. |
| `model`, `device`, `session`, `engine` | What it uses underneath. |

### `DeviceProfile`

| Member | Description |
|---|---|
| `DeviceProfile.current({quickTest})` | OS, CPU, RAM and a CPU speed test of a fraction of a second (`quickTest: false` skips it). |
| `supports(m)`, `canRun(m)`, `isComfortableFor(m)` | Platform; platform + RAM; platform + RAM + speed. |
| `estimateTokensPerSecond(m)` | Rough guess before the download. |
| `recommendedModel({bitNetOnly, minTokensPerSecond, from})` | Best model for the device, or `null`. |
| `inferenceThreads` | CPU threads the engine uses: the fast cores, not all of them. |

### `BitNetEngine`

| Member | Description |
|---|---|
| `BitNetEngine({BitNetModelInfo model, int? threads})` | Native isolate engine, or WASM worker engine on web. `threads` overrides the automatic choice. |
| `Future<SpeedResult> benchmark({int tokens})` | Measures the loaded model's speed. |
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

`BitNetCatalog.all` lists the curated, SHA-256-pinned models and
`BitNetCatalog.bitNetModels` only the BitNet ones. Each says what it is:

- `isBitNet`: a BitNet b1.58 model, run by bitnet.cpp.
- `isTernary`: weights of −1, 0 and +1. True for every BitNet model, and also
  for Bonsai, which gets there another way and is not a BitNet model.

| Model | BitNet | Params | Quant | Min RAM | Web | License |
|---|---|---|---|---|---|---|
| `microsoft/bitnet-b1.58-2B-4T` | **yes** | 2.0B | I2_S | 3 GB | yes | MIT |
| `tiiuae/Falcon3-1B-Instruct-1.58bit` | **yes** | 1.7B | I2_S | 3 GB | yes | Falcon LLM |
| `tiiuae/Falcon3-3B-Instruct-1.58bit` | **yes** | 3.2B | I2_S | 4 GB | — | Falcon LLM |
| `tiiuae/Falcon3-7B-Instruct-1.58bit` | **yes** | 7.5B | I2_S | 5 GB | — | Falcon LLM |
| `tiiuae/Falcon3-10B-Instruct-1.58bit` | **yes** | 10.3B | I2_S | 6 GB | — | Falcon LLM |
| `tiiuae/Falcon-E-1B-Instruct` | **yes** | 1.7B | I2_S | 2 GB | yes | Falcon LLM |
| `tiiuae/Falcon-E-3B-Instruct` | **yes** | 3.1B | I2_S | 3 GB | yes | Falcon LLM |
| `prism-ml/Ternary-Bonsai-1.7B` | no† | 1.7B | PQ2_0 | 2 GB | — | Apache-2.0 |
| `prism-ml/Ternary-Bonsai-4B` | no† | 4.0B | PQ2_0 | 3 GB | — | Apache-2.0 |
| `prism-ml/Ternary-Bonsai-8B` | no† | 8.2B | PQ2_0 | 5 GB | — | Apache-2.0 |

"Web" is the models small enough for a browser tab (`supportsWeb`). Desktop and
phones run all of them, memory permitting.

**Your own model.** Any GGUF that a backend can run:

```dart
const mine = BitNetModelInfo.custom(
  id: 'my-org/my-bitnet',
  displayName: 'My BitNet',
  paramsBillion: 2.0,
  ggufFileName: 'my-bitnet-i2_s.gguf',
  ggufSizeBytes: 1187801280,
  ggufDownloadUrl: 'https://example.com/my-bitnet-i2_s.gguf',
  ggufSha256: '…',   // without it the download is not verified
);
final ai = await BitNet.start(model: mine);
```

It is a BitNet I2_S model unless you say otherwise (`quantization`,
`engineBackend`, `chatTemplate`; they must match the file).

`BitNetModelInfo.fromJson` / `toJson` let you keep the list on your server and
add models without an app update.

**Languages:** BitNet 2B-4T and Falcon3 are English-centric. For other
languages (e.g. Arabic input) prefer the Qwen3-based Ternary Bonsai models.

† **PrismML "Ternary Bonsai"** is a ternary Qwen3 model in a format of its own,
so it runs on a second native library (`libprism_bridge.so`, from PrismML's
llama.cpp fork), which ships with the package too. Both libraries have the same
`bn_*` C ABI and the engine picks the right one from `model.engineBackend`.
There is no web build of it.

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
| `BitNetLibraryLoadException` | Native library missing, or built for another bn ABI version (this release needs v4), or the CPU is too old for it |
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

Copy these four files from this package's `example/web/` into your app's `web/`
folder: `bitnet_glue.js` (the only one `index.html` names), `bitnet_worker.js`
(the Web Worker that owns the engine), and `bitnet_bridge.js` +
`bitnet_bridge.wasm` (the engine). Copy them again when you update the package.
`tool/build_web.sh` rebuilds them.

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

You do not need this to use the package: the libraries for Android, iOS and
Linux are included. It is for changing the native code or moving to a newer
upstream.

Each library is **one self-contained file**: the bridge plus llama.cpp and ggml,
exporting only the 18 functions of the `bn_*` C ABI (v4). The scripts fetch the
upstream sources at pinned commits, apply the patches in `native/patches/`,
build, and put the result where the package ships it:

| Script | Runs on | Produces |
|---|---|---|
| `tool/build_android.sh`, `tool/build_android_prism.sh` | Linux, macOS + NDK | `android/src/main/jniLibs/<abi>/` |
| `tool/build_linux.sh`, `tool/build_linux_prism.sh` | Linux | `linux/` |
| `tool/build_ios.sh`, `tool/build_ios_prism.sh` | macOS + Xcode | `ios/bitnet_flutter_ai/Frameworks/` |
| `tool/build_web.sh` | Linux, macOS + Emscripten | `example/web/` |

```bash
ANDROID_NDK=$HOME/Android/Sdk/ndk/28.2.13676358 ./tool/build_android.sh
./tool/build_linux.sh
```

**No Mac?** The GitHub Actions workflow `.github/workflows/native.yml` runs all
of them, the iOS ones on GitHub's macOS machines, and offers the files as
downloads.

[BUILD_GUIDE.md](BUILD_GUIDE.md) has the details, the desktop platforms without
prebuilt libraries (macOS, Windows), and how to check a build.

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

- Android is tested on the x86_64 emulator, and the ARM code on an emulated
  CPU. It has not been measured on a physical phone in this version, so the
  speed estimates for phones are uncalibrated.
- macOS and Windows have no prebuilt libraries and are untested.
- 32-bit Android phones (`armeabi-v7a`) are not supported.
- The Bonsai models do not run on the web.
- Web is **desktop-browser only** and **single-threaded scalar** (~1–2 tok/s for
  the 2B model). The model lives in the browser tab's memory, so mobile browsers
  will run out of it. Cancellation on web takes effect at the next token.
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

This package is MIT: see [LICENSE](LICENSE). The code it is built on also allows
commercial and closed-source apps:

| Part | License |
|---|---|
| bitnet.cpp, llama.cpp, ggml, PrismML's fork | MIT |
| LLVM runtime (`libomp`, `libc++`) inside the Android and web libraries | Apache-2.0 with LLVM exceptions |
| GCC runtime (`libstdc++`, `libgcc`) inside the Linux libraries | GPL-3.0 with the GCC Runtime Library Exception, which puts no conditions on your app |
| Dart dependencies | BSD-3-Clause |

These licenses ask you to pass on their notices. They are in
[THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES), and Flutter adds them to your
app's license page (`showLicensePage`) by itself.

**Models have their own licenses.** They are not part of this package; your app
downloads them. `model.license` says which one applies:

- BitNet b1.58 2B-4T, the default: MIT. Ternary Bonsai: Apache-2.0.
- Falcon3 and Falcon-E: the
  [Falcon LLM license](https://falconllm.tii.ae/falcon-terms-and-conditions.html).
  It is free of charge, and requires you to follow its acceptable use policy.

`BitNet.start()` may choose a Falcon model on a phone that is too small or slow
for the default. To use MIT models only, choose the model yourself:

```dart
final device = await DeviceProfile.current();
final model = device.recommendedModel(
  from: BitNetCatalog.all.where((m) => m.license == 'MIT'),
); // null when none fits this device
```

Published by [utanium.org](https://pub.dev/publishers/utanium.org/packages).
