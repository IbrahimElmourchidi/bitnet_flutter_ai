import 'package:flutter/widgets.dart';

import 'bitnet_session.dart';

/// Saving a [BitNetSession] when the app leaves the foreground.
///
/// Lives apart from the session so that the session itself does not depend
/// on Flutter (it runs in plain Dart programs too).
extension BitNetSessionLifecycle on BitNetSession {
  /// Reacts to an app lifecycle change: when the app is hidden, paused or
  /// detached, saves the chat and its KV snapshot ([BitNetSession.persist]).
  /// Other states do nothing.
  ///
  /// The snapshot is written only when the chat changed since the last one,
  /// so the hidden → paused sequence writes it once. A turn still running
  /// is finished first; if the OS ends the app before that, the next launch
  /// only has a slower first reply.
  Future<void> handleAppLifecycle(
    AppLifecycleState state, {
    bool snapshot = true,
  }) async {
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        await persist(snapshot: snapshot);
      case AppLifecycleState.resumed:
      case AppLifecycleState.inactive:
        break;
    }
  }

  /// Calls [handleAppLifecycle] on every app lifecycle change until the
  /// returned watch is disposed. Needs a Flutter binding
  /// (`WidgetsFlutterBinding.ensureInitialized()`, which `runApp` does).
  ///
  /// ```dart
  /// final watch = session.watchAppLifecycle();
  /// // ... when the session is no longer used:
  /// watch.dispose();
  /// ```
  BitNetLifecycleWatch watchAppLifecycle({bool snapshot = true}) =>
      BitNetLifecycleWatch._(
        AppLifecycleListener(
          onStateChange: (s) => handleAppLifecycle(s, snapshot: snapshot),
        ),
      );
}

/// Returned by [BitNetSessionLifecycle.watchAppLifecycle]: stops watching
/// when disposed.
final class BitNetLifecycleWatch {
  final AppLifecycleListener _listener;
  BitNetLifecycleWatch._(this._listener);

  /// Stops saving on lifecycle changes.
  void dispose() => _listener.dispose();
}
