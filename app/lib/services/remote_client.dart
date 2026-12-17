import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/widgets.dart';

enum ConnState { disconnected, connecting, connected, authFailed, error }

/// The PC's word on one [RemoteClient.launch] (`t:"launched"`), from servers
/// with [RemoteClient.launchReplies].
@immutable
class LaunchReply {
  const LaunchReply(this.id, this.state);

  /// The id [RemoteClient.launch] returned.
  final int id;

  /// One of [ok], [failed], [waiting], [already], [busy].
  final String state;

  /// Opened.
  static const String ok = 'ok';

  /// Not found, couldn't be opened, or the user cancelled a prompt at the PC.
  static const String failed = 'failed';

  /// Still starting after a couple of seconds: most likely Windows is showing
  /// a prompt at the PC. Not the last word: [ok] or [failed] follows.
  static const String waiting = 'waiting';

  /// The same target is still starting from an earlier tap; nothing new
  /// started.
  static const String already = 'already';

  /// The PC has too many launches still starting; nothing started.
  static const String busy = 'busy';

  static const Set<String> states = {ok, failed, waiting, already, busy};

  /// Every state but [waiting] is the last reply for its id.
  bool get isFinal => state != waiting;

  @override
  bool operator ==(Object other) =>
      other is LaunchReply && other.id == id && other.state == state;

  @override
  int get hashCode => Object.hash(id, state);

  @override
  String toString() => 'LaunchReply($id, $state)';
}

/// TCP client speaking the newline-delimited JSON protocol to the PC server.
///
/// Reliability ("rock-solid reconnect"): while [_wantConnected] is true it
/// auto-reconnects with a fast backoff; a ping/pong heartbeat detects silently
/// dropped ("half-open") links that never send a FIN; a handshake watchdog
/// covers a server that accepts the socket but never replies; and it reconnects
/// the moment the app returns to the foreground (where the OS often kills idle
/// sockets out from under us).
class RemoteClient extends ChangeNotifier with WidgetsBindingObserver {
  Socket? _sock;
  ConnState state = ConnState.disconnected;
  String serverName = '';
  String serverMac = '';
  String lastError = '';

  /// The server's reason when it rejected our hello ('bad_pin', 'locked', …);
  /// '' otherwise.
  String authError = '';

  /// Quick-launch apps configured on the PC (empty for older servers, which
  /// makes the Apps screen fall back to its built-in defaults).
  List<Map<String, dynamic>> serverApps = [];

  /// Last clipboard text received from the PC (clipboard sync).
  String pcClipboard = '';

  /// Set by [FileTransfer]; receives the file-transfer frames (file*). Kept off
  /// [notifyListeners] so a chunked transfer doesn't churn the whole UI tree.
  void Function(Map<String, dynamic> msg)? onFileFrame;

  /// What this link's server says it can do (the welcome's `caps`, e.g.
  /// `{"jp": 1}`). Empty for older servers; reset on every new socket.
  Map<String, dynamic> caps = const {};

  /// The PC's server relays JawnPlay commands (`caps.jp`). Says nothing about
  /// whether JawnPlay itself is installed or running.
  bool get jawnPlaySupported {
    final v = caps['jp'];
    return v is num && v >= 1;
  }

  // JawnPlay replies (`t:"jp"`). A stream rather than notifyListeners, like
  // onFileFrame: the JawnPlay screen polls every second, and RemoteScreen
  // (trackpad included) rebuilds on every client notification.
  final StreamController<Map<String, dynamic>> _jpFrames =
      StreamController<Map<String, dynamic>>.broadcast();

  /// Every JawnPlay reply from the PC, for [JawnPlayController].
  Stream<Map<String, dynamic>> get jpFrames => _jpFrames.stream;

  /// The PC's server says how each [launch] went (`caps.launch`), on
  /// [launchEvents]. Older servers say nothing.
  bool get launchReplies {
    final v = caps['launch'];
    return v is num && v >= 1;
  }

