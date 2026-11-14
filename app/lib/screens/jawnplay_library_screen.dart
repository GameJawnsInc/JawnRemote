import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/jawnplay.dart';
import '../services/remote_client.dart';
import 'jawnplay_episodes_screen.dart';
import 'jawnplay_widgets.dart';

/// JawnPlay's library, to pick something to watch (protocol §7.9): one list
/// in the PC's own order, with All / Shows / Movies / In progress chips and
/// a title search (both on the phone, over the list it has). A show opens
/// its episodes; a film plays; a long press offers the item's play and
/// Start over. Whatever JawnPlay takes, the phone goes back to now playing.
class JawnPlayLibraryScreen extends StatefulWidget {
  static const String routeName = jpLibraryRoute;

  final RemoteClient client;
  final JawnPlayController controller;

  const JawnPlayLibraryScreen(
      {super.key, required this.client, required this.controller});

  @override
  State<JawnPlayLibraryScreen> createState() => _JawnPlayLibraryScreenState();
}

class _JawnPlayLibraryScreenState extends State<JawnPlayLibraryScreen> {
  JawnPlayController get _jp => widget.controller;
  late final JpPollDemand _demand;
  StreamSubscription<String>? _notices;
  final TextEditingController _search = TextEditingController();
  final ScrollController _scroll = ScrollController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _demand = JpPollDemand(_jp);
    _jp.watchLibrary(this);
    _notices = _jp.notices.listen((m) => showJpNotice(this, m));
  }

  @override
  void dispose() {
    _jp.unwatchLibrary(this);
    _demand.dispose();
    _notices?.cancel();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _tap(VoidCallback action) {
    if (widget.client.isConnected) {
      HapticFeedback.lightImpact();
    } else {
      HapticFeedback.vibrate();
    }
    action();
  }

  /// Sends a play; once JawnPlay has taken it, back to now playing (where
  /// "Preparing stream…" or the new title shows). A refusal stays here.
  Future<void> _start(Future<bool> Function() send) async {
    if (widget.client.isConnected) {
      HapticFeedback.lightImpact();
    } else {
      HapticFeedback.vibrate();
    }
    final took = await send();
    if (took && mounted) popToNowPlaying(context);
  }

  void _open(JpItem item) {
    if (item.isShow) {
      Navigator.of(context).push(MaterialPageRoute(
        settings: const RouteSettings(name: JawnPlayEpisodesScreen.routeName),
        builder: (_) => JawnPlayEpisodesScreen(
            client: widget.client, controller: _jp, item: item),
      ));
    } else {
      _start(() => _jp.playItem(item.k));
    }
  }

  /// A new chip or search is a new list: shown from its top, not at the old
  /// one's scroll offset (clamped, that would open it at its end). A
  /// refresh, which keeps the filter, keeps the place.
  void _refilter(VoidCallback change) {
    setState(change);
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _menu(JpItem item) {
    final play = item.play, over = item.over;
    if (play == null && over == null) return;
    HapticFeedback.selectionClick();
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        void pick(VoidCallback f) {
          Navigator.of(ctx).pop();
          f();
        }

        return SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w600)),
            ),
            if (play != null)
              ListTile(
                leading: const Icon(Icons.play_arrow),
                title: Text(jpMenuText(play)),
                onTap: () => pick(() => _start(() => _jp.playItem(item.k))),
              ),
            if (over != null)
              ListTile(
                leading: const Icon(Icons.replay),
                title: Text(over),
                onTap: () => pick(() => _start(() => _jp.startOver(item.k))),
              ),
            if (item.isShow)
              ListTile(
                leading: const Icon(Icons.format_list_bulleted),
                title: const Text('Episodes'),
                onTap: () => pick(() => _open(item)),
              ),
          ]),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    return Scaffold(
      backgroundColor: jpBackground,
      appBar: AppBar(title: const Text('Library')),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([client, _jp]),
          builder: (context, _) => Column(children: [
            JpTopBanners(client: client, jp: _jp),
            Expanded(child: _body()),
          ]),
        ),
      ),
    );
  }

  Widget _body() {
    if (_jp.status != JpStatus.ready) {
      // The cached list comes back once JawnPlay answers again.
      return JpStatusView(jp: _jp, tap: _tap);
    }
    if (!_jp.hasLibrary) {
      return const JpMessage(
        icon: Icons.system_update_alt,
        title: JawnPlayController.noLibraryText,
      );
    }
    final lib = _jp.library;
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
        child: TextField(
          controller: _search,
          onChanged: (v) => _refilter(() => _query = v),
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            hintText: 'Search titles',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: _query.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Clear',
                    icon: const Icon(Icons.close),
                    onPressed: () => _refilter(() {
                      _search.clear();
                      _query = '';
                    }),
                  ),
            isDense: true,
            filled: true,
            fillColor: jpCard,
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide.none),
          ),
        ),
      ),
      _chips(),
      if (lib != null && lib.sort.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text('Sorted like the PC: ${lib.sort}',
                style: const TextStyle(color: Colors.white54, fontSize: 12)),
          ),
        ),
      if (_jp.libBusy)
        const _InlineBar('The PC is busy. Pull down to try again.'),
      Expanded(child: _list(lib)),
    ]);
  }

  static const Map<JpLibFilter, String> _chipLabels = {
    JpLibFilter.all: 'All',
    JpLibFilter.shows: 'Shows',
    JpLibFilter.movies: 'Movies',
    JpLibFilter.inProgress: 'In progress',
  };

  Widget _chips() {
    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        children: [
          for (final f in JpLibFilter.values)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text(_chipLabels[f]!),
                selected: _jp.libFilter == f,
                showCheckmark: false,
                onSelected: (_) {
                  if (_jp.libFilter != f) _refilter(() => _jp.libFilter = f);
                },
              ),
            ),
        ],
      ),
    );
  }

  bool _keeps(JpItem i, String q) {
    final kind = switch (_jp.libFilter) {
      JpLibFilter.all => true,
      JpLibFilter.shows => i.isShow,
      JpLibFilter.movies => !i.isShow,
      JpLibFilter.inProgress => i.prog,
    };
    return kind && (q.isEmpty || i.title.toLowerCase().contains(q));
  }

  /// Why the list is empty, in the PC's nouns.
  String _emptyText(JpLibrary lib, String q) {
    if (lib.items.isEmpty) return 'Nothing in JawnPlay\'s library yet.';
    final raw = _query.trim();
    if (q.isNotEmpty) {
      return switch (_jp.libFilter) {
        JpLibFilter.all => 'No matches for "$raw".',
        JpLibFilter.shows => 'No shows match "$raw".',
        JpLibFilter.movies => 'No movies match "$raw".',
        JpLibFilter.inProgress => 'No titles in progress match "$raw".',
      };
    }
    return switch (_jp.libFilter) {
      JpLibFilter.all => 'Nothing in JawnPlay\'s library yet.',
      JpLibFilter.shows => 'No shows.',
      JpLibFilter.movies => 'No movies.',
      JpLibFilter.inProgress => 'No titles in progress.',
    };
  }

  Widget _list(JpLibrary? lib) {
    Future<void> pull() => _jp.refreshLibrary(force: true);
    // Scrollable even when short, so a pull always works.
    Widget note(Widget child) => RefreshIndicator(
          onRefresh: pull,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            children: [
              Padding(padding: const EdgeInsets.all(32), child: child),
            ],
          ),
        );
    if (lib == null) {
      if (_jp.libBusy) {
        return note(const Text('Couldn\'t load the library.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white54)));
      }
      return note(const Column(children: [
        CircularProgressIndicator(),
        SizedBox(height: 16),
        Text('Loading the library…', style: TextStyle(color: Colors.white54)),
      ]));
    }
    final q = _query.trim().toLowerCase();
    final shown = [
      for (final i in lib.items)
        if (_keeps(i, q)) i
    ];
    if (shown.isEmpty) {
      return note(Text(_emptyText(lib, q),
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white54, fontSize: 15)));
    }
    return RefreshIndicator(
      onRefresh: pull,
      child: ListView.builder(
        controller: _scroll, // ids are stable: the place survives a refresh
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 16),
        itemCount: shown.length,
        itemBuilder: (context, n) {
          final item = shown[n];
          return _ItemRow(
            key: ValueKey(item.k),
            item: item,
            onTap: () => _open(item),
            onLongPress: () => _menu(item),
          );
        },
      ),
    );
  }
}

