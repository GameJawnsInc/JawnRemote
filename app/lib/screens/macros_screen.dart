import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../app_scope.dart';
import '../models/macro.dart';
import '../services/remote_client.dart';
import '../services/settings.dart';
import '../widgets/macro_style.dart';
import 'macro_editor_screen.dart';

/// Custom buttons & macros: user-defined buttons that fire a sequence of
/// keystrokes, text, app launches and pauses over the existing protocol.
/// Stored on the phone (per-device). Tap to run (and again, once it shows a
/// stop, to stop), long-press to edit.
class MacrosScreen extends StatefulWidget {
  final RemoteClient client;
  const MacrosScreen({super.key, required this.client});

  @override
  State<MacrosScreen> createState() => _MacrosScreenState();
}

class _MacrosScreenState extends State<MacrosScreen> {
  Settings get _settings => AppScope.of(context).settings;

  // Macros mid-run (by identity), each with its stop. A tap on a running one
  // stops it rather than interleaving a second copy's keystrokes on the PC.
  // Shared by every visit to this screen: a run held up by a prompt at the
  // PC goes on while the user is off on the trackpad answering it, and must
  // still show (and still be stoppable) when they come back.
  static final _Running _running = _Running();

  // The Macros screen up now, if any: a run's news from the PC goes to it,
  // even when another visit started the run.
  static _MacrosScreenState? _live;

  static const Duration _short = Duration(milliseconds: 1200);

  @override
  void initState() {
    super.initState();
    _live = this;
  }

  @override
  void dispose() {
    if (identical(_live, this)) _live = null;
    super.dispose();
  }

  /// A tap on [m]: runs it, or stops it if it's running. A tap just after
  /// the one that started it is that tap doubled, not a stop; just after
  /// the one that stopped it, likewise, not a fresh run.
  void _tap(Macro m) {
    final run = _running[m];
    if (run == null) {
      if (!_running.justStopped(m)) _run(m);
    } else if (run.fresh) {
      _snack('${m.label} is still running.');
    } else {
      _stop(run);
    }
  }

  Future<void> _run(Macro m) async {
    if (!widget.client.isConnected) {
      _snack('Not connected to a PC.');
      return;
    }
    final run = _running.start(m);
    HapticFeedback.lightImpact();
    _snack('Running ${m.label}…');
    try {
      final stopped = await runMacro(widget.client, m, stop: run.stop,
          onLaunching: (target) => run.launching = target,
          onLaunchWait: (target, state) {
        run.prompt = state == LaunchReply.waiting;
        if (run.prompt) {
          _tell('$target is waiting on the PC. Answer the prompt there.',
              const Duration(seconds: 8),
              stoppable: run);
        } else {
          _tell('$target is open on the PC.', _short);
        }
      });
      if (stopped != null) _tell(stopped, const Duration(seconds: 5));
    } finally {
      _running.end(run);
    }
  }

  /// Stops [run] and says so: the answer to the user's tap, so it shows at
  /// once. A launch already sent can't be taken back: its prompt may still
  /// be up on the PC, or, with no word on it yet, it may still open there.
  /// [later]: from a snackbar's action, which hides the current bar once
  /// this returns. The answer goes up after that: with TalkBack on, bars
  /// hide at once, so the answer would be the bar hidden. A bar's Stop can
  /// outlast its run (one that ended quietly, its link gone): nothing is
  /// left to stop, but the tap still gets its answer.
  void _stop(_Run run, {bool later = false}) {
    final label = run.macro.label;
    // Read before the stop, which ends the wait on a launch.
    final still = run.prompt
        ? ' The prompt may still be up on the PC.'
        : run.launching != null
            ? ' ${run.launching} may still open on the PC.'
            : '';
    if (_running.isCurrent(run)) {
      run.stop.stop();
      _running.stopped(run);
      HapticFeedback.lightImpact();
    }
    void say() => _snack('Stopped $label.$still',
        duration: still.isEmpty ? _short : const Duration(seconds: 5));
    later ? scheduleMicrotask(say) : say();
  }

  /// A run's news from the PC, for whichever Macros screen is up by then.
  /// [stoppable]: the news offers to stop that run.
  static void _tell(String msg, Duration duration, {_Run? stoppable}) =>
      _live?._snack(msg, duration: duration, news: true, stoppable: stoppable);

