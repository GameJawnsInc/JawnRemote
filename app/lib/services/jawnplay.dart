import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'remote_client.dart';

/// Where JawnPlay stands on the PC, as far as the phone can tell
/// (JAWNPLAY_PROTOCOL.md §3 and §6).
enum JpStatus {
  /// No answer yet: the screen just opened, or the link only came back.
  checking,

  /// The PC's JawnRemote server predates JawnPlay support (no `caps.jp`).
  unsupported,

  /// No JawnPlay on the PC.
  notInstalled,

  /// Installed, not open.
  notRunning,

  /// A JawnPlay from before the phone remote is running.
  old,

  /// Starting up; [JawnPlayController.statusMsg] holds the phase.
  starting,

  /// Stuck on something only someone at the PC can answer.
  attention,

  /// Open, but its phone control couldn't start: only restarting JawnPlay
  /// brings it back (Open JawnPlay would just raise its window).
  unavailable,

  /// Answering: [JawnPlayController.state] is live.
  ready,
}

/// JawnPlay's "Up next" card, while it shows.
class JpUpNext {
  final String label;

  /// Left before it plays, in media time (it freezes while paused).
  final int leftMs;
  const JpUpNext(this.label, this.leftMs);
}

/// One JawnPlay `state` snapshot (protocol §5). Missing fields read as empty
/// and unknown ones are ignored, so an older or newer JawnPlay parses fine.
class JpState {
  final String st; // idle | playing | paused | ended
  final String title;
  final String ep; // episode label, year, or ''
  final int pos; // ms
  final int dur; // ms; 0 when unknown
  final double rate;
  final int vol; // 0..150
  final bool muted;
  final bool fs;
  final bool streaming;
  final bool preparing;
  final bool buffering; // stalled on the download: the position stands still
  final bool prev;
  final bool next;
  final bool intro;
  final JpUpNext? upnext;
  final String? modal; // title of a dialog open on the PC
  final String? cont; // Continue-watching label when idle
  final Map<String, dynamic>? lastOp;

  const JpState({
    this.st = 'idle',
    this.title = '',
    this.ep = '',
    this.pos = 0,
    this.dur = 0,
    this.rate = 1.0,
    this.vol = 100,
    this.muted = false,
    this.fs = false,
    this.streaming = false,
    this.preparing = false,
    this.buffering = false,
    this.prev = false,
    this.next = false,
    this.intro = false,
    this.upnext,
    this.modal,
    this.cont,
    this.lastOp,
  });

  factory JpState.fromJson(Map<String, dynamic> m) {
    int i(Object? v) => v is num ? v.toInt() : 0;
    String s(Object? v) => v is String ? v : '';
    String? opt(Object? v) => v is String && v.isNotEmpty ? v : null;
    final rate = m['rate'];
    final up = m['upnext'];
    final op = m['last_op'];
    return JpState(
      st: opt(m['st']) ?? 'idle',
      title: s(m['title']),
      ep: s(m['ep']),
      pos: math.max(i(m['pos']), 0),
      dur: math.max(i(m['dur']), 0),
      rate: rate is num && rate > 0 ? rate.toDouble() : 1.0,
      vol: i(m['vol']).clamp(0, JawnPlayController.maxVolume),
      muted: m['muted'] == true,
      fs: m['fs'] == true,
      streaming: m['streaming'] == true,
      preparing: m['preparing'] == true,
      buffering: m['buffering'] == true,
      prev: m['prev'] == true,
      next: m['next'] == true,
      intro: m['intro'] == true,
      upnext: up is Map<String, dynamic>
          ? JpUpNext(s(up['label']), math.max(i(up['left_ms']), 0))
          : null,
      modal: opt(m['modal']),
      cont: opt(m['cont']),
      lastOp: op is Map<String, dynamic> ? op : null,
    );
  }
}

/// An optimistic value shown until a snapshot agrees or [until] passes.
class _Hold<T> {
  final T value;
  final DateTime until;

  /// The request that set it (0: not tracked). Replies come back in the
  /// order the requests went out (one first-in-first-out lane), so a
  /// snapshot from the reply to an earlier request predates it.
  final int id;
  _Hold(this.value, this.until, [this.id = 0]);

