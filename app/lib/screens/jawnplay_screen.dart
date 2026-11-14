import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/hardware_volume.dart';
import '../services/jawnplay.dart';
import '../services/remote_client.dart';
import '../widgets/hold_repeat_button.dart';

const Color _accent = Color(0xFF4F8CFF);
const Color _card = Color(0xFF161C24);
const Color _amber = Color(0xFFE8A33D);

/// Now-playing remote for JawnPlay on the PC: what's on, a seek bar, episode
/// skip, the player's own volume (the phone's rocker too), subtitles/audio,
/// fullscreen, Skip intro, Up next and Continue watching. It talks to JawnPlay
/// itself through the PC's server, so it works whatever has focus on the PC
/// (unlike the Media panel's media keys).
class JawnPlayScreen extends StatefulWidget {
  final RemoteClient client;

  /// For an owner that outlives this screen (and tests): started and stopped
  /// here but not disposed. Without one the screen makes its own.
  final JawnPlayController? controller;

  const JawnPlayScreen({super.key, required this.client, this.controller});

  @override
  State<JawnPlayScreen> createState() => _JawnPlayScreenState();
}

class _JawnPlayScreenState extends State<JawnPlayScreen>
    with WidgetsBindingObserver {
  late final JawnPlayController _jp;
  late final bool _ownsJp;
  StreamSubscription<String>? _notices;
  VoidCallback? _releaseRocker;
  Timer? _ticker;

  // Bumped while playing so the seek bar and the Up-next countdown move
  // between polls without rebuilding the whole screen.
  final ValueNotifier<int> _tick = ValueNotifier<int>(0);

  @override
  void initState() {
    super.initState();
    _ownsJp = widget.controller == null;
    _jp = widget.controller ?? JawnPlayController(widget.client);
    _jp.start();
    _notices = _jp.notices.listen(_snack);
    // The rocker drives JawnPlay's volume while it answers, and the PC's
    // volume (RemoteScreen's handler) otherwise.
    _releaseRocker = HardwareVolume.overrideVolume(_jp.handleRocker);
    _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (_jp.status == JpStatus.ready && _jp.isPlaying) _tick.value++;
    });
    WidgetsBinding.instance.addObserver(this);
  }

  // Poll only while someone can see this.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _jp.start();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _jp.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.cancel();
    _releaseRocker?.call();
    _notices?.cancel();
    _jp.stop();
    if (_ownsJp) _jp.dispose();
    _tick.dispose();
    super.dispose();
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
          SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  /// Runs [action] with a tick of haptics (a longer buzz when the link is
  /// down: the controller then says so instead of sending).
  void _tap(VoidCallback action) {
    if (widget.client.isConnected) {
      HapticFeedback.lightImpact();
    } else {
      HapticFeedback.vibrate();
    }
    action();
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    final both = Listenable.merge([client, _jp]);
    return Scaffold(
      backgroundColor: const Color(0xFF0E1116),
      appBar: AppBar(
        title: const Text('JawnPlay'),
        actions: [
          ListenableBuilder(
            listenable: both,
            builder: (_, _) => Row(mainAxisSize: MainAxisSize.min, children: [
              // A late reply: the last state stays up, with this hint.
              if (_jp.busy && client.isConnected)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white38),
                ),
              Padding(
                padding: const EdgeInsets.only(left: 14, right: 18),
                child: _Dot(connected: client.isConnected),
              ),
            ]),
          ),
        ],
      ),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: both,
          builder: (context, _) => Column(children: [
            // Link down: say so up top (RemoteScreen's banner is hidden
            // under this screen).
            if (!client.isConnected)
              _Banner(client.state == ConnState.connecting
                  ? 'Reconnecting… taps won\'t reach the PC'
                  : 'Disconnected from the PC')
            else if (_jp.pcBusy)
              const _Banner('The PC is busy. Waiting for JawnPlay…',
                  spinner: true),
            if (_jp.dialog != null)
              _Banner('JawnPlay has a dialog open on the PC: ${_jp.dialog}',
                  icon: Icons.web_asset),
            Expanded(child: _body()),
          ]),
        ),
      ),
    );
  }

  Widget _body() {
    switch (_jp.status) {
      case JpStatus.checking:
        return const _Message(
          icon: Icons.smart_display,
          title: 'Connecting to JawnPlay…',
          spinner: true,
        );
      case JpStatus.unsupported:
        return const _Message(
          icon: Icons.system_update_alt,
          title: 'Update JawnRemote on your PC',
          detail: 'The JawnRemote server on this PC is too old to control '
              'JawnPlay. Install the latest version on the PC, then '
              'reconnect.',
        );
      case JpStatus.notInstalled:
        return _Message(
          icon: Icons.smart_display,
          title: 'JawnPlay isn\'t on this PC',
          detail: 'JawnPlay is a free player for your movies and shows, and '
              'this phone works as its remote. The button opens its download '
              'page on the PC.',
          actionLabel: 'Get JawnPlay',
          onAction: () => _tap(_jp.getJawnPlay),
        );
      case JpStatus.notRunning:
        return _Message(
          icon: Icons.smart_display,
          title: 'JawnPlay isn\'t open',
          detail: 'Open it on the PC to control it from here.',
          actionLabel: 'Open JawnPlay',
          onAction: () => _tap(_jp.launch),
        );
      case JpStatus.old:
        return const _Message(
          icon: Icons.system_update_alt,
          title: 'Update JawnPlay to use phone control',
          detail: 'This JawnPlay is too old for the phone remote: update it '
              'on the PC. Meanwhile the Media panel\'s play/pause and skip '
              'buttons still reach it.',
        );
      case JpStatus.starting:
        return _Message(
          icon: Icons.smart_display,
          title: 'Starting JawnPlay…',
          detail: _jp.statusMsg == 'waiting_qbit'
              ? 'Waiting for qBittorrent…'
              : null,
          spinner: true,
        );
      case JpStatus.attention:
        return const _Message(
          icon: Icons.desktop_windows_outlined,
          title: 'JawnPlay needs you on the PC',
          detail: 'It\'s showing a question or a setup window. Answer it on '
              'the PC, then come back.',
        );
      case JpStatus.unavailable:
        // No Open button: JawnPlay is already open, so that would only bring
        // its window up. Polling carries on, so this clears by itself once
        // JawnPlay restarts.
        return const _Message(
          icon: Icons.restart_alt,
          title: 'Phone control isn\'t working in JawnPlay',
          detail: 'Restart JawnPlay on the PC.',
        );
      case JpStatus.ready:
        final s = _jp.state!;
        return s.st == 'idle' ? _idle(s) : _player(s);
    }
  }

  // ---- nothing loaded ----

  Widget _idle(JpState s) {
    final cont = s.cont;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (s.preparing) ...[
              _PreparingCard(onCancel: () => _tap(_jp.cancelStream)),
              const SizedBox(height: 20),
            ],
            const Icon(Icons.smart_display, size: 56, color: Colors.white38),
            const SizedBox(height: 16),
            const Text('Nothing playing',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text(
              cont != null
                  ? 'Pick up where you left off:'
                  : 'Start something in JawnPlay on the PC.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white54),
            ),
            if (cont != null) ...[
              const SizedBox(height: 22),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 20, vertical: 18),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(18)),
                  ),
                  onPressed: () => _tap(_jp.playContinue),
                  icon: const Icon(Icons.play_arrow, size: 30),
                  label: Text(cont,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 16)),
                ),
              ),
            ],
          ]),
        ),
      ),
    );
  }

  // ---- playing / paused / ended ----

  Widget _player(JpState s) {
    // A stream is being prepared while the finished episode is still loaded:
    // replaying or seeking it would play it unseen under JawnPlay's
    // "Preparing stream…" overlay, so its own controls stand down.
    final outgoing = s.preparing && _jp.st == 'ended';
    final top = <Widget>[
      _header(s),
      if (s.preparing) ...[
        const SizedBox(height: 12),
        _PreparingCard(onCancel: () => _tap(_jp.cancelStream)),
      ],
      if (s.intro) ...[
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          height: 48,
          child: FilledButton.icon(
            onPressed: () => _tap(_jp.skipIntro),
            icon: const Icon(Icons.fast_forward),
            label: const Text('Skip intro'),
          ),
        ),
      ],
      if (s.upnext != null) ...[
        const SizedBox(height: 12),
        _UpNextBanner(
          label: s.upnext!.label,
          jp: _jp,
          tick: _tick,
          onPlay: () => _tap(_jp.upNextPlay),
          onCancel: () => _tap(_jp.upNextCancel),
        ),
      ],
      const SizedBox(height: 8),
      _SeekBar(jp: _jp, tick: _tick, enabled: !outgoing),
      _transport(s, outgoing: outgoing),
    ];
    final bottom = <Widget>[
      _volume(),
      const SizedBox(height: 12),
      _chips(s),
    ];
    return LayoutBuilder(builder: (context, box) {
      // Landscape: two scrolling panes side by side; portrait: one column.
      if (box.maxWidth > box.maxHeight && box.maxWidth >= 560) {
        return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: _pane(top)),
          Expanded(child: _pane([const SizedBox(height: 8), ...bottom])),
        ]);
      }
      return _pane([...top, const SizedBox(height: 12), ...bottom]);
    });
  }

  Widget _pane(List<Widget> children) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ),
      );

  Widget _header(JpState s) {
    final line = [
      switch (_jp.st) {
        'ended' => 'ENDED',
        // Stalled on the download, playing or parked for a reload (which
        // JawnPlay reports as paused): it plays on once there's more.
        _ when s.buffering => 'BUFFERING',
        'playing' => 'PLAYING',
        'paused' => 'PAUSED',
        _ => '',
      },
      if (s.streaming) 'STREAMING',
      if (s.rate != 1.0) '${s.rate}×',
    ].where((e) => e.isNotEmpty).join(' · ');
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(s.title.isEmpty ? 'Untitled' : s.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
      if (s.ep.isNotEmpty) ...[
        const SizedBox(height: 4),
        Text(s.ep,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white70, fontSize: 15)),
      ],
      if (line.isNotEmpty) ...[
        const SizedBox(height: 6),
        Text(line,
            style: const TextStyle(
                color: _accent,
                fontSize: 12,
                fontWeight: FontWeight.bold,
                letterSpacing: 1.0)),
      ],
    ]);
  }

  Widget _transport(JpState s, {bool outgoing = false}) {
    final st = _jp.st;
    Widget side(IconData icon, String tip, VoidCallback? onTap) => Expanded(
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: SizedBox(
              height: 56,
              child: Tooltip(
                message: tip,
                child: FilledButton.tonal(
                  onPressed: onTap == null ? null : () => _tap(onTap),
                  style: FilledButton.styleFrom(padding: EdgeInsets.zero),
                  child: Icon(icon, size: 26),
                ),
              ),
            ),
          ),
        );
    final Widget main = st == 'ended'
        ? const FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.replay, size: 24),
              SizedBox(width: 6),
              Text('Watch again', style: TextStyle(fontSize: 15)),
            ]),
          )
        : Icon(st == 'playing' ? Icons.pause : Icons.play_arrow, size: 34);
    return Row(children: [
      side(Icons.skip_previous, 'Previous episode', s.prev ? _jp.prev : null),
      side(Icons.replay_10, 'Back 10 seconds',
          outgoing ? null : () => _jp.seekBy(-10000)),
      Expanded(
        flex: 2,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: SizedBox(
            height: 64,
            child: FilledButton(
              onPressed: outgoing ? null : () => _tap(_jp.playPause),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18)),
              ),
              child: main,
            ),
          ),
        ),
      ),
      side(Icons.forward_10, 'Forward 10 seconds',
          outgoing ? null : () => _jp.seekBy(10000)),
      side(Icons.skip_next, 'Next episode', s.next ? _jp.next : null),
    ]);
  }

  Widget _volume() {
    final muted = _jp.muted;
    // Narrow on a small phone: let the icon use the whole button.
    final tight = FilledButton.styleFrom(padding: EdgeInsets.zero);
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(children: [
        Row(children: [
          Expanded(
            flex: 3,
            child: HoldRepeatButton(
                icon: Icons.volume_down,
                label: 'Volume down',
                onFire: () => _jp.volBy(-5)),
          ),
          Expanded(
            flex: 2,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: SizedBox(
                height: 54,
                child: Tooltip(
                  message: muted ? 'Unmute' : 'Mute',
                  child: muted
                      ? FilledButton(
                          onPressed: () => _tap(_jp.toggleMute),
                          style: tight,
                          child: const Icon(Icons.volume_off, size: 24))
                      : FilledButton.tonal(
                          onPressed: () => _tap(_jp.toggleMute),
                          style: tight,
                          child: const Icon(Icons.volume_mute, size: 24)),
                ),
              ),
            ),
          ),
          Expanded(
            flex: 3,
            child: HoldRepeatButton(
                icon: Icons.volume_up,
                label: 'Volume up',
                onFire: () => _jp.volBy(5)),
          ),
        ]),
        _VolumeSlider(jp: _jp),
      ]),
    );
  }

  Widget _chips(JpState s) {
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 8,
      runSpacing: 8,
      children: [
        ActionChip(
          avatar: const Icon(Icons.subtitles_outlined, size: 18),
          label: const Text('Subtitles'),
          onPressed: () => _tap(_jp.cycleSubtitles),
        ),
        ActionChip(
          avatar: const Icon(Icons.audiotrack, size: 18),
          label: const Text('Audio'),
          onPressed: () => _tap(_jp.cycleAudio),
        ),
        FilterChip(
          avatar: Icon(s.fs ? Icons.fullscreen_exit : Icons.fullscreen,
              size: 18),
          showCheckmark: false,
          label: const Text('Fullscreen'),
          selected: s.fs,
          onSelected: (_) => _tap(_jp.toggleFullscreen),
        ),
      ],
    );
  }
}

