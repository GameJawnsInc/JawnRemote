import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jawnremote/app_scope.dart';
import 'package:jawnremote/models/host.dart';
import 'package:jawnremote/screens/jawnplay_episodes_screen.dart';
import 'package:jawnremote/screens/jawnplay_library_screen.dart';
import 'package:jawnremote/screens/jawnplay_screen.dart';
import 'package:jawnremote/screens/remote_screen.dart';
import 'package:jawnremote/services/discovery.dart';
import 'package:jawnremote/services/file_transfer.dart';
import 'package:jawnremote/services/jawnplay.dart';
import 'package:jawnremote/services/remote_client.dart';
import 'package:jawnremote/services/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A RemoteClient without a network: records the jp frames (with their
/// lane) and media keys the app sends, and plays the PC's replies.
class FakeJpClient extends RemoteClient {
  final List<Map<String, dynamic>> jps = [];
  final List<String> keys = [];
  final StreamController<Map<String, dynamic>> _in =
      StreamController<Map<String, dynamic>>.broadcast();

  void emit(ConnState s) {
    state = s;
    notifyListeners();
  }

  @override
  Future<void> connect(String host, int port, String pin) async =>
      emit(ConnState.connecting);

  @override
  Stream<Map<String, dynamic>> get jpFrames => _in.stream;

  @override
  void jp(String cmd,
          {Map<String, dynamic>? args, int? id, bool bulk = false}) =>
      jps.add({...?args, 'cmd': cmd, 'id': ?id, if (bulk) 'lane': 'bulk'});

  @override
  void key(String k, [List<String> mods = const []]) => keys.add(k);

  void reply(Map<String, dynamic> m) => _in.add({...m, 't': 'jp'});
}

class _NoDiscovery extends Discovery {
  @override
  Stream<DiscoveredServer> get stream => const Stream.empty();
  @override
  Future<void> start({int port = 8770}) async {}
  @override
  Future<void> stop() async {}
}

// ---- the PC's library, as JawnPlay would send it (protocol §7.4/§7.5) ----

const String sevK = 'c_3fa94c1e0b7d2a55';
const String curbK = 'c_81d0a6f4c2e93b17';
const String tampopoK = 'c_0b6e2f9a7d1c4e58';
const String duneK = 'c_1111111111111111';
const String heatK = 'c_2222222222222222';

const Map<String, dynamic> severance = {
  'k': sevK,
  'kind': 'show',
  'title': 'Severance (2022)',
  'sub': '2 seasons · Resume S02E04',
  'st': 'ready',
  'eps': 19,
  'watched': 12,
  'prog': true,
  'play': 'Resume S02E04 at 12:34',
  'over': 'Start S02E04 over',
  'now': true,
};
// All watched, but a season still arriving: the download state wins.
const Map<String, dynamic> curb = {
  'k': curbK,
  'kind': 'show',
  'title': 'Curb Your Enthusiasm (2000)',
  'sub': 'Season 12 · Stream S12E03',
  'st': 'downloading',
  'dl': 43,
  'eps': 10,
  'watched': 10,
  'play': '▶ Stream S12E03 (still downloading)',
  'pin': true,
};
const Map<String, dynamic> tampopo = {
  'k': tampopoK,
  'kind': 'movie',
  'title': 'Tampopo (1985)',
  'sub': '1.4 GiB · Resume 1:02:03',
  'st': 'ready',
  'eps': 1,
  'watched': 0,
  'prog': true,
  'play': 'Resume at 1:02:03',
  'over': 'Start over',
};
const Map<String, dynamic> dune = {
  'k': duneK,
  'kind': 'movie',
  'title': 'Dune (2021)',
  'sub': '2.3 GiB · ✓ Watched',
  'st': 'ready',
  'eps': 1,
  'watched': 1,
  'play': 'Watch again',
};
const Map<String, dynamic> heat = {
  'k': heatK,
  'kind': 'movie',
  'title': 'Heat (1995)',
  'sub': '1.9 GiB',
  'st': 'stalled',
  'dl': 7,
  'eps': 1,
  'watched': 0,
};

const String s1e1 = 'e_77a0c3e91b5d2f40';
const String s2e3 = 'e_9e41b7d02ca85f13';
const String s2e4 = 'e_5d1c09ab37f2e684';
const String s2e5 = 'e_c03f6a18e29d7b45';
const String s2e6 = 'e_2a8d5f71b06c9e34';

Map<String, dynamic> sevEpisodes({String rev = '1b7e0c9d44a2f310'}) => {
      'k': sevK,
      'rev': rev,
      'kind': 'show',
      'title': 'Severance (2022)',
      'sub': '2 seasons · Resume S02E04',
      'play': {
        'k': s2e4,
        'text': 'Resume S02E04 at 12:34',
        'over': 'Start S02E04 over',
      },
      'seasons': [
        {
          'label': 'Season 1',
          'st': 'ready',
          'eps': [
            {
              'k': s1e1,
              'ref': 'S01E01',
              'label': 'S01E01 · Good News About Hell',
              'ready': true,
              'watched': true,
            },
          ],
        },
        {
          'label': 'Season 2',
          'st': 'downloading',
          'dl': 43,
          'eps': [
            {
              'k': s2e3,
              'ref': 'S02E03',
              'label': 'S02E03 · Who Is Alive?',
              'ready': true,
              'watched': true,
            },
            {
              'k': s2e4,
              'ref': 'S02E04',
              'label': 'S02E04 · Woe\'s Hollow',
              'ready': true,
              'resume': 754000,
              'now': true,
            },
            {
              'k': s2e5,
              'ref': 'S02E05',
              'label': 'S02E05 · Trojan\'s Horse',
              'ready': false,
              'dl': 40,
              'stream': true,
            },
            {
              'k': s2e6,
              'ref': 'S02E06',
              'label': 'S02E06',
              'ready': false,
              'dl': 100,
            },
          ],
        },
      ],
    };

