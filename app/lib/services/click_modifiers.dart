import 'package:flutter/foundation.dart';

import 'remote_client.dart';

/// How a click modifier is set.
enum ModLatch {
  off,

  /// For the next click (or drag) only, then it lets go by itself.
  once,

  /// Kept down until it's tapped off (Ctrl+click several files).
  locked,
}

/// Ctrl / Shift / Alt / Win for mouse clicks. A lit modifier is held down on
/// the PC ([RemoteClient.keyDown]), so it applies to whatever the mouse does
/// meanwhile: a click, a drag (Shift+drag extends a selection), even a scroll
/// (Ctrl+scroll zooms). The PC lets go of them by itself if the link drops.
///
/// Like a phone keyboard's Shift: a tap arms one for the next click, a quick
/// second tap (or a long press) locks it, and a tap on a lit one turns it off.
class ClickModifiers extends ChangeNotifier {
  ClickModifiers(this.client, {DateTime Function()? clock})
      : _clock = clock ?? DateTime.now {
    client.addListener(_onClient);
  }

  final RemoteClient client;
  final DateTime Function() _clock;

  static const order = ['ctrl', 'shift', 'alt', 'win'];
  static const labels = {
    'ctrl': 'Ctrl',
    'shift': 'Shift',
    'alt': 'Alt',
    'win': 'Win',
  };

  /// A second tap this soon after arming one locks it.
  static const doubleTap = Duration(milliseconds: 350);

  final Map<String, ModLatch> _on = {};
  final Map<String, DateTime> _armedAt = {};
  bool _disposed = false;

  ModLatch of(String m) => _on[m] ?? ModLatch.off;
  bool get anyOn => _on.isNotEmpty;

  void tap(String m) {
    switch (of(m)) {
      case ModLatch.off:
        _set(m, ModLatch.once);
        _armedAt[m] = _clock();
      case ModLatch.once:
        final at = _armedAt[m];
        final quick = at != null && _clock().difference(at) < doubleTap;
        _set(m, quick ? ModLatch.locked : ModLatch.off);
      case ModLatch.locked:
        _set(m, ModLatch.off);
    }
  }

  void lock(String m) => _set(m, ModLatch.locked);

  /// A click or a drag just ended: let go of the one-shot modifiers.
  void afterClick() {
    for (final m in [..._on.keys]) {
      if (_on[m] == ModLatch.once) _set(m, ModLatch.off);
    }
  }

  /// Let go of everything (the remote is closing).
  void releaseAll() {
    for (final m in [..._on.keys]) {
      _set(m, ModLatch.off);
    }
  }

  void _set(String m, ModLatch v) {
    final was = of(m);
    if (was == v) return;
    if (v == ModLatch.off) {
      _on.remove(m);
      client.keyUp(m);
    } else {
      if (was == ModLatch.off) client.keyDown(m);
      _on[m] = v;
    }
    if (!_disposed) notifyListeners();
  }

  void _onClient() {
    // The PC let go of everything when the link dropped (and a new link's
    // server may not hold keys at all): show them off.
    if (!client.isConnected && _on.isNotEmpty) {
      _on.clear();
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    client.removeListener(_onClient);
    releaseAll();
    super.dispose();
  }
}