  /// Whether the reply to request [rid] comes from this hold's own command
  /// or later, so its snapshot (or refusal) is about this hold.
  bool answeredBy(int? rid) => rid == null || rid >= id;
}

/// Talks to JawnPlay through the PC's server for the JawnPlay screen.
///
/// - Polls `state` about once a second, one poll in flight (tagged with an
///   id; any other id is stale), only while [start]ed and the link is up.
/// - Shows play/pause, seeks, volume and mute optimistically: libvlc applies
///   them asynchronously, so a snapshot that disagrees is ignored for up to
///   1.5 s (or until one agrees). A snapshot taken before the latest such
///   command (still out or queued) never ends its hold, agreeing or not.
/// - Volume and seek_to are latest-value-wins: one of each in flight, and
///   whatever the user does meanwhile goes out, merged, when the reply lands.
/// - The position and the Up-next countdown move locally between polls.
///
/// Errors meant for the user arrive on [notices]. The screen owns one today;
/// nothing here depends on that, so RemoteScreen can own it later.
class JawnPlayController extends ChangeNotifier {
  JawnPlayController(this.client, {DateTime Function()? now})
      : _now = now ?? DateTime.now {
    _up = client.isConnected;
    _session = client.session;
    _sub = client.jpFrames.listen(_onFrame);
    _launchSub = client.launchEvents.listen(_onLaunched);
    client.addListener(_onClient);
  }

  final RemoteClient client;

  /// JawnPlay's player volume tops out at 150%.
  static const int maxVolume = 150;

  /// What "Get JawnPlay" opens on the PC.
  static const String downloadUrl = 'https://jawnston.com/jawnplay/';

  static const Duration _pollEvery = Duration(seconds: 1);
  static const Duration _replyTimeout = Duration(milliseconds: 4500);
  static const Duration _holdFor = Duration(milliseconds: 1500);
  // After Open JawnPlay, "not running" just means it hasn't said hello yet.
  static const Duration _launchGrace = Duration(seconds: 10);
  // Stop moving the slider on our own if JawnPlay goes quiet this long.
  static const Duration _maxCoast = Duration(seconds: 6);

  final DateTime Function() _now;
  late final StreamSubscription<Map<String, dynamic>> _sub;
  late final StreamSubscription<LaunchReply> _launchSub;
  int? _getId; // the Get JawnPlay launch still to hear about
  final StreamController<String> _notices =
      StreamController<String>.broadcast();

  JpStatus _status = JpStatus.checking;
  String _statusMsg = '';
  JpState? _state;
  String? _dialog;
  int _busy = 0; // late or "busy" polls in a row
  DateTime? _launchUntil;

  bool _started = false;
  bool _up = false;
  int _session = 0;
  int _seq = 0; // ids for everything we send
  int? _pollId; // the one poll in flight
  Timer? _pollTimer; // its timeout, or the wait before the next one

  // Latest-value-wins sends. A pending volume is either an absolute value
  // (slider) or the deltas pressed since the last send.
  int? _volId;
  Timer? _volTimer;
  int? _pendVolSet;
  bool _pendVolQuiet = false;
  int _pendVolBy = 0;
  int? _seekId;
  Timer? _seekTimer;
  int? _pendSeek;

  // Optimistic values. The position's lives in _posBase/_posAt.
  _Hold<String>? _stHold;
  _Hold<int>? _volHold;
  _Hold<bool>? _muteHold;
  DateTime? _posHoldUntil;
  int? _restartId; // a "Watch again" play, which holds the position at 0
  int _posBase = 0;
  DateTime _posAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _stateAt = DateTime.fromMillisecondsSinceEpoch(0); // of _state
  int _upLeft = 0;
  DateTime _upAt = DateTime.fromMillisecondsSinceEpoch(0);

  // Deferred commands we queued; their outcome turns up as state.last_op.
  final Set<int> _myOps = {}; // insertion-ordered: first is the oldest

  // The last notice, so a repeat of it right away is dropped.
  String _lastNotice = '';
  DateTime _lastNoticeAt = DateTime.fromMillisecondsSinceEpoch(0);

  // ---- what the screen reads ----

  JpStatus get status => _status;

  /// Detail for [status]: the startup phase while [JpStatus.starting].
  String get statusMsg => _statusMsg;

