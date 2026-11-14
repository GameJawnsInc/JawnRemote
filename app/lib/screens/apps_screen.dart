import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/remote_client.dart';

/// Quick-launch remote: tap to open a media service or app on the PC.
///
/// The list is configured on the PC (the server's "Manage apps" window) and
/// fetched over the connection. Older servers that don't support it return
/// nothing, so we fall back to a built-in default set. Tapping sends the
/// server's `launch` command; drive playback afterward with the trackpad +
/// Media controls. A server that answers launches (`caps.launch`) says when
/// one is stuck on a prompt at the PC or didn't open, and that shows here.
class AppsScreen extends StatefulWidget {
  final RemoteClient client;
  const AppsScreen({super.key, required this.client});

  @override
  State<AppsScreen> createState() => _AppsScreenState();
}

/// A launch from this screen still to hear about.
class _Pending {
  _Pending(this.name);
  final String name;
  bool waited = false; // the PC said it's waiting on a prompt
}

class _AppsScreenState extends State<AppsScreen> {
  bool _wasConnected = false;
  int _session = 0;
  StreamSubscription<LaunchReply>? _replies;

  // By launch id, oldest first.
  final Map<int, _Pending> _pending = {};

  @override
  void initState() {
    super.initState();
    // Pull the PC-configured list; the handler updates serverApps + notifies.
    widget.client.requestApps();
    _wasConnected = widget.client.isConnected;
    _session = widget.client.session;
    widget.client.addListener(_onClient);
    _replies = widget.client.launchEvents.listen(_onReply);
  }

  @override
  void dispose() {
    widget.client.removeListener(_onClient);
    _replies?.cancel();
    super.dispose();
  }

  // Opened while reconnecting, the request above went nowhere: ask again
  // whenever the link comes back (the PC's list may have changed, too).
  void _onClient() {
    final c = widget.client;
    if (c.isConnected && !_wasConnected) c.requestApps();
    _wasConnected = c.isConnected;
    // Launches sent on a link that's gone are never answered.
    if (c.session != _session || !c.isConnected) _pending.clear();
    _session = c.session;
  }

  // This screen's snackbar while it's up, and whether the user has left.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _shown;
  bool _left = false;

  void _snack(String msg, {Duration duration = const Duration(seconds: 3)}) {
    if (!mounted || _left) return;
    final messenger = ScaffoldMessenger.of(context)..clearSnackBars();
    final shown = _shown = messenger.showSnackBar(SnackBar(
      content: Text(msg),
      duration: duration,
      behavior: SnackBarBehavior.floating,
    ));
    shown.closed.then((_) {
      if (identical(_shown, shown)) _shown = null;
    });
  }

  /// Snackbars outlive routes. Going back to the remote, a long one from
  /// here ("waiting on the PC… answer the prompt there") would sit over the
  /// mouse buttons the user went back to answer that prompt with.
  void _onPop(bool didPop, Object? _) {
    if (!didPop) return;
    _left = true; // a reply during the exit animation stays quiet too
    if (_shown != null) ScaffoldMessenger.of(context).clearSnackBars();
  }

