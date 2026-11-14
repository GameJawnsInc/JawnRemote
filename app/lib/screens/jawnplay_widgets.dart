import 'package:flutter/material.dart';

import '../services/jawnplay.dart';
import '../services/remote_client.dart';

/// Shared by the JawnPlay screens: the status cards (JawnPlay not open, too
/// old, starting, …) and the banners over them (link down, PC busy, a
/// dialog open on the PC).

const Color jpAccent = Color(0xFF4F8CFF);
const Color jpCard = Color(0xFF161C24);
const Color jpAmber = Color(0xFFE8A33D);
const Color jpBackground = Color(0xFF0E1116);

/// The amber strip across the top of a JawnPlay screen.
class JpBanner extends StatelessWidget {
  final String text;
  final bool spinner;
  final IconData? icon;
  const JpBanner(this.text, {super.key, this.spinner = false, this.icon});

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
            child: CircularProgressIndicator(strokeWidth: 2, color: jpAmber),
          ),
          const SizedBox(width: 12),
        ] else if (icon != null) ...[
          Icon(icon, size: 16, color: jpAmber),
          const SizedBox(width: 10),
        ],
        Flexible(
          child: Text(text,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(color: jpAmber, fontWeight: FontWeight.w600)),
        ),
      ]),
    );
  }
}

/// The banners every JawnPlay screen shows over its content: the link down
/// (RemoteScreen's banner is hidden under these screens), the PC slow to
/// answer, and a dialog open in JawnPlay on the PC.
class JpTopBanners extends StatelessWidget {
  final RemoteClient client;
  final JawnPlayController jp;
  const JpTopBanners({super.key, required this.client, required this.jp});

  @override
  Widget build(BuildContext context) {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      if (!client.isConnected)
        JpBanner(client.state == ConnState.connecting
            ? 'Reconnecting… taps won\'t reach the PC'
            : 'Disconnected from the PC')
      else if (jp.pcBusy)
        const JpBanner('The PC is busy. Waiting for JawnPlay…', spinner: true),
      if (jp.dialog != null)
        JpBanner('JawnPlay has a dialog open on the PC: ${jp.dialog}',
            icon: Icons.web_asset),
    ]);
  }
}

/// A centred icon, title, detail and button.
class JpMessage extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? detail;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool spinner;
  const JpMessage({
    super.key,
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

/// What a JawnPlay screen shows while JawnPlay isn't answering (protocol
/// §6's table): every [JpStatus] but [JpStatus.ready], which is the screen's
/// own business. [tap] wraps the buttons (haptics).
class JpStatusView extends StatelessWidget {
  final JawnPlayController jp;
  final void Function(VoidCallback action) tap;
  const JpStatusView({super.key, required this.jp, required this.tap});

  @override
  Widget build(BuildContext context) {
    switch (jp.status) {
      case JpStatus.checking:
      case JpStatus.ready: // not shown for ready: the screen has its own
        return const JpMessage(
          icon: Icons.smart_display,
          title: 'Connecting to JawnPlay…',
          spinner: true,
        );
      case JpStatus.unsupported:
        return const JpMessage(
          icon: Icons.system_update_alt,
          title: 'Update JawnRemote on your PC',
          detail: 'The JawnRemote server on this PC is too old to control '
              'JawnPlay. Install the latest version on the PC, then '
              'reconnect.',
        );
      case JpStatus.notInstalled:
        return JpMessage(
          icon: Icons.smart_display,
          title: 'JawnPlay isn\'t on this PC',
          detail: 'JawnPlay is a free player for your movies and shows, and '
              'this phone works as its remote. The button opens its download '
              'page on the PC.',
          actionLabel: 'Get JawnPlay',
          onAction: () => tap(jp.getJawnPlay),
        );
      case JpStatus.notRunning:
        return JpMessage(
          icon: Icons.smart_display,
          title: 'JawnPlay isn\'t open',
          detail: 'Open it on the PC to control it from here.',
          actionLabel: 'Open JawnPlay',
          onAction: () => tap(jp.launch),
        );
      case JpStatus.old:
        return const JpMessage(
          icon: Icons.system_update_alt,
          title: 'Update JawnPlay to use phone control',
          detail: 'This JawnPlay is too old for the phone remote: update it '
              'on the PC. Meanwhile the Media panel\'s play/pause and skip '
              'buttons still reach it.',
        );
      case JpStatus.starting:
        return JpMessage(
          icon: Icons.smart_display,
          title: 'Starting JawnPlay…',
          detail:
              jp.statusMsg == 'waiting_qbit' ? 'Waiting for qBittorrent…' : null,
          spinner: true,
        );
      case JpStatus.attention:
        return const JpMessage(
          icon: Icons.desktop_windows_outlined,
          title: 'JawnPlay needs you on the PC',
          detail: 'It\'s showing a question or a setup window. Answer it on '
              'the PC, then come back.',
        );
      case JpStatus.unavailable:
        // No Open button: JawnPlay is already open, so that would only bring
        // its window up. Polling carries on, so this clears by itself once
        // JawnPlay restarts.
        return const JpMessage(
          icon: Icons.restart_alt,
          title: 'Phone control isn\'t working in JawnPlay',
          detail: 'Restart JawnPlay on the PC.',
        );
    }
  }
}

/// Route names of the library screens, so a start from either can pop back
/// to the now-playing screen under them.
const String jpLibraryRoute = 'jawnplay/library';
const String jpEpisodesRoute = 'jawnplay/episodes';

/// JawnPlay took something picked from the library: back to now playing
/// (the JawnPlay screen), closing the library screens over it.
void popToNowPlaying(BuildContext context) {
  Navigator.of(context).popUntil((r) =>
      r.settings.name != jpLibraryRoute && r.settings.name != jpEpisodesRoute);
}

/// "1:02:03" / "12:34".
String jpClock(int ms) {
  final t = ms ~/ 1000;
  final h = t ~/ 3600, m = (t % 3600) ~/ 60, s = t % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '$m:${two(s)}';
}

/// A snackbar for a JawnPlay notice, shown only by the screen on top (each
/// JawnPlay screen listens; the ones underneath stay quiet).
void showJpNotice(State state, String message) {
  if (!state.mounted) return;
  final context = state.context;
  if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(
        SnackBar(content: Text(message), behavior: SnackBarBehavior.floating));
}

/// Polls JawnPlay for a screen while it is on show: [JawnPlayController.want]
/// now, [JawnPlayController.unwant] when the app goes to the background or
/// the screen goes away.
class JpPollDemand with WidgetsBindingObserver {
  /// [key] names the demand to the controller (default: this object).
  JpPollDemand(this.jp,
      {this.every = JawnPlayController.pollEvery, Object? key}) {
    _key = key ?? this;
    WidgetsBinding.instance.addObserver(this);
    jp.want(_key, every: every);
  }

  final JawnPlayController jp;
  final Duration every;
  late final Object _key;
  bool _on = true; // wanted unless the app is in the background
  bool _shown = true; // the owner is on show

  /// The owner (a panel under other routes) is on show or not.
  set shown(bool v) {
    if (_shown == v) return;
    _shown = v;
    _apply();
  }

  void _apply() =>
      _on && _shown ? jp.want(_key, every: every) : jp.unwant(_key);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _on = true;
      _apply();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _on = false;
      _apply();
    }
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    jp.unwant(_key);
  }
}
