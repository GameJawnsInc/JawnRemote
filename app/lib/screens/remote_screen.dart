import 'dart:async';

import 'package:flutter/material.dart';
import '../app_scope.dart';
import '../models/host.dart';
import '../services/file_transfer.dart';
import '../services/jawnplay.dart';
import '../services/remote_client.dart';
import '../services/hardware_volume.dart';
import '../services/wol.dart';
import '../widgets/hold_repeat_button.dart';
import '../widgets/trackpad.dart';
import '../widgets/keyboard_bar.dart';
import 'apps_screen.dart';
import 'clipboard_screen.dart';
import 'files_screen.dart';
import 'gamepad_screen.dart';
import 'jawnplay_screen.dart';
import 'jawnplay_widgets.dart';
import 'macros_screen.dart';
import 'presentation_screen.dart';
import 'settings_screen.dart';

class RemoteScreen extends StatefulWidget {
  final RemoteHost host;
  const RemoteScreen({super.key, required this.host});
  @override
  State<RemoteScreen> createState() => _RemoteScreenState();
}

class _RemoteScreenState extends State<RemoteScreen> {
  bool _keyboard = false;
  bool _media = false;
  bool _saved = false;
  bool _started = false;
  bool _intercepting = false;
  bool? _keepOnApplied; // last "Keep screen on" value sent to the platform
  DateTime? _lastBack;
  RemoteClient? _client;
  FileTransfer? _ft;
  int _seenReceived = 0;
  final HardwareVolume _hwVolume = HardwareVolume();