/// A play text for a menu row with its own ▶ icon: without the PC's ▶.
String jpMenuText(String text) =>
    text.startsWith('▶') ? text.substring(1).trimLeft() : text;

class _InlineBar extends StatelessWidget {
  final String text;
  const _InlineBar(this.text);

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF3A2E12),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(text,
          style: const TextStyle(color: jpAmber, fontWeight: FontWeight.w600)),
    );
  }
}

/// The marker on the right of a library row (§7.9), the first that applies:
/// the download state, ✓ (all watched), a progress mark, or nothing.
class JpItemMarker extends StatelessWidget {
  final JpItem item;
  const JpItemMarker({super.key, required this.item});

  static const Color _blue = jpAccent;
  static const Color _red = Color(0xFFE5534B);
  static const Color _grey = Colors.white54;

  /// The download state's words and colour, or null when ready.
  static (String, Color)? stateOf(String st, int? dl) {
    final pc = '${dl ?? 0}%';
    return switch (st) {
      'ready' => null,
      'downloading' => ('↓ $pc', _blue),
      'stalled' => ('Stalled $pc', jpAmber),
      'queued' => ('Queued', _grey),
      'checking' => ('Checking $pc', _blue),
      'paused' => ('Paused $pc', _grey),
      'error' => ('Error', _red),
      _ => (pc, _grey),
    };
  }