  /// The last snapshot; live while [status] is [JpStatus.ready].
  JpState? get state => _state;

  /// A reply is late or the PC said "busy": the last state is still shown.
  bool get busy => _busy > 0;

  /// Several in a row: worth telling the user.
  bool get pcBusy => _busy >= 3;

  /// Title of a dialog open in JawnPlay on the PC, if any.
  String? get dialog => _status == JpStatus.ready ? _dialog : null;

  /// One-off messages for a snackbar (a command JawnPlay refused, …).
  Stream<String> get notices => _notices.stream;

  /// idle | playing | paused | ended, optimistic.
  String get st => _stHold?.value ?? _state?.st ?? 'idle';
  bool get isPlaying => st == 'playing';
  int get duration => _state?.dur ?? 0;
  int get volume => _volHold?.value ?? _state?.vol ?? 0;
  bool get muted => _muteHold?.value ?? _state?.muted ?? false;

  /// The playback position (ms), moved on locally while playing.
  int get position {
    final s = _state;
    if (s == null) return 0;
    final p = _posBase + _elapsed(_posAt);
    return s.dur > 0 ? p.clamp(0, s.dur) : math.max(p, 0);
  }

  /// Time left on the Up-next countdown (media time), or null when no card.
  int? get upNextLeftMs {
    if (_state?.upnext == null) return null;
    return math.max(_upLeft - _elapsed(_upAt), 0);
  }

  int _elapsed(DateTime since) {
    if (!isPlaying || (_state?.buffering ?? false)) return 0;
    final ms = _now().difference(since).inMilliseconds;
    return (ms.clamp(0, _maxCoast.inMilliseconds) * (_state?.rate ?? 1.0))
        .round();
  }

  // ---- lifecycle ----

  /// Start polling (the JawnPlay screen is on show).
  void start() {
    if (_started) return;
    _started = true;
    final was = _status;
    _checkCaps();
    _kick();
    // Quiet otherwise: a screen may call this while the tree is building.
    if (_status != was) notifyListeners();
  }

  /// Stop polling. A volume or seek the user is still waiting on goes out now
  /// rather than being dropped; nothing waits for those replies.
  void stop() {
    if (!_started) return;
    _started = false;
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollId = null;
    final vol = _pendVolSet, quiet = _pendVolQuiet, by = _pendVolBy;
    final seek = _pendSeek;
    _resetSends();
    if (!client.isConnected) return;
    if (vol != null) {
      client.jp('vol_set', args: {'v': vol, 'quiet': quiet}, id: ++_seq);
    } else if (by != 0) {
      client.jp('vol_by', args: {'d': by}, id: ++_seq);
    }
    if (seek != null) client.jp('seek_to', args: {'ms': seek}, id: ++_seq);
  }

  void _resetSends() {
    _volTimer?.cancel();
    _seekTimer?.cancel();
    _volTimer = _seekTimer = null;
    _volId = _seekId = null;
    _pendVolSet = null;
    _pendVolBy = 0;
    _pendSeek = null;
  }

  void _checkCaps() {
    if (!client.isConnected) return; // caps are unknown until the welcome
    if (!client.jawnPlaySupported) {
      _status = JpStatus.unsupported;
    } else if (_status == JpStatus.unsupported) {
      _status = JpStatus.checking;
    }
  }

  void _onClient() {
    final up = client.isConnected;
    if (up == _up && client.session == _session) return;
    // The link dropped or came back (maybe to an updated server): nothing in
    // flight will be answered.
    _up = up;
    _session = client.session;
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollId = null;
    _resetSends();
    _busy = 0;
    _checkCaps();
    _kick();
    notifyListeners();
  }

  void _kick() {
    if (_pollId == null) _poll();
  }

  void _poll() {
    _pollTimer?.cancel();
    _pollTimer = null;
    if (!_started || !client.isConnected || !client.jawnPlaySupported) return;
    final id = ++_seq;
    _pollId = id;
    client.jp('state', id: id);
    _pollTimer = Timer(_replyTimeout, () {
      _pollId = null;
      _busy++;
      notifyListeners();
      _poll();
    });
  }

  // ---- replies ----

