import 'dart:async';

import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';

void main() {
  BitNetLog.enabled = true;
  BitNetLog.sink = _LogBuffer.instance.add;
  runApp(const BitNetExampleApp());
}

/// In-memory ring buffer for the Logs tab.
class _LogBuffer extends ChangeNotifier {
  static final instance = _LogBuffer();
  final List<String> lines = [];
  void add(String line) {
    lines.add(line);
    if (lines.length > 500) lines.removeRange(0, lines.length - 500);
    notifyListeners();
  }

  void clear() {
    lines.clear();
    notifyListeners();
  }
}

class BitNetExampleApp extends StatelessWidget {
  const BitNetExampleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'BitNet Flutter AI',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF6750A4)),
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  /// The app's one chat. Opened at startup from disk (saved after every
  /// turn) and kept across model switches: only its engine changes.
  BitNetSession? _session;

  /// Saves the chat and its KV snapshot when the app is backgrounded.
  BitNetLifecycleWatch? _lifecycle;
  BitNetRag? _rag;
  DeviceProfile? _profile;
  DeviceHealth? _health;
  BitNetModelInfo _selectedModel = BitNetCatalog.defaultModel;
  // The model currently loaded into _session, or null if none. Distinct from
  // _selectedModel so the UI can detect when the selection has diverged and
  // offer to (re)load — without this, switching models after one is loaded
  // silently does nothing.
  BitNetModelInfo? _loadedModel;
  // Whether the user picked a model; until then the recommended one is shown.
  bool _userSelected = false;
  // Measured speeds (tokens per second) by model id, from this or an earlier
  // launch.
  Map<String, double> _speeds = const {};
  bool _measuring = false;
  // Which catalog models are already downloaded, keyed by model id. Drives the
  // "Cached / Needs download" badge in the model picker.
  Map<String, bool> _cachedStatus = const {};

  _LoadState _state = _LoadState.idle;
  double _progress = 0;
  String? _errorMsg;

  @override
  void initState() {
    super.initState();
    _openSession();
    _profileDevice();
    _refreshHealth();
    _refreshCacheStatus();
  }

  Future<void> _openSession() async {
    final session = await BitNetSession.open(
      systemPrompt:
          'You are a helpful, concise assistant running fully on-device.',
      // Bring back up to 2 earlier exchanges about the same thing, once
      // they are no longer in the model's window.
      recallExchanges: 2,
    );
    if (!mounted) return;
    _lifecycle = session.watchAppLifecycle();
    setState(() => _session = session);
  }

  /// Live memory / thermal / power snapshot (direct native interop — no
  /// platform channel). Refreshed on demand from the Device tab.
  Future<void> _refreshHealth() async {
    final health = await DeviceInspector.instance.health();
    if (!mounted) return;
    setState(() => _health = health);
  }

  Future<void> _profileDevice() async {
    final profile = await DeviceProfile.current();
    final speeds = await SpeedStore.all();
    // The model to suggest: a suitable one that is already downloaded, else
    // the best one for this device. Throws when none fits.
    BitNetModelInfo? suggested;
    try {
      suggested = await BitNet.chooseModel();
    } on BitNetUnsupportedDeviceException {
      suggested = null;
    }
    if (!mounted) return;
    setState(() {
      _profile = profile;
      _speeds = speeds;
      if (!_userSelected && _loadedModel == null && suggested != null) {
        _selectedModel = suggested;
      }
    });
  }

  /// Times the loaded model for a few seconds and remembers the result, so
  /// the picker shows the real speed instead of the estimate.
  Future<void> _measureSpeed() async {
    final engine = _session?.engine;
    if (engine == null || _measuring) return;
    setState(() => _measuring = true);
    try {
      await SpeedStore.save(await engine.benchmark());
      final speeds = await SpeedStore.all();
      if (mounted) setState(() => _speeds = speeds);
    } on BitNetException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } finally {
      if (mounted) setState(() => _measuring = false);
    }
  }

  /// Refreshes which catalog models are already downloaded on disk. Called on
  /// startup and after a load completes (a fresh download may have landed).
  Future<void> _refreshCacheStatus() async {
    // On the web the browser keeps the models; there is no list to show.
    if (kIsWeb) return;
    final status = await ModelCache.cachedStatus(BitNetCatalog.all);
    if (!mounted) return;
    setState(() => _cachedStatus = status);
  }

  Future<void> _loadEngine() async {
    final session = _session;
    if (session == null) return; // still opening (a moment at startup)
    // Release the previous model first: its engine owns a native context +
    // inference isolate (two full models won't fit in RAM). Its KV snapshot
    // is saved, so switching back later does not re-read the chat. The
    // conversation itself stays in the session.
    setState(() {
      _state = _LoadState.loading;
      _errorMsg = null;
      _progress = 0;
      _rag = null;
      _loadedModel = null;
    });
    await session.saveSnapshot();
    final previous = await session.detachEngine();
    await previous?.dispose();

    final target = _selectedModel;
    final engine = BitNetEngine(model: target);
    try {
      await engine.load(
        onProgress: (p) {
          // The model is ~1 GB; the user can leave this screen mid-download, so
          // every callback that outlives the widget has to be dropped.
          if (!mounted) return;
          setState(() => _progress = p);
        },
      );
      // Continues the same chat on this model (and restores its KV snapshot
      // when one was saved for it).
      await session.attachEngine(engine);
      final rag = BitNetRag(
        session: session,
        source: AssetKnowledgeSource(
          assetPaths: const ['assets/knowledge/bitnet_faq.md'],
        ),
      );
      await rag.warmUp();
      if (!mounted) {
        // Widget went away while the model was loading — nothing will ever
        // dispose this engine, so release the native context here.
        await session.detachEngine();
        await engine.dispose();
        return;
      }
      setState(() {
        _rag = rag;
        _loadedModel = target;
        _state = _LoadState.ready;
      });
      // A download may have just completed — reflect it in the picker badges.
      _refreshCacheStatus();
    } catch (e) {
      // Catches everything, not just BitNetException, so a stray error can
      // never strand the UI on "Loading" with no message and no way to retry.
      await session.detachEngine();
      await engine.dispose();
      if (!mounted) return;
      setState(() {
        _state = _LoadState.error;
        _errorMsg = e is BitNetException ? e.message : e.toString();
      });
    }
  }

  @override
  void dispose() {
    // Fire-and-forget: dispose() is synchronous, but the chat must still be
    // saved and the native context (~1 GB of weights) freed.
    _lifecycle?.dispose();
    final session = _session;
    if (session != null) {
      session
          .persist()
          .then((_) => session.detachEngine())
          .then((engine) => engine?.dispose());
    }
    super.dispose();
  }

  /// The session, once a model is loaded into it.
  BitNetSession? get _readySession =>
      _state == _LoadState.ready ? _session : null;

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 6,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('BitNet Flutter AI'),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: _StatusChip(state: _state),
            ),
          ],
          bottom: const TabBar(
            isScrollable: true,
            tabs: [
              Tab(text: 'Device'),
              Tab(text: 'Chat'),
              Tab(text: 'Extract'),
              Tab(text: 'Summarise'),
              Tab(text: 'Ask (RAG)'),
              Tab(text: 'Logs'),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _DeviceTab(
              profile: _profile,
              health: _health,
              onRefreshHealth: _refreshHealth,
              speeds: _speeds,
              measuring: _measuring,
              onMeasureSpeed: _measureSpeed,
              cachedStatus: _cachedStatus,
              selectedModel: _selectedModel,
              loadedModel: _loadedModel,
              onSelectModel: (m) => setState(() {
                _userSelected = true;
                _selectedModel = m;
              }),
              state: _state,
              progress: _progress,
              errorMsg: _errorMsg,
              onLoad: _loadEngine,
            ),
            _ChatTab(session: _session, ready: _state == _LoadState.ready),
            _ExtractTab(session: _readySession),
            _SummariseTab(session: _readySession),
            _RagTab(rag: _rag),
            const _LogsTab(),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Device tab
// ---------------------------------------------------------------------------

class _DeviceTab extends StatelessWidget {
  final DeviceProfile? profile;
  final DeviceHealth? health;
  final VoidCallback onRefreshHealth;

  /// Measured tokens per second by model id.
  final Map<String, double> speeds;
  final bool measuring;
  final VoidCallback onMeasureSpeed;

  /// Downloaded-on-disk status keyed by model id. A missing key is treated as
  /// not-yet-known (cache scan still in flight).
  final Map<String, bool> cachedStatus;
  final BitNetModelInfo selectedModel;
  final BitNetModelInfo? loadedModel;
  final ValueChanged<BitNetModelInfo> onSelectModel;
  final _LoadState state;
  final double progress;
  final String? errorMsg;
  final VoidCallback onLoad;

  const _DeviceTab({
    required this.profile,
    required this.health,
    required this.onRefreshHealth,
    required this.speeds,
    required this.measuring,
    required this.onMeasureSpeed,
    required this.cachedStatus,
    required this.selectedModel,
    required this.loadedModel,
    required this.onSelectModel,
    required this.state,
    required this.progress,
    required this.errorMsg,
    required this.onLoad,
  });

  /// Why [m] cannot run here, or how fast it is: measured, or estimated ("~").
  String _fit(BitNetModelInfo m) {
    if (!profile!.supports(m)) return 'not available on ${profile!.os}';
    if (!profile!.canRun(m)) return 'needs ${_gb(m.minimumRamBytes)} RAM';
    final measured = speeds[m.id];
    if (measured != null) return '${measured.toStringAsFixed(1)} tok/s';
    return '~${profile!.estimateTokensPerSecond(m).toStringAsFixed(1)} tok/s';
  }

  @override
  Widget build(BuildContext context) {
    if (profile == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final canRun = profile!.canRun(selectedModel);

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _Card(
          title: 'Device profile',
          children: [
            _Kv('OS / ABI', '${profile!.os} / ${profile!.abi}'),
            _Kv(
              'CPU cores',
              '${profile!.cpuCores} (${profile!.inferenceThreads} used)',
            ),
            _Kv(
              'RAM',
              _gb(profile!.isRamKnown ? profile!.totalRamBytes : null),
            ),
          ],
        ),
        const SizedBox(height: 12),
        _Card(
          title: 'Device health',
          children: [
            if (health == null)
              const _Kv('Status', 'reading…')
            else ...[
              _Kv('Available RAM', _gb(health!.availableRamBytes)),
              _Kv('Low memory', _yesNo(health!.lowMemory)),
              _Kv('Thermal', health!.thermal.name),
              _Kv('Low power mode', _yesNo(health!.lowPowerMode)),
              _Kv('Throttle heavy work', health!.shouldThrottle ? 'yes' : 'no'),
            ],
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: onRefreshHealth,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('Refresh'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        _Card(
          title: 'Available models',
          children: [
            // A plain ListTile acting as a radio row (tap to select).
            for (final m in BitNetCatalog.all)
              ListTile(
                onTap: state == _LoadState.loading
                    ? null
                    : () => onSelectModel(m),
                enabled: state != _LoadState.loading,
                leading: Icon(
                  m == selectedModel
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  color: m == selectedModel
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
                title: Text(m.displayName),
                subtitle: Text(
                  '${m.isBitNet ? "BitNet" : "Not BitNet"} • '
                  '${(m.ggufSizeBytes / (1024 * 1024)).toStringAsFixed(0)} MB • '
                  '${_fit(m)}',
                  style: const TextStyle(fontSize: 12),
                ),
                trailing: kIsWeb
                    ? null
                    : _CacheBadge(cached: cachedStatus[m.id]),
              ),
          ],
        ),
        const SizedBox(height: 12),
        _Card(
          title: 'Selected: ${selectedModel.displayName}',
          children: [
            _Kv('BitNet model', _yesNo(selectedModel.isBitNet)),
            _Kv('Runs here', _fit(selectedModel)),
            _Kv(
              'Size',
              '${selectedModel.paramsBillion}B parameters, '
                  '${selectedModel.quantization.name.toUpperCase()}',
            ),
            _Kv('Context window', '${selectedModel.contextLength} tokens'),
            _Kv(
              'Capabilities',
              selectedModel.capabilities.map((c) => c.name).join(', '),
            ),
            if (state == _LoadState.ready && selectedModel == loadedModel)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: measuring ? null : onMeasureSpeed,
                  icon: const Icon(Icons.speed, size: 18),
                  label: Text(measuring ? 'Measuring…' : 'Measure speed'),
                ),
              ),
          ],
        ),
        const SizedBox(height: 16),
        if (state == _LoadState.loading) ...[
          LinearProgressIndicator(value: progress > 0 ? progress : null),
          const SizedBox(height: 8),
          if (progress > 0)
            // Covers both phases: model download, then (on web) the WASM
            // model-load progress reported during bn_init.
            Center(child: Text('Loading… ${(progress * 100).toInt()}%'))
          else
            const Center(child: Text('Initialising…')),
        ] else if (state == _LoadState.error) ...[
          Text(
            errorMsg ?? 'Failed to load engine.',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
          const SizedBox(height: 8),
          FilledButton(onPressed: onLoad, child: const Text('Retry')),
        ] else if (state == _LoadState.ready && selectedModel == loadedModel)
          const Center(child: Text('Engine ready — switch tabs to use it.'))
        else if (state == _LoadState.ready)
          // A different model is selected than the one loaded — offer to switch.
          Column(
            children: [
              Text(
                '${loadedModel?.displayName ?? "A model"} is loaded. '
                'Load ${selectedModel.displayName} instead?',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: canRun ? onLoad : null,
                child: Text('Switch to ${selectedModel.displayName}'),
              ),
            ],
          )
        else
          FilledButton(
            onPressed: canRun ? onLoad : null,
            child: const Text('Load model'),
          ),
      ],
    );
  }
}

String _gb(int? bytes) => bytes == null
    ? 'unknown'
    : '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';

String _yesNo(bool? v) => v == null ? 'unknown' : (v ? 'yes' : 'no');

// ---------------------------------------------------------------------------
// Chat tab
// ---------------------------------------------------------------------------

class _ChatTab extends StatefulWidget {
  /// The app's chat (null while it is being opened at startup).
  final BitNetSession? session;

  /// Whether a model is loaded, so messages can be sent.
  final bool ready;
  const _ChatTab({required this.session, required this.ready});

  @override
  State<_ChatTab> createState() => _ChatTabState();
}

class _ChatTabState extends State<_ChatTab> with AutomaticKeepAliveClientMixin {
  final _ctrl = TextEditingController();
  final _scroll = ScrollController();

  /// The message being answered. The session adds it to its transcript only
  /// once the turn starts, so it is shown from here until the reply is done.
  String? _pending;

  /// Live reply text. Held in a [ValueNotifier] rather than in State because a
  /// `setState` per token rebuilt every bubble in the list — on the same CPU
  /// that is busy decoding the model.
  final _streaming = ValueNotifier<String>('');
  StreamSubscription<String>? _sub;
  String? _error;

  bool get _busy => _pending != null;

  /// TabBarView only keeps adjacent pages alive; keep the scroll position.
  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _sub?.cancel();
    _ctrl.dispose();
    _scroll.dispose();
    _streaming.dispose();
    super.dispose();
  }

  /// Keeps the newest text in view while streaming, unless the user has
  /// scrolled up to read back — then leave their position alone.
  void _followStream() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    if (pos.maxScrollExtent - pos.pixels > 120) return;
    pos.jumpTo(pos.maxScrollExtent);
  }

  void _send() => _run(_ctrl.text.trim(), (s, msg) => s.chat(msg));

  /// Asks the last message again. (Same as `session.regenerate()`, done in
  /// two steps so the old reply leaves the screen before the new one streams.)
  Future<void> _retry() async {
    final s = widget.session;
    if (s == null || _busy) return;
    final last = await s.undoLastExchange();
    if (last != null) _run(last, (s, msg) => s.chat(msg));
  }

  void _run(
    String msg,
    Stream<String> Function(BitNetSession s, String msg) start,
  ) {
    final session = widget.session;
    if (session == null || !widget.ready || _busy || msg.isEmpty) return;
    _ctrl.clear();
    _streaming.value = '';
    setState(() {
      _pending = msg;
      _error = null;
    });

    void finish([Object? error]) {
      _sub = null;
      _streaming.value = '';
      if (!mounted) return;
      setState(() {
        _pending = null;
        _error = error?.toString();
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => _followStream());
    }

    try {
      _sub = start(session, msg).listen(
        (piece) {
          _streaming.value += piece;
          WidgetsBinding.instance.addPostFrameCallback((_) => _followStream());
        },
        onDone: finish,
        onError: finish,
      );
    } catch (e) {
      finish(e);
    }
  }

  Future<void> _clear() async {
    final session = widget.session;
    if (session == null || _busy) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear the chat?'),
        content: const Text(
          'Deletes the conversation and what the model remembered about '
          'you, on this device.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await session.clear();
    if (mounted) setState(() => _error = null);
  }

  Future<void> _undo() async {
    await widget.session?.undoLastExchange();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // required by AutomaticKeepAliveClientMixin
    final session = widget.session;
    if (session == null) return const _NotReady();
    var messages = session.transcript;
    // The message being answered is already in the transcript; it is shown
    // by the pending bubble until the reply is done.
    if (_pending != null &&
        messages.isNotEmpty &&
        messages.last.role == ChatRole.user &&
        messages.last.text == _pending) {
      messages = messages.sublist(0, messages.length - 1);
    }
    final usage = session.contextUsage;
    final extra = (_pending != null ? 2 : 0) + (_error != null ? 1 : 0);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 0),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '${messages.length} messages · ${session.facts.length} facts'
                  '${usage == null ? '' : ' · context ${(usage.fraction * 100).round()}%'}'
                  '${widget.ready ? '' : ' · load a model to chat'}',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              IconButton(
                onPressed: _busy || messages.isEmpty || !widget.ready
                    ? null
                    : _retry,
                icon: const Icon(Icons.refresh),
                tooltip: 'Regenerate the last reply',
              ),
              IconButton(
                onPressed: _busy || messages.isEmpty ? null : _undo,
                icon: const Icon(Icons.undo),
                tooltip: 'Remove the last exchange',
              ),
              IconButton(
                onPressed: _busy || messages.isEmpty ? null : _clear,
                icon: const Icon(Icons.delete_outline),
                tooltip: 'Clear the chat',
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            controller: _scroll,
            padding: const EdgeInsets.all(12),
            itemCount: messages.length + extra,
            itemBuilder: (ctx, i) {
              if (i < messages.length) {
                final m = messages[i];
                return _Bubble(
                  key: ValueKey(m.id),
                  role: m.role == ChatRole.user ? 'user' : 'assistant',
                  body: m.text,
                  note: !m.interrupted
                      ? null
                      : m.role == ChatRole.user
                      ? 'Not answered: the app closed first. Tap ↻ to ask again.'
                      : 'Reply cut off.',
                );
              }
              final k = i - messages.length;
              if (_pending != null && k == 0) {
                return _Bubble(role: 'user', body: _pending!);
              }
              if (_pending != null && k == 1) {
                // Only this bubble rebuilds per token.
                return ValueListenableBuilder<String>(
                  valueListenable: _streaming,
                  builder: (_, text, __) =>
                      _Bubble(role: 'assistant', body: text),
                );
              }
              return _Bubble(role: 'assistant', body: 'Error: $_error');
            },
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _ctrl,
                    enabled: !_busy && widget.ready,
                    decoration: InputDecoration(
                      hintText: widget.ready
                          ? 'Message…'
                          : 'Load a model first',
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => _send(),
                  ),
                ),
                const SizedBox(width: 4),
                if (_busy)
                  IconButton.filled(
                    onPressed: () => widget.session?.stop(),
                    icon: const Icon(Icons.stop),
                    tooltip: 'Stop',
                  )
                else
                  IconButton.filled(
                    onPressed: widget.ready ? _send : null,
                    icon: const Icon(Icons.send),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Extract tab — structured extraction with confidence (expense logging)
// ---------------------------------------------------------------------------

/// The shape a voice/text expense entry is turned into.
const _expenseShape = JsonShape({
  'amount': JsonField.number(description: 'Amount of money spent'),
  'currency': JsonField.enumOf([
    'EGP',
    'USD',
    'EUR',
  ], description: 'Assume EGP when no currency is mentioned'),
  'vendor': JsonField.string(
    nullable: true,
    description: 'Shop, brand or payee, if named',
  ),
  'category': JsonField.enumOf([
    'food',
    'groceries',
    'transport',
    'utilities',
    'shopping',
    'health',
    'other',
  ]),
  'date': JsonField.date(nullable: true, description: 'When it happened'),
});

const _expenseExamples = [
  ExtractExample('paid 40 dollars for an uber this morning', {
    'amount': 40,
    'currency': 'USD',
    'vendor': 'Uber',
    'category': 'transport',
    'date': '2026-11-13',
  }),
  ExtractExample('electricity bill 150', {
    'amount': 150,
    'currency': 'EGP',
    'vendor': null,
    'category': 'utilities',
    'date': null,
  }),
  ExtractExample('bought vegetables and bread from Carrefour for 320', {
    'amount': 320,
    'currency': 'EGP',
    'vendor': 'Carrefour',
    'category': 'groceries',
    'date': null,
  }),
];

class _ExtractTab extends StatefulWidget {
  final BitNetSession? session;
  const _ExtractTab({required this.session});

  @override
  State<_ExtractTab> createState() => _ExtractTabState();
}

class _ExtractTabState extends State<_ExtractTab>
    with AutomaticKeepAliveClientMixin {
  final _ctrl = TextEditingController(
    text: 'I spent 250 EGP at the supermarket yesterday',
  );
  ExtractResult? _result;
  String? _error;
  int? _ms;
  bool _busy = false;

  /// Below this confidence the app asks the user to confirm instead of saving.
  static const _threshold = 0.5;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final session = widget.session;
    if (session == null || _busy || _ctrl.text.trim().isEmpty) return;
    setState(() {
      _busy = true;
      _result = null;
      _error = null;
    });
    final sw = Stopwatch()..start();
    try {
      final r = await session.extract(
        _ctrl.text,
        shape: _expenseShape,
        instructions: "Extract the expense from the user's sentence.",
        examples: _expenseExamples,
        today: DateTime.now(),
      );
      if (!mounted) return;
      setState(() {
        _result = r;
        _ms = sw.elapsedMilliseconds;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e is BitNetException ? e.message : '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // required by AutomaticKeepAliveClientMixin
    if (widget.session == null) return const _NotReady();
    final r = _result;
    final scheme = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        TextField(
          controller: _ctrl,
          minLines: 2,
          maxLines: 4,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            labelText: 'Expense, as you would say it',
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: FilledButton(
                onPressed: _busy ? null : _run,
                child: Text(_busy ? 'Extracting…' : 'Extract'),
              ),
            ),
            if (_busy) ...[
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: () => widget.session?.stop(),
                icon: const Icon(Icons.stop),
                label: const Text('Stop'),
              ),
            ],
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          'The first run processes the instructions and examples; later runs '
          'reuse them from the KV cache and only read the new sentence.',
          style: TextStyle(fontSize: 12),
        ),
        const SizedBox(height: 12),
        if (_error != null)
          Text(_error!, style: TextStyle(color: scheme.error)),
        if (r != null)
          _Card(
            title: r.isConfident(_threshold)
                ? 'Confident — save it'
                : 'Please confirm: ${r.uncertainFields(_threshold).join(', ')}',
            children: [
              for (final MapEntry(:key, :value) in r.value.entries)
                _FieldRow(
                  name: key,
                  value: value == null ? '—' : '$value',
                  confidence: r.fieldConfidence[key] ?? 1,
                  uncertain: (r.fieldConfidence[key] ?? 1) < _threshold,
                ),
              const Divider(),
              _Kv(
                'Overall confidence',
                '${(r.confidence * 100).toStringAsFixed(0)}%',
              ),
              if (_ms != null) _Kv('Time', '$_ms ms'),
              const SizedBox(height: 4),
              SelectableText(
                r.raw,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ],
          ),
      ],
    );
  }
}

class _FieldRow extends StatelessWidget {
  final String name;
  final String value;
  final double confidence;
  final bool uncertain;
  const _FieldRow({
    required this.name,
    required this.value,
    required this.confidence,
    required this.uncertain,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 80,
            child: Text(name, style: const TextStyle(fontSize: 13)),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: uncertain ? scheme.error : null,
              ),
            ),
          ),
          SizedBox(
            width: 56,
            child: LinearProgressIndicator(
              value: confidence,
              color: uncertain ? scheme.error : scheme.primary,
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 36,
            child: Text(
              '${(confidence * 100).toStringAsFixed(0)}%',
              textAlign: TextAlign.right,
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Summarise tab
// ---------------------------------------------------------------------------

class _SummariseTab extends StatefulWidget {
  final BitNetSession? session;
  const _SummariseTab({required this.session});

  @override
  State<_SummariseTab> createState() => _SummariseTabState();
}

class _SummariseTabState extends State<_SummariseTab>
    with AutomaticKeepAliveClientMixin {
  final _ctrl = TextEditingController(
    text:
        'BitNet b1.58 is a 1.58-bit quantised LLM architecture from Microsoft. '
        'It constrains every weight to -1, 0, or +1, which dramatically reduces '
        'model size and lets the network run on CPU without a GPU. The 2B-4T '
        'variant fits in roughly 1.1 GB on disk.',
  );
  SummaryStyle _style = SummaryStyle.paragraph;
  String _output = '';
  bool _busy = false;

  /// See the note on _ChatTabState.wantKeepAlive.
  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final session = widget.session;
    if (session == null || _busy) return;
    setState(() {
      _busy = true;
      _output = '';
    });
    try {
      final out = await session.summarize(_ctrl.text, style: _style);
      if (!mounted) return;
      setState(() => _output = out);
    } catch (e) {
      if (!mounted) return;
      setState(() => _output = 'Error: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // required by AutomaticKeepAliveClientMixin
    if (widget.session == null) return const _NotReady();
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        TextField(
          controller: _ctrl,
          maxLines: 8,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            labelText: 'Text to summarise',
          ),
        ),
        const SizedBox(height: 12),
        SegmentedButton<SummaryStyle>(
          segments: const [
            ButtonSegment(
              value: SummaryStyle.paragraph,
              label: Text('Paragraph'),
            ),
            ButtonSegment(value: SummaryStyle.bullets, label: Text('Bullets')),
            ButtonSegment(value: SummaryStyle.tldr, label: Text('TL;DR')),
          ],
          selected: {_style},
          onSelectionChanged: (s) => setState(() => _style = s.first),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: FilledButton(
                onPressed: _busy ? null : _run,
                child: Text(_busy ? 'Working…' : 'Summarise'),
              ),
            ),
            if (_busy) ...[
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: () => widget.session?.stop(),
                icon: const Icon(Icons.stop),
                label: const Text('Stop'),
              ),
            ],
          ],
        ),
        const SizedBox(height: 16),
        if (_output.isNotEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: SelectableText(_output),
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// RAG tab
// ---------------------------------------------------------------------------

class _RagTab extends StatefulWidget {
  final BitNetRag? rag;
  const _RagTab({required this.rag});

  @override
  State<_RagTab> createState() => _RagTabState();
}

class _RagTabState extends State<_RagTab> with AutomaticKeepAliveClientMixin {
  final _ctrl = TextEditingController(text: 'How big is the BitNet download?');
  String _answer = '';
  List<RetrievedChunk> _citations = const [];
  bool _busy = false;

  /// See the note on _ChatTabState.wantKeepAlive.
  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _ask() async {
    final rag = widget.rag;
    if (rag == null || _busy) return;
    setState(() {
      _busy = true;
      _answer = '';
      _citations = const [];
    });
    try {
      final res = await rag.ask(_ctrl.text);
      if (!mounted) return;
      setState(() {
        _answer = res.answer;
        _citations = res.citations;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _answer = 'Error: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // required by AutomaticKeepAliveClientMixin
    if (widget.rag == null) return const _NotReady();
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Text(
          'Asks the model with retrieved context from '
          'assets/knowledge/bitnet_faq.md.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _ctrl,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            labelText: 'Question',
          ),
          onSubmitted: (_) => _ask(),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: FilledButton(
                onPressed: _busy ? null : _ask,
                child: Text(_busy ? 'Thinking…' : 'Ask'),
              ),
            ),
            if (_busy) ...[
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: () => widget.rag?.stop(),
                icon: const Icon(Icons.stop),
                label: const Text('Stop'),
              ),
            ],
          ],
        ),
        const SizedBox(height: 16),
        if (_answer.isNotEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: SelectableText(_answer),
            ),
          ),
        if (_citations.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('Citations', style: Theme.of(context).textTheme.titleSmall),
          for (final c in _citations)
            ListTile(
              dense: true,
              title: Text(
                '${c.chunk.source}#${c.chunk.chunkIndex}',
                style: const TextStyle(fontFamily: 'monospace'),
              ),
              subtitle: Text(
                c.chunk.text,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Text('score ${c.score.toStringAsFixed(1)}'),
            ),
        ],
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Logs tab
// ---------------------------------------------------------------------------

class _LogsTab extends StatefulWidget {
  const _LogsTab();
  @override
  State<_LogsTab> createState() => _LogsTabState();
}

class _LogsTabState extends State<_LogsTab> {
  @override
  void initState() {
    super.initState();
    _LogBuffer.instance.addListener(_onChange);
  }

  @override
  void dispose() {
    _LogBuffer.instance.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final lines = _LogBuffer.instance.lines;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '${lines.length} log lines',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              TextButton.icon(
                onPressed: _LogBuffer.instance.clear,
                icon: const Icon(Icons.clear_all, size: 18),
                label: const Text('Clear'),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.builder(
            reverse: true,
            itemCount: lines.length,
            itemBuilder: (ctx, i) {
              final line = lines[lines.length - 1 - i];
              return Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 2,
                ),
                child: SelectableText(
                  line,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Shared widgets
// ---------------------------------------------------------------------------

enum _LoadState { idle, loading, ready, error }

class _StatusChip extends StatelessWidget {
  final _LoadState state;
  const _StatusChip({required this.state});

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (state) {
      _LoadState.idle => ('Idle', Colors.grey),
      _LoadState.loading => ('Loading', Colors.orange),
      _LoadState.ready => ('Ready', Colors.green),
      _LoadState.error => ('Error', Colors.red),
    };
    return Chip(
      label: Text(label, style: const TextStyle(fontSize: 12)),
      backgroundColor: color.withAlpha(40),
      side: BorderSide(color: color),
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
    );
  }
}

/// Small trailing badge indicating whether a model's GGUF is already on disk.
/// [cached] null → the cache scan is still running (shows a spinner).
class _CacheBadge extends StatelessWidget {
  final bool? cached;
  const _CacheBadge({required this.cached});

  @override
  Widget build(BuildContext context) {
    if (cached == null) {
      return const SizedBox(
        width: 16,
        height: 16,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }
    final (label, icon, color) = cached!
        ? ('Cached', Icons.check_circle, Colors.green)
        : ('Download', Icons.download, Colors.blueGrey);
    return Chip(
      avatar: Icon(icon, size: 16, color: color),
      label: Text(label, style: const TextStyle(fontSize: 11)),
      backgroundColor: color.withAlpha(30),
      side: BorderSide(color: color),
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
  }
}

class _NotReady extends StatelessWidget {
  const _NotReady();
  @override
  Widget build(BuildContext context) => const Center(
    child: Padding(
      padding: EdgeInsets.all(24),
      child: Text(
        'Engine not loaded yet.\nGo to the Device tab and tap "Load model".',
        textAlign: TextAlign.center,
      ),
    ),
  );
}

class _Card extends StatelessWidget {
  final String title;
  final List<Widget> children;
  const _Card({required this.title, required this.children});

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            ...children,
          ],
        ),
      ),
    );
  }
}

class _Kv extends StatelessWidget {
  final String k;
  final String v;
  const _Kv(this.k, this.v);
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Row(
      children: [
        SizedBox(width: 130, child: Text(k)),
        Expanded(
          child: Text(v, style: const TextStyle(fontFamily: 'monospace')),
        ),
      ],
    ),
  );
}

class _Bubble extends StatelessWidget {
  final String role;
  final String body;

  /// A line under the text, e.g. that the reply was cut off.
  final String? note;
  const _Bubble({super.key, required this.role, required this.body, this.note});
  @override
  Widget build(BuildContext context) {
    final isUser = role == 'user';
    final bg = isUser
        ? Theme.of(context).colorScheme.primaryContainer
        : Theme.of(context).colorScheme.surfaceContainerHighest;
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.all(10),
        constraints: const BoxConstraints(maxWidth: 480),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(12),
        ),
        child: note == null
            ? SelectableText(body)
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  SelectableText(body),
                  const SizedBox(height: 4),
                  Text(
                    note!,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(fontStyle: FontStyle.italic),
                  ),
                ],
              ),
      ),
    );
  }
}
