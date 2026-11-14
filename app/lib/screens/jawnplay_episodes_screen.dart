import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../services/jawnplay.dart';
import '../services/remote_client.dart';
import 'jawnplay_library_screen.dart';
import 'jawnplay_widgets.dart';

/// One library item's seasons and episodes (protocol §7.9): its main play
/// and Start over up top, then each season with the PC's episode rows
/// (downloading, ✓ Watched, Resume 12:34). A tap plays the episode as a
/// double-click on its PC row does; a long press on one with a resume point
/// offers Start over. Whatever JawnPlay takes, the phone goes back to now
/// playing.
class JawnPlayEpisodesScreen extends StatefulWidget {
  static const String routeName = jpEpisodesRoute;

  final RemoteClient client;
  final JawnPlayController controller;

  /// The library row this opened from: its title and sub show until the
  /// episodes arrive.
  final JpItem item;

  const JawnPlayEpisodesScreen(
      {super.key,
      required this.client,
      required this.controller,
      required this.item});

  @override
  State<JawnPlayEpisodesScreen> createState() => _JawnPlayEpisodesScreenState();
}

/// One line of the list: a season's header or an episode.
typedef _Entry = ({JpSeason? season, JpEpisode? ep});

class _JawnPlayEpisodesScreenState extends State<JawnPlayEpisodesScreen> {
  JawnPlayController get _jp => widget.controller;
  String get _k => widget.item.k;
  late final JpPollDemand _demand;
  StreamSubscription<String>? _notices;
  final ScrollController _scroll = ScrollController();
  bool _scrolled = false; // to the play button's episode, once
  bool _leaving = false;

  static const double _headerHeight = 44;
  static const double _rowHeight = 64;

  @override
  void initState() {
    super.initState();
    _demand = JpPollDemand(_jp);
    _jp.watchEpisodes(this, _k);
    _notices = _jp.notices.listen((m) => showJpNotice(this, m));
  }

  @override
  void dispose() {
    _jp.unwatchEpisodes(this);
    _demand.dispose();
    _notices?.cancel();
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

  Future<void> _start(Future<bool> Function() send) async {
    if (widget.client.isConnected) {
      HapticFeedback.lightImpact();
    } else {
      HapticFeedback.vibrate();
    }
    final took = await send();
    if (took && mounted) popToNowPlaying(context);
  }

  void _menu(JpEpisode e) {
    if (e.resume == null) return;
    HapticFeedback.selectionClick();
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Text(e.label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style:
                    const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          ),
          ListTile(
            leading: const Icon(Icons.play_arrow),
            title: Text('Resume at ${jpClock(e.resume!)}'),
            onTap: () {
              Navigator.of(ctx).pop();
              _start(() => _jp.playEpisode(e.k));
            },
          ),
          ListTile(
            leading: const Icon(Icons.replay),
            title: const Text('Start over'),
            onTap: () {
              Navigator.of(ctx).pop();
              _start(() => _jp.startOver(e.k));
            },
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    final eps = _jp.episodes(_k);
    return Scaffold(
      backgroundColor: jpBackground,
      appBar: AppBar(
        title: Text(eps?.title ?? widget.item.title,
            maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([client, _jp]),
          builder: (context, _) {
            // Gone from JawnPlay's library: back to the list (the snackbar
            // says so).
            if (_jp.episodesGone(_k) && !_leaving) {
              _leaving = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) Navigator.of(context).maybePop();
              });
            }
            return Column(children: [
              JpTopBanners(client: client, jp: _jp),
              Expanded(child: _body()),
            ]);
          },
        ),
      ),
    );
  }

  Widget _body() {
    if (_jp.status != JpStatus.ready) return JpStatusView(jp: _jp, tap: _tap);
    if (!_jp.hasLibrary) {
      return const JpMessage(
        icon: Icons.system_update_alt,
        title: JawnPlayController.noLibraryText,
      );
    }
    final eps = _jp.episodes(_k);
    final entries = <_Entry>[
      if (eps != null)
        for (final s in eps.seasons) ...[
          if (s.label.isNotEmpty || !JpSeasonHeader.isReady(s))
            (season: s, ep: null),
          for (final e in s.eps) (season: null, ep: e),
        ],
    ];
    final target = eps?.play?.k;
    if (!_scrolled && eps != null) {
      _scrolled = true;
      _scrollTo(entries, target);
    }
    Future<void> pull() async => _jp.loadEpisodes(_k, force: true);
    // The header scrolls with the episodes rather than sitting over them: in
    // landscape, or with large text, it would leave the list a row or none.
    return RefreshIndicator(
      onRefresh: pull,
      child: CustomScrollView(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(child: _header(eps)),
          if (_jp.episodesBusy(_k) && eps != null)
            SliverToBoxAdapter(
              child: Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFF3A2E12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Text('The PC is busy. Pull down to try again.',
                    style:
                        TextStyle(color: jpAmber, fontWeight: FontWeight.w600)),
              ),
            ),
          if (eps == null)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: _jp.episodesBusy(_k)
                    ? const Text('Couldn\'t load the episodes.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white54))
                    : const Column(children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 16),
                        Text('Loading the episodes…',
                            style: TextStyle(color: Colors.white54)),
                      ]),
              ),
            )
          else
            SliverPadding(
              key: _listKey,
              padding: const EdgeInsets.only(bottom: 16),
              // Fixed heights: the play button's episode can be scrolled to
              // before it is built.
              sliver: SliverVariedExtentList.builder(
                itemCount: entries.length,
                itemExtentBuilder: (n, _) => n >= entries.length
                    ? null
                    : entries[n].ep == null
                        ? _headerHeight
                        : _rowHeight,
                itemBuilder: (context, n) {
                  final entry = entries[n];
                  final e = entry.ep;
                  if (e == null) return JpSeasonHeader(season: entry.season!);
                  return JpEpisodeRow(
                    key: ValueKey(e.k),
                    ep: e,
                    highlight: e.k == target,
                    onTap: () => _start(() => _jp.playEpisode(e.k)),
                    onLongPress: e.resume == null ? null : () => _menu(e),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  /// The episodes' sliver, to find where it starts below the header.
  final GlobalKey _listKey = GlobalKey();

  /// Brings the play button's episode into view once the list has its size:
  /// where it is when it already shows under the header, else a third of the
  /// way down.
  void _scrollTo(List<_Entry> entries, String? k) {
    if (k == null) return;
    var offset = 0.0;
    var found = false;
    for (final e in entries) {
      if (e.ep?.k == k) {
        found = true;
        break;
      }
      offset += e.ep == null ? _headerHeight : _rowHeight;
    }
    if (!found) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final list = _listKey.currentContext?.findRenderObject();
      if (list is! RenderSliver) return;
      final top = list.constraints.precedingScrollExtent + offset;
      final pos = _scroll.position;
      if (top + _rowHeight <= pos.pixels + pos.viewportDimension) return;
      final to = top - pos.viewportDimension / 3 + _rowHeight / 2;
      _scroll.jumpTo(to.clamp(pos.minScrollExtent, pos.maxScrollExtent));
    });
  }

  Widget _header(JpEpisodes? eps) {
    final item = widget.item;
    final sub = eps?.sub ?? item.sub;
    // Until the episodes come, the library row's own play / over.
    final playText = eps != null ? eps.play?.text : item.play;
    final overText = eps != null ? eps.play?.over : item.over;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(eps?.title ?? item.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
        if (sub.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(sub,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white70)),
        ],
        if (playText != null) ...[
          const SizedBox(height: 12),
          SizedBox(
            height: 52,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
              ),
              onPressed: () => _start(() => _jp.playItem(_k)),
              icon: const Icon(Icons.play_arrow, size: 28),
              label: Text(jpMenuText(playText),
                  maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ),
        ],
        if (playText != null && overText != null) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () => _start(() => _jp.startOver(_k)),
            icon: const Icon(Icons.replay),
            label: Text(overText, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ],
      ]),
    );
  }
}