  /// The PC places the cursor itself for [moveExact] (`caps.mp`), so Windows'
  /// pointer acceleration doesn't land on top of the trackpad's own.
  bool get exactMoves {
    final v = caps['mp'];
    return v is num && v >= 1;
  }

  /// The PC can keep a modifier held across clicks ([keyDown] / [keyUp],
  /// `caps.hold`).
  bool get holdKeys {
    final v = caps['hold'];
    return v is num && v >= 1;
  }

  // Launch replies, off notifyListeners like jpFrames.
  final StreamController<LaunchReply> _launchEvents =
      StreamController<LaunchReply>.broadcast();

  /// How each [launch] went, for servers with [launchReplies]. Ids are never
  /// reused, and only the live socket's frames get here, so a reply always
  /// belongs to a launch sent on the current link; a launch whose link
  /// dropped first is never answered.
  Stream<LaunchReply> get launchEvents => _launchEvents.stream;

  // Ids for launch(); never reset, so a reply can't be taken for a newer
  // launch's.
  int _launchSeq = 0;

  String _host = '';
  int _port = 8770;
  String _pin = '';
  String deviceName = 'Phone';

  bool _wantConnected = false;
  bool _everConnected = false;
  int _retry = 0;
  int _failStreak = 0; // failed attempts in a row before the first welcome
  // Bumped by every connect attempt and by disconnect(); an attempt that
  // finishes after being superseded throws its socket away.
  int _gen = 0;
  Timer? _reconnectTimer;
  Timer? _heartbeatTimer;
  Timer? _probeTimer; // handshake watchdog / app-resume probe
  DateTime _lastInbound = DateTime.fromMillisecondsSinceEpoch(0);
  // Bytes of a line still arriving. Lines are split on the raw '\n' byte and
  // decoded whole: decoding each TCP read on its own garbles a character
  // whose UTF-8 bytes straddle two reads. The pieces are kept as they came
  // (each read's tail is copied once, here) and joined once, when the line's
  // '\n' arrives: a big frame (a JawnPlay library page is up to ~260 KB)
  // over many reads costs time in proportion to its size, never more.
  final BytesBuilder _pending = BytesBuilder(copy: false);

  /// Bumped every time the PC accepts us. Work that outlives one link (a
  /// macro waiting between steps) checks it so it never carries on into a
  /// different session — or a different PC.
  int session = 0;

  /// In-flight Quick View screenshot request (one-shot request/response).
  Completer<Uint8List>? _shotPending;

  /// In-flight monitor-list request.
  Completer<List<Map<String, dynamic>>>? _displaysPending;

  /// In-flight virtual-gamepad plug request (padconnect -> padstatus).
  Completer<bool>? _padPending;

  /// In-flight clipboard request (clipget -> clip).
  Completer<String?>? _clipPending;

  /// Whether the PC reported a virtual gamepad is available (ViGEmBus present).
  bool padReady = false;
  String padError = '';

  /// True when the last [padConnect] got no reply at all (link down, or a
  /// server too old to know the gamepad) rather than a driver failure.
  bool padNoReply = false;

  // Reconnect backoff (ms) by attempt — the first retry is near-instant.
  static const List<int> _backoffMs = [200, 500, 1000, 2000, 3000, 5000];
  // Heartbeat: ping this often; declare the link dead after this much silence.
  static const Duration _pingEvery = Duration(seconds: 4);
  static const Duration _deadAfter = Duration(seconds: 9);

  RemoteClient() {
    WidgetsBinding.instance.addObserver(this);
  }

  bool get isConnected => state == ConnState.connected;

  /// True while re-establishing a link that was previously live — lets the UI
  /// show a "Reconnecting…" hint over the controls instead of the first-time
  /// connecting screen.
  bool get isReconnecting =>
      _everConnected && state == ConnState.connecting && _wantConnected;

  /// The PIN this client connects with (the one last passed to [connect]).
  String get pin => _pin;