String _clock(int ms) {
  final t = ms ~/ 1000;
  final h = t ~/ 3600, m = (t % 3600) ~/ 60, s = t % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '$m:${two(s)}';
}

/// The seek bar: follows the (locally moving) position, and seeks only when
/// the thumb is let go.
class _SeekBar extends StatefulWidget {
  final JawnPlayController jp;
  final ValueListenable<int> tick;
  final bool enabled;
  const _SeekBar({required this.jp, required this.tick, this.enabled = true});
  @override
  State<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<_SeekBar> {
  double? _drag; // ms under the thumb while it's held

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: widget.tick,
      builder: (context, _, _) {
        final jp = widget.jp;
        final dur = jp.duration;
        final known = dur > 0;
        final live = known && widget.enabled;
        final pos = (_drag ?? jp.position.toDouble())
            .clamp(0.0, known ? dur.toDouble() : 0.0);
        return Column(children: [
          Slider(
            value: known ? pos : 0,
            max: known ? dur.toDouble() : 1,
            onChanged: live ? (v) => setState(() => _drag = v) : null,
            onChangeEnd: live
                ? (v) {
                    setState(() => _drag = null);
                    jp.seekTo(v.round());
                  }
                : null,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 22),
            child: Row(children: [
              Text(_clock(pos.round()),
                  style: const TextStyle(color: Colors.white70, fontSize: 12)),
              const Spacer(),
              Text(known ? _clock(dur) : '--:--',
                  style: const TextStyle(color: Colors.white54, fontSize: 12)),
            ]),
          ),
        ]);
      },
    );
  }
}

