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
  final String ver; // JawnPlay's version, e.g. "0.6.0"; '' if unknown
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

  /// The library's content revision (P2, protocol §7.7); null from a
  /// JawnPlay that predates the library commands.
  final String? libRev;

  const JpState({
    this.ver = '',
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
    this.libRev,
  });

  factory JpState.fromJson(Map<String, dynamic> m) {
    int i(Object? v) => v is num ? v.toInt() : 0;
    String s(Object? v) => v is String ? v : '';
    String? opt(Object? v) => v is String && v.isNotEmpty ? v : null;
    final rate = m['rate'];
    final up = m['upnext'];
    final op = m['last_op'];
    return JpState(
      ver: s(m['ver']),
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
      libRev: opt(m['lib_rev']),
    );
  }
}

// ---- the library (P2, protocol §7) ----

int _int(Object? v) => v is num ? v.toInt() : 0;
int? _optInt(Object? v) => v is num ? v.toInt() : null;
String _str(Object? v) => v is String ? v : '';
String? _optStr(Object? v) => v is String && v.isNotEmpty ? v : null;

/// One entry of JawnPlay's library (§7.4): a show (all its seasons) or a
/// film / single file. Named by an opaque id; no paths ever reach the phone.
@immutable
class JpItem {
  final String k; // c_… id
  final String kind; // show | movie
  final String title;
  final String sub;
  final String st; // ready | downloading | stalled | queued | checking | paused | error
  final int? dl; // download %, only when not ready
  final int eps;
  final int watched;
  final bool prog; // the PC's "In progress"
  final String? play; // what play_item does, in the PC's words
  final String? over; // what start_over does, when it differs
  final bool pin;
  final bool now; // what JawnPlay is playing

  const JpItem({
    required this.k,
    this.kind = 'movie',
    this.title = '',
    this.sub = '',
    this.st = 'ready',
    this.dl,
    this.eps = 1,
    this.watched = 0,
    this.prog = false,
    this.play,
    this.over,
    this.pin = false,
    this.now = false,
  });

  bool get isShow => kind == 'show';
  bool get ready => st == 'ready';
  bool get allWatched => eps > 0 && watched >= eps;

  /// Null for an entry without a usable id (never sent, but skipped).
  static JpItem? fromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final k = _optStr(raw['k']);
    if (k == null) return null;
    return JpItem(
      k: k,
      kind: raw['kind'] == 'show' ? 'show' : 'movie',
      title: _str(raw['title']),
      sub: _str(raw['sub']),
      st: _optStr(raw['st']) ?? 'ready',
      dl: _optInt(raw['dl'])?.clamp(0, 100),
      eps: math.max(_int(raw['eps']), 0),
      watched: math.max(_int(raw['watched']), 0),
      prog: raw['prog'] == true,
      play: _optStr(raw['play']),
      over: _optStr(raw['over']),
      pin: raw['pin'] == true,
      now: raw['now'] == true,
    );
  }
}

/// The whole list, as one revision of it (every page arrived).
@immutable
class JpLibrary {
  final String rev;
  final String sort; // how the PC sorts it, for display
  final List<JpItem> items;
  const JpLibrary(this.rev, this.sort, this.items);
}

/// The library screen's chips (§7.9).
enum JpLibFilter { all, shows, movies, inProgress }

/// One episode row (§7.5).
@immutable
class JpEpisode {
  final String k; // e_… id
  final String ref; // S01E03, for menus
  final String label;
  final bool ready; // on disk: a tap plays it
  final int? dl; // only when not ready; 100 = missing from disk
  final bool stream; // not ready, but JawnPlay can stream it now
  final bool watched;
  final int? resume; // ms, when there's a resume point and not watched
  final bool now;

  const JpEpisode({
    required this.k,
    this.ref = '',
    this.label = '',
    this.ready = true,
    this.dl,
    this.stream = false,
    this.watched = false,
    this.resume,
    this.now = false,
  });

  /// A tap can play it (otherwise JawnPlay's refusal says why).
  bool get playable => ready || stream;

  static JpEpisode? fromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final k = _optStr(raw['k']);
    if (k == null) return null;
    final resume = _optInt(raw['resume']);
    return JpEpisode(
      k: k,
      ref: _str(raw['ref']),
      label: _str(raw['label']),
      ready: raw['ready'] != false,
      dl: _optInt(raw['dl'])?.clamp(0, 100),
      stream: raw['stream'] == true,
      watched: raw['watched'] == true,
      resume: resume != null && resume > 0 ? resume : null,
      now: raw['now'] == true,
    );
  }
}

/// One season (one PC card) of an item.
@immutable
class JpSeason {
  final String label; // '' for a card without a parsed season
  final String st;
  final int? dl;
  final List<JpEpisode> eps;
  const JpSeason(
      {this.label = '', this.st = 'ready', this.dl, this.eps = const []});

  static JpSeason? fromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final eps = raw['eps'];
    return JpSeason(
      label: _str(raw['label']),
      st: _optStr(raw['st']) ?? 'ready',
      dl: _optInt(raw['dl'])?.clamp(0, 100),
      eps: [
        if (eps is List)
          for (final e in eps) ?JpEpisode.fromJson(e),
      ],
    );
  }
}

/// What an item's main button does (§7.5 `play`).
@immutable
class JpPlayTarget {
  final String k; // the episode it names
  final String text;
  final String? over;
  const JpPlayTarget(this.k, this.text, [this.over]);
}

/// One item's seasons and episodes (§7.5).
@immutable
class JpEpisodes {
  final String k;
  final String rev;
  final String kind;
  final String title;
  final String sub;
  final JpPlayTarget? play;
  final List<JpSeason> seasons;
  const JpEpisodes({
    required this.k,
    required this.rev,
    this.kind = 'show',
    this.title = '',
    this.sub = '',
    this.play,
    this.seasons = const [],
  });