  static const Map<String, JpStatus> _statusErrors = {
    'not_installed': JpStatus.notInstalled,
    'not_running': JpStatus.notRunning,
    'old': JpStatus.old,
    'starting': JpStatus.starting,
    'attention': JpStatus.attention,
    'unavailable': JpStatus.unavailable,
  };

  void _onFrame(Map<String, dynamic> m) {
    final cmd = (m['cmd'] ?? '').toString();
    final rawId = m['id'];
    final id = rawId is num ? rawId.toInt() : null;
    final ok = m['ok'] == true;
    final err = (m['err'] ?? '').toString();
    final msg = (m['msg'] ?? '').toString();
    if (cmd == 'state') {
      if (id == null || id != _pollId) return; // stale: not the current poll
      _pollId = null;
      _pollTimer?.cancel();
      if (ok) {
        _applyReply(m);
      } else {
        final s = _statusErrors[err];
        if (s != null) {
          _setStatus(s, msg);
        } else if (err == 'dialog') {
          _dialog = msg;
        } else {
          _busy++; // busy, expired, closing: keep showing the last state
        }
      }
      if (_started) _pollTimer = Timer(_pollEvery, _poll);
      notifyListeners();
      return;
    }
    // Before the state below: a queued volume or seek goes out now, so its
    // optimistic value is still held while that snapshot is applied.
    if (id != null && id == _volId) _volDone();
    if (id != null && id == _seekId) _seekDone();
    if (ok) {
      final op = m['op'];
      if (m['queued'] == true && op is num) {
        _myOps.add(op.toInt());
        if (_myOps.length > 16) _myOps.remove(_myOps.first);
      }
      if (m['state'] is Map<String, dynamic>) _applyReply(m);
    } else {
      _dropHold(cmd, id);
      // JawnPlay's refusals carry its state too (protocol §2): with the
      // refused value no longer held, it shows what really happened now
      // rather than at the next poll.
      if (m['state'] is Map<String, dynamic>) _applyReply(m);
      _onCommandError(cmd, err, msg);
    }
    notifyListeners();
  }

  void _applyReply(Map<String, dynamic> m) {
    final raw = m['state'];
    if (raw is! Map<String, dynamic>) {
      _busy++;
      return;
    }
    final s = JpState.fromJson(raw);
    final rawId = m['id'];
    final rid = rawId is num ? rawId.toInt() : null; // the request it answers
    final now = _now();
    final prev = _state;
    final local = position; // from the old snapshot, before s replaces it
    _status = JpStatus.ready;
    _statusMsg = '';
    _launchUntil = null;
    _busy = 0;
    _dialog = s.modal;

    // Keep each optimistic value until a snapshot agrees or it lapses. While
    // a volume or seek send is still out or queued, neither counts: any
    // snapshot then predates the latest send (one lane, first in first out),
    // so agreeing with it is only a coincidence. The same goes for play/pause
    // and mute, which go out at once: a snapshot from a request sent before
    // the latest one (a lower id) was taken before it, and doesn't count.
    final volBusy = _volId != null || _pendVolSet != null || _pendVolBy != 0;
    final seekBusy = _seekId != null || _pendSeek != null;
    bool lapsed(DateTime until) => now.isAfter(until);
    if (_stHold != null &&
        _stHold!.answeredBy(rid) &&
        (s.st == _stHold!.value || lapsed(_stHold!.until))) {
      _stHold = null;
    }
    if (_volHold != null &&
        !volBusy &&
        (s.vol == _volHold!.value || lapsed(_volHold!.until))) {
      _volHold = null;
    }
    if (_muteHold != null &&
        _muteHold!.answeredBy(rid) &&
        (s.muted == _muteHold!.value || lapsed(_muteHold!.until))) {
      _muteHold = null;
    }
    final newMedia = prev != null && (prev.title != s.title || prev.ep != s.ep);
    if (_posHoldUntil != null &&
        (newMedia ||
            (!seekBusy &&
                ((s.pos - local).abs() <= 1500 || lapsed(_posHoldUntil!))))) {
      _posHoldUntil = null;
    }
    _state = s;
    _stateAt = now;
    if (_posHoldUntil == null) {
      _posBase = s.pos;
      _posAt = now;
    }
    _upLeft = s.upnext?.leftMs ?? 0;
    _upAt = now;

    final op = s.lastOp;
    final opNo = op?['op'];
    if (op != null && opNo is num && _myOps.remove(opNo.toInt())) {
      if (op['ok'] != true) {
        // `err` says why, like an immediate refusal's (absent from older
        // JawnPlays: then the msg is all there is).
        final opErr = (op['err'] ?? '').toString();
        final opMsg = (op['msg'] ?? '').toString();
        _notice(opErr == 'dialog'
            ? _dialogText(opMsg)
            : _errorText((op['cmd'] ?? '').toString(),
                opErr.isEmpty ? 'error' : opErr, opMsg));
      }
    }
  }