  void _open(_AppEntry app) {
    final client = widget.client;
    if (!client.isConnected) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(const SnackBar(
          content: Text('Not connected to a PC.'),
          behavior: SnackBarBehavior.floating,
        ));
      return;
    }
    HapticFeedback.lightImpact();
    final id = client.launch(app.target);
    if (client.launchReplies) {
      _pending[id] = _Pending(app.name);
      // A server that never answers mustn't grow this for ever.
      if (_pending.length > 32) _pending.remove(_pending.keys.first);
    }
    _snack('Opening ${app.name} on the PC…',
        duration: const Duration(milliseconds: 1400));
  }

  void _onReply(LaunchReply r) {
    if (!mounted) return;
    final p = _pending[r.id];
    if (p == null) return; // not ours (a macro's, JawnPlay's) or forgotten
    if (!r.isFinal) {
      p.waited = true;
      _snack('${p.name} is waiting on the PC. Answer the prompt there.',
          duration: const Duration(seconds: 8));
      return;
    }
    _pending.remove(r.id);
    switch (r.state) {
      case LaunchReply.ok:
        // "Opening…" already said it; only a wait needs closing off.
        if (p.waited) _snack('${p.name} is open on the PC.');
      case LaunchReply.failed:
        _snack('Couldn\'t open ${p.name} on the PC.',
            duration: const Duration(seconds: 4));
      case LaunchReply.already:
        _snack('${p.name} is still opening on the PC. Check for a prompt there.',
            duration: const Duration(seconds: 6));
      case LaunchReply.busy:
        _snack('The PC is still opening other apps. Try again in a moment.',
            duration: const Duration(seconds: 4));
    }
  }

  List<_AppEntry> _entries() {
    final server = widget.client.serverApps;
    if (server.isEmpty) return _defaults;
    return server
        .map((m) => _AppEntry(
              (m['name'] ?? '').toString(),
              (m['target'] ?? '').toString(),
              _colorFromHex((m['color'] ?? '').toString()),
              _iconFor((m['icon'] ?? 'app').toString()),
            ))
        .where((e) => e.name.isNotEmpty && e.target.isNotEmpty)
        .toList();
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
        title: const Text('Apps'),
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
      body: SafeArea(
        child: ListenableBuilder(
          listenable: widget.client,
          builder: (context, _) {
            final entries = _entries();
            return GridView.builder(
              padding: const EdgeInsets.all(14),
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 130,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: 0.92,
              ),
              itemCount: entries.length,
              itemBuilder: (context, i) =>
                  _AppTile(app: entries[i], onTap: () => _open(entries[i])),
            );
          },
        ),
      ),
    );
  }
}

/// Maps the server's icon keyword to a Material icon.
IconData _iconFor(String key) {
  switch (key.toLowerCase()) {
    case 'play':
      return Icons.smart_display;
    case 'movie':
      return Icons.movie;
    case 'music':
      return Icons.music_note;
    case 'film':
      return Icons.theaters;
    case 'castle':
      return Icons.castle;
    case 'sparkle':
      return Icons.movie_filter;
    case 'tv':
      return Icons.live_tv;
    case 'game':
      return Icons.videogame_asset;
    case 'video':
      return Icons.ondemand_video;
    case 'web':
      return Icons.language;
    case 'folder':
      return Icons.folder;
    case 'star':
      return Icons.star;
    case 'app':
    default:
      return Icons.apps;
  }
}

/// Parses an "RRGGBB" (or "#RRGGBB") hex string; falls back to the accent blue.
Color _colorFromHex(String hex) {
  final h = hex.replaceAll('#', '').trim();
  final v = int.tryParse(h, radix: 16);
  if (v == null || h.length != 6) return const Color(0xFF4F8CFF);
  return Color(0xFF000000 | v);
}

/// Built-in fallback set, used when the server doesn't provide a list.
const List<_AppEntry> _defaults = [
  _AppEntry('YouTube', 'https://www.youtube.com', Color(0xFFFF0000),
      Icons.smart_display),
  _AppEntry('Netflix', 'https://www.netflix.com', Color(0xFFE50914), Icons.movie),
  _AppEntry('Spotify', 'https://open.spotify.com', Color(0xFF1DB954),
      Icons.music_note),
  _AppEntry('Prime Video', 'https://www.primevideo.com', Color(0xFF00A8E1),
      Icons.theaters),
  _AppEntry('Disney+', 'https://www.disneyplus.com', Color(0xFF113CCF),
      Icons.castle),
  _AppEntry('Max', 'https://play.max.com', Color(0xFF0046FF), Icons.movie_filter),
  _AppEntry('Hulu', 'https://www.hulu.com', Color(0xFF1CE783), Icons.live_tv),
  _AppEntry('Twitch', 'https://www.twitch.tv', Color(0xFF9146FF),
      Icons.videogame_asset),
  _AppEntry('VLC', 'vlc.exe', Color(0xFFFF8800), Icons.play_circle_fill),
  _AppEntry('Kodi', 'kodi.exe', Color(0xFF17B2E7), Icons.ondemand_video),
];

class _AppEntry {
  final String name;
  final String target;
  final Color color;
  final IconData icon;
  const _AppEntry(this.name, this.target, this.color, this.icon);
}

class _AppTile extends StatelessWidget {
  final _AppEntry app;
  final VoidCallback onTap;
  const _AppTile({required this.app, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF161C24),
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 52,
              height: 52,
              decoration:
                  BoxDecoration(color: app.color, shape: BoxShape.circle),
              child: Icon(app.icon, color: Colors.white, size: 28),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text(
                app.name,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, color: Colors.white),
              ),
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