  /// The address this client connects to (the one last passed to
  /// [connect]); '' before that.
  String get host => _host;

  /// True once the PC has accepted us since the last [connect].
  bool get everConnected => _everConnected;

  /// True while a first connect keeps failing (3+ attempts in a row). It keeps
  /// retrying — a PC that's booting connects on its own — and [lastError]
  /// says why the attempts fail.
  bool get struggling =>
      !_everConnected &&
      _wantConnected &&
      state == ConnState.connecting &&
      _failStreak >= 3;

  Future<void> connect(String host, int port, String pin) async {
    _host = host;
    _port = port;
    _pin = pin;
    _wantConnected = true;
    _everConnected = false;
    _retry = 0;
    _failStreak = 0;
    lastError = '';
    authError = '';
    // The client is shared by every PC: what the last one sent (its app
    // list, its clipboard) must not show up — or launch — on this one.
    serverApps = [];
    pcClipboard = '';
    await _open();
  }

  void disconnect() {
    _wantConnected = false;
    _everConnected = false;
    _gen++; // a connect still in flight must not come back to life
    _reconnectTimer?.cancel();
    _stopTimers();
    _cleanupSocket();
    _setState(ConnState.disconnected);
  }

  Future<void> _open() async {
    final gen = ++_gen;
    _reconnectTimer?.cancel();
    _stopTimers();
    _cleanupSocket();
    caps = const {}; // the next welcome says what this server can do
    _setState(ConnState.connecting);
    try {
      final s = await Socket.connect(_host, _port,
          timeout: const Duration(seconds: 6));
      if (gen != _gen || !_wantConnected) {
        s.destroy(); // superseded by a newer attempt or disconnect()
        return;
      }
      s.setOption(SocketOption.tcpNoDelay, true);
      _sock = s;
      _pending.clear();
      _lastInbound = DateTime.now();
      // Bound to this socket: once we drop it ourselves (reconnect, rejected
      // PIN, disconnect) its late onDone/onError must not touch newer state.
      s.listen((d) {
        if (identical(_sock, s)) _onData(d);
      }, onError: (Object e) {
        if (identical(_sock, s)) _onError(e);
      }, onDone: () {
        if (identical(_sock, s)) _onDone();
      }, cancelOnError: true);
      _sendRaw({'t': 'hello', 'pin': _pin, 'name': deviceName});
      // Handshake watchdog: if no "welcome" arrives, drop and retry.
      _probeTimer?.cancel();
      _probeTimer = Timer(const Duration(seconds: 7), () {
        if (state == ConnState.connecting) _onDead();
      });
    } catch (e) {
      if (gen != _gen) return; // superseded; the newer attempt owns the state
      lastError = _friendly(e);
      _cleanupSocket();
      if (_wantConnected && !_everConnected && _unfixable(e)) {
        // A malformed address never starts working — show the error instead
        // of retrying forever.
        _wantConnected = false;
        _reconnectTimer?.cancel();
        _stopTimers();
        _setState(ConnState.error);
      } else if (_wantConnected) {
        _scheduleReconnect();
      } else {
        _setState(ConnState.error);
      }
    }
  }

  static bool _unfixable(Object e) =>
      e is ArgumentError || e.toString().contains('Failed host lookup');

  /// Feeds [data] to the line splitter as if the socket had read it.
  @visibleForTesting
  void debugReceive(List<int> data) => _onData(data);

  // A read's [start, end) without copying it: decoded (or joined into a new
  // buffer) before this read handler returns.
  static List<int> _slice(List<int> data, int start, int end) =>
      data is Uint8List
          ? Uint8List.sublistView(data, start, end)
          : data.sublist(start, end);