  static JpEpisodes? fromJson(Map<String, dynamic> m, String k) {
    final rev = _optStr(m['rev']);
    if (rev == null) return null;
    final p = m['play'];
    final seasons = m['seasons'];
    return JpEpisodes(
      k: k,
      rev: rev,
      kind: m['kind'] == 'movie' ? 'movie' : 'show',
      title: _str(m['title']),
      sub: _str(m['sub']),
      play: p is Map<String, dynamic> && _optStr(p['k']) != null
          ? JpPlayTarget(p['k'] as String, _str(p['text']), _optStr(p['over']))
          : null,
      seasons: [
        if (seasons is List)
          for (final s in seasons) ?JpSeason.fromJson(s),
      ],
    );
  }
}

/// How one `episodes` fetch is going, per item id.
class _EpFetch {
  int? id; // the request in flight
  String? libRev; // the snapshot's lib_rev when it went
  DateTime? sentAt;
  Timer? timeout;
  Timer? wait; // the 2 s throttle, or the busy retry
  bool retried = false;
  bool busy = false; // failed twice: "The PC is busy"
  bool gone = false; // not_found: the item left the library

  void cancel() {
    timeout?.cancel();
    wait?.cancel();
    timeout = wait = null;
  }
}

/// A cached `episodes` reply and the lib_rev it was checked against.
class _EpCache {
  final JpEpisodes data;
  String? libRev;
  _EpCache(this.data, this.libRev);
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

/// Talks to JawnPlay through the PC's server for the JawnPlay screens and
/// the Media panel.
///
/// - Polls `state`, one poll in flight (tagged with an id; any other id is
///   stale), only while something on screen [want]s it and the link is up:
///   every second for a JawnPlay screen, every 2 s for the Media panel alone.
/// - Shows play/pause, seeks, volume and mute optimistically: libvlc applies
///   them asynchronously, so a snapshot that disagrees is ignored for up to
///   1.5 s (or until one agrees). A snapshot taken before the latest such
///   command (still out or queued) never ends its hold, agreeing or not.
/// - Volume and seek_to are latest-value-wins: one of each in flight, and
///   whatever the user does meanwhile goes out, merged, when the reply lands.
/// - The position and the Up-next countdown move locally between polls.
/// - Brings JawnPlay to the front on the PC (`present`) once something the
///   phone started (full screen) or resumed (as it is) has gone through, so
///   it shows on the TV instead of playing behind other windows. [autoPresent]
///   (the Settings switch) gates that; [showOnTv] works either way.
/// - Keeps JawnPlay's library in memory (P2): fetched on the bulk lane, page
///   by page, and again only when the snapshot's `lib_rev` moves on
///   ([refreshLibrary], [loadEpisodes]); starts what's picked from it
///   ([playItem], [playEpisode], [startOver]) like any new media.
/// - Lets the Media panel's transport buttons (⏯, ⏮/⏭) drive JawnPlay while
///   it plays ([routesMedia] and the `panel…` methods), falling back to the
///   media keys when JawnPlay can't take them. The panel's volume and mute
///   are always the PC's (Windows) media keys.
///
/// Errors meant for the user arrive on [notices] (the JawnPlay screens) and
/// [panelNotices] (the Media panel's). RemoteScreen owns one per link.
class JawnPlayController extends ChangeNotifier {
  JawnPlayController(this.client,
      {DateTime Function()? now, bool Function()? autoPresent})
      : _now = now ?? DateTime.now,
        _autoPresent = autoPresent ?? _always {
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

  /// How often a JawnPlay screen polls; the Media panel alone asks for
  /// [panelPollEvery].
  static const Duration pollEvery = Duration(seconds: 1);
  static const Duration panelPollEvery = Duration(seconds: 2);

  /// The Media panel alone, while there is no JawnPlay to route to (not
  /// installed, closed, too old, …): routing can't happen, and every poll
  /// costs the PC a look at its pipes, registry and processes. A tap on the
  /// panel, or a JawnPlay screen opening, asks at once.
  static const Duration panelAwayEvery = Duration(seconds: 15);
  static const Set<JpStatus> _away = {
    JpStatus.notInstalled,
    JpStatus.notRunning,
    JpStatus.old,
    JpStatus.unavailable,
    JpStatus.attention,
  };
  static const Duration _replyTimeout = Duration(milliseconds: 4500);
  // The library (§7.9): refetched at most this often while it changes, and
  // the bulk lane can take this long (10 s in its queue, then 5 s).
  static const Duration _libEvery = Duration(seconds: 5);
  static const Duration _epsEvery = Duration(seconds: 2);
  static const Duration _bulkTimeout = Duration(seconds: 16);
  static const Duration _bulkRetry = Duration(seconds: 2);
  static const int _epsKept = 20;
  // The Media panel routes to JawnPlay only on a snapshot this fresh.
  static const Duration _routeFresh = Duration(seconds: 5);
  static const String goneText = 'That\'s no longer in JawnPlay\'s library.';
  static const String noLibraryText =
      'Update JawnPlay on the PC to browse its library.';
  static const Duration _holdFor = Duration(milliseconds: 1500);
  // After Open JawnPlay, "not running" just means it hasn't said hello yet.
  static const Duration _launchGrace = Duration(seconds: 10);
  // Stop moving the slider on our own if JawnPlay goes quiet this long.
  static const Duration _maxCoast = Duration(seconds: 6);
  // "Couldn't bring JawnPlay to the front" after an automatic present: once
  // a minute at most, not after every episode.
  static const Duration _frontHintEvery = Duration(minutes: 1);
  static const String frontHint =
      'Couldn\'t bring JawnPlay to the front. Click it on the PC\'s taskbar.';
  // The same, when the PC's server says the lock screen (or a UAC prompt) has
  // the PC: there is no taskbar to click.
  static const String lockedHint =
      'The PC is locked. Unlock it to see JawnPlay.';

  static bool _always() => true;

  final DateTime Function() _now;

  /// Whether to bring JawnPlay to the front after the phone starts or
  /// resumes something; asked each time, so a change applies at once.
  final bool Function() _autoPresent;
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

  // Who wants polling, and how often: the visible JawnPlay screens and the
  // Media panel (want/unwant), or start/stop's own entry.
  final Map<Object, Duration> _wants = {};
  bool get _started => _wants.isNotEmpty;
  bool _disposed = false;
  bool _up = false;
  int _session = 0;
  int _seq = 0; // ids for everything we send
  int? _pollId; // the one poll in flight
  Timer? _pollTimer; // its timeout, or the wait before the next one
  Timer? _tapAsked; // a panel tap asked for a poll lately: not again yet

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

  // Showing it on the TV (P1.5). Commands that bring JawnPlay to the front
  // once it accepts them: id -> the command and whether to go full screen.
  final Map<int, ({String cmd, bool fs})> _presentAfter = {};
  // Queued ones waiting to be seen done (state.last_op): op -> full screen.
  final Map<int, bool> _presentOnOp = {};
  // Presents still out: id -> sent on their own (auto) or by Show on TV,
  // full screen or not, and whether this is already the retry.
  final Map<int, ({bool auto, bool fs, bool again})> _presents = {};
  // This JawnPlay answered `present` with unknown_cmd (it predates it): not
  // asked again on this link until its version changes.
  bool _noPresent = false;
  String _noPresentVer = '';
  DateTime? _frontHintAt; // the last "couldn't bring it to the front"

  // The last notice, so a repeat of it right away is dropped.
  String _lastNotice = '';
  DateTime _lastNoticeAt = DateTime.fromMillisecondsSinceEpoch(0);

  // The library (P2). Kept for this PC across screen pops, link drops and
  // JawnPlay restarts; another PC starts empty.
  String? _libPc;
  JpLibrary? _lib;
  JpLibFilter libFilter = JpLibFilter.all; // remembered for the session
  final Set<Object> _libWatchers = {};
  int? _libId; // the library request in flight
  ({int offset, String? since, String? rev})? _libReq;
  Timer? _libTimeout;
  Timer? _libWait; // the 5 s throttle, or the busy retry
  DateTime? _libSentAt; // of the last first page
  bool _libRetried = false;
  bool _libBusy = false;
  int _libRestarts = 0; // not_found restarts in a row
  bool _noLibCmd = false; // this JawnPlay answered unknown_cmd
  String _noLibVer = ''; // ... at this version
  // Pages of one rev still arriving: shown only once all are in.
  List<JpItem>? _pages;
  String _pagesRev = '';
  String _pagesSort = '';
  final List<Completer<void>> _libDone = [];
  // Episodes, per item id: the last ~20 replies (insertion-ordered, the
  // most recently used last), and the fetches.
  final Map<String, _EpCache> _eps = {};
  final Map<String, _EpFetch> _epFetch = {};
  final Map<int, String> _epIds = {}; // request id -> item id
  final Map<Object, String> _epWatchers = {};
  // Plays from the library: the screen hears whether JawnPlay took them.
  final Map<int, ({Completer<bool> done, Timer timer})> _playWaits = {};

  // The Media panel (§7.9 "Media panel routing").
  bool _panelPaused = false; // the panel's own ⏯ paused JawnPlay
  bool _routeOff = false; // a fallback happened: until the next good snapshot
  final Map<int, ({String key, Timer timer})> _panelSends = {};
  final Set<int> _panelOps = {};
  final StreamController<String> _panelNotices =
      StreamController<String>.broadcast();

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

  /// [showOnTv] can work: false once this JawnPlay said it doesn't know it.
  bool get canPresent => !_noPresent;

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

  /// [who] is on screen and wants JawnPlay's state polled, every [every] (a
  /// JawnPlay screen: [pollEvery]; the Media panel: [panelPollEvery]). The
  /// shortest wish wins. Calling it again for [who] changes its interval.
  void want(Object who, {Duration every = pollEvery}) {
    if (_disposed || _wants[who] == every) return;
    final was = _status;
    if (!_started) _checkCaps();
    _wants[who] = every;
    // A poll now (unless one is out): a screen just opened wants it fresh.
    _kick();
    // Later: a screen may call this while the tree is building.
    if (_status != was) _notifyLater();
  }

  /// [who] went away (or the app to the background). Polling stops when
  /// nobody wants it any more, as [stop] says.
  void unwant(Object who) {
    if (_wants.remove(who) == null) return;
    if (!_started) _halt();
  }

  /// Start polling (the JawnPlay screen is on show): [want] for
  /// [screenKey].
  void start() => want(screenKey);

  /// The now-playing screen's [want]: the one [start] stands for.
  static const Object screenKey = #jawnPlayScreen;

  /// Stop polling, whoever wanted it. A volume or seek the user is still
  /// waiting on goes out now rather than being dropped; nothing waits for
  /// those replies. So does a `present` still waiting to see its command done
  /// (no poll will say now): JawnPlay runs it after that command anyway.
  void stop() {
    if (!_started) return;
    _wants.clear();
    _halt();
  }

  void _notifyLater() => scheduleMicrotask(() {
        if (!_disposed) notifyListeners();
      });

  void _halt() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollId = null;
    _tapAsked?.cancel();
    _tapAsked = null;
    if (_presentOnOp.isNotEmpty) {
      final fs = _presentOnOp.values.any((f) => f);
      _presentOnOp.clear();
      _present(fs: fs, auto: true);
    }
    final vol = _pendVolSet, quiet = _pendVolQuiet, by = _pendVolBy;
    final seek = _pendSeek;
    _resetSends();
    _dropRequests();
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
    if (client.session != _session) _noPresent = false; // a new link
    _up = up;
    _session = client.session;
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollId = null;
    _resetSends();
    _presentAfter.clear();
    _presentOnOp.clear();
    _presents.clear();
    _busy = 0;
    _dropRequests();
    _clearFetchBusy();
    _panelOps.clear();
    _panelPaused = false;
    _routeOff = false;
    _checkCaps();
    _kick();
    notifyListeners();
  }