/// 0–150% player volume. Dragging sends quiet updates (no toast on the TV for
/// each step); letting go sends the final value.
class _VolumeSlider extends StatefulWidget {
  final JawnPlayController jp;
  const _VolumeSlider({required this.jp});
  @override
  State<_VolumeSlider> createState() => _VolumeSliderState();
}

class _VolumeSliderState extends State<_VolumeSlider> {
  double? _drag;

  @override
  Widget build(BuildContext context) {
    final jp = widget.jp;
    final v = _drag ?? jp.volume.toDouble();
    return Row(children: [
      Expanded(
        child: Slider(
          value: v.clamp(0, JawnPlayController.maxVolume.toDouble()),
          max: JawnPlayController.maxVolume.toDouble(),
          divisions: JawnPlayController.maxVolume ~/ 5,
          label: '${v.round()}%',
          onChanged: (x) {
            setState(() => _drag = x);
            jp.volSet(x.round(), quiet: true);
          },
          onChangeEnd: (x) {
            setState(() => _drag = null);
            jp.volSet(x.round());
          },
        ),
      ),
      SizedBox(
        width: 64,
        child: Text(jp.muted && _drag == null ? 'Muted' : '${v.round()}%',
            textAlign: TextAlign.end,
            style: const TextStyle(color: Colors.white70, fontSize: 13)),
      ),
      const SizedBox(width: 12),
    ]);
  }
}