  void _setStatus(JpStatus s, String msg) {
    final launching = _launchUntil != null && _now().isBefore(_launchUntil!);
    if (s == JpStatus.notRunning && launching) return; // not up *yet*
    _launchUntil = null;
    _status = s;
    _statusMsg = msg;
    _busy = 0;
    _dialog = null;
  }

  void _onCommandError(String cmd, String err, String msg) {
    final s = _statusErrors[err];
    if (s != null) {
      if (cmd == 'launch') _launchUntil = null;
      _setStatus(s, msg);
      return;
    }
    if (cmd == 'launch' && _launchUntil != null) {
      // JawnPlay isn't starting after all (found but wouldn't start, or the
      // PC was too busy to try): back to the Open button, with the reason.
      _launchUntil = null;
      _status = JpStatus.notRunning;
      _statusMsg = '';
    }
    switch (err) {
      case 'dialog':
        _dialog = msg.isNotEmpty ? msg : 'a dialog';
        return;
      case 'superseded': // a newer vol_set / seek_to took its place
        return;
      case 'busy':
      case 'expired':
      case 'closing':
      case 'auth':
        // A newer volume, seek, play/pause or mute is already on its way
        // (its hold outlived this refusal): no need to retry.
        if (cmd.startsWith('vol_') && _volHold != null) return;
        if (cmd.startsWith('seek') && _posHoldUntil != null) return;
        if ((cmd == 'play' || cmd == 'pause') && _stHold != null) return;
        if (cmd == 'mute' && _muteHold != null) return;
        _notice('The PC is busy. Try that again.');
        return;
    }
    _notice(_errorText(cmd, err, msg));
  }

  /// A refused command's optimistic value goes; the snapshot shows the
  /// truth (unless a newer change of the same thing is still out).
  void _dropHold(String cmd, int? id) {
    switch (cmd) {
      case 'play':
      case 'pause':
        // An earlier one refused leaves the latest one's hold alone: that
        // says play or pause outright, whatever became of this one.
        if (_stHold?.answeredBy(id) ?? false) _stHold = null;
        if (id != null && id == _restartId) _dropPosHold(); // Watch again
        break;
      case 'mute':
        if (_muteHold?.answeredBy(id) ?? false) _muteHold = null;
        break;
      case 'vol_by':
      case 'vol_set':
        if (_volId == null && _pendVolSet == null && _pendVolBy == 0) {
          _volHold = null;
        }
        break;
      case 'seek_by':
      case 'seek_to':
        _dropPosHold();
        break;
    }
  }

  /// The position goes back to where the last snapshot put it, rather than
  /// staying (and moving on) at a seek that didn't happen.
  void _dropPosHold() {
    if (_posHoldUntil == null || _seekId != null || _pendSeek != null) return;
    _posHoldUntil = null;
    _posBase = _state?.pos ?? 0;
    _posAt = _stateAt;
  }

  static String _dialogText(String title) => title.isEmpty
      ? 'JawnPlay has a dialog open on the PC.'
      : 'JawnPlay has a dialog open on the PC: $title';

  static String _errorText(String cmd, String err, String msg) {
    // JawnPlay says only "Unknown command": what to do about it is ours.
    if (err == 'unknown_cmd') return 'Update JawnPlay on the PC to use that.';
    if (msg.isNotEmpty) return msg;
    switch (err) {
      case 'nothing':
        return switch (cmd) {
          'next' => 'There\'s no next episode.',
          'prev' => 'There\'s no previous episode.',
          'skip_intro' => 'There\'s no intro to skip right now.',
          'play_continue' => 'Nothing to continue.',
          'upnext_play' || 'upnext_cancel' => 'Up next has already gone.',
          'cancel_stream' => 'Nothing to cancel.',
          _ => 'Nothing to do there.',
        };
      case 'not_ready':
        return 'Nothing is loaded in JawnPlay.';
      case 'not_downloaded':
        return 'That part hasn\'t downloaded yet.';
      case 'bad_args':
        return 'JawnPlay didn\'t understand that.';
    }
    return 'JawnPlay couldn\'t do that.';
  }