  // This screen's own snackbar while it's up (not the delete's Undo bar);
  // the Undo bar while it's up; the latest news held back; left yet?
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _shown;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _undo;
  VoidCallback? _held;
  bool _left = false;

  /// [news]: from the PC, not an answer to a tap, so it can land any time.
  /// It waits while the editor or the long-press sheet is over this screen
  /// (it would show over them) or a delete's Undo bar is up (it would wipe
  /// it); only the latest such news is kept. [stoppable]: a Stop action for
  /// that run, while it's still going.
  void _snack(String msg,
      {Duration duration = _short, bool news = false, _Run? stoppable}) {
    if (!mounted || _left) return;
    if (news &&
        (_undo != null || !(ModalRoute.isCurrentOf(context) ?? false))) {
      _held = () =>
          _snack(msg, duration: duration, news: true, stoppable: stoppable);
      return;
    }
    _held = null; // what the user just did, or newer news, wins
    final stop = stoppable != null && _running.isCurrent(stoppable)
        ? stoppable
        : null;
    final messenger = ScaffoldMessenger.of(context)..clearSnackBars();
    final shown = _shown = messenger.showSnackBar(SnackBar(
      content: Text(msg),
      duration: duration,
      // An action would otherwise keep it up until used. A Stop times out
      // like the rest, but not with TalkBack on: reaching it takes longer.
      persist: stop != null && MediaQuery.accessibleNavigationOf(context),
      behavior: SnackBarBehavior.floating,
      action: stop == null
          ? null
          : SnackBarAction(
              label: 'Stop', onPressed: () => _stop(stop, later: true)),
    ));
    shown.closed.then((_) {
      if (identical(_shown, shown)) _shown = null;
    });
  }

  void _showHeld() {
    final held = _held;
    _held = null;
    held?.call();
  }

  /// Snackbars outlive routes. Going back to the remote, a long one from
  /// here ("waiting on the PC… answer the prompt there") would sit over the
  /// mouse buttons the user went back to answer that prompt with. A delete's
  /// Undo is left to run its course.
  void _onPop(bool didPop, Object? _) {
    if (!didPop) return;
    _left = true; // news during the exit animation stays quiet too
    _held = null;
    if (_shown != null) ScaffoldMessenger.of(context).clearSnackBars();
  }

  Future<void> _add() async {
    final m = await Navigator.of(context).push<Macro>(MaterialPageRoute(
        builder: (_) => const MacroEditorScreen(initial: null)));
    if (m != null) await _settings.saveMacros([..._settings.macros, m]);
    if (mounted) _showHeld();
  }

  Future<void> _edit(int i) async {
    final settings = _settings;
    final orig = settings.macros[i];
    // A pending delete's Undo would otherwise ride along over the editor.
    ScaffoldMessenger.of(context).clearSnackBars();
    final m = await Navigator.of(context).push<Macro>(MaterialPageRoute(
        builder: (_) => MacroEditorScreen(initial: orig)));
    if (mounted) _showHeld();
    if (m != null) {
      // By identity, not index: the list may have shifted meanwhile.
      final list = [...settings.macros];
      final at = list.indexWhere((e) => identical(e, orig));
      if (at >= 0) {
        list[at] = m;
      } else {
        list.add(m);
      }
      await settings.saveMacros(list);
      // A run of the old one goes on as it was, stoppable from the new one.
      _running.rekey(orig, m);
    }
  }