  // JawnPlay, for this link: the JawnPlay screens and the Media panel share
  // it (one poll, one library cache).
  JawnPlayController? _jp;
  StreamSubscription<String>? _panelNotices;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = AppScope.of(context);
    _client = scope.client;
    if (!identical(_jp?.client, scope.client)) {
      _panelNotices?.cancel();
      _jp?.dispose();
      final settings = scope.settings;
      _jp = JawnPlayController(scope.client,
          autoPresent: () => settings.jawnPlayToFront);
      _panelNotices = _jp!.panelNotices.listen(_onPanelNotice);
    }
    if (!identical(_ft, scope.fileTransfer)) {
      _ft?.removeListener(_onFiles);
      _ft = scope.fileTransfer..addListener(_onFiles);
      _seenReceived = _ft!.received.length;
    }
  }

  /// A file the PC pushed lands in the Files list; say so here too, or it
  /// goes unnoticed unless that screen happens to be open.
  void _onFiles() {
    final ft = _ft!;
    final n = ft.received.length;
    final arrived = n > _seenReceived;
    _seenReceived = n;
    if (!arrived || !mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) {
      return;
    }
    final client = _client!;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text('Received ${ft.received.first.name} from the PC.'),
        behavior: SnackBarBehavior.floating,
        action: SnackBarAction(
          label: 'View',
          onPressed: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => FilesScreen(client: client))),
        ),
      ));
  }

  // RemoteScreens alive right now. Opening a PC during the previous remote's
  // close animation runs the new one's initState before the old one's
  // dispose, so only the last one out may disconnect / release the rocker /
  // clear keep-screen-on (the newer screen applies its own on build).
  static int _live = 0;

  @override
  void initState() {
    super.initState();
    _live++;
    // Hardware volume rocker -> PC volume (forwarded only while connected).
    _hwVolume.onVolume =
        (dir) => _client?.key(dir == 'up' ? 'volumeup' : 'volumedown');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_started || !mounted) return;
      _started = true;
      final scope = AppScope.of(context);
      scope.client.deviceName = scope.settings.deviceName;
      scope.client.connect(widget.host.ip, widget.host.port, widget.host.pin);
    });
  }

  /// A Media panel button JawnPlay refused (a dialog open on the PC, an
  /// episode still downloading, ...): said here, where the panel is.
  void _onPanelNotice(String m) {
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
          SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  @override
  void dispose() {
    _panelNotices?.cancel();
    _jp?.dispose();
    _ft?.removeListener(_onFiles);
    _hwVolume.onVolume = null;
    if (--_live == 0) {
      _hwVolume.setIntercept(false); // restore normal volume-button behavior
      if (_keepOnApplied == true) HardwareVolume.setKeepScreenOn(false);
      _client?.disconnect();
    }
    super.dispose();
  }

  void _saveHostOnce(RemoteClient client) {
    if (_saved) return;
    _saved = true;
    final scope = AppScope.of(context);
    // Keep a user-set name; otherwise adopt the server's hostname.
    final name = (widget.host.customName && widget.host.name.isNotEmpty)
        ? widget.host.name
        : (client.serverName.isNotEmpty ? client.serverName : widget.host.name);
    final mac =
        client.serverMac.isNotEmpty ? client.serverMac : widget.host.mac;
    // The PIN the PC just accepted (it differs after "Re-enter PIN").
    final pin = client.pin;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scope.settings
          .upsertHost(widget.host.copyWith(name: name, mac: mac, pin: pin));
    });
  }

  Future<void> _wake(RemoteHost host) async {
    final ok = await sendMagicPacket(host.mac, ip: host.ip);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(ok
          ? 'Wake signal sent to ${host.name}. Give it a few seconds…'
          : 'Couldn\'t send the wake signal.'),
      behavior: SnackBarBehavior.floating,
    ));
  }

  Future<void> _reenterPin(RemoteClient client) async {
    final ctrl = TextEditingController(text: client.pin);
    final pin = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Enter PIN'),
        content: TextField(
            controller: ctrl,
            keyboardType: TextInputType.number,
            textInputAction: TextInputAction.go,
            autofocus: true,
            onSubmitted: (v) => Navigator.pop(ctx, v.trim())),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('Connect')),
        ],
      ),
    );
    if (pin != null && mounted) {
      _saved = false; // save the new PIN once the PC accepts it
      client.connect(widget.host.ip, widget.host.port, pin);
    }
  }

  /// Back while the remote is live (an edge swipe on the trackpad counts)
  /// needs a second press within 2 s before it drops the session.
  void _onBackBlocked(bool didPop) {
    final now = DateTime.now();
    final messenger = ScaffoldMessenger.of(context);
    final hinted = _lastBack != null &&
        now.difference(_lastBack!) < const Duration(seconds: 2);
    if (didPop) {
      // Leaving (second back, the arrow, or back after the link dropped):
      // don't carry the "press back again" hint over to the host list.
      if (hinted) messenger.hideCurrentSnackBar();
      return;
    }
    if (hinted) {
      Navigator.of(context).pop();
      return;
    }
    _lastBack = now;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(
        content: Text('Press back again to disconnect'),
        duration: Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ));
  }

  PopupMenuItem<String> _powerItem(String value, IconData icon, String label) =>
      PopupMenuItem<String>(
        value: value,
        child: Row(children: [
          Icon(icon, size: 20),
          const SizedBox(width: 12),
          Text(label),
        ]),
      );

  Future<void> _onPower(RemoteClient client, String action) async {
    const labels = {
      'logoff': 'Log off',
      'restart': 'Restart',
      'shutdown': 'Shut down',
    };
    // Confirm the destructive ones; lock/sleep fire immediately.
    if (labels.containsKey(action)) {
      final who = client.serverName.isNotEmpty ? client.serverName : 'the PC';
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('${labels[action]} $who?'),
          content: Text('This will ${labels[action]!.toLowerCase()} $who now.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(labels[action]!)),
          ],
        ),
      );
      if (ok != true) return;
    }
    client.power(action);
  }

  /// The strip of feature controls under the app bar (only shown while
  /// connected). Media/Keyboard toggle their bottom panels; Present opens the
  /// presenter screen; Power opens the power menu.
  Widget _featureBar(RemoteClient client) {
    // Keys must match models/feature.dart. Hidden ones are dropped here.
    final s = AppScope.of(context).settings;
    final cells = <Widget>[
      if (s.isFeatureVisible('media'))
        Expanded(
          child: _FeatureCell(
            icon: Icons.play_circle_outline,
            label: 'Media',
            active: _media,
            onTap: () => setState(() => _media = !_media),
          ),
        ),
      if (s.isFeatureVisible('keyboard'))
        Expanded(
          child: _FeatureCell(
            icon: _keyboard ? Icons.keyboard_hide : Icons.keyboard,
            label: 'Keyboard',
            active: _keyboard,
            onTap: () => setState(() => _keyboard = !_keyboard),
          ),
        ),
      if (s.isFeatureVisible('gamepad'))
        Expanded(
          child: _FeatureCell(
            icon: Icons.sports_esports,
            label: 'Gamepad',
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => GamepadScreen(client: client))),
          ),
        ),
      if (s.isFeatureVisible('apps'))
        Expanded(
          child: _FeatureCell(
            icon: Icons.apps,
            label: 'Apps',
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => AppsScreen(client: client))),
          ),
        ),
      if (s.isFeatureVisible('macros'))
        Expanded(
          child: _FeatureCell(
            icon: Icons.bolt,
            label: 'Macros',
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => MacrosScreen(client: client))),
          ),
        ),
      if (s.isFeatureVisible('present'))
        Expanded(
          child: _FeatureCell(
            icon: Icons.slideshow,
            label: 'Present',
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => PresentationScreen(client: client))),
          ),
        ),
      if (s.isFeatureVisible('clipboard'))
        Expanded(
          child: _FeatureCell(
            icon: Icons.content_paste,
            label: 'Clipboard',
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => ClipboardScreen(client: client))),
          ),
        ),
      if (s.isFeatureVisible('files'))
        Expanded(
          child: _FeatureCell(
            icon: Icons.folder_open,
            label: 'Files',
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => FilesScreen(client: client))),
          ),
        ),
      if (s.isFeatureVisible('power'))
        Expanded(
          child: PopupMenuButton<String>(
            tooltip: 'Power',
            onSelected: (v) => _onPower(client, v),
            itemBuilder: (_) => [
              _powerItem('lock', Icons.lock_outline, 'Lock'),
              _powerItem('sleep', Icons.bedtime_outlined, 'Sleep'),
              const PopupMenuDivider(),
              _powerItem('logoff', Icons.logout, 'Log off'),
              _powerItem('restart', Icons.restart_alt, 'Restart'),
              _powerItem('shutdown', Icons.power_settings_new, 'Shut down'),
            ],
            child: const _FeatureCell(
              icon: Icons.power_settings_new,
              label: 'Power',
            ),
          ),
        ),
    ];
    if (cells.isEmpty) return const SizedBox.shrink();
    return Material(
      color: const Color(0xFF161C24),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(children: cells),
      ),
    );
  }

  /// Media + mouse buttons + keyboard, below the trackpad. Capped and
  /// scrollable so the column never overflows in landscape or when the soft
  /// keyboard pushes the layout up. [avail] is the body height left over by
  /// the app bar, system insets and the soft keyboard.
  Widget _bottomPanels(RemoteClient client, double avail, bool imeUp) {
    final s = AppScope.of(context).settings;
    // Minus the feature bar (~72); keeps roughly 45% for the trackpad.
    final maxH = ((avail - 72) * 0.55).clamp(0.0, double.infinity);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxH),
      child: SingleChildScrollView(
        // Anchored to the bottom: when it all doesn't fit, the media row
        // scrolls off the top instead of the text field being typed into.
        reverse: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // A panel whose feature was hidden in Settings would have no
            // toggle left to close it.
            if (_media && s.isFeatureVisible('media'))
              _MediaBar(client: client, jp: _jp!),
            _MouseButtons(client: client),
            if (_keyboard && s.isFeatureVisible('keyboard'))
              KeyboardBar(
                client: client,
                imeVisible: imeUp,
                suggestions: s.keyboardSuggestions,
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final client = scope.client;
    return ListenableBuilder(
      listenable: Listenable.merge([client, scope.settings]),
      builder: (context, _) {
        if (client.isConnected) _saveHostOnce(client);
        if (client.isConnected != _intercepting) {
          _intercepting = client.isConnected;
          _hwVolume.setIntercept(_intercepting); // capture rocker only while connected
        }
        final keepOn = scope.settings.keepScreenOn;
        if (keepOn != _keepOnApplied) {
          _keepOnApplied = keepOn;
          HardwareVolume.setKeepScreenOn(keepOn); // cleared again in dispose
        }
        final page = Scaffold(
          appBar: AppBar(
            // The arrow is a deliberate tap: leave at once (only system
            // back / edge swipes need the second press).
            leading: BackButton(onPressed: () => Navigator.of(context).pop()),
            title: Row(children: [
              _StatusDot(client.state),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  client.isConnected && client.serverName.isNotEmpty
                      ? client.serverName
                      : widget.host.name,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ]),
            actions: [
              IconButton(
                tooltip: 'Settings',
                icon: const Icon(Icons.settings_outlined),
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => const SettingsScreen())),
              ),
            ],
          ),
          // No bottom inset otherwise: the mouse buttons would sit under the
          // system nav bar (edge-to-edge). The app bar already covers the top.
          body: SafeArea(top: false, child: _body(client, scope)),
        );
        final live = client.isConnected || client.isReconnecting;
        return PopScope(
          canPop: !live,
          onPopInvokedWithResult: (didPop, _) => _onBackBlocked(didPop),
          child: page,
        );
      },
    );
  }

  Widget _body(RemoteClient client, AppScope scope) {
    switch (client.state) {
      case ConnState.connected:
        return _connectedView(client, scope, reconnecting: false);
      case ConnState.connecting:
        // A drop after we'd connected keeps the controls up with a banner; a
        // first-time connect shows the full connecting screen.
        if (client.isReconnecting) {
          return _connectedView(client, scope, reconnecting: true);
        }
        return _connectingMessage(client);
      case ConnState.authFailed:
        // The PC refuses every PIN from this phone for a minute after too
        // many wrong ones.
        if (client.authError == 'locked') {
          return _Message(
            icon: Icons.lock_clock,
            title: 'Too many tries',
            detail: 'The PC paused PIN attempts from this phone for a minute. '
                'Wait a moment, then try again.',
            actionLabel: 'Try again',
            onAction: () =>
                client.connect(widget.host.ip, widget.host.port, client.pin),
            secondaryLabel: 'Re-enter PIN',
            onSecondary: () => _reenterPin(client),
          );
        }
        return _Message(
          icon: Icons.lock_outline,
          title: 'Wrong PIN',
          detail:
              'The PIN didn\'t match. Check the number shown in the PC server window.',
          actionLabel: 'Re-enter PIN',
          onAction: () => _reenterPin(client),
        );
      case ConnState.error:
        return _Message(
          icon: Icons.error_outline,
          title: 'Can\'t connect',
          detail: client.lastError,
          actionLabel: 'Retry',
          onAction: () =>
              client.connect(widget.host.ip, widget.host.port, client.pin),
          secondaryLabel: widget.host.mac.isNotEmpty ? 'Wake PC' : null,
          onSecondary:
              widget.host.mac.isNotEmpty ? () => _wake(widget.host) : null,
        );
      case ConnState.disconnected:
        return _connectingMessage(client);
    }
  }

  Widget _connectingMessage(RemoteClient client) {
    // A first connect that keeps failing (PC off or asleep, wrong IP, firewall)
    // says why and offers Wake PC; it keeps retrying underneath, so a PC that
    // is booting connects on its own.
    if (client.struggling) {
      final canWake = widget.host.mac.isNotEmpty;
      return _Message(
        icon: Icons.wifi_off,
        title: 'Can\'t reach ${widget.host.name}',
        detail: '${client.lastError.isNotEmpty ? '${client.lastError}\n' : ''}'
            'Still trying ${widget.host.ip}:${widget.host.port}…',
        showSpinner: true,
        secondaryLabel: canWake ? 'Wake PC' : null,
        onSecondary: canWake ? () => _wake(widget.host) : null,
      );
    }
    return _Message(
      icon: Icons.wifi_tethering,
      title: 'Connecting…',
      detail: '${widget.host.ip}:${widget.host.port}',
      showSpinner: true,
    );
  }

  Widget _connectedView(RemoteClient client, AppScope scope,
      {required bool reconnecting}) {
    // Read above the Scaffold: it strips the keyboard inset from its body.
    final imeUp = MediaQuery.viewInsetsOf(context).bottom > 0;
    // Sized from the real body height (after the soft keyboard and insets),
    // not the window, so the bottom panels can't squeeze out the trackpad.
    return LayoutBuilder(
      builder: (context, box) => Column(children: [
        _featureBar(client),
        if (reconnecting) const _ReconnectBanner(),
        Expanded(
          child: Trackpad(client: client, settings: scope.settings),
        ),
        _bottomPanels(client, box.maxHeight, imeUp),
      ]),
    );
  }
}