const String rev1 = '9f2c4e7a10b3d685';
const String rev2 = 'aaaaaaaaaaaaaaaa';
const String rev3 = 'bbbbbbbbbbbbbbbb';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const volume = MethodChannel('jawnremote/volume');
  late FakeJpClient client;
  late JawnPlayController jp;
  final nav = GlobalKey<NavigatorState>();

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(volume, (call) async => null);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(volume, null);
  });

  Future<void> step(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  // Stream events arrive in a microtask; elapsing (even zero) runs it.
  Future<void> reply(WidgetTester tester, Map<String, dynamic> m) async {
    client.reply(m);
    await tester.pump(Duration.zero);
  }

  List<Map<String, dynamic>> sent(String cmd) =>
      [for (final m in client.jps) if (m['cmd'] == cmd) m];
  int lastId(String cmd) => sent(cmd).last['id'] as int;
  List<String> cmds() => [
        for (final m in client.jps)
          if (m['cmd'] != 'state') m['cmd'] as String
      ];

  Map<String, dynamic> snap([Map<String, dynamic> over = const {}]) => {
        'api': 1,
        'ver': '0.6.0',
        'st': 'idle',
        'title': '',
        'ep': '',
        'pos': 0,
        'dur': 0,
        'vol': 80,
        'prev': false,
        'next': false,
        'lib_rev': rev1,
        ...over,
      };

  Future<void> answer(WidgetTester tester, Map<String, dynamic> state) =>
      reply(tester,
          {'cmd': 'state', 'id': lastId('state'), 'ok': true, 'state': state});

  Future<void> libReply(WidgetTester tester, Map<String, dynamic> body) =>
      reply(tester,
          {'cmd': 'library', 'id': lastId('library'), 'ok': true, ...body});

  Future<void> libRefuse(WidgetTester tester, String err) => reply(tester, {
        'cmd': 'library',
        'id': lastId('library'),
        'ok': false,
        'err': err,
        'msg': '',
      });

  Map<String, dynamic> page(List<Map<String, dynamic>> items,
          {String rev = rev1,
          int offset = 0,
          int? next,
          int? total,
          String sort = 'Recently added'}) =>
      {
        'rev': rev,
        'total': total ?? items.length,
        'offset': offset,
        'next_offset': next,
        'sort': sort,
        'items': items,
        'state': snap(),
      };

  /// The JawnPlay screen, over a blank page, with JawnPlay answering.
  Future<void> openJp(WidgetTester tester,
      {bool Function()? autoPresent,
      Map<String, dynamic>? state,
      bool tall = false}) async {
    if (tall) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 1600);
      addTearDown(tester.view.reset);
    }
    client = FakeJpClient()
      ..state = ConnState.connected
      ..caps = const {'jp': 1};
    jp = JawnPlayController(client,
        now: () => tester.binding.clock.now(), autoPresent: autoPresent);
    addTearDown(jp.dispose);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: nav, home: const Scaffold(body: Text('home'))));
    nav.currentState!.push(MaterialPageRoute(
        builder: (_) => JawnPlayScreen(client: client, controller: jp)));
    await step(tester);
    await answer(tester, state ?? snap());
  }

  /// The Library, opened from the JawnPlay screen's app bar.
  Future<void> openLibrary(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Library'));
    await step(tester);
  }

  /// The library, fetched and shown.
  Future<void> openLoaded(WidgetTester tester, List<Map<String, dynamic>> items,
      {bool Function()? autoPresent, bool tall = false}) async {
    await openJp(tester, autoPresent: autoPresent, tall: tall);
    await openLibrary(tester);
    await libReply(tester, page(items));
    await tester.pump();
  }

  group('library', () {
    testWidgets('pages arrive whole on the bulk lane, then the cache is kept '
        'until lib_rev moves on', (tester) async {
      await openJp(tester);
      expect(sent('library'), isEmpty, reason: 'nothing until it is opened');
      await openLibrary(tester);
      expect(find.byType(JawnPlayLibraryScreen), findsOneWidget);
      // No cache: the whole list, on the bulk lane.
      expect(sent('library'), hasLength(1));
      expect(sent('library').last, {
        'cmd': 'library',
        'id': lastId('library'),
        'lane': 'bulk',
      });
      expect(find.text('Loading the library…'), findsOneWidget);

      // The first of two pages: nothing shown until the second is in.
      await libReply(tester,
          page([severance, curb], next: 2, total: 4, sort: 'Title (A–Z)'));
      expect(sent('library'), hasLength(2));
      expect(sent('library').last,
          containsPair('offset', 2));
      expect(sent('library').last, containsPair('rev', rev1));
      expect(sent('library').last, containsPair('lane', 'bulk'));
      expect(sent('library').last.containsKey('since'), isFalse);
      expect(find.text('Severance (2022)'), findsNothing);
      expect(find.text('Loading the library…'), findsOneWidget);

      await libReply(
          tester, page([tampopo, dune], offset: 2, total: 4, next: null));
      await tester.pump();
      expect(find.text('Loading the library…'), findsNothing);
      for (final t in [
        'Severance (2022)',
        'Curb Your Enthusiasm (2000)',
        'Tampopo (1985)',
        'Dune (2021)',
      ]) {
        expect(find.text(t), findsOneWidget, reason: t);
      }
      expect(find.text('Sorted like the PC: Title (A–Z)'), findsOneWidget);
      expect(jp.library!.rev, rev1);
      expect(jp.library!.items.map((i) => i.k),
          [sevK, curbK, tampopoK, duneK]);

      // Polls with the same lib_rev: no refetch, however long it shows.
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(seconds: 1));
        await answer(tester, snap());
      }
      expect(sent('library'), hasLength(2));

      // Closed and opened again with nothing changed: the cache, no request.
      nav.currentState!.pop();
      await step(tester);
      await answer(tester, snap());
      await openLibrary(tester);
      expect(find.text('Severance (2022)'), findsOneWidget);
      expect(sent('library'), hasLength(2));
    });

    testWidgets('a new lib_rev refetches with since, at most every 5 s; '
        'same keeps the list', (tester) async {
      await openJp(tester);
      await openLibrary(tester);
      await libReply(tester, page([severance, tampopo]));
      await tester.pump();
      expect(sent('library'), hasLength(1));

      // Moved on 1.5 s after the last fetch: it waits out the 5 s.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'lib_rev': rev2}));
      expect(sent('library'), hasLength(1));
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'lib_rev': rev2}));
      expect(sent('library'), hasLength(1));
      await tester.pump(const Duration(milliseconds: 2600));
      expect(sent('library'), hasLength(2));
      expect(sent('library').last, containsPair('since', rev1));
      expect(sent('library').last.containsKey('offset'), isFalse);

      // `same`: the list stays as it is.
      await libReply(tester,
          {'rev': rev1, 'same': true, 'total': 2, 'state': snap()});
      expect(find.text('Severance (2022)'), findsOneWidget);
      expect(jp.library!.rev, rev1);

      // A real change: replaced once all of it is in.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'lib_rev': rev3}));
      await tester.pump(const Duration(seconds: 5));
      expect(sent('library').last, containsPair('since', rev1));
      await libReply(tester, page([tampopo], rev: rev3));
      await tester.pump();
      expect(find.text('Severance (2022)'), findsNothing);
      expect(find.text('Tampopo (1985)'), findsOneWidget);
      expect(jp.library!.rev, rev3);
      final n = sent('library').length;

      // Pull to refresh: at once, the whole list.
      unawaited(jp.refreshLibrary(force: true));
      await tester.pump();
      expect(sent('library'), hasLength(n + 1));
      expect(sent('library').last.containsKey('since'), isFalse);
    });

    testWidgets('not_found while paging starts over from the top, quietly',
        (tester) async {
      await openJp(tester);
      await openLibrary(tester);
      await libReply(tester, page([severance], next: 1, total: 2));
      expect(sent('library').last, containsPair('offset', 1));
      await libRefuse(tester, 'not_found');
      await tester.pump(const Duration(seconds: 1));
      expect(sent('library'), hasLength(3));
      expect(sent('library').last.containsKey('offset'), isFalse);
      expect(sent('library').last.containsKey('since'), isFalse);
      expect(find.byType(SnackBar), findsNothing);
      await libReply(tester, page([severance, tampopo], rev: rev2));
      await tester.pump();
      expect(find.text('Tampopo (1985)'), findsOneWidget);
    });

    testWidgets('busy: retried once after 2 s, then the busy bar; no '
        'snackbar', (tester) async {
      await openJp(tester);
      await openLibrary(tester);
      await libRefuse(tester, 'busy');
      expect(sent('library'), hasLength(1));
      await tester.pump(const Duration(seconds: 2));
      expect(sent('library'), hasLength(2));
      expect(find.text('The PC is busy. Pull down to try again.'),
          findsNothing);
      await libRefuse(tester, 'expired');
      await tester.pump();
      expect(find.text('The PC is busy. Pull down to try again.'),
          findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(jp.pcBusy, isFalse, reason: 'that is the polls\' business');
      await tester.pump(const Duration(seconds: 3));
      expect(sent('library'), hasLength(2), reason: 'until a pull');

      // A pull tries again.
      await tester.fling(find.text('Couldn\'t load the library.'),
          const Offset(0, 400), 1000);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(sent('library'), hasLength(3));
      await libReply(tester, page([dune]));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('The PC is busy. Pull down to try again.'),
          findsNothing);
      expect(find.text('Dune (2021)'), findsOneWidget);
    });

    testWidgets('the busy bar lasts only for the look that hit it: the '
        'Library opened again, a new link or JawnPlay back asks again',
        (tester) async {
      const bar = 'The PC is busy. Pull down to try again.';
      Future<void> busyTwice() async {
        await libRefuse(tester, 'busy');
        await tester.pump(const Duration(seconds: 2));
        await libRefuse(tester, 'expired');
        await tester.pump();
        expect(find.text(bar), findsOneWidget);
      }

      await openJp(tester);
      await openLibrary(tester);
      await busyTwice();
      expect(sent('library'), hasLength(2));

      // Backed out; later the PC is free and the library has moved on.
      nav.currentState!.pop();
      await step(tester);
      await tester.pump(const Duration(seconds: 5));
      await answer(tester, snap({'lib_rev': rev2}));
      expect(sent('library'), hasLength(2), reason: 'nobody is looking');
      await openLibrary(tester);
      expect(sent('library'), hasLength(3), reason: 'opened again: it asks');
      expect(find.text(bar), findsNothing);

      // Busy again; the link drops and comes back: asked again as soon as
      // JawnPlay answers on the new one.
      await busyTwice();
      final n = sent('library').length;
      client.emit(ConnState.connecting);
      await tester.pump();
      client.emit(ConnState.connected);
      await tester.pump(const Duration(seconds: 6));
      await answer(tester, snap({'lib_rev': rev2}));
      expect(sent('library'), hasLength(n + 1));
      expect(find.text(bar), findsNothing);

      // Busy again; JawnPlay closes, then is back: asked again.
      await busyTwice();
      final m = sent('library').length;
      await tester.pump(const Duration(seconds: 1));
      await reply(tester, {
        'cmd': 'state',
        'id': lastId('state'),
        'ok': false,
        'err': 'not_running',
        'msg': '',
      });
      await tester.pump(const Duration(seconds: 6));
      expect(sent('library'), hasLength(m));
      await answer(tester, snap({'lib_rev': rev3}));
      expect(sent('library'), hasLength(m + 1));
      await libReply(tester, page([dune], rev: rev3));
      await tester.pump();
      expect(find.text('Dune (2021)'), findsOneWidget);
      expect(find.text(bar), findsNothing);
    });

    testWidgets('a new chip or search shows its list from the top',
        (tester) async {
      // 80 films, every other one in progress.
      await openLoaded(tester, [
        for (var i = 0; i < 80; i++)
          {
            'k': 'c_${i.toRadixString(16).padLeft(16, '0')}',
            'kind': 'movie',
            'title': i.isEven ? 'Prog ${i ~/ 2}' : 'Plain ${i ~/ 2}',
            'sub': '1.0 GiB',
            'st': 'ready',
            'eps': 1,
            'watched': 0,
            if (i.isEven) 'prog': true,
          },
      ]);
      double offset() => tester
          .state<ScrollableState>(find.descendant(
              of: find.byType(RefreshIndicator),
              matching: find.byType(Scrollable)))
          .position
          .pixels;
      Future<void> scrollDown(double by) async {
        await tester.drag(find.byType(RefreshIndicator), Offset(0, -by));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
      }

      await scrollDown(3000);
      expect(offset(), greaterThan(2000));
      await tester.tap(find.text('In progress'));
      await tester.pump();
      expect(offset(), 0);
      expect(find.text('Prog 0'), findsOneWidget);

      await scrollDown(1500);
      expect(offset(), greaterThan(1000));
      await tester.enterText(find.byType(TextField), 'prog 1');
      await tester.pump();
      expect(offset(), 0);
      expect(find.text('Prog 1'), findsOneWidget);

      // Tapping the chip that is already on keeps the place.
      await scrollDown(200);
      final at = offset();
      expect(at, greaterThan(0));
      await tester.tap(find.text('In progress'));
      await tester.pump();
      expect(offset(), at);
    });

    testWidgets('a JawnPlay from before the library: nothing sent, it says '
        'to update', (tester) async {
      await openJp(tester,
          state: {...snap(), 'lib_rev': null}..remove('lib_rev'));
      expect(find.text('Browse library'), findsOneWidget);
      await tester.tap(find.byTooltip('Library'));
      await tester.pump();
      expect(find.text(JawnPlayController.noLibraryText), findsOneWidget);
      await tester.tap(find.text('Browse library'));
      await tester.pump();
      expect(find.byType(JawnPlayLibraryScreen), findsNothing);
      expect(sent('library'), isEmpty);
    });

    testWidgets('chips, search and empty states filter on the phone',
        (tester) async {
      await openLoaded(tester, [severance, curb, tampopo, dune, heat]);
      final before = client.jps.length;
      Iterable<String> titles() => [
            for (final t in [
              'Severance (2022)',
              'Curb Your Enthusiasm (2000)',
              'Tampopo (1985)',
              'Dune (2021)',
              'Heat (1995)',
            ])
              if (find.text(t).evaluate().isNotEmpty) t
          ];
      expect(titles(), hasLength(5));

      await tester.tap(find.text('Shows'));
      await tester.pump();
      expect(titles(), ['Severance (2022)', 'Curb Your Enthusiasm (2000)']);
      await tester.tap(find.text('Movies'));
      await tester.pump();
      expect(titles(), ['Tampopo (1985)', 'Dune (2021)', 'Heat (1995)']);
      await tester.tap(find.text('In progress'));
      await tester.pump();
      expect(titles(), ['Severance (2022)', 'Tampopo (1985)']);

      // Search goes with the chip, case-insensitively.
      await tester.tap(find.text('All'));
      await tester.enterText(find.byType(TextField), 'DUNE');
      await tester.pump();
      expect(titles(), ['Dune (2021)']);
      await tester.tap(find.text('Shows'));
      await tester.pump();
      expect(find.text('No shows match "DUNE".'), findsOneWidget);
      await tester.tap(find.text('All'));
      await tester.enterText(find.byType(TextField), 'zzz');
      await tester.pump();
      expect(find.text('No matches for "zzz".'), findsOneWidget);
      await tester.tap(find.text('Movies'));
      await tester.pump();
      expect(find.text('No movies match "zzz".'), findsOneWidget);
      expect(client.jps.length, before, reason: 'all on the phone');

      // The chip is remembered for the session (the controller).
      expect(jp.libFilter, JpLibFilter.movies);
    });

    testWidgets('empty library and empty chips', (tester) async {
      await openLoaded(tester, []);
      expect(find.text('Nothing in JawnPlay\'s library yet.'), findsOneWidget);
      nav.currentState!.pop();
      await step(tester);
      // A library of films only.
      await answer(tester, snap({'lib_rev': rev2}));
      await tester.pump(const Duration(seconds: 5));
      await openLibrary(tester);
      await libReply(tester, page([dune], rev: rev2));
      await tester.pump();
      await tester.tap(find.text('Shows'));
      await tester.pump();
      expect(find.text('No shows.'), findsOneWidget);
      await tester.tap(find.text('In progress'));
      await tester.pump();
      expect(find.text('No titles in progress.'), findsOneWidget);
    });

    testWidgets('the marker: download state, then ✓, then progress',
        (tester) async {
      await openLoaded(tester, [severance, curb, tampopo, dune, heat]);
      // Curb is all watched but still downloading: the download shows.
      expect(find.text('↓ 43%'), findsOneWidget);
      expect(find.text('Stalled 7%'), findsOneWidget);
      // Dune: all watched.
      expect(find.text('✓'), findsOneWidget);
      // Severance in progress: 12 of 19.
      expect(find.text('12/19'), findsOneWidget);
      // Playing and pinned.
      expect(find.text('▶ Playing'), findsOneWidget);
      expect(find.byIcon(Icons.push_pin), findsOneWidget);
      // The rest of the states, straight from the marker.
      for (final (st, text) in [
        ('queued', 'Queued'),
        ('checking', 'Checking 40%'),
        ('paused', 'Paused 40%'),
        ('error', 'Error'),
      ]) {
        expect(JpItemMarker.stateOf(st, 40)!.$1, text);
      }
      expect(JpItemMarker.stateOf('ready', null), isNull);
    });
  });

  group('playing from the library', () {
    List<Map<String, dynamic>> presents() => sent('present');
    var op = 0;

    Future<void> queued(WidgetTester tester, String cmd) => reply(tester, {
          'cmd': cmd,
          'id': lastId(cmd),
          'ok': true,
          'queued': true,
          'op': ++op,
          'state': snap(),
        });

    Future<void> ran(WidgetTester tester, String cmd,
            {bool ok = true, String err = '', String msg = ''}) =>
        answer(
            tester,
            snap({
              'st': 'playing',
              'title': 'Tampopo',
              'last_op': {
                'op': op,
                'cmd': cmd,
                'ok': ok,
                'msg': msg,
                if (!ok) 'err': err,
              },
            }));

    testWidgets('a film: play_item, queued, back to now playing, then to '
        'the front full screen', (tester) async {
      await openLoaded(tester, [severance, tampopo]);
      await tester.tap(find.text('Tampopo (1985)'));
      await tester.pump();
      expect(sent('play_item').last, {
        'cmd': 'play_item',
        'k': tampopoK,
        'id': lastId('play_item'),
      });
      expect(find.byType(JawnPlayLibraryScreen), findsOneWidget);
      await queued(tester, 'play_item');
      await step(tester);
      expect(find.byType(JawnPlayLibraryScreen), findsNothing);
      expect(find.byType(JawnPlayScreen), findsOneWidget);
      expect(presents(), isEmpty, reason: 'not before it has run');
      await ran(tester, 'play_item');
      expect(presents(), hasLength(1));
      expect(presents().last, containsPair('fs', true));
      expect(cmds().where((c) => c == 'present'), hasLength(1));
    });

    testWidgets('the setting off: no present', (tester) async {
      await openLoaded(tester, [tampopo], autoPresent: () => false);
      await tester.tap(find.text('Tampopo (1985)'));
      await tester.pump();
      await queued(tester, 'play_item');
      await step(tester);
      await ran(tester, 'play_item');
      expect(presents(), isEmpty);
    });

    testWidgets('refused: stays put, says why, nothing comes forward',
        (tester) async {
      await openLoaded(tester, [tampopo, heat]);
      await tester.tap(find.text('Heat (1995)'));
      await tester.pump();
      await reply(tester, {
        'cmd': 'play_item',
        'id': lastId('play_item'),
        'ok': false,
        'err': 'not_downloaded',
        'msg': 'Still downloading: 7%',
        'state': snap(),
      });
      await tester.pump();
      expect(find.text('Still downloading: 7%'), findsOneWidget);
      expect(find.byType(JawnPlayLibraryScreen), findsOneWidget);

      // A dialog on the PC: the banner; the list stays browsable.
      await tester.pump(const Duration(seconds: 3));
      await tester.tap(find.text('Tampopo (1985)'));
      await tester.pump();
      await reply(tester, {
        'cmd': 'play_item',
        'id': lastId('play_item'),
        'ok': false,
        'err': 'dialog',
        'msg': 'Settings',
        'state': snap({'modal': 'Settings'}),
      });
      await tester.pump();
      expect(find.text('JawnPlay has a dialog open on the PC: Settings'),
          findsOneWidget);
      expect(find.byType(JawnPlayLibraryScreen), findsOneWidget);

      // Queued, then failed when it ran: its snackbar, no present.
      await tester.pump(const Duration(seconds: 3));
      await tester.tap(find.text('Tampopo (1985)'));
      await tester.pump();
      await queued(tester, 'play_item');
      await step(tester);
      await ran(tester, 'play_item',
          ok: false, err: 'not_downloaded', msg: 'File missing from disk');
      await step(tester); // the last snackbar goes first
      expect(find.text('File missing from disk'), findsOneWidget);
      expect(presents(), isEmpty);
    });

    testWidgets('a stale id: says it\'s gone and fetches the whole list '
        'again', (tester) async {
      await openLoaded(tester, [tampopo]);
      await tester.pump(const Duration(seconds: 6)); // past the throttle
      await tester.tap(find.text('Tampopo (1985)'));
      await tester.pump();
      final n = sent('library').length;
      await reply(tester, {
        'cmd': 'play_item',
        'id': lastId('play_item'),
        'ok': false,
        'err': 'not_found',
        'msg': 'That\'s no longer in JawnPlay\'s library.',
        'state': snap(),
      });
      await tester.pump();
      expect(find.text(JawnPlayController.goneText), findsOneWidget);
      expect(sent('library'), hasLength(n + 1));
      expect(sent('library').last.containsKey('since'), isFalse);
      expect(find.byType(JawnPlayLibraryScreen), findsOneWidget);
      expect(presents(), isEmpty);
    });

    testWidgets('long press: the item\'s play and Start over', (tester) async {
      await openLoaded(tester, [tampopo, heat]);
      await tester.longPress(find.text('Tampopo (1985)'));
      await step(tester);
      expect(find.text('Resume at 1:02:03'), findsOneWidget);
      await tester.tap(find.text('Start over'));
      await step(tester);
      expect(sent('start_over').last, containsPair('k', tampopoK));
      await queued(tester, 'start_over');
      await step(tester);
      expect(find.byType(JawnPlayScreen), findsOneWidget);
      await ran(tester, 'start_over');
      expect(presents().last, containsPair('fs', true));

      // Nothing to play or start over: no sheet.
      await tester.tap(find.byTooltip('Library'));
      await step(tester);
      await tester.longPress(find.text('Heat (1995)'));
      await step(tester);
      expect(find.byType(BottomSheet), findsNothing);
      expect(sent('play_item'), isEmpty);
    });
  });

  group('episodes', () {
    Future<void> openShow(WidgetTester tester) async {
      await openLoaded(tester, [severance, tampopo], tall: true);
      await tester.tap(find.text('Severance (2022)'));
      await step(tester);
      expect(find.byType(JawnPlayEpisodesScreen), findsOneWidget);
    }

    Future<void> epsReply(WidgetTester tester, Map<String, dynamic> body) =>
        reply(tester,
            {'cmd': 'episodes', 'id': lastId('episodes'), 'ok': true, ...body});

    testWidgets('a show opens its episodes, by the PC row\'s precedence',
        (tester) async {
      await openShow(tester);
      expect(sent('episodes').last, {
        'cmd': 'episodes',
        'k': sevK,
        'id': lastId('episodes'),
        'lane': 'bulk',
      });
      // Until they come: the row's own title and play.
      expect(find.text('Resume S02E04 at 12:34'), findsOneWidget);
      await epsReply(tester, sevEpisodes());
      await tester.pump();
      expect(find.text('Season 1'), findsOneWidget);
      expect(find.text('Season 2 · ↓ 43%'), findsOneWidget);
      expect(find.text('✓ Watched'), findsNWidgets(2));
      expect(find.text('Resume 12:34'), findsOneWidget);
      expect(find.text('Playing'), findsOneWidget);
      expect(find.text('Downloading 40%'), findsOneWidget);
      expect(find.text('Can stream'), findsOneWidget);
      expect(find.text('Missing from disk'), findsOneWidget);
      expect(find.text('Start S02E04 over'), findsOneWidget);

      // The row's right side, straight from the rule.
      expect(
          JpEpisodeRow.rightText(const JpEpisode(
              k: 'e_1', ready: true, watched: true, resume: 5000)),
          '✓ Watched');
      expect(
          JpEpisodeRow.rightText(
              const JpEpisode(k: 'e_1', ready: false, dl: 3, watched: true)),
          'Downloading 3%');
      expect(JpEpisodeRow.rightText(const JpEpisode(k: 'e_1')), isNull);

      // An unchanged lib_rev asks nothing more.
      final n = sent('episodes').length;
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 1));
        await answer(tester, snap());
      }
      expect(sent('episodes'), hasLength(n));
      // A new one asks with since (at most every 2 s); `same` keeps it.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'lib_rev': rev2}));
      expect(sent('episodes'), hasLength(n + 1));
      expect(sent('episodes').last,
          containsPair('since', '1b7e0c9d44a2f310'));
      await epsReply(tester,
          {'k': sevK, 'rev': '1b7e0c9d44a2f310', 'same': true});
      await tester.pump();
      expect(find.text('Missing from disk'), findsOneWidget);
    });

    testWidgets('tap plays the episode; long press starts it over',
        (tester) async {
      await openShow(tester);
      await epsReply(tester, sevEpisodes());
      await tester.pump();
      await tester.longPress(find.text('S02E04 · Woe\'s Hollow'));
      await step(tester);
      await tester.tap(find.text('Start over'));
      await step(tester);
      expect(sent('start_over').last, containsPair('k', s2e4));
      await reply(tester, {
        'cmd': 'start_over',
        'id': lastId('start_over'),
        'ok': false,
        'err': 'busy',
        'msg': '',
      });
      await tester.pump();
      expect(find.byType(JawnPlayEpisodesScreen), findsOneWidget);

      // No resume point: no menu.
      await tester.pump(const Duration(seconds: 3));
      await tester.longPress(find.text('S02E05 · Trojan\'s Horse'));
      await step(tester);
      expect(find.text('Start over'), findsNothing);

      await tester.tap(find.text('S02E05 · Trojan\'s Horse'));
      await tester.pump();
      expect(sent('play_ep').last, containsPair('k', s2e5));
      await reply(tester, {
        'cmd': 'play_ep',
        'id': lastId('play_ep'),
        'ok': true,
        'queued': true,
        'op': 3,
        'state': snap(),
      });
      await step(tester);
      // Both library screens close: now playing.
      expect(find.byType(JawnPlayEpisodesScreen), findsNothing);
      expect(find.byType(JawnPlayLibraryScreen), findsNothing);
      expect(find.byType(JawnPlayScreen), findsOneWidget);
      await answer(
          tester,
          snap({
            'st': 'playing',
            'preparing': true,
            'last_op': {'op': 3, 'cmd': 'play_ep', 'ok': true, 'msg': ''},
          }));
      expect(sent('present'), hasLength(1));
      expect(sent('present').last, containsPair('fs', true));
    });

    testWidgets('in landscape the header scrolls with the episodes',
        (tester) async {
      await openLoaded(tester, [severance, tampopo]);
      // A phone on its side.
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(780, 360);
      addTearDown(tester.view.reset);
      await tester.pump();
      await tester.tap(find.text('Severance (2022)'));
      await step(tester);
      await epsReply(tester, sevEpisodes());
      await tester.pump();
      await tester.pump(); // the first-open scroll to play.k
      final list = find
          .ancestor(
              of: find.byType(JpEpisodeRow).first,
              matching: find.byType(Scrollable))
          .first;
      final view = tester.getRect(list);
      bool shows(Finder f) {
        final r = tester.getRect(f);
        return r.top >= view.top - 0.5 && r.bottom <= view.bottom + 0.5;
      }

      // More than a row or two of episodes, with play.k's among them.
      final rows = find.byType(JpEpisodeRow);
      final shown = [
        for (var i = 0; i < rows.evaluate().length; i++)
          if (shows(rows.at(i))) i
      ];
      expect(shown.length, greaterThanOrEqualTo(3));
      expect(shows(find.text('S02E04 · Woe\'s Hollow')), isTrue);
      // Back at the top, the header's buttons are there.
      await tester.drag(list, const Offset(0, 250));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(shows(find.text('Start S02E04 over')), isTrue);
      await tester.tap(find.text('Start S02E04 over'));
      await tester.pump();
      expect(sent('start_over').last, containsPair('k', sevK));
    });

    testWidgets('a target that already shows under the header: no scroll',
        (tester) async {
      await openShow(tester);
      await epsReply(tester, sevEpisodes());
      await tester.pump();
      await tester.pump();
      final pos = tester
          .state<ScrollableState>(find
              .ancestor(
                  of: find.byType(JpEpisodeRow).first,
                  matching: find.byType(Scrollable))
              .first)
          .position;
      expect(pos.pixels, 0);
      expect(find.text('Resume S02E04 at 12:34'), findsOneWidget);
    });

    testWidgets('a show that left the library pops back to the list',
        (tester) async {
      await openShow(tester);
      await tester.pump(const Duration(seconds: 5));
      final n = sent('library').length;
      await reply(tester, {
        'cmd': 'episodes',
        'id': lastId('episodes'),
        'ok': false,
        'err': 'not_found',
        'msg': '',
        'state': snap(),
      });
      await step(tester);
      expect(find.byType(JawnPlayEpisodesScreen), findsNothing);
      expect(find.byType(JawnPlayLibraryScreen), findsOneWidget);
      expect(find.text(JawnPlayController.goneText), findsOneWidget);
      expect(sent('library'), hasLength(n + 1));
      expect(sent('library').last.containsKey('since'), isFalse);
    });
  });

  group('Media panel', () {
    late Settings settings;
    const desk = RemoteHost(name: 'Desk', ip: '10.0.0.5', pin: '1111');
    // The JawnPlay row's cue while the transport buttons are routed.
    const cue = 'Play, pause and skip control JawnPlay';

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    /// RemoteScreen, connected to a server with caps.jp, Media panel open.
    Future<void> openPanel(WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      settings = Settings();
      await settings.load();
      client = FakeJpClient()..caps = const {'jp': 1};
      await tester.pumpWidget(AppScope(
        settings: settings,
        client: client,
        discovery: _NoDiscovery(),
        fileTransfer: FileTransfer(client),
        child: MaterialApp(
            navigatorKey: nav, home: const Scaffold(body: Text('home'))),
      ));
      nav.currentState!
          .push(MaterialPageRoute(builder: (_) => const RemoteScreen(host: desk)));
      await settle(tester);
      client.emit(ConnState.connected);
      await settle(tester);
      expect(sent('state'), isEmpty, reason: 'no polls without the panel');
      await tester.tap(find.text('Media'));
      await settle(tester);
    }

    Future<void> tapIcon(WidgetTester tester, IconData icon) async {
      await tester.tap(find.byIcon(icon));
      await tester.pump();
    }

    Map<String, dynamic> playing([Map<String, dynamic> over = const {}]) =>
        snap({
          'st': 'playing',
          'title': 'Severance',
          'ep': 'S02E05',
          'pos': 1000,
          'dur': 3000000,
          'next': false,
          'prev': true,
          ...over,
        });

    testWidgets('routed only while JawnPlay plays; media keys otherwise',
        (tester) async {
      await openPanel(tester);
      expect(sent('state'), hasLength(1), reason: 'the panel polls');
      await answer(tester, snap()); // idle
      // The panel alone polls every 2 s.
      await tester.pump(const Duration(milliseconds: 1500));
      expect(sent('state'), hasLength(1));
      await tester.pump(const Duration(milliseconds: 600));
      expect(sent('state'), hasLength(2));

      // Idle: everything is a media key.
      await tapIcon(tester, Icons.play_arrow);
      await tapIcon(tester, Icons.skip_next);
      await tapIcon(tester, Icons.volume_off);
      expect(client.keys, ['playpause', 'medianext', 'volumemute']);
      expect(find.text(cue), findsNothing);
      expect(find.text('JawnPlay'), findsOneWidget);

      // Playing: JawnPlay's own transport commands, and the row says so.
      await answer(tester, playing());
      await tester.pump();
      expect(find.text('JawnPlay · Severance'), findsOneWidget);
      expect(find.text(cue), findsOneWidget);
      expect(find.bySemanticsLabel('JawnPlay play or pause'), findsOneWidget);
      // Volume and mute stay the PC's: no JawnPlay labels, and their keys go
      // out as ever, with nothing sent to JawnPlay.
      expect(find.bySemanticsLabel('Volume up'), findsOneWidget);
      expect(find.bySemanticsLabel('Volume down'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('JawnPlay (volume|mute)')),
          findsNothing);
      client.keys.clear();
      final before = client.jps.length;
      await tapIcon(tester, Icons.volume_up);
      await tapIcon(tester, Icons.volume_down);
      await tapIcon(tester, Icons.volume_off);
      expect(client.keys, ['volumeup', 'volumedown', 'volumemute']);
      expect(client.jps.length, before);
      expect(sent('vol_by'), isEmpty);
      expect(sent('vol_set'), isEmpty);
      expect(sent('mute'), isEmpty);
      // ... and leave the transport routed.
      expect(find.text(cue), findsOneWidget);
      client.keys.clear();
      await tapIcon(tester, Icons.skip_previous);
      expect(cmds().last, 'prev');
      await reply(tester, {
        'cmd': 'prev',
        'id': lastId('prev'),
        'ok': true,
        'queued': true,
        'op': 1,
        'state': playing(),
      });
      // No next episode (a film, the last one): the media key, no round trip.
      final n = client.jps.length;
      await tapIcon(tester, Icons.skip_next);
      expect(client.keys, ['medianext']);
      expect(client.jps.length, n);
      // Stop is always the key.
      await tapIcon(tester, Icons.stop);
      expect(client.keys, ['medianext', 'mediastop']);

      // The panel never brings JawnPlay forward.
      await tester.pump(const Duration(seconds: 2));
      await answer(
          tester,
          playing({
            'last_op': {'op': 1, 'cmd': 'prev', 'ok': true, 'msg': ''},
          }));
      await tester.pump(const Duration(seconds: 2));
      expect(sent('present'), isEmpty);
    });

    testWidgets('paused by the panel stays routed; paused elsewhere doesn\'t',
        (tester) async {
      await openPanel(tester);
      await answer(tester, playing());
      await tester.pump();
      await tapIcon(tester, Icons.play_arrow);
      expect(cmds().last, 'pause');
      expect(client.keys, isEmpty);
      await reply(tester, {
        'cmd': 'pause',
        'id': lastId('pause'),
        'ok': true,
        'state': playing({'st': 'paused'}),
      });
      await tester.pump(const Duration(seconds: 2));
      await answer(tester, playing({'st': 'paused'}));
      await tester.pump();
      expect(find.text(cue), findsOneWidget);
      // The PC's volume meanwhile: its keys, and the pause stays the panel's.
      await tapIcon(tester, Icons.volume_up);
      await tapIcon(tester, Icons.volume_off);
      expect(client.keys, ['volumeup', 'volumemute']);
      expect(sent('vol_by'), isEmpty);
      expect(sent('mute'), isEmpty);
      expect(find.text(cue), findsOneWidget);
      await tapIcon(tester, Icons.play_arrow);
      expect(cmds().last, 'play');
      expect(sent('present'), isEmpty);
      expect(client.keys, ['volumeup', 'volumemute']);
      await reply(tester, {
        'cmd': 'play',
        'id': lastId('play'),
        'ok': true,
        'state': playing(),
      });

      // Paused on the PC (not by the panel): the media key.
      client.keys.clear();
      await tester.pump(const Duration(seconds: 2));
      await answer(tester, playing({'st': 'paused'}));
      await tester.pump();
      expect(find.text(cue), findsNothing);
      await tapIcon(tester, Icons.play_arrow);
      expect(client.keys, ['playpause']);
    });

    testWidgets('a transport media key ends the panel\'s pause', (tester) async {
      await openPanel(tester);
      await answer(tester, playing());
      await tester.pump();
      await tapIcon(tester, Icons.play_arrow);
      expect(cmds().last, 'pause');
      await reply(tester, {
        'cmd': 'pause',
        'id': lastId('pause'),
        'ok': true,
        'state': playing({'st': 'paused'}),
      });
      await tester.pump();
      expect(find.text(cue), findsOneWidget);
      // ⏹ is always the media key, and whatever plays now may not be
      // JawnPlay: the pause is no longer the panel's own. The row says so
      // at once, and ⏯ is the media key too.
      await tapIcon(tester, Icons.stop);
      expect(client.keys, ['mediastop']);
      expect(find.text(cue), findsNothing);
      final n = client.jps.length;
      await tapIcon(tester, Icons.play_arrow);
      expect(client.keys, ['mediastop', 'playpause']);
      expect(client.jps.length, n);
    });

    testWidgets('an error falls back to the media key once; a dialog says '
        'so instead', (tester) async {
      await openPanel(tester);
      await answer(tester, playing());
      await tester.pump();
      await tapIcon(tester, Icons.play_arrow);
      await reply(tester, {
        'cmd': 'pause',
        'id': lastId('pause'),
        'ok': false,
        'err': 'busy',
        'msg': '',
      });
      expect(client.keys, ['playpause']);
      expect(find.byType(SnackBar), findsNothing);
      // Routing rests until a later snapshot is good.
      expect(find.text(cue), findsNothing);
      await tapIcon(tester, Icons.skip_previous);
      expect(client.keys, ['playpause', 'mediaprev']);
      expect(sent('prev'), isEmpty);
      await tester.pump(const Duration(seconds: 2));
      await answer(tester, playing());
      await tester.pump();
      expect(find.text(cue), findsOneWidget);

      // Never answered within 4.5 s: the key, once.
      await tapIcon(tester, Icons.skip_previous);
      expect(sent('prev'), hasLength(1));
      await tester.pump(const Duration(milliseconds: 4400));
      expect(client.keys, ['playpause', 'mediaprev']);
      await tester.pump(const Duration(milliseconds: 200));
      expect(client.keys, ['playpause', 'mediaprev', 'mediaprev']);

      // A dialog open on the PC: a snackbar, no key.
      await answer(tester, playing());
      await tester.pump();
      await tapIcon(tester, Icons.skip_previous);
      await reply(tester, {
        'cmd': 'prev',
        'id': lastId('prev'),
        'ok': false,
        'err': 'dialog',
        'msg': 'Settings',
        'state': playing({'modal': 'Settings'}),
      });
      await tester.pump();
      expect(find.text('JawnPlay has a dialog open on the PC: Settings'),
          findsOneWidget);
      expect(client.keys, ['playpause', 'mediaprev', 'mediaprev']);

      // Not downloaded: its words, no key.
      await tester.pump(const Duration(seconds: 4));
      await answer(tester, playing());
      await tester.pump();
      await tapIcon(tester, Icons.skip_previous);
      await reply(tester, {
        'cmd': 'prev',
        'id': lastId('prev'),
        'ok': false,
        'err': 'not_downloaded',
        'msg': 'Episode still downloading: 40%',
        'state': playing(),
      });
      await settle(tester); // the dialog's snackbar goes first
      expect(find.text('Episode still downloading: 40%'), findsOneWidget);
      expect(client.keys, hasLength(3));
      expect(sent('present'), isEmpty);
    });

    testWidgets('JawnPlay away: the panel alone polls every 15 s; a tap asks '
        'at once', (tester) async {
      Future<void> status(String err) => reply(tester, {
            'cmd': 'state',
            'id': lastId('state'),
            'ok': false,
            'err': err,
            'msg': '',
          });

      await openPanel(tester);
      expect(sent('state'), hasLength(1));
      await status('not_installed');
      await tester.pump(const Duration(seconds: 14));
      expect(sent('state'), hasLength(1));
      await tester.pump(const Duration(milliseconds: 1100));
      expect(sent('state'), hasLength(2));
      await status('not_running');

      // The PC's volume keys never route, so they don't ask.
      await tester.pump(const Duration(seconds: 3));
      await tapIcon(tester, Icons.volume_up);
      expect(client.keys, ['volumeup']);
      expect(sent('state'), hasLength(2));
      // A transport tap is the media key, and asks now: one poll, however
      // many taps.
      await tapIcon(tester, Icons.play_arrow);
      expect(client.keys, ['volumeup', 'playpause']);
      expect(sent('state'), hasLength(3));
      await tapIcon(tester, Icons.skip_next);
      expect(client.keys, ['volumeup', 'playpause', 'medianext']);
      expect(sent('state'), hasLength(3));

      // JawnPlay has started meanwhile: routed, and every 2 s again.
      await answer(tester, playing());
      await tester.pump();
      expect(find.text(cue), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 2100));
      expect(sent('state'), hasLength(4));

      // The JawnPlay screen keeps its own pace whatever the status.
      await answer(tester, playing());
      await tester.tap(find.text('JawnPlay · Severance'));
      await settle(tester);
      await status('not_running');
      await tester.pump(const Duration(milliseconds: 1100));
      expect(sent('state'), hasLength(6));
    });

    testWidgets('the JawnPlay row opens the remote on the same controller',
        (tester) async {
      await openPanel(tester);
      await answer(tester, playing());
      await tester.pump();
      await tester.tap(find.text('JawnPlay · Severance'));
      await settle(tester);
      expect(find.byType(JawnPlayScreen), findsOneWidget);
      // Already answering: no "Connecting…" for the shared controller.
      expect(find.text('Connecting to JawnPlay…'), findsNothing);
      expect(find.text('Severance'), findsOneWidget);
    });
  });

  testWidgets('routing needs a fresh snapshot', (tester) async {
    client = FakeJpClient()
      ..state = ConnState.connected
      ..caps = const {'jp': 1};
    final c = JawnPlayController(client, now: () => tester.binding.clock.now());
    addTearDown(c.dispose);
    c.want(#panel, every: JawnPlayController.panelPollEvery);
    await reply(tester, {
      'cmd': 'state',
      'id': lastId('state'),
      'ok': true,
      'state': snap({'st': 'playing'}),
    });
    expect(c.routesMedia, isTrue);
    c.unwant(#panel); // no polls: the snapshot ages
    await tester.pump(const Duration(seconds: 6));
    expect(c.routesMedia, isFalse);
    expect(c.panelPlayPause(), isFalse);
    // The link drops: off too.
    c.want(#panel);
    await reply(tester, {
      'cmd': 'state',
      'id': lastId('state'),
      'ok': true,
      'state': snap({'st': 'playing'}),
    });
    expect(c.routesMedia, isTrue);
    client.emit(ConnState.connecting);
    expect(c.routesMedia, isFalse);
    c.unwant(#panel);
  });
}