  Future<void> _delete(int i) async {
    final settings = _settings; // the Undo may outlive this screen
    final m = settings.macros[i];
    // Its run stops too, quietly: no button would be left to stop it by.
    // Undo brings back the button, not a half-done run.
    _running.cancel(m);
    final list = [...settings.macros]..removeAt(i);
    await settings.saveMacros(list);
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context)..clearSnackBars();
    _shown = null;
    final undo = _undo = messenger.showSnackBar(SnackBar(
      content: Text('Deleted "${m.label}"'),
      duration: const Duration(seconds: 4),
      persist: false, // has an action, so it would otherwise never time out
      behavior: SnackBarBehavior.floating,
      action: SnackBarAction(
        label: 'Undo',
        onPressed: () {
          final cur = [...settings.macros];
          cur.insert(i.clamp(0, cur.length), m);
          settings.saveMacros(cur);
        },
      ),
    ));
    undo.closed.then((_) {
      if (!identical(_undo, undo)) return;
      _undo = null;
      if (mounted) _showHeld();
    });
  }

  void _longPress(int i) {
    final m = _settings.macros[i];
    showModalBottomSheet<bool>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: Text('Edit "${m.label}"'),
            onTap: () {
              Navigator.pop(ctx, true);
              _edit(i);
            },
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('Delete'),
            onTap: () {
              Navigator.pop(ctx, true);
              _delete(i);
            },
          ),
        ]),
      ),
    ).then((chose) {
      // Edit and Delete show held news once the editor or Undo bar is done.
      if (chose != true && mounted) _showHeld();
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      onPopInvokedWithResult: _onPop,
      child: _scaffold(context),
    );
  }

  Widget _scaffold(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0E1116),
      appBar: AppBar(
        title: const Text('Macros'),
        actions: [
          ListenableBuilder(
            listenable: widget.client,
            builder: (_, _) => Padding(
              padding: const EdgeInsets.only(right: 18),
              child: Center(child: _Dot(connected: widget.client.isConnected)),
            ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _add,
        icon: const Icon(Icons.add),
        label: const Text('New'),
      ),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([_settings, _running]),
          builder: (context, _) {
            final macros = _settings.macros;
            if (macros.isEmpty) return const _Empty();
            // A run is stoppable once a tap would stop it, not just double
            // the start tap: a short run never shows a stop at all.
            bool stoppable(Macro m) => !(_running[m]?.fresh ?? true);
            return Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                      macros.any(stoppable)
                          ? 'Tap a running button to stop it'
                          : 'Tap to run · long-press to edit',
                      style: const TextStyle(
                          color: Colors.white38, fontSize: 12)),
                ),
              ),
              Expanded(
                child: GridView.builder(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 90),
                  gridDelegate:
                      const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 130,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 12,
                    childAspectRatio: 0.92,
                  ),
                  itemCount: macros.length,
                  itemBuilder: (context, i) => _MacroTile(
                    macro: macros[i],
                    running: _running[macros[i]] != null,
                    stoppable: stoppable(macros[i]),
                    onTap: () => _tap(macros[i]),
                    onLongPress: () => _longPress(i),
                  ),
                ),
              ),
            ]);
          },
        ),
      ),
    );
  }
}

/// One macro mid-run: its stop, and what it's up to.
class _Run {
  /// [onStale]: once a tap would stop it, no longer just doubling the one
  /// that started it.
  _Run(this.macro, VoidCallback onStale) : _fresh = Timer(_doubleTap, onStale);

  /// A tap this soon after the one that started (or stopped) a run is that
  /// tap doubled.
  static const Duration _doubleTap = Duration(milliseconds: 500);

  /// The button it runs from; an edit of that button moves it to the new one.
  Macro macro;
  final MacroStop stop = MacroStop();

  // Running since the start tap: a timer rather than a timestamp, so it
  // keeps the same clock as the run's own timers (and a test's fake one).
  final Timer _fresh;
  bool get fresh => _fresh.isActive;

  /// The PC said a launch is waiting on a prompt there, and not since that
  /// it opened.
  bool prompt = false;

  /// The target of a launch sent and not yet answered for good: whatever
  /// the run does now, it may still open on the PC.
  String? launching;
}

/// Macros mid-run, by identity.
class _Running extends ChangeNotifier {
  final Map<Macro, _Run> _runs = Map.identity();

  // Macros whose run a tap stopped a moment ago (same clock as _Run._fresh).
  final Map<Macro, Timer> _stopped = Map.identity();

  /// [m]'s run, if it's running.
  _Run? operator [](Macro m) => _runs[m];

  bool isCurrent(_Run run) => identical(_runs[run.macro], run);

  /// A tap stopped [m]'s run a moment ago: a tap now is that one doubled.
  bool justStopped(Macro m) => _stopped[m]?.isActive ?? false;

  /// A new run of [m], which must not be running. Its button turns into its
  /// stop once a tap would stop it ([end] calls that off).
  _Run start(Macro m) {
    assert(!_runs.containsKey(m));
    final run = _runs[m] = _Run(m, notifyListeners);
    notifyListeners();
    return run;
  }