/// A season's heading: its label, and its state while not ready
/// ("Season 3 · ↓ 43%").
class JpSeasonHeader extends StatelessWidget {
  final JpSeason season;
  const JpSeasonHeader({super.key, required this.season});

  static bool isReady(JpSeason s) => s.st == 'ready';

  @override
  Widget build(BuildContext context) {
    final state = JpItemMarker.stateOf(season.st, season.dl);
    final text = [
      if (season.label.isNotEmpty) season.label,
      if (state != null) state.$1,
    ].join(' · ');
    return Container(
      alignment: Alignment.bottomLeft,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Text(text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
              color: jpAccent,
              fontSize: 13,
              fontWeight: FontWeight.bold,
              letterSpacing: 0.5)),
    );
  }
}

/// One episode, as the PC's row shows it: not ready says how far along
/// ("Downloading 40%", "Missing from disk", plus "Can stream"), then
/// ✓ Watched, then Resume 12:34.
class JpEpisodeRow extends StatelessWidget {
  final JpEpisode ep;
  final bool highlight;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  const JpEpisodeRow({
    super.key,
    required this.ep,
    required this.onTap,
    this.onLongPress,
    this.highlight = false,
  });

  /// The right-hand side, by the PC row's precedence.
  static String? rightText(JpEpisode e) {
    if (!e.ready) {
      return e.dl == 100 ? 'Missing from disk' : 'Downloading ${e.dl ?? 0}%';
    }
    if (e.watched) return '✓ Watched';
    final r = e.resume;
    if (r != null) return 'Resume ${jpClock(r)}';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final e = ep;
    final right = rightText(e);
    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(children: [
        if (e.now) ...[
          const Icon(Icons.play_arrow,
              color: jpAccent, size: 20, semanticLabel: 'Playing'),
          const SizedBox(width: 6),
        ],
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(e.label.isEmpty ? e.ref : e.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 15,
                      fontWeight: e.now ? FontWeight.bold : FontWeight.normal)),
              if (e.now || (!e.ready && e.stream))
                Text(e.now ? 'Playing' : 'Can stream',
                    style: const TextStyle(color: jpAccent, fontSize: 12)),
            ],
          ),
        ),
        if (right != null) ...[
          const SizedBox(width: 12),
          Text(right,
              style: TextStyle(
                  fontSize: 13,
                  color: e.watched && e.ready
                      ? Colors.greenAccent
                      : Colors.white60)),
        ],
      ]),
    );
    return Material(
      color: highlight ? const Color(0x224F8CFF) : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        // Neither on disk nor streamable: dimmed, but a tap still asks
        // (JawnPlay's refusal says why, in the PC's words).
        child: Opacity(opacity: e.playable ? 1 : 0.5, child: row),
      ),
    );
  }
}