  void _notice(String m) {
    // A held button repeating while offline would restart the same snackbar
    // ten times a second.
    final now = _now();
    if (m == _lastNotice &&
        now.difference(_lastNoticeAt) < const Duration(seconds: 2)) {
      return;
    }
    _lastNotice = m;
    _lastNoticeAt = now;
    if (!_notices.isClosed) _notices.add(m);
  }


  // ---- commands ----

  /// Sends [cmd]; the id, or null (and a notice) when the link is down.
  int? _send(String cmd, [Map<String, dynamic>? args]) {
    if (!client.isConnected) {
      _notice('Not connected to the PC.');
      return null;
    }
    final id = ++_seq;
    client.jp(cmd, args: args, id: id);
    return id;
  }

  /// Player commands need JawnPlay answering (the screen only shows them
  /// then; this covers a tap racing a status change).
  bool _canPlay() {
    if (!client.isConnected) {
      _notice('Not connected to the PC.');
      return false;
    }
    return _status == JpStatus.ready;
  }

  DateTime _holdUntil() => _now().add(_holdFor);

  /// Play, or pause. Never `toggle`: a retap after a lost reply must not undo
  /// the first tap. On `ended` this plays again from the start.
  void playPause() {
    if (!_canPlay()) return;
    final play = !isPlaying;
    final restart = st == 'ended';
    final id = _send(play ? 'play' : 'pause');
    if (id == null) return;
    _freeze();
    _stHold = _Hold(play ? 'playing' : 'paused', _holdUntil(), id);
    if (restart) {
      _holdPos(0);
      _restartId = id;
    }
    notifyListeners();
  }

  // Pin the moving position (and countdown) where they are, before the
  // playing state flips.
  void _freeze() {
    final now = _now();
    _posBase = position;
    _posAt = now;
    _upLeft = upNextLeftMs ?? 0;
    _upAt = now;
  }

  void _holdPos(int ms) {
    _posBase = ms;
    _posAt = _now();
    _posHoldUntil = _holdUntil();
  }

  int _clampPos(int ms) {
    final d = duration;
    return d > 0 ? ms.clamp(0, d) : math.max(ms, 0);
  }

  /// Skip by [ms] (±10 s buttons).
  void seekBy(int ms) {
    if (!_canPlay()) return;
    final target = _clampPos(position + ms);
    if (_pendSeek != null) {
      _pendSeek = target; // a queued seek_to would land after it: fold it in
    } else if (_send('seek_by', {'ms': ms}) == null) {
      return;
    }
    _holdPos(target);
    notifyListeners();
  }

  /// Jump to [ms] (the seek bar, on release).
  void seekTo(int ms) {
    if (!_canPlay()) return;
    final target = _clampPos(ms);
    if (_seekId != null) {
      _pendSeek = target;
    } else if (!_sendSeek(target)) {
      return;
    }
    _holdPos(target);
    notifyListeners();
  }

  bool _sendSeek(int ms) {
    final id = _send('seek_to', {'ms': ms});
    if (id == null) return false;
    _seekId = id;
    _seekTimer?.cancel();
    _seekTimer = Timer(_replyTimeout, _seekDone);
    return true;
  }

  void _seekDone() {
    _seekTimer?.cancel();
    _seekTimer = null;
    _seekId = null;
    final p = _pendSeek;
    _pendSeek = null;
    if (p != null && client.isConnected) _sendSeek(p);
  }

  /// Nudge the volume by [d] percent (buttons, held buttons, the rocker).
  void volBy(int d) {
    if (!_canPlay()) return;
    final v = (volume + d).clamp(0, maxVolume);
    if (_volId != null) {
      // Pile up what actually moved (not past 0 or 150) for the next send.
      if (_pendVolSet != null) {
        _pendVolSet = (_pendVolSet! + d).clamp(0, maxVolume);
      } else {
        _pendVolBy += v - volume;
      }
    } else if (!_sendVol('vol_by', {'d': d})) {
      return;
    }
    _volHold = _Hold(v, _holdUntil());
    notifyListeners();
  }