class _ReconnectBanner extends StatelessWidget {
  const _ReconnectBanner();
  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: const Color(0xFF3A2E12),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: const Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
                strokeWidth: 2, color: Color(0xFFE8A33D)),
          ),
          SizedBox(width: 12),
          Text('Reconnecting…',
              style: TextStyle(
                  color: Color(0xFFE8A33D),
                  fontSize: 13,
                  fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

class _StatusDot extends StatelessWidget {
  final ConnState state;
  const _StatusDot(this.state);
  @override
  Widget build(BuildContext context) {
    Color col;
    switch (state) {
      case ConnState.connected:
        col = Colors.greenAccent;
        break;
      case ConnState.connecting:
        col = Colors.orangeAccent;
        break;
      case ConnState.authFailed:
      case ConnState.error:
        col = Colors.redAccent;
        break;
      default:
        col = Colors.grey;
    }
    return Container(
      width: 11,
      height: 11,
      decoration: BoxDecoration(color: col, shape: BoxShape.circle),
    );
  }
}

/// One control in the feature bar under the app bar. Highlights when [active]
/// (the Media/Keyboard toggles). Pass a null [onTap] when a parent handles the
/// tap (e.g. the Power PopupMenuButton).
class _FeatureCell extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback? onTap;
  const _FeatureCell({
    required this.icon,
    required this.label,
    this.active = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    const accent = Color(0xFF4F8CFF);
    final fg = active ? accent : Colors.white70;
    final content = Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: fg, size: 24),
          const SizedBox(height: 3),
          // Nine cells share a phone's width: shrink a long label to fit
          // rather than ellipsizing it ("Keyb…").
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(label,
                maxLines: 1,
                softWrap: false,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: fg,
                  fontSize: 11,
                  fontWeight: active ? FontWeight.w600 : FontWeight.normal,
                )),
          ),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
      child: Material(
        color: active ? const Color(0x334F8CFF) : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: onTap == null ? content : InkWell(onTap: onTap, child: content),
      ),
    );
  }
}