  void _onData(List<int> data) {
    _lastInbound = DateTime.now(); // any byte proves the link is alive
    final sock = _sock;
    var start = 0;
    while (true) {
      final nl = data.indexOf(0x0A, start);
      if (nl < 0) break;
      final List<int> bytes;
      if (_pending.isEmpty) {
        bytes = _slice(data, start, nl);
      } else {
        _pending.add(_slice(data, start, nl));
        bytes = _pending.takeBytes(); // the one join
      }
      start = nl + 1;
      final line = utf8.decode(bytes, allowMalformed: true).trim();
      if (line.isNotEmpty) {
        try {
          _handle(jsonDecode(line) as Map<String, dynamic>);
        } catch (_) {}
      }
      // A frame that dropped the link (a rejected PIN) ends this socket's
      // input; the rest of the read belongs to nobody.
      if (!identical(_sock, sock)) return;
    }
    if (start < data.length) _pending.add(data.sublist(start));
  }

  void _handle(Map<String, dynamic> msg) {
    switch (msg['t']) {
      case 'welcome':
        if (msg['ok'] == true) {
          serverName = (msg['server'] ?? _host).toString();
          serverMac = (msg['mac'] ?? '').toString();
          final c = msg['caps'];
          caps = c is Map<String, dynamic> ? c : const {};
          _retry = 0;
          _failStreak = 0;
          _everConnected = true;
          session++;
          _probeTimer?.cancel(); // handshake succeeded
          _setState(ConnState.connected);
          _startHeartbeat();
        } else {
          authError = (msg['err'] ?? '').toString();
          _wantConnected = false;
          _stopTimers(); // incl. the handshake watchdog
          _setState(ConnState.authFailed);
          _cleanupSocket();
        }
        break;
      case 'apps':
        final list = msg['apps'];
        if (list is List) {
          serverApps = list.whereType<Map<String, dynamic>>().toList();
          notifyListeners();
        }
        break;
      case 'clip':
        pcClipboard = (msg['s'] ?? '').toString();
        final c = _clipPending;
        _clipPending = null;
        if (c != null && !c.isCompleted) c.complete(pcClipboard);
        notifyListeners();
        break;
      case 'shot':
        final c = _shotPending;
        _shotPending = null;
        if (c != null && !c.isCompleted) {
          if (msg['err'] == true) {
            c.completeError('The PC could not capture the screen.');
          } else {
            try {
              c.complete(base64Decode((msg['img'] ?? '').toString()));
            } catch (e) {
              c.completeError(e);
            }
          }
        }
        break;
      case 'displays':
        final c = _displaysPending;
        _displaysPending = null;
        if (c != null && !c.isCompleted) {
          final list = msg['list'];
          c.complete(list is List
              ? list.whereType<Map<String, dynamic>>().toList()
              : const <Map<String, dynamic>>[]);
        }
        break;
      case 'padstatus':
        padReady = msg['ok'] == true;
        padError = (msg['err'] ?? '').toString();
        padNoReply = false;
        final c = _padPending;
        _padPending = null;
        if (c != null && !c.isCompleted) c.complete(padReady);
        notifyListeners();
        break;
      case 'fileack':
      case 'filedone':
      case 'filebeg':
      case 'filedat':
      case 'fileend':
      case 'fileabort':
        onFileFrame?.call(msg);
        break;
      case 'jp':
        _jpFrames.add(msg);
        break;
      case 'launched':
        // The server echoes our id as sent (always an int).
        final id = msg['id'], st = msg['state'];
        if (id is int && st is String && LaunchReply.states.contains(st)) {
          _launchEvents.add(LaunchReply(id, st));
        }
        break;
    }
  }

  // ---- heartbeat ----
  void _startHeartbeat() {
    _lastInbound = DateTime.now();
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(_pingEvery, (_) {
      if (state != ConnState.connected) return;
      if (DateTime.now().difference(_lastInbound) > _deadAfter) {
        _onDead();
      } else {
        ping();
      }
    });
  }