  void end(_Run run) {
    if (!isCurrent(run)) return;
    _runs.remove(run.macro);
    run._fresh.cancel();
    notifyListeners();
  }

  /// Ends [run], which the user just stopped.
  void stopped(_Run run) {
    if (!isCurrent(run)) return;
    final m = run.macro;
    _stopped[m]?.cancel();
    _stopped[m] = Timer(_Run._doubleTap, () => _stopped.remove(m));
    end(run);
  }

  /// Stops [m]'s run, if it has one, and ends it.
  void cancel(Macro m) {
    final run = _runs[m];
    if (run == null) return;
    run.stop.stop();
    end(run);
  }

  /// [to] replaced [from] (an edit): [from]'s run, if any, is now [to]'s.
  void rekey(Macro from, Macro to) {
    if (identical(from, to)) return;
    final run = _runs.remove(from);
    if (run == null) return;
    assert(!_runs.containsKey(to));
    _runs[to] = run..macro = to;
    notifyListeners();
  }
}

/// Stops a macro mid-run: pass one to [runMacro]. Once stopped, the run
/// sends nothing more, and a delay, the pause between steps or the wait on
/// a launch ends at once. A launch already sent can't be taken back.
class MacroStop {
  bool _stopped = false;
  final List<VoidCallback> _onStop = [];

  bool get stopped => _stopped;

  void stop() {
    if (_stopped) return;
    _stopped = true;
    final calls = [..._onStop];
    _onStop.clear();
    for (final f in calls) {
      f();
    }
  }

  /// Calls [f] on [stop]; the function returned takes that back.
  VoidCallback _listen(VoidCallback f) {
    _onStop.add(f);
    return () => _onStop.remove(f);
  }
}

/// Waits [d], or until [stop] if that comes first; leaves no timer behind.
Future<void> _pause(Duration d, MacroStop? stop) {
  if (stop == null) return Future.delayed(d);
  if (stop.stopped) return Future.value();
  final done = Completer<void>();
  late final VoidCallback off;
  final timer = Timer(d, () {
    off();
    done.complete();
  });
  off = stop._listen(() {
    timer.cancel();
    done.complete();
  });
  return done.future;
}

/// The longest a macro waits on one launch step before giving up on it.
const Duration macroLaunchWait = Duration(seconds: 60);

/// Runs a macro's steps in order over the live connection. Stops if that
/// connection ends: a step waiting out a delay must not fire into a later
/// session, possibly on another PC.
///
/// On a server that answers launches ([RemoteClient.launchReplies]), a launch
/// step waits for how it went before the next step: the next keys must not
/// land on a prompt the launch raised on the PC, where Enter could answer it.
/// [onLaunchWait] hears when the PC says a launch is waiting on a prompt
/// there (`waiting`), then whether it opened after all (`ok`, and the run
/// goes on). [onLaunching] hears a launch's target just before it's sent,
/// then null once the PC's final word on it is in or the wait ends: while
/// it's out, the launch may yet open whatever the run does. (On an older
/// server a launch gets no word, so it's never out.)
///
/// [stop] stops the run between steps, or mid-delay or mid-wait on a launch.
///
/// Returns why the run stopped short when the user should hear it (a launch
/// that failed or never finished), or null: it ran to the end, its
/// connection ended, or [stop] stopped it (whoever stopped it says so).
Future<String?> runMacro(RemoteClient client, Macro m,
    {void Function(String target, String state)? onLaunchWait,
    void Function(String? target)? onLaunching,
    MacroStop? stop}) async {
  final session = client.session;
  bool live() => client.isConnected && client.session == session;
  bool stopped() => stop?.stopped ?? false;
  for (final s in m.steps) {
    if (!live() || stopped()) return null;
    switch (s.type) {
      case 'key':
        if (s.value.isNotEmpty) client.key(s.value, s.mods);
        break;
      case 'text':
        if (s.value.isNotEmpty) client.text(s.value);
        break;
      case 'launch':
        if (s.value.isEmpty) break;
        if (!client.launchReplies) {
          client.launch(s.value); // an older server: no word on how it went
          break;
        }
        final why = await _launchAndWait(
            client, s.value, live, onLaunchWait, onLaunching, stop);
        if (stopped()) return null; // the user's word wins over the PC's
        if (why != null) return why;
        break;
      case 'delay':
        await _pause(
            Duration(milliseconds: int.tryParse(s.value) ?? 100), stop);
        continue; // skip the default inter-step pacing
    }
    await _pause(const Duration(milliseconds: 70), stop);
  }
  return null;
}