class _MouseButtons extends StatelessWidget {
  final RemoteClient client;
  const _MouseButtons({required this.client});

  @override
  Widget build(BuildContext context) {
    Widget b(String label, String btn, int flex) => Expanded(
          flex: flex,
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: SizedBox(
              height: 54,
              child: FilledButton.tonal(
                onPressed: () => client.click(btn),
                child: Text(label),
              ),
            ),
          ),
        );
    return Container(
      color: const Color(0xFF0E1116),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Row(children: [
        b('Left', 'left', 3),
        b('•', 'middle', 1),
        b('Right', 'right', 3),
      ]),
    );
  }
}

/// Media transport + system-volume controls. Each button is a named key the
/// server maps to the VK_MEDIA_* / VK_VOLUME_* virtual keys, except while
/// JawnPlay is the one playing (decision 6, protocol §7.9): then play/pause
/// and previous/next drive JawnPlay itself, and fall back to the key whenever
/// JawnPlay can't take them. Volume and mute are always the PC's keys (the
/// JawnPlay remote has JawnPlay's own). Volume up/down repeat while held.
/// A row on top opens the JawnPlay remote (title, seek bar, library).
class _MediaBar extends StatefulWidget {
  final RemoteClient client;
  final JawnPlayController jp;
  const _MediaBar({required this.client, required this.jp});