  @override
  Widget build(BuildContext context) {
    final i = item;
    final state = stateOf(i.st, i.dl);
    if (state != null) {
      return Text(state.$1,
          style: TextStyle(
              color: state.$2, fontSize: 13, fontWeight: FontWeight.w600));
    }
    if (i.allWatched) {
      return const Text('✓',
          semanticsLabel: 'Watched',
          style: TextStyle(color: Colors.greenAccent, fontSize: 18));
    }
    if (i.prog) {
      if (!i.isShow) {
        return Semantics(
          label: 'In progress',
          child: Container(
            width: 9,
            height: 9,
            decoration:
                const BoxDecoration(color: jpAccent, shape: BoxShape.circle),
          ),
        );
      }
      return Row(mainAxisSize: MainAxisSize.min, children: [
        SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(
            value: i.eps > 0 ? i.watched / i.eps : 0,
            strokeWidth: 2.5,
            backgroundColor: Colors.white12,
            color: jpAccent,
          ),
        ),
        const SizedBox(width: 6),
        Text('${i.watched}/${i.eps}',
            style: const TextStyle(color: Colors.white70, fontSize: 12)),
      ]);
    }
    return const SizedBox.shrink();
  }
}

class _ItemRow extends StatelessWidget {
  final JpItem item;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  const _ItemRow(
      {super.key,
      required this.item,
      required this.onTap,
      required this.onLongPress});

  @override
  Widget build(BuildContext context) {
    final i = item;
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  if (i.now) ...[
                    const _PlayingBadge(),
                    const SizedBox(width: 8),
                  ],
                  Flexible(
                    child: Text(i.title.isEmpty ? 'Untitled' : i.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                  ),
                  if (i.pin) ...[
                    const SizedBox(width: 6),
                    const Icon(Icons.push_pin,
                        size: 14,
                        color: Colors.white38,
                        semanticLabel: 'Pinned'),
                  ],
                ]),
                if (i.sub.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(i.sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          const TextStyle(color: Colors.white60, fontSize: 13)),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          JpItemMarker(item: i),
          if (i.isShow) ...[
            const SizedBox(width: 4),
            const Icon(Icons.chevron_right, size: 18, color: Colors.white38),
          ],
        ]),
      ),
    );
  }
}

class _PlayingBadge extends StatelessWidget {
  const _PlayingBadge();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: const Color(0x334F8CFF),
        borderRadius: BorderRadius.circular(6),
      ),
      child: const Text('▶ Playing',
          style: TextStyle(
              color: jpAccent, fontSize: 11, fontWeight: FontWeight.bold)),
    );
  }
}