  /// Set the volume to [v] percent. Slider drags pass [quiet] (no toast on
  /// the TV for every step), then send the final value without it.
  void volSet(int v, {bool quiet = false}) {
    if (!_canPlay()) return;
    v = v.clamp(0, maxVolume);
    if (_volId != null) {
      _pendVolSet = v;
      _pendVolQuiet = quiet;
      _pendVolBy = 0;
    } else if (!_sendVol('vol_set', {'v': v, 'quiet': quiet})) {
      return;
    }
    _volHold = _Hold(v, _holdUntil());
    notifyListeners();
  }

  bool _sendVol(String cmd, Map<String, dynamic> args) {
    final id = _send(cmd, args);
    if (id == null) return false;
    _volId = id;
    _volTimer?.cancel();
    _volTimer = Timer(_replyTimeout, _volDone);
    return true;
  }

  void _volDone() {
    _volTimer?.cancel();
    _volTimer = null;
    _volId = null;
    final set = _pendVolSet, quiet = _pendVolQuiet, by = _pendVolBy;
    _pendVolSet = null;
    _pendVolBy = 0;
    if (!client.isConnected) return;
    if (set != null) {
      _sendVol('vol_set', {'v': set, 'quiet': quiet});
    } else if (by != 0) {
      _sendVol('vol_by', {'d': by});
    }
  }

  void toggleMute() {
    if (!_canPlay()) return;
    final on = !muted;
    final id = _send('mute', {'on': on});
    if (id == null) return;
    _muteHold = _Hold(on, _holdUntil(), id);
    notifyListeners();
  }

  void _simple(String cmd, [Map<String, dynamic>? args]) {
    if (_canPlay()) _send(cmd, args);
  }

  void next() => _simple('next');
  void prev() => _simple('prev');
  void cycleSubtitles() => _simple('cycle_sub');
  void cycleAudio() => _simple('cycle_audio');
  void toggleFullscreen() =>
      _simple('fullscreen', {'on': !(_state?.fs ?? false)});
  void skipIntro() => _simple('skip_intro');
  void upNextPlay() => _simple('upnext_play');
  void upNextCancel() => _simple('upnext_cancel');
  void cancelStream() => _simple('cancel_stream');
  void playContinue() => _simple('play_continue');

  /// Open JawnPlay on the PC. Shows "Starting…" right away; the PC's server
  /// answers `not_installed` if it can't find it.
  void launch() {
    if (_send('launch') == null) return;
    _status = JpStatus.starting;
    _statusMsg = 'launching';
    _launchUntil = _now().add(_launchGrace);
    notifyListeners();
  }

  /// Open JawnPlay's download page in the PC's browser.
  void getJawnPlay() {
    if (!client.isConnected) {
      _notice('Not connected to the PC.');
      return;
    }
    _getId = client.launch(downloadUrl);
    _notice('Opening the JawnPlay download page on the PC…');
  }

  // How Get JawnPlay went, from a server that says (caps.launch). Opened, or
  // already opening from an earlier tap: "Opening…" said it all.
  void _onLaunched(LaunchReply r) {
    if (r.id != _getId) return;
    if (r.isFinal) _getId = null;
    switch (r.state) {
      case LaunchReply.waiting:
        _notice('The PC is showing a prompt. Answer it there.');
      case LaunchReply.failed:
        _notice('Couldn\'t open the download page on the PC.');
    }
  }

  /// For [HardwareVolume.overrideVolume]: the rocker nudges JawnPlay's volume
  /// while JawnPlay answers, and is left to the PC's volume otherwise.
  bool handleRocker(String direction) {
    if (!client.isConnected || _status != JpStatus.ready) return false;
    volBy(direction == 'up' ? 5 : -5);
    return true;
  }

  @override
  void dispose() {
    stop();
    _resetSends();
    _sub.cancel();
    _launchSub.cancel();
    client.removeListener(_onClient);
    _notices.close();
    super.dispose();
  }
}