class _UpNextBanner extends StatelessWidget {
  final String label;
  final JawnPlayController jp;
  final ValueListenable<int> tick;
  final VoidCallback onPlay;
  final VoidCallback onCancel;
  const _UpNextBanner({
    required this.label,
    required this.jp,
    required this.tick,
    required this.onPlay,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0x664F8CFF)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Text('UP NEXT',
              style: TextStyle(
                  color: _accent,
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 1.0)),
          const SizedBox(width: 10),
          Expanded(
            child: ValueListenableBuilder<int>(
              valueListenable: tick,
              builder: (_, _, _) {
                final left = jp.upNextLeftMs ?? 0;
                return Text('Plays in ${(left / 1000).ceil()} s',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        const TextStyle(color: Colors.white54, fontSize: 12));
              },
            ),
          ),
        ]),
        const SizedBox(height: 4),
        Text(label.isEmpty ? 'Next episode' : label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        // Wraps rather than overflowing on a narrow phone or large text.
        Align(
          alignment: Alignment.centerRight,
          child: Wrap(spacing: 4, runSpacing: 4, children: [
            TextButton(onPressed: onCancel, child: const Text('Cancel')),
            FilledButton(onPressed: onPlay, child: const Text('Play now')),
          ]),
        ),
      ]),
    );
  }
}

