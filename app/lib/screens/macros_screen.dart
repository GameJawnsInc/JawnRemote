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
/// Stored on the phone (per-device). Tap to run, long-press to edit.
class MacrosScreen extends StatefulWidget {
  final RemoteClient client;
  const MacrosScreen({super.key, required this.client});

  @override
  State<MacrosScreen> createState() => _MacrosScreenState();
}

class _MacrosScreenState extends State<MacrosScreen> {
  Settings get _settings => AppScope.of(context).settings;

  // Macros mid-run (by identity). A second tap waits for the first run to end
  // instead of interleaving two copies' keystrokes on the PC.
  final Set<Macro> _running = Set.identity();

  Future<void> _run(Macro m) async {
    if (!widget.client.isConnected) {
      _snack('Not connected to a PC.');
      return;
    }
    if (_running.contains(m)) return;
    setState(() => _running.add(m));
    HapticFeedback.lightImpact();
    _snack('Running ${m.label}…');
    try {
      await runMacro(widget.client, m);
    } finally {
      if (mounted) {
        setState(() => _running.remove(m));
      } else {
        _running.remove(m);
      }
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(msg),
        duration: const Duration(milliseconds: 1200),
        behavior: SnackBarBehavior.floating,
      ));
  }

  Future<void> _add() async {
    final m = await Navigator.of(context).push<Macro>(MaterialPageRoute(
        builder: (_) => const MacroEditorScreen(initial: null)));
    if (m != null) await _settings.saveMacros([..._settings.macros, m]);
  }

  Future<void> _edit(int i) async {
    final settings = _settings;
    final orig = settings.macros[i];
    // A pending delete's Undo would otherwise ride along over the editor.
    ScaffoldMessenger.of(context).clearSnackBars();
    final m = await Navigator.of(context).push<Macro>(MaterialPageRoute(
        builder: (_) => MacroEditorScreen(initial: orig)));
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
    }
  }

  Future<void> _delete(int i) async {
    final settings = _settings; // the Undo may outlive this screen
    final m = settings.macros[i];
    final list = [...settings.macros]..removeAt(i);
    await settings.saveMacros(list);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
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
  }

  void _longPress(int i) {
    final m = _settings.macros[i];
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: Text('Edit "${m.label}"'),
            onTap: () {
              Navigator.pop(ctx);
              _edit(i);
            },
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('Delete'),
            onTap: () {
              Navigator.pop(ctx);
              _delete(i);
            },
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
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
          listenable: _settings,
          builder: (context, _) {
            final macros = _settings.macros;
            if (macros.isEmpty) return const _Empty();
            return Column(children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 10, 16, 0),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('Tap to run · long-press to edit',
                      style: TextStyle(color: Colors.white38, fontSize: 12)),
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
                    running: _running.contains(macros[i]),
                    onTap: () => _run(macros[i]),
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

/// Runs a macro's steps in order over the live connection. Stops if that
/// connection ends: a step waiting out a delay must not fire into a later
/// session, possibly on another PC.
Future<void> runMacro(RemoteClient client, Macro m) async {
  final session = client.session;
  for (final s in m.steps) {
    if (!client.isConnected || client.session != session) return;
    switch (s.type) {
      case 'key':
        if (s.value.isNotEmpty) client.key(s.value, s.mods);
        break;
      case 'text':
        if (s.value.isNotEmpty) client.text(s.value);
        break;
      case 'launch':
        if (s.value.isNotEmpty) client.launch(s.value);
        break;
      case 'delay':
        await Future.delayed(
            Duration(milliseconds: int.tryParse(s.value) ?? 100));
        continue; // skip the default inter-step pacing
    }
    await Future.delayed(const Duration(milliseconds: 70));
  }
}

class _MacroTile extends StatelessWidget {
  final Macro macro;
  final bool running;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  const _MacroTile({
    required this.macro,
    required this.running,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF161C24),
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Opacity(
          opacity: running ? 0.7 : 1,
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
                  child: Icon(macroIcon(macro.icon),
                      color: Colors.white, size: 28),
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
                  style: const TextStyle(fontSize: 13, color: Colors.white),
                ),
              ),
            ],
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