  void _stopTimers() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _probeTimer?.cancel();
    _probeTimer = null;
  }

  /// The link went silent (half-open, or never completed the handshake). Drop
  /// it and reconnect on the fastest backoff step.
  void _onDead() {
    if (!_wantConnected) return;
    lastError = _everConnected
        ? 'Connection lost — reconnecting…'
        : 'The PC accepted the connection but didn\'t answer — '
            'is JawnRemote Server running on that port?';
    _stopTimers();
    _cleanupSocket();
    _retry = 0;
    _scheduleReconnect();
  }

  void _onError(Object e) {
    lastError = _friendly(e);
    _stopTimers();
    _cleanupSocket();
    if (state == ConnState.authFailed) return; // stay on the Wrong PIN screen
    if (_wantConnected) {
      _scheduleReconnect();
    } else {
      _setState(ConnState.error);
    }
  }

  void _onDone() {
    _stopTimers();
    _cleanupSocket();
    if (state == ConnState.authFailed) return; // stay on the Wrong PIN screen
    if (!_everConnected) {
      lastError = 'The PC closed the connection — '
          'is JawnRemote Server running on that port?';
    }
    if (_wantConnected) {
      _scheduleReconnect();
    } else {
      _setState(ConnState.disconnected);
    }
  }

  void _scheduleReconnect() {
    _stopTimers();
    if (_reconnectTimer?.isActive ?? false) return; // already pending
    if (!_everConnected) _failStreak++;
    _setState(ConnState.connecting);
    final delay = _backoffMs[_retry.clamp(0, _backoffMs.length - 1)];
    _retry = (_retry + 1).clamp(0, _backoffMs.length - 1);
    _reconnectTimer = Timer(Duration(milliseconds: delay), () {
      if (_wantConnected) _open();
    });
  }

  // ---- app lifecycle: reconnect fast when returning to the foreground ----
  @override
  // ignore: avoid_renaming_method_parameters  (would shadow our `state` field)
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s != AppLifecycleState.resumed || !_wantConnected) return;
    if (state == ConnState.connected) {
      // The socket may have died while we were backgrounded. Ping now; if
      // nothing comes back shortly, treat it as dead and reconnect.
      final pingedAt = DateTime.now();
      ping();
      _probeTimer?.cancel();
      _probeTimer = Timer(const Duration(seconds: 3), () {
        if (state == ConnState.connected && _lastInbound.isBefore(pingedAt)) {
          _onDead();
        }
      });
    } else {
      // Mid-reconnect or dropped — retry now instead of waiting out the backoff.
      _retry = 0;
      _reconnectTimer?.cancel();
      _open();
    }
  }

  void _cleanupSocket() {
    final s = _sock;
    _sock = null; // first: destroy() may deliver onDone synchronously
    try {
      s?.destroy();
    } catch (_) {}
  }

  void _setState(ConnState s) {
    state = s;
    notifyListeners();
  }

  void _sendRaw(Map<String, dynamic> m) {
    final s = _sock;
    if (s == null) return;
    try {
      s.add(utf8.encode('${jsonEncode(m)}\n'));
    } catch (e) {
      _onError(e);
    }
  }

  String _friendly(Object e) {
    if (e is ArgumentError) return 'Invalid port.';
    final s = e.toString();
    if (s.contains('refused')) {
      return 'Connection refused — is the server running?';
    }
    if (s.contains('timed out') || s.contains('timeout')) {
      return 'Timed out — check the IP and that the firewall allows port $_port.';
    }
    if (s.contains('Network is unreachable')) return 'Network unreachable.';
    if (s.contains('No route to host') ||
        s.contains('Host is down') ||
        s.contains('Host is unreachable')) {
      return 'Can\'t reach the PC — is it on and on this Wi-Fi?';
    }
    if (s.contains('Failed host lookup')) {
      return 'That address isn\'t valid — enter the IP shown in the server window.';
    }
    return s.replaceFirst('SocketException: ', '');
  }

  /// Bumped whenever a click goes out, since a click can move the PC's text
  /// caret. The keyboard panel then forgets what it typed, so the phone
  /// keyboard can't rewrite that text (autocorrect, a re-picked swipe word)
  /// with backspaces at the new caret position.
  final ValueNotifier<int> caretMoved = ValueNotifier<int>(0);

  // ---- input API ----
  /// Relative move in mouse counts: Windows' pointer speed and acceleration
  /// apply on the PC.
  void move(int dx, int dy) => _sendRaw({'t': 'm', 'x': dx, 'y': dy});

  /// Move the PC cursor exactly (dx, dy) logical pixels (fractions add up on
  /// the PC). Only for servers with [exactMoves].
  void moveExact(double dx, double dy) =>
      _sendRaw({'t': 'm', 'x': _q(dx), 'y': _q(dy), 'p': 1});
  static double _q(double v) => (v * 1000).roundToDouble() / 1000;

  /// Hold a modifier ('ctrl', 'shift', 'alt' or 'win') down on the PC until
  /// [keyUp]. The PC lets go by itself if the link drops. Only for servers
  /// with [holdKeys].
  void keyDown(String k) => _sendRaw({'t': 'kd', 'k': k});
  void keyUp(String k) => _sendRaw({'t': 'ku', 'k': k});
  void click([String b = 'left']) {
    caretMoved.value++;
    _sendRaw({'t': 'click', 'b': b});
  }

  void mouseDown([String b = 'left']) {
    caretMoved.value++;
    _sendRaw({'t': 'down', 'b': b});
  }

  void mouseUp([String b = 'left']) => _sendRaw({'t': 'up', 'b': b});
  void scroll(int dy, [int dx = 0]) => _sendRaw({'t': 'scroll', 'y': dy, 'x': dx});
  void text(String s) => _sendRaw({'t': 'text', 's': s});
  void key(String k, [List<String> mods = const []]) =>
      _sendRaw({'t': 'key', 'k': k, 'm': mods});
  void power(String action) => _sendRaw({'t': 'power', 'action': action});

  /// Open [target] (an app, file or URL) on the PC. Returns the launch's id;
  /// a server with [launchReplies] says how it went on [launchEvents]. Older
  /// servers ignore the id.
  int launch(String target) {
    final id = ++_launchSeq;
    _sendRaw({'t': 'launch', 'target': target, 'id': id});
    return id;
  }

  void requestApps() => _sendRaw({'t': 'getapps'});
  void sendClipboard(String text) => _sendRaw({'t': 'clipset', 's': text});
  void requestClipboard() => _sendRaw({'t': 'clipget'});
  void ping() => _sendRaw({'t': 'ping'});

  /// Ask the PC for its clipboard. Resolves with the text ('' when the PC
  /// clipboard holds no text, e.g. files or an image), or null if no reply
  /// arrives within 5 s. Concurrent calls share one request.
  Future<String?> fetchClipboard() {
    final prev = _clipPending;
    if (prev != null && !prev.isCompleted) return prev.future;
    final c = Completer<String?>();
    _clipPending = c;
    _sendRaw({'t': 'clipget'});
    Future.delayed(const Duration(seconds: 5), () {
      if (!c.isCompleted) {
        if (identical(_clipPending, c)) _clipPending = null;
        c.complete(null);
      }
    });
    return c.future;
  }

  // ---- virtual gamepad (stateful: each message is the full current state) ----
  /// Ask the PC to plug in a virtual Xbox 360 pad. Resolves true if the driver
  /// is present and the pad is live, false otherwise (resolves false on timeout
  /// or when ViGEmBus isn't installed). [padError] holds the reason on failure.
  Future<bool> padConnect() {
    final prev = _padPending;
    if (prev != null && !prev.isCompleted) return prev.future;
    final c = Completer<bool>();
    _padPending = c;
    padNoReply = false;
    _sendRaw({'t': 'padconnect'});
    Future.delayed(const Duration(seconds: 6), () {
      if (!c.isCompleted) {
        if (identical(_padPending, c)) _padPending = null;
        padNoReply = true;
        c.complete(false);
      }
    });
    return c.future;
  }

  void padDisconnect() => _sendRaw({'t': 'paddisconnect'});

  /// Send the full pad state. [b] is the XUSB button bitmask; triggers are
  /// 0–255; sticks are int16 (-32768..32767, +Y is up).
  void sendPad(
          {int b = 0,
          int lt = 0,
          int rt = 0,
          int lx = 0,
          int ly = 0,
          int rx = 0,
          int ry = 0}) =>
      _sendRaw({
        't': 'pad',
        'b': b,
        'lt': lt,
        'rt': rt,
        'lx': lx,
        'ly': ly,
        'rx': rx,
        'ry': ry,
      });

  /// Ask the PC for a one-off screenshot. [display] is a monitor index from
  /// [requestDisplays] (null = whole virtual desktop). Resolves with PNG bytes,
  /// or errors on timeout / capture failure. Nothing is stored or saved.
  Future<Uint8List> requestShot({int? display}) {
    final prev = _shotPending;
    if (prev != null && !prev.isCompleted) return prev.future; // coalesce
    final c = Completer<Uint8List>();
    _shotPending = c;
    _sendRaw(display == null
        ? {'t': 'shot'}
        : {'t': 'shot', 'display': display});
    Future.delayed(const Duration(seconds: 15), () {
      if (!c.isCompleted) {
        if (identical(_shotPending, c)) _shotPending = null;
        c.completeError('Timed out waiting for the screenshot.');
      }
    });
    return c.future;
  }

  /// Ask the PC which monitors it has -> [{index,x,y,w,h,primary,name}, ...].
  /// Resolves empty on timeout (caller falls back to the whole desktop).
  Future<List<Map<String, dynamic>>> requestDisplays() {
    final prev = _displaysPending;
    if (prev != null && !prev.isCompleted) return prev.future;
    final c = Completer<List<Map<String, dynamic>>>();
    _displaysPending = c;
    _sendRaw({'t': 'displays'});
    Future.delayed(const Duration(seconds: 8), () {
      if (!c.isCompleted) {
        if (identical(_displaysPending, c)) _displaysPending = null;
        c.complete(const <Map<String, dynamic>>[]);
      }
    });
    return c.future;
  }

  // ---- JawnPlay (relayed by the PC's server; see JAWNPLAY_PROTOCOL.md) ----
  /// Send JawnPlay command [cmd] with its [args]. The reply comes back on
  /// [jpFrames] carrying [id] when one is given. [bulk] puts it on the
  /// server's slow lane (big replies), out of the way of transport commands.
  void jp(String cmd,
          {Map<String, dynamic>? args, int? id, bool bulk = false}) =>
      _sendRaw({
        ...?args,
        // After the args, so an argument can't change where the frame goes.
        't': 'jp',
        'cmd': cmd,
        'id': ?id,
        if (bulk) 'lane': 'bulk',
      });

  // ---- file transfer (chunked; driven by FileTransfer) ----
  void fileBegin(String id, String name, int size) =>
      _sendRaw({'t': 'filebeg', 'id': id, 'name': name, 'size': size});
  void fileData(String id, int i, String b64) =>
      _sendRaw({'t': 'filedat', 'id': id, 'i': i, 'b': b64});
  void fileEnd(String id, String sha) =>
      _sendRaw({'t': 'fileend', 'id': id, 'sha': sha});
  void fileAbort(String id) => _sendRaw({'t': 'fileabort', 'id': id});
  void fileAck(String id, int i) => _sendRaw({'t': 'fileack', 'id': id, 'i': i});
  void fileDone(String id, bool ok, {String? path, String? err}) => _sendRaw({
        't': 'filedone',
        'id': id,
        'ok': ok,
        'path': ?path,
        'err': ?err,
      });

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    disconnect();
    caretMoved.dispose();
    _jpFrames.close();
    _launchEvents.close();
    super.dispose();
  }
}