class _PreparingCard extends StatelessWidget {
  final VoidCallback onCancel;
  const _PreparingCard({required this.onCancel});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(children: [
        const SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        const SizedBox(width: 14),
        const Expanded(
          child: Text('Preparing stream…',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
        ),
        TextButton(onPressed: onCancel, child: const Text('Cancel')),
      ]),
    );
  }
}

class _Banner extends StatelessWidget {
  final String text;
  final bool spinner;
  final IconData? icon;
  const _Banner(this.text, {this.spinner = false, this.icon});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: const Color(0xFF3A2E12),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        if (spinner) ...[
          const SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2, color: _amber),
          ),
          const SizedBox(width: 12),
        ] else if (icon != null) ...[
          Icon(icon, size: 16, color: _amber),
          const SizedBox(width: 10),
        ],
        Flexible(
          child: Text(text,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(color: _amber, fontWeight: FontWeight.w600)),
        ),
      ]),
    );
  }
}

class _Message extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? detail;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool spinner;
  const _Message({
    required this.icon,
    required this.title,
    this.detail,
    this.actionLabel,
    this.onAction,
    this.spinner = false,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      // Scrolls rather than clipping the button in landscape.
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (spinner)
            const Padding(
              padding: EdgeInsets.only(bottom: 22),
              child: CircularProgressIndicator(),
            )
          else
            Icon(icon, size: 56, color: Colors.white38),
          const SizedBox(height: 16),
          Text(title,
              textAlign: TextAlign.center,
              style:
                  const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
          if (detail != null) ...[
            const SizedBox(height: 8),
            Text(detail!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white54)),
          ],
          if (actionLabel != null) ...[
            const SizedBox(height: 22),
            FilledButton(onPressed: onAction, child: Text(actionLabel!)),
          ],
        ]),
      ),
    );
  }
}

class _Dot extends StatelessWidget {
  final bool connected;
  const _Dot({required this.connected});
  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: connected ? 'Connected' : 'Not connected',
      child: Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          color: connected ? Colors.greenAccent : Colors.orangeAccent,
          shape: BoxShape.circle,
        ),
      ),
    );
  }
}