/// Launches [target] and waits for its final reply. Returns why the macro
/// stops, or null to go on. A connection that ends meanwhile, or [stop],
/// ends the wait with null too: the run's own check then stops it, quietly.
Future<String?> _launchAndWait(
    RemoteClient client,
    String target,
    bool Function() live,
    void Function(String, String)? onLaunchWait,
    void Function(String?)? onLaunching,
    MacroStop? stop) async {
  final done = Completer<String?>();
  void finish(String? why) {
    if (!done.isCompleted) done.complete(why);
  }

  var waited = false;
  int? id; // set before any reply can arrive (stream events come later)
  final sub = client.launchEvents.listen((r) {
    if (r.id != id || done.isCompleted) return;
    switch (r.state) {
      case LaunchReply.waiting:
        waited = true;
        onLaunchWait?.call(target, r.state);
      case LaunchReply.ok:
        if (waited) onLaunchWait?.call(target, r.state);
        finish(null);
      case LaunchReply.failed:
        finish('Stopped: couldn\'t open $target on the PC.');
      case LaunchReply.already:
        finish('Stopped: $target is still opening on the PC. '
            'Check for a prompt there.');
      case LaunchReply.busy:
        finish('Stopped: the PC is still opening other apps, so $target '
            'didn\'t open. Try again in a moment.');
    }
  });
  void onClient() {
    if (!live()) finish(null);
  }

  client.addListener(onClient);
  final unstop = stop?._listen(() => finish(null));
  final cap = Timer(macroLaunchWait,
      () => finish('Stopped: $target didn\'t open in time.'));
  try {
    onLaunching?.call(target);
    id = client.launch(target);
    if (!live()) finish(null); // the send itself found the link dead
    return await done.future;
  } finally {
    onLaunching?.call(null);
    cap.cancel();
    unstop?.call();
    client.removeListener(onClient);
    // Takes effect at once; nothing to wait for.
    unawaited(sub.cancel());
  }
}

class _MacroTile extends StatelessWidget {
  final Macro macro;
  final bool running;

  /// Running, and a tap would stop it (not just double the start tap).
  final bool stoppable;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  const _MacroTile({
    required this.macro,
    required this.running,
    required this.stoppable,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    // Running, the spinner rings its icon. Once a tap would stop the run,
    // the tile is its stop button (a stop glyph in the ring), and says so
    // to a screen reader. One node throughout, so a screen reader's focus
    // stays on it as a run starts, turns stoppable and ends.
    return Semantics(
      container: true,
      button: stoppable ? true : null,
      label: stoppable ? 'Stop ${macro.label}' : null,
      child: Material(
        color: const Color(0xFF161C24),
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: ExcludeSemantics(
            excluding: stoppable,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Stack(alignment: Alignment.center, children: [
                  Container(
                    width: 52,
                    height: 52,
                    decoration: BoxDecoration(
                        color: colorFromHex(macro.color),
                        shape: BoxShape.circle),
                    child: Icon(
                        stoppable ? Icons.stop_rounded : macroIcon(macro.icon),
                        color: Colors.white,
                        size: 28),
                  ),
                  if (running)
                    const SizedBox(
                      width: 52,
                      height: 52,
                      child: CircularProgressIndicator(
                          strokeWidth: 3, color: Colors.white),
                    ),
                ]),
                const SizedBox(height: 10),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    macro.label,
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        const TextStyle(fontSize: 13, color: Colors.white),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty();
  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Padding(
        padding: EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.bolt, size: 56, color: Colors.white24),
            SizedBox(height: 16),
            Text('No buttons yet',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            SizedBox(height: 8),
            Text(
              'Tap "New" to make a button that fires a shortcut (e.g. Ctrl+Shift+Esc), types text, or launches an app.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white54),
            ),
          ],
        ),
      ),
    );
  }
}

class _Dot extends StatelessWidget {
  final bool connected;
  const _Dot({required this.connected});
  @override
  Widget build(BuildContext context) {
    return Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(
        color: connected ? Colors.greenAccent : Colors.orangeAccent,
        shape: BoxShape.circle,
      ),
    );
  }
}