  @override
  State<_MediaBar> createState() => _MediaBarState();
}

class _MediaBarState extends State<_MediaBar> {
  late final JpPollDemand _demand;

  @override
  void initState() {
    super.initState();
    // Polled every 2 s while the panel shows, to know whether JawnPlay plays.
    _demand =
        JpPollDemand(widget.jp, every: JawnPlayController.panelPollEvery);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Not while a screen covers the remote (the JawnPlay screen polls for
    // itself).
    _demand.shown = ModalRoute.of(context)?.isCurrent ?? true;
  }

  @override
  void dispose() {
    _demand.dispose();
    super.dispose();
  }

  /// [routed] took it (JawnPlay's), or else the media [key] goes.
  void _press(bool Function() routed, String key) {
    if (!routed()) widget.client.key(key);
  }

  Widget _tap(IconData icon, String key, bool Function() routed,
          {String? label}) =>
      Expanded(
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: SizedBox(
            height: 52,
            child: FilledButton.tonal(
              onPressed: () => _press(routed, key),
              child: Icon(icon, size: 24, semanticLabel: label),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    final jp = widget.jp;
    return ListenableBuilder(
      listenable: jp,
      builder: (context, _) {
        final routed = jp.routesMedia;
        final title = jp.state?.title ?? '';
        return Container(
          color: const Color(0xFF0E1116),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            // Slim on purpose: a tenth feature tile would narrow every other
            // one.
            _JawnPlayRow(
              title: routed ? title : null,
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) =>
                      JawnPlayScreen(client: client, controller: jp))),
            ),
            // Transport
            Row(children: [
              _tap(Icons.skip_previous, 'mediaprev', jp.panelPrev,
                  label: routed ? 'JawnPlay previous episode' : null),
              _tap(Icons.play_arrow, 'playpause', jp.panelPlayPause,
                  label: routed ? 'JawnPlay play or pause' : null),
              _tap(Icons.skip_next, 'medianext', jp.panelNext,
                  label: routed ? 'JawnPlay next episode' : null),
              _tap(Icons.stop, 'mediastop', jp.panelStop),
            ]),
            // Volume: the PC's, even while JawnPlay plays (§7.9, option C).
            Row(children: [
              Expanded(
                flex: 3,
                child: HoldRepeatButton(
                  icon: Icons.volume_down,
                  label: 'Volume down',
                  onFire: () => client.key('volumedown'),
                ),
              ),
              Expanded(
                flex: 2,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: SizedBox(
                    height: 52,
                    child: FilledButton.tonal(
                      onPressed: () => client.key('volumemute'),
                      child: const Icon(Icons.volume_off, size: 24),
                    ),
                  ),
                ),
              ),
              Expanded(
                flex: 3,
                child: HoldRepeatButton(
                  icon: Icons.volume_up,
                  label: 'Volume up',
                  onFire: () => client.key('volumeup'),
                ),
              ),
            ]),
          ]),
        );
      },
    );
  }
}