  /// Nothing sent on the old link will be answered, and nothing on screen
  /// waits for an answer any more once polling stops: forget the library
  /// and episode requests (the cache stays), the plays and the panel's
  /// sends.
  void _dropRequests() {
    _libTimeout?.cancel();
    _libWait?.cancel();
    _libTimeout = _libWait = null;
    _libId = null;
    _libReq = null;
    _pages = null;
    _libRetried = false;
    _finishLib();
    for (final f in _epFetch.values) {
      f.cancel();
      f.id = null;
      f.retried = false;
    }
    _epIds.clear();
    for (final w in _playWaits.values) {
      w.timer.cancel();
      if (!w.done.isCompleted) w.done.complete(false);
    }
    _playWaits.clear();
    for (final p in _panelSends.values) {
      p.timer.cancel();
    }
    _panelSends.clear();
  }

  void _kick() {
    if (_pollId == null) _poll();
  }

  Duration get _pollEvery {
    final every = _wants.values.fold(panelPollEvery, (a, b) => b < a ? b : a);
    // A JawnPlay screen shows: its pace, whatever the status.
    if (every < panelPollEvery) return every;
    return _away.contains(_status) ? panelAwayEvery : every;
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
    if (cmd == 'present') {
      _onPresented(m, id, ok, err, msg);
      notifyListeners();
      return;
    }
    if (cmd == 'library') {
      _onLibrary(m, id, ok, err, msg);
      notifyListeners();
      return;
    }
    if (cmd == 'episodes') {
      _onEpisodes(m, id, ok, err, msg);
      notifyListeners();
      return;
    }
    // One of the Media panel's: an error falls back to its media key, and
    // what's said about it shows on the panel's screen (RemoteScreen).
    final panel = id == null ? null : _panelSends.remove(id);
    panel?.timer.cancel();
    final fallback = panel != null && !ok && _panelFallsBack(err);
    // Before the state below: a queued volume or seek goes out now, so its
    // optimistic value is still held while that snapshot is applied.
    if (id != null && id == _volId) _volDone();
    if (id != null && id == _seekId) _seekDone();
    final then = id == null ? null : _presentAfter.remove(id);
    final play = id == null ? null : _playWaits.remove(id);
    if (play != null) {
      play.timer.cancel();
      if (!play.done.isCompleted) play.done.complete(ok);
    }
    if (ok) {
      final rawOp = m['op'];
      final op = m['queued'] == true && rawOp is num ? rawOp.toInt() : null;
      if (op != null && panel != null) {
        _panelOps.add(op);
        if (_panelOps.length > 16) _panelOps.remove(_panelOps.first);
      } else if (op != null) {
        _myOps.add(op);
        if (_myOps.length > 16) _myOps.remove(_myOps.first);
      }
      if (m['state'] is Map<String, dynamic>) _applyReply(m);
      if (then != null && then.cmd == cmd) {
        if (op == null) {
          _present(fs: then.fs, auto: true); // done already
        } else if (_started && _status == JpStatus.ready) {
          // Queued: it runs on JawnPlay's GUI thread next, which loading a
          // stream can tie up past a present's 1 s expiry, and it may still
          // fail. So the present waits for a snapshot that shows it done
          // (_presentFor), and a poll goes now to fetch one: it runs after
          // the command, so its state says how that went.
          _presentOnOp[op] = then.fs;
          if (_presentOnOp.length > 16) {
            _presentOnOp.remove(_presentOnOp.keys.first);
          }
          _kick();
        } else if (!_started) {
          // No polls to say how it went (the screen is hidden): as soon as
          // it has run, which is all a present sent now waits for.
          _present(fs: then.fs, auto: true);
        }
      }
    } else {
      _dropHold(cmd, id);
      // JawnPlay's refusals carry its state too (protocol §2): with the
      // refused value no longer held, it shows what really happened now
      // rather than at the next poll.
      if (m['state'] is Map<String, dynamic>) _applyReply(m);
      if (panel != null) {
        _onPanelError(cmd, err, msg, panel.key, fallback);
      } else {
        _onCommandError(cmd, err, msg);
      }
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
    // JawnPlay answers again: the library is worth asking for again too.
    if (_status != JpStatus.ready) _clearFetchBusy();
    _status = JpStatus.ready;
    _statusMsg = '';
    _launchUntil = null;
    _busy = 0;
    _dialog = s.modal;
    // JawnPlay updated under the same link: it may know `present` now.
    if (_noPresent && s.ver != _noPresentVer) _noPresent = false;
    if (_noLibCmd && s.ver != _noLibVer) _noLibCmd = false;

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
    // The Media panel: a good snapshot ends a fallback's pause, and the
    // panel's own pause holds only while JawnPlay stays paused.
    _routeOff = false;
    if (st != 'paused') _panelPaused = false;

    final op = s.lastOp;
    final opNo = op?['op'];
    if (op != null && opNo is num) _presentFor(opNo.toInt(), op['ok'] == true);
    final mine = op != null && opNo is num && _myOps.remove(opNo.toInt());
    final panel = op != null && opNo is num && _panelOps.remove(opNo.toInt());
    if ((mine || panel) && op['ok'] != true) {
      // `err` says why, like an immediate refusal's (absent from older
      // JawnPlays: then the msg is all there is).
      final opErr = (op['err'] ?? '').toString();
      final opMsg = (op['msg'] ?? '').toString();
      final text = opErr == 'dialog'
          ? _dialogText(opMsg)
          : _errorText((op['cmd'] ?? '').toString(),
              opErr.isEmpty ? 'error' : opErr, opMsg);
      panel ? _panelNotice(text) : _notice(text);
      if (opErr == 'not_found') _libraryGone();
    }
    _afterSnapshot();
  }

  /// A snapshot says deferred command [n] ran, [ok] or not. JawnPlay runs
  /// them in the order they came, so every one of ours up to it has run too:
  /// bring JawnPlay to the front for them, once (full screen if any asked),
  /// unless [n] itself is ours and failed. An earlier one whose outcome was
  /// never reported (a later command's took its place) still counts.
  void _presentFor(int n, bool ok) {
    if (_presentOnOp.isEmpty) return;
    var go = false, fs = false;
    _presentOnOp.removeWhere((p, full) {
      if (p > n) return false; // still to run
      if (p < n || ok) {
        go = true;
        fs = fs || full;
      }
      return true;
    });
    if (go) _present(fs: fs, auto: true);
  }

  void _setStatus(JpStatus s, String msg) {
    final launching = _launchUntil != null && _now().isBefore(_launchUntil!);
    if (s == JpStatus.notRunning && launching) return; // not up *yet*
    _launchUntil = null;
    _status = s;
    _statusMsg = msg;
    _busy = 0;
    _dialog = null;
    // A JawnPlay that comes back numbers its commands afresh.
    _presentOnOp.clear();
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
      case 'not_found': // a library pick that has gone meanwhile
        _notice(goneText);
        _libraryGone();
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

  /// A `present` reply. One sent on its own stays quiet unless JawnPlay
  /// couldn't be brought to the front (and then once a minute at most); Show
  /// on TV's says how it went like any other button's.
  void _onPresented(
      Map<String, dynamic> m, int? id, bool ok, String err, String msg) {
    final sent = id == null ? null : _presents.remove(id);
    if (sent == null) return; // not one of ours (or from before a reconnect)
    final auto = sent.auto;
    if (m['state'] is Map<String, dynamic>) _applyReply(m);
    if (auto && !sent.again && (err == 'expired' || err == 'busy')) {
      // It never ran: JawnPlay's GUI thread was tied up past its expiry (or
      // the PC's server gave up waiting). Once more, now that it's free.
      _present(fs: sent.fs, auto: true, again: true);
      return;
    }
    if (ok) {
      // `front` comes from the PC's server: absent if it doesn't bring
      // windows forward itself, or ran out of time trying. With false,
      // `front_why` says why: nothing to say when there was no JawnPlay
      // window to show (`gone`, the next poll tells) or the PC's server hit
      // a snag (`error`); a missing or unknown one counts as `refused`.
      if (m['front'] == false) {
        final why = m['front_why'];
        if (why == 'gone' || why == 'error') return;
        final now = _now();
        final last = _frontHintAt;
        if (auto && last != null && now.difference(last) < _frontHintEvery) {
          return;
        }
        _frontHintAt = now;
        _notice(why == 'locked' ? lockedHint : frontHint);
      }
      return;
    }
    if (err == 'unknown_cmd') {
      // A JawnPlay from before `present`: stop asking, and hide Show on TV.
      _noPresent = true;
      _noPresentVer = _state?.ver ?? '';
      _presentAfter.clear();
      _presentOnOp.clear();
      if (!auto) _notice(_errorText('present', err, msg));
      return;
    }
    if (!auto) {
      _onCommandError('present', err, msg);
    } else if (_statusErrors[err] case final s?) {
      _setStatus(s, msg); // JawnPlay went away meanwhile
    }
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
    if (err == 'not_found') return goneText;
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

  void _panelNotice(String m) {
    if (!_panelNotices.isClosed) _panelNotices.add(m);
  }

  // ---- the library (P2, protocol §7.9) ----

  /// JawnPlay's library as last fetched in full, or null before that. Kept
  /// for this PC whatever happens to the link or to JawnPlay.
  JpLibrary? get library {
    _checkPc();
    return _lib;
  }

  /// This JawnPlay can list its library: its snapshot carries `lib_rev`
  /// (and it didn't answer `unknown_cmd`). Unknown until it answers.
  bool get hasLibrary =>
      _status == JpStatus.ready && _state?.libRev != null && !_noLibCmd;

  /// A library request is out (a spinner for an empty list).
  bool get libLoading => _libId != null || (_libWait != null && _libRetried);

  /// The library didn't come twice in a row: "The PC is busy" until a pull.
  bool get libBusy => _libBusy;

  /// [who] shows the library: while it does, a new `lib_rev` refetches it
  /// (at most every 5 s). Fetches now unless the cache is current.
  void watchLibrary(Object who) {
    // A fresh look at the library: an earlier one's busy bar doesn't hold.
    if (_libWatchers.add(who)) _clearLibBusy();
    refreshLibrary();
  }

  void unwatchLibrary(Object who) => _libWatchers.remove(who);

  /// Bring the list up to date: nothing if it is (the snapshot's `lib_rev`
  /// is the cache's), else `library {since}`, at most every 5 s. [force]
  /// (pull to refresh) asks at once, for everything. Completes when that
  /// fetch is over, however it went.
  Future<void> refreshLibrary({bool force = false}) {
    _checkPc();
    final rev = _state?.libRev;
    if (!client.isConnected || !hasLibrary || rev == null) {
      return Future.value();
    }
    if (force) {
      _libBusy = false;
      _libRetried = false;
      _libRestarts = 0;
      _pages = null;
      _sendLibrary(0);
    } else if (_libId == null && _lib?.rev != rev && !_libBusy) {
      final last = _libSentAt;
      final wait = last == null
          ? Duration.zero
          : _libEvery - _now().difference(last);
      if (wait <= Duration.zero) {
        _sendLibrary(0, since: _lib?.rev);
      } else {
        // A change inside the 5 s waits it out.
        _libWait ??= Timer(wait, () {
          _libWait = null;
          if (_libWatchers.isNotEmpty) refreshLibrary();
        });
      }
    }
    if (_libId == null) return Future.value();
    final c = Completer<void>();
    _libDone.add(c);
    return c.future;
  }

  /// Another PC under the same controller (never in practice: one per
  /// link) starts with an empty cache.
  void _checkPc() {
    final pc = client.serverMac.isNotEmpty ? client.serverMac : client.host;
    if (pc == _libPc) return;
    _libPc = pc;
    _lib = null;
    _eps.clear();
  }

  void _sendLibrary(int offset, {String? since, String? rev}) {
    _libWait?.cancel();
    _libWait = null;
    final id = ++_seq;
    _libId = id;
    _libReq = (offset: offset, since: since, rev: rev);
    if (offset == 0) _libSentAt = _now();
    client.jp('library',
        args: {
          'since': ?since,
          if (offset > 0) 'offset': offset,
          if (offset > 0) 'rev': rev,
        },
        id: id,
        bulk: true);
    _libTimeout?.cancel();
    _libTimeout = Timer(_bulkTimeout, () {
      _libTimeout = null;
      if (_libId != id) return;
      _libId = null;
      _libFailed();
      notifyListeners();
    });
  }

  void _finishLib() {
    final done = List.of(_libDone);
    _libDone.clear();
    for (final c in done) {
      if (!c.isCompleted) c.complete();
    }
  }

  void _onLibrary(
      Map<String, dynamic> m, int? id, bool ok, String err, String msg) {
    if (id == null || id != _libId) return; // not the current request
    _libId = null;
    _libTimeout?.cancel();
    _libTimeout = null;
    final req = _libReq;
    // Its `state` is left alone: this lane's replies can overtake the polls'
    // or fall behind them, and the polls keep the state fresh anyway.
    if (!ok) {
      _onLibraryError(err, msg, req);
      return;
    }
    _libBusy = false;
    _libRetried = false;
    final rev = _optStr(m['rev']) ?? '';
    if (m['same'] == true && _lib == null) {
      _sendLibrary(0); // the cache went meanwhile: the whole list after all
      return;
    }
    if (m['same'] == true) {
      _pages = null;
      _libRestarts = 0;
      _finishLib();
      if (_libWatchers.isNotEmpty) refreshLibrary(); // moved on meanwhile?
      return;
    }
    final offset = _int(m['offset']);
    final raw = m['items'];
    final items = [
      if (raw is List)
        for (final i in raw) ?JpItem.fromJson(i),
    ];
    if (offset == 0) {
      _pages = items;
      _pagesRev = rev;
      _pagesSort = _str(m['sort']);
    } else if (_pages == null ||
        rev != _pagesRev ||
        offset != _pages!.length) {
      _restartLibrary(); // not the next slice of the list we're building
      return;
    } else {
      _pages!.addAll(items);
    }
    final next = _optInt(m['next_offset']);
    if (next != null && next > offset) {
      _sendLibrary(next, rev: rev);
      return;
    }
    // Every page of this rev is in: only now does the list change.
    _lib = JpLibrary(rev, _pagesSort, List.unmodifiable(_pages!));
    _pages = null;
    _libRestarts = 0;
    _finishLib();
    if (_libWatchers.isNotEmpty) refreshLibrary();
  }

  void _onLibraryError(
      String err, String msg, ({int offset, String? since, String? rev})? req) {
    final s = _statusErrors[err];
    if (s != null) {
      _setStatus(s, msg);
      _pages = null;
      _finishLib();
      return;
    }
    switch (err) {
      case 'not_found':
        // The pages' rev is gone from JawnPlay: from the top, quietly.
        _restartLibrary();
        return;
      case 'busy':
      case 'expired':
      case 'closing':
        _libFailed(req);
        return;
      case 'unknown_cmd':
        _noLibCmd = true;
        _noLibVer = _state?.ver ?? '';
        _pages = null;
        _finishLib();
        return;
    }
    _pages = null;
    _finishLib();
    _notice(_errorText('library', err, msg));
  }

  /// "The PC is busy" (the library's bar) stops it fetching on its own, but
  /// only for the look that hit it: the Library opened again, a new link or
  /// JawnPlay answering again asks afresh rather than wait for a pull.
  void _clearLibBusy() {
    if (!_libBusy) return;
    _libBusy = false;
    _libRetried = false;
    _libRestarts = 0;
  }

  /// [_clearLibBusy], and the open episode lists' bars too.
  void _clearFetchBusy() {
    _clearLibBusy();
    for (final f in _epFetch.values) {
      if (!f.busy) continue;
      f.busy = false;
      f.retried = false;
    }
  }

  void _restartLibrary() {
    _pages = null;
    if (++_libRestarts > 3) {
      _libBusy = true; // it keeps changing under us: let a pull try again
      _finishLib();
      return;
    }
    _sendLibrary(0);
  }

  /// No answer, or the PC was busy: once more after 2 s (the same page),
  /// then the busy bar until a pull.
  void _libFailed([({int offset, String? since, String? rev})? req]) {
    req ??= _libReq;
    if (_libRetried || req == null) {
      _libRetried = false;
      _libBusy = true;
      _pages = null;
      _finishLib();
      return;
    }
    _libRetried = true;
    _libWait?.cancel();
    _libWait = Timer(_bulkRetry, () {
      _libWait = null;
      if (!client.isConnected || !hasLibrary) {
        _libRetried = false;
        _finishLib();
        return;
      }
      _sendLibrary(req!.offset, since: req.since, rev: req.rev);
    });
  }

  /// A pick turned out to be gone: the list is out of date. Fetch it again
  /// (whole), and the open episode lists too.
  void _libraryGone() {
    if (_libWatchers.isNotEmpty) refreshLibrary(force: true);
    for (final k in _epWatchers.values.toSet()) {
      loadEpisodes(k, force: true);
    }
  }

  /// A new snapshot: what's on screen follows its `lib_rev`.
  void _afterSnapshot() {
    if (_libWatchers.isNotEmpty) refreshLibrary();
    for (final k in _epWatchers.values.toSet()) {
      loadEpisodes(k);
    }
  }

  // ---- episodes ----

  /// Item [k]'s seasons and episodes as last fetched, or null.
  JpEpisodes? episodes(String k) {
    _checkPc();
    return _eps[k]?.data;
  }

  bool episodesLoading(String k) => _epFetch[k]?.id != null;

  /// Item [k]'s episodes didn't come twice in a row.
  bool episodesBusy(String k) => _epFetch[k]?.busy ?? false;

  /// JawnPlay said item [k] isn't in its library any more.
  bool episodesGone(String k) => _epFetch[k]?.gone ?? false;

  /// [who] shows item [k]'s episodes: fetched now (unless the cache is
  /// current), then again when `lib_rev` moves on, at most every 2 s.
  void watchEpisodes(Object who, String k) {
    _epWatchers[who] = k;
    loadEpisodes(k);
  }

  void unwatchEpisodes(Object who) {
    final k = _epWatchers.remove(who);
    if (k == null || _epWatchers.containsValue(k)) return;
    final f = _epFetch.remove(k);
    f?.cancel();
    if (f?.id != null) _epIds.remove(f!.id);
  }

  /// `episodes {k, since}` unless the cache is up to date with the snapshot.
  /// [force]: at once (the cache may still answer `same`).
  void loadEpisodes(String k, {bool force = false}) {
    _checkPc();
    final rev = _state?.libRev;
    if (!client.isConnected || !hasLibrary || rev == null) return;
    final f = _epFetch.putIfAbsent(k, _EpFetch.new);
    if (f.gone || (f.busy && !force)) return;
    final cached = _eps[k];
    if (f.id != null) {
      if (!force) return; // one in flight; its reply checks again
      _epIds.remove(f.id);
    } else if (!force && cached != null && cached.libRev == rev) {
      return;
    }
    if (force) {
      f.busy = false;
      f.retried = false;
    }
    final last = f.sentAt;
    final wait = force || last == null
        ? Duration.zero
        : _epsEvery - _now().difference(last);
    if (wait > Duration.zero) {
      f.wait ??= Timer(wait, () {
        f.wait = null;
        if (_epWatchers.containsValue(k)) loadEpisodes(k);
      });
      return;
    }
    _sendEpisodes(k, f, since: cached?.data.rev);
  }

  void _sendEpisodes(String k, _EpFetch f, {String? since}) {
    f.cancel();
    final id = ++_seq;
    f.id = id;
    f.libRev = _state?.libRev;
    f.sentAt = _now();
    _epIds[id] = k;
    client.jp('episodes', args: {'k': k, 'since': ?since}, id: id, bulk: true);
    f.timeout = Timer(_bulkTimeout, () {
      f.timeout = null;
      if (f.id != id) return;
      f.id = null;
      _epIds.remove(id);
      _epsFailed(k, f);
      notifyListeners();
    });
  }

  void _onEpisodes(
      Map<String, dynamic> m, int? id, bool ok, String err, String msg) {
    final k = id == null ? null : _epIds.remove(id);
    final f = k == null ? null : _epFetch[k];
    if (k == null || f == null || f.id != id) return;
    f.id = null;
    f.timeout?.cancel();
    f.timeout = null;
    if (ok) {
      f.busy = false;
      f.retried = false;
      final cached = _eps.remove(k);
      if (m['same'] == true && cached == null) {
        _sendEpisodes(k, f); // dropped from the cache meanwhile: all of it
        return;
      } else if (m['same'] == true) {
        _eps[k] = cached!..libRev = f.libRev; // most recently used
      } else {
        final data = JpEpisodes.fromJson(m, k);
        if (data != null) {
          _eps[k] = _EpCache(data, f.libRev);
        } else if (cached != null) {
          _eps[k] = cached;
        }
      }
      while (_eps.length > _epsKept) {
        _eps.remove(_eps.keys.first);
      }
      if (_epWatchers.containsValue(k)) loadEpisodes(k); // moved on meanwhile?
      return;
    }
    final s = _statusErrors[err];
    if (s != null) {
      _setStatus(s, msg);
      return;
    }
    switch (err) {
      case 'not_found':
        f.gone = true;
        _eps.remove(k);
        _notice(goneText);
        if (_libWatchers.isNotEmpty) refreshLibrary(force: true);
        return;
      case 'busy':
      case 'expired':
      case 'closing':
        _epsFailed(k, f);
        return;
      case 'unknown_cmd':
        _noLibCmd = true;
        _noLibVer = _state?.ver ?? '';
        return;
    }
    _notice(_errorText('episodes', err, msg));
  }

  void _epsFailed(String k, _EpFetch f) {
    if (f.retried) {
      f.retried = false;
      f.busy = true;
      return;
    }
    f.retried = true;
    f.wait?.cancel();
    f.wait = Timer(_bulkRetry, () {
      f.wait = null;
      if (!client.isConnected || !hasLibrary || !identical(_epFetch[k], f)) {
        f.retried = false;
        return;
      }
      _sendEpisodes(k, f, since: _eps[k]?.data.rev);
    });
  }

  // ---- playing from the library ----

  /// Play item [k] (a film, or a show's next episode), as its card's main
  /// action on the PC does. True once JawnPlay has taken it (queued): it
  /// then comes to the front, full screen, once it has run. False when it
  /// was refused (the reason is on [notices]) or never answered.
  Future<bool> playItem(String k) => _play('play_item', k);

  /// Play episode [k], as a click on its row on the PC does.
  Future<bool> playEpisode(String k) => _play('play_ep', k);

  /// Play item or episode [k] from 0:00.
  Future<bool> startOver(String k) => _play('start_over', k);

  Future<bool> _play(String cmd, String k) {
    final id = _simple(cmd, {'k': k});
    if (id == null) return Future.value(false);
    _presentWhenAccepted(id, cmd, fs: true);
    final done = Completer<bool>();
    _playWaits[id] = (
      done: done,
      timer: Timer(_replyTimeout, () {
        _playWaits.remove(id);
        if (!done.isCompleted) done.complete(false);
      }),
    );
    return done.future;
  }

  // ---- the Media panel (decision 6, protocol §7.9) ----

  /// The Media panel's own notices (a refused routed command).
  Stream<String> get panelNotices => _panelNotices.stream;

  /// The Media panel's transport buttons drive JawnPlay right now: it is
  /// playing (or the panel itself paused it), per a snapshot no older than
  /// 5 s, and nothing has failed since that one. Never its volume and mute:
  /// those stay the PC's media keys (protocol §7.9, option C).
  bool get routesMedia {
    if (!client.isConnected || !client.jawnPlaySupported) return false;
    if (_status != JpStatus.ready || _routeOff || _state == null) return false;
    if (_now().difference(_stateAt) > _routeFresh) return false;
    final st = this.st;
    return st == 'playing' || (st == 'paused' && _panelPaused);
  }

  /// The panel's ⏯. False: send the media key instead (and so for all the
  /// `panel…` methods).
  bool panelPlayPause() {
    if (!routesMedia) return _panelKey();
    final play = !isPlaying;
    final id = _send(play ? 'play' : 'pause');
    if (id == null) return _panelKey();
    _panelSent(id, 'playpause');
    _freeze();
    _stHold = _Hold(play ? 'playing' : 'paused', _holdUntil(), id);
    _panelPaused = !play; // never `present`: media keys never did
    notifyListeners();
    return true;
  }

  /// ⏮ / ⏭: JawnPlay's previous / next episode when it has one; a film or
  /// the last episode gets the media key, with no round trip.
  bool panelPrev() => _panelSkip('prev', 'mediaprev');
  bool panelNext() => _panelSkip('next', 'medianext');

  bool _panelSkip(String cmd, String key) {
    final s = _state;
    if (!routesMedia || s == null || !(cmd == 'next' ? s.next : s.prev)) {
      return _panelKey();
    }
    final id = _send(cmd);
    if (id == null) return _panelKey();
    _panelSent(id, key);
    return true;
  }

  /// ⏹ is always the media key.
  bool panelStop() => _panelKey();

  /// The panel sends a transport media key: whatever it paused is no longer
  /// its own. While JawnPlay was away (polled only every [panelAwayEvery]),
  /// the tap also asks now (once per [panelPollEvery], however many taps), so
  /// a JawnPlay that has just started takes the next tap. The panel's volume
  /// and mute keys never come here: they go straight out as the PC's, and
  /// leave the panel's pause as it is.
  bool _panelKey() {
    if (_panelPaused) {
      // Routing ends here (routesMedia): the row's cue goes now, not at the
      // next poll.
      _panelPaused = false;
      notifyListeners();
    }
    if (_started &&
        _away.contains(_status) &&
        _pollId == null &&
        _tapAsked == null) {
      _tapAsked = Timer(panelPollEvery, () => _tapAsked = null);
      _kick();
    }
    return false;
  }

  void _panelSent(int id, String key) {
    _panelSends[id] = (
      key: key,
      timer: Timer(_replyTimeout, () {
        // Never answered: the media key, once.
        if (_panelSends.remove(id) == null) return;
        _fallBack(key);
        notifyListeners();
      }),
    );
  }

  static bool _panelFallsBack(String err) => !const {
        'dialog',
        'not_downloaded',
        'nothing',
        'superseded',
      }.contains(err);

  void _onPanelError(
      String cmd, String err, String msg, String key, bool fallback) {
    final s = _statusErrors[err];
    if (s != null) _setStatus(s, msg); // JawnPlay went away meanwhile
    if (fallback) {
      _fallBack(key);
      return;
    }
    switch (err) {
      case 'superseded':
        return;
      case 'dialog':
        // A media key would make JawnPlay do under the dialog just what its
        // modal policy refused.
        _dialog = msg.isNotEmpty ? msg : 'a dialog';
        _panelNotice(_dialogText(msg));
        return;
    }
    // not_downloaded, nothing: JawnPlay answered, and the key would reach
    // the same JawnPlay to fail silently.
    _panelNotice(_errorText(cmd, err, msg));
  }

  /// JawnPlay couldn't take the panel's button: the media key goes instead,
  /// and the panel leaves JawnPlay alone until a later snapshot is good.
  void _fallBack(String key) {
    _routeOff = true;
    _panelPaused = false;
    if (client.isConnected) client.key(key);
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
    // Watch again starts it over: full screen, like a new episode. Resuming
    // just brings the window up as it was.
    if (play) _presentWhenAccepted(id, 'play', fs: restart);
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

  int? _simple(String cmd, [Map<String, dynamic>? args]) =>
      _canPlay() ? _send(cmd, args) : null;

  /// Starts something new (another episode, Continue): once JawnPlay has
  /// done it, JawnPlay comes to the front, full screen.
  void _startNew(String cmd) {
    final id = _simple(cmd);
    if (id != null) _presentWhenAccepted(id, cmd, fs: true);
  }

  void next() => _startNew('next');
  void prev() => _startNew('prev');
  void cycleSubtitles() => _simple('cycle_sub');
  void cycleAudio() => _simple('cycle_audio');
  void toggleFullscreen() =>
      _simple('fullscreen', {'on': !(_state?.fs ?? false)});
  void skipIntro() => _simple('skip_intro');
  void upNextPlay() => _startNew('upnext_play');
  void upNextCancel() => _simple('upnext_cancel');
  void cancelStream() => _simple('cancel_stream');
  void playContinue() => _startNew('play_continue');

  /// Show on TV: JawnPlay's window to the front on the PC, full screen or
  /// not as it already is. Not gated by [autoPresent]: the user asked.
  void showOnTv() {
    if (!_canPlay()) return;
    if (_noPresent) {
      _notice(_errorText('present', 'unknown_cmd', ''));
      return;
    }
    _present(fs: false, auto: false);
  }

  /// Once JawnPlay has done command [id] ([cmd]), bring it to the front: on
  /// its ok reply, or for a queued one once a snapshot shows it went well.
  void _presentWhenAccepted(int id, String cmd, {required bool fs}) {
    if (_noPresent) return;
    _presentAfter[id] = (cmd: cmd, fs: fs);
    if (_presentAfter.length > 16) {
      _presentAfter.remove(_presentAfter.keys.first);
    }
  }

  /// Sends `present`: JawnPlay un-minimizes and raises its window ([fs]: and
  /// goes full screen, or will once a stream being prepared starts), and the
  /// PC's server brings it to the front. Only while JawnPlay answers; one
  /// sent on its own ([auto]) only while the Settings switch is on.
  void _present({required bool fs, required bool auto, bool again = false}) {
    if (_noPresent || _status != JpStatus.ready) return;
    if (!client.isConnected || !client.jawnPlaySupported) return;
    if (auto && !_autoPresent()) return;
    final id = ++_seq;
    client.jp('present', args: {'fs': fs}, id: id);
    _presents[id] = (auto: auto, fs: fs, again: again);
    if (_presents.length > 16) _presents.remove(_presents.keys.first);
  }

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
    _disposed = true;
    _tapAsked?.cancel();
    _resetSends();
    _dropRequests();
    for (final f in _epFetch.values) {
      f.cancel();
    }
    _sub.cancel();
    _launchSub.cancel();
    client.removeListener(_onClient);
    _notices.close();
    _panelNotices.close();
    super.dispose();
  }
}