/// "JawnPlay ›": the Media panel's way into the JawnPlay remote. While the
/// panel's transport buttons drive JawnPlay it says so, with what's playing.
class _JawnPlayRow extends StatelessWidget {
  final VoidCallback onTap;

  /// What JawnPlay plays while the panel routes to it; null otherwise.
  final String? title;
  const _JawnPlayRow({required this.onTap, this.title});

  @override
  Widget build(BuildContext context) {
    final routed = title != null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
      child: Material(
        color: routed ? const Color(0x334F8CFF) : const Color(0xFF161C24),
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(children: [
              const Icon(Icons.smart_display,
                  size: 18, color: Color(0xFF4F8CFF)),
              const SizedBox(width: 10),
              Expanded(
                child: routed
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                              title!.isEmpty
                                  ? 'JawnPlay'
                                  : 'JawnPlay · $title',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w600)),
                          const Text('Play, pause and skip control JawnPlay',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 11, color: Colors.white60)),
                        ],
                      )
                    : const Text('JawnPlay',
                        style: TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600)),
              ),
              const Icon(Icons.chevron_right, size: 18, color: Colors.white38),
            ]),
          ),
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  final IconData icon;
  final String title;
  final String detail;
  final String? actionLabel;
  final VoidCallback? onAction;
  final String? secondaryLabel;
  final VoidCallback? onSecondary;
  final bool showSpinner;
  const _Message({
    required this.icon,
    required this.title,
    required this.detail,
    this.actionLabel,
    this.onAction,
    this.secondaryLabel,
    this.onSecondary,
    this.showSpinner = false,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      // Scrolls rather than clipping the buttons in landscape.
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showSpinner)
              const Padding(
                padding: EdgeInsets.only(bottom: 22),
                child: CircularProgressIndicator(),
              )
            else
              Icon(icon, size: 56, color: Colors.white38),
            const SizedBox(height: 16),
            Text(title,
                style:
                    const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text(detail,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white54)),
            if (actionLabel != null) ...[
              const SizedBox(height: 22),
              FilledButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
            if (secondaryLabel != null) ...[
              const SizedBox(height: 8),
              TextButton(onPressed: onSecondary, child: Text(secondaryLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}
