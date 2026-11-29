import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jawnremote/app_scope.dart';
import 'package:jawnremote/models/macro.dart';
import 'package:jawnremote/screens/apps_screen.dart';
import 'package:jawnremote/screens/clipboard_screen.dart';
import 'package:jawnremote/screens/files_screen.dart';
import 'package:jawnremote/screens/gamepad_screen.dart';
import 'package:jawnremote/screens/jawnplay_screen.dart';
import 'package:jawnremote/screens/macro_editor_screen.dart';
import 'package:jawnremote/screens/macros_screen.dart';
import 'package:jawnremote/screens/settings_screen.dart';
import 'package:jawnremote/services/discovery.dart';
import 'package:jawnremote/services/file_transfer.dart';
import 'package:jawnremote/services/hardware_volume.dart';
import 'package:jawnremote/services/jawnplay.dart';
import 'package:jawnremote/services/remote_client.dart';
import 'package:jawnremote/services/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Network-free client for the feature screens: tests set its state and
/// scripted replies, and read back what the UI sent.
class FakeClient extends RemoteClient {
  final List<String> sent = [];
  final List<List<int>> pads = [];
  int appRequests = 0;
  int clipFetches = 0;
  Completer<String?>? clip;
  Completer<List<Map<String, dynamic>>>? displays;
  Completer<Uint8List>? shot;
  bool padOk = true;
  bool padSilent = false;

  void emit(ConnState s) {
    state = s;
    notifyListeners();
  }

  @override
  void key(String k, [List<String> mods = const []]) =>
      sent.add(mods.isEmpty ? 'key:$k' : 'key:${[...mods, k].join('+')}');
  @override
  void text(String s) => sent.add('text:$s');
  // Launches: ids like the real client's, and replies from "the PC".
  int lastLaunchId = 0;
  final StreamController<LaunchReply> _launchIn =
      StreamController<LaunchReply>.broadcast();

  @override
  int launch(String target) {
    sent.add('launch:$target');
    return ++lastLaunchId;
  }

  @override
  Stream<LaunchReply> get launchEvents => _launchIn.stream;

  void launched(int id, String state) => _launchIn.add(LaunchReply(id, state));

  bool get launchListened => _launchIn.hasListener;

  /// Something (a macro's launch wait, say) follows the connection state.
  bool get listened => hasListeners;

  @override
  void requestApps() => appRequests++;

  @override
  Future<String?> fetchClipboard() {
    clipFetches++;
    clip = Completer<String?>();
    return clip!.future;
  }

  @override
  Future<List<Map<String, dynamic>>> requestDisplays() {
    displays = Completer();
    return displays!.future;
  }

  @override
  Future<Uint8List> requestShot({int? display}) {
    shot = Completer();
    return shot!.future;
  }

  @override
  Future<bool> padConnect() async {
    padNoReply = padSilent;
    return padOk && !padSilent;
  }

  @override
  void padDisconnect() => sent.add('paddisconnect');

  // JawnPlay: what the screen sent (args + cmd + id), and replies from "the PC".
  final List<Map<String, dynamic>> jps = [];
  final StreamController<Map<String, dynamic>> _jpIn =
      StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<Map<String, dynamic>> get jpFrames => _jpIn.stream;

  @override
  void jp(String cmd,
          {Map<String, dynamic>? args, int? id, bool bulk = false}) =>
      jps.add({...?args, 'cmd': cmd, 'id': ?id});

  void jpReply(Map<String, dynamic> m) => _jpIn.add({...m, 't': 'jp'});

  @override
  void sendPad(
          {int b = 0,
          int lt = 0,
          int rt = 0,
          int lx = 0,
          int ly = 0,
          int rx = 0,
          int ry = 0}) =>
      pads.add([b, lt, rt, lx, ly, rx, ry]);
}

class _NoDiscovery extends Discovery {
  @override
  Stream<DiscoveredServer> get stream => const Stream.empty();
  @override
  Future<void> start({int port = 8770}) async {}
  @override
  Future<void> stop() async {}
}

// A valid 1x1 PNG for the Quick View viewer.
final Uint8List _png = Uint8List.fromList(const [
  137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, //
  0, 0, 0, 1, 8, 2, 0, 0, 0, 144, 119, 83, 222, 0, 0, 0, 12, 73, 68, 65, 84,
  120, 156, 99, 96, 96, 96, 0, 0, 0, 4, 0, 1, 246, 23, 56, 85, 0, 0, 0, 0, 73,
  69, 78, 68, 174, 66, 96, 130,
]);

// XUSB bits (gamepad_win.BUTTON_BITS).
const int _up = 0x0001, _down = 0x0002, _left = 0x0004, _right = 0x0008;
const int _a = 0x1000;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const volume = MethodChannel('jawnremote/volume');
  const files = MethodChannel('jawnremote/files');
  const pads = MethodChannel('xyz.luan/gamepads');
  final volumeCalls = <MethodCall>[];
  final platformCalls = <MethodCall>[];
  final fileCalls = <MethodCall>[];
  Completer<Object?>? pick;

  late Settings settings;
  late FakeClient client;
  final nav = GlobalKey<NavigatorState>();

  TestDefaultBinaryMessenger messenger() =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    settings = Settings();
    await settings.load();
    volumeCalls.clear();
    platformCalls.clear();
    fileCalls.clear();
    messenger().setMockMethodCallHandler(volume, (call) async {
      volumeCalls.add(call);
      return null;
    });
    messenger().setMockMethodCallHandler(SystemChannels.platform,
        (call) async {
      platformCalls.add(call);
      return null;
    });
    messenger().setMockMethodCallHandler(files, (call) async {
      fileCalls.add(call);
      if (call.method == 'pickFile') return pick?.future;
      return null;
    });
    messenger().setMockMethodCallHandler(pads, (call) async => <Object?>[]);
  });

  tearDown(() {
    for (final c in [volume, SystemChannels.platform, files, pads]) {
      messenger().setMockMethodCallHandler(c, null);
    }
  });

  /// Pushes [screen] over a blank home page (so it can be popped).
  Future<void> open(WidgetTester tester, Widget Function(FakeClient) screen,
      {bool connected = true}) async {
    client = FakeClient();
    if (connected) client.state = ConnState.connected;
    await tester.pumpWidget(AppScope(
      settings: settings,
      client: client,
      discovery: _NoDiscovery(),
      fileTransfer: FileTransfer(client),
      child: MaterialApp(
          navigatorKey: nav, home: const Scaffold(body: Text('home'))),
    ));
    nav.currentState!.push(MaterialPageRoute(builder: (_) => screen(client)));
    await tester.pumpAndSettle();
  }

  List<Object?> setClips() => [
        for (final c in platformCalls)
          if (c.method == 'Clipboard.setData') (c.arguments as Map)['text']
      ];

  group('Clipboard', () {
    testWidgets('Get from PC with no text leaves the phone clipboard alone',
        (tester) async {
      await open(tester, (c) => ClipboardScreen(client: c));
      await tester.tap(find.text('Get from PC'));
      await tester.pump();
      // Busy: spinner in the card, and a second tap doesn't ask again.
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tester.tap(find.text('Get from PC'));
      expect(client.clipFetches, 1);

      // A notification unrelated to the reply must not be taken as it.
      client.emit(ConnState.connecting);
      client.emit(ConnState.connected);
      await tester.pump();
      expect(setClips(), isEmpty);

      client.clip!.complete('');
      await tester.pump();
      expect(setClips(), isEmpty);
      expect(
          find.text(
              'The PC clipboard has no text (it may hold an image or files).'),
          findsOneWidget);
      expect(find.text('(no text on the PC clipboard)'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('Get from PC copies text; no reply says so', (tester) async {
      await open(tester, (c) => ClipboardScreen(client: c));
      await tester.tap(find.text('Get from PC'));
      await tester.pump();
      client.pcClipboard = 'hello';
      client.clip!.complete('hello');
      await tester.pumpAndSettle();
      expect(setClips(), ['hello']);
      expect(find.text('Copied the PC clipboard to your phone.'),
          findsOneWidget);

      await tester.tap(find.text('Get from PC'));
      await tester.pump();
      client.clip!.complete(null);
      await tester.pumpAndSettle();
      expect(setClips(), ['hello']);
      expect(find.text('The PC didn\'t answer. Try again.'), findsOneWidget);
    });

    testWidgets('Back during the Quick View spinner cancels it',
        (tester) async {
      await open(tester, (c) => ClipboardScreen(client: c));
      await tester.tap(find.text('Quick View'));
      await tester.pump();
      expect(find.text('Capturing the PC screen…'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Capturing the PC screen…'), findsNothing);

      client.displays!.complete(const []);
      await tester.pump();
      client.shot!.complete(_png);
      await tester.pumpAndSettle();
      // Still on the Clipboard screen, and no viewer popped up.
      expect(find.byType(ClipboardScreen), findsOneWidget);
      expect(find.text('Quick View'), findsOneWidget); // just the card
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('Quick View opens the viewer when not canceled',
        (tester) async {
      await open(tester, (c) => ClipboardScreen(client: c));
      await tester.tap(find.text('Quick View'));
      await tester.pump();
      client.displays!.complete(const []);
      await tester.pump();
      client.shot!.complete(_png);
      await tester.pumpAndSettle();
      expect(find.text('Capturing the PC screen…'), findsNothing);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      nav.currentState!.pop();
      await tester.pumpAndSettle();
      expect(find.byType(ClipboardScreen), findsOneWidget);
    });

    testWidgets('Cancel on the Quick View spinner cancels it',
        (tester) async {
      await open(tester, (c) => ClipboardScreen(client: c));
      await tester.tap(find.text('Quick View'));
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      client.displays!.complete(const []);
      await tester.pump();
      client.shot!.completeError('The PC could not capture the screen.');
      await tester.pumpAndSettle();
      expect(find.byType(ClipboardScreen), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    });
  });

  group('Files', () {
    testWidgets('shows Preparing while the pick runs; no second picker',
        (tester) async {
      await open(tester, (c) => FilesScreen(client: c));
      pick = Completer<Object?>();
      await tester.tap(find.text('Send a file to PC'));
      await tester.pump();
      expect(find.text('Preparing file…'), findsOneWidget);
      await tester.tap(find.text('Send a file to PC'));
      await tester.pump();
      expect(fileCalls.where((c) => c.method == 'pickFile').length, 1);

      pick!.complete(null); // picker canceled
      await tester.pumpAndSettle();
      expect(find.text('Preparing file…'), findsNothing);
      pick = null;
    });
  });

  group('Apps', () {
    testWidgets('offline tap says so; list is re-requested on reconnect',
        (tester) async {
      await open(tester, (c) => AppsScreen(client: c), connected: false);
      expect(client.appRequests, 1);
      await tester.tap(find.text('YouTube'));
      await tester.pump();
      expect(client.sent, isEmpty);
      expect(find.text('Not connected to a PC.'), findsOneWidget);

      client.emit(ConnState.connected);
      expect(client.appRequests, 2);
      client.emit(ConnState.connecting);
      client.serverApps = [
        {'name': 'Plex', 'target': 'plex.exe'}
      ];
      client.emit(ConnState.connected);
      expect(client.appRequests, 3); // refreshed: the PC's list may change
      await tester.pump();
      await tester.tap(find.text('Plex'));
      expect(client.sent, ['launch:plex.exe']);
    });

    // The reply comes in a microtask, then the snackbar swap animates.
    Future<void> launched(WidgetTester tester, int id, String state) async {
      client.launched(id, state);
      await tester.pump(Duration.zero);
      await tester.pumpAndSettle();
    }

    Future<int> tapApp(WidgetTester tester, String name) async {
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
      expect(find.text('Opening $name on the PC…'), findsOneWidget);
      return client.lastLaunchId;
    }

    testWidgets('a server that answers launches: a snackbar for each outcome',
        (tester) async {
      await open(tester, (c) => AppsScreen(client: c));
      client.caps = const {'launch': 1};

      // Opened straight away: "Opening…" said it all.
      var id = await tapApp(tester, 'YouTube');
      await launched(tester, id, LaunchReply.ok);
      expect(find.textContaining('YouTube is'), findsNothing);
      expect(find.text('Opening YouTube on the PC…'), findsOneWidget);

      // Held up by a prompt at the PC, then opened.
      id = await tapApp(tester, 'Netflix');
      await launched(tester, id, LaunchReply.waiting);
      expect(
          find.text('Netflix is waiting on the PC. Answer the prompt there.'),
          findsOneWidget);
      await launched(tester, id, LaunchReply.ok);
      expect(find.text('Netflix is open on the PC.'), findsOneWidget);
      // After its final reply, that launch is done with.
      await launched(tester, id, LaunchReply.failed);
      expect(find.text('Couldn\'t open Netflix on the PC.'), findsNothing);

      id = await tapApp(tester, 'Spotify');
      await launched(tester, id, LaunchReply.failed);
      expect(find.text('Couldn\'t open Spotify on the PC.'), findsOneWidget);

      id = await tapApp(tester, 'Twitch');
      await launched(tester, id, LaunchReply.already);
      expect(
          find.text(
              'Twitch is still opening on the PC. Check for a prompt there.'),
          findsOneWidget);

      id = await tapApp(tester, 'VLC');
      await launched(tester, id, LaunchReply.busy);
      expect(
          find.text(
              'The PC is still opening other apps. Try again in a moment.'),
          findsOneWidget);

      // Another launch's reply (a macro's) is none of this screen's business.
      id = await tapApp(tester, 'Kodi');
      await launched(tester, id + 1, LaunchReply.failed);
      expect(find.textContaining('Couldn\'t open'), findsNothing);
      expect(find.text('Opening Kodi on the PC…'), findsOneWidget);
    });

    testWidgets('no snackbar for a reply that lands after the screen is gone',
        (tester) async {
      await open(tester, (c) => AppsScreen(client: c));
      client.caps = const {'launch': 1};
      final id = await tapApp(tester, 'YouTube');
      expect(client.launchListened, isTrue);
      nav.currentState!.pop();
      await tester.pumpAndSettle();
      expect(client.launchListened, isFalse);
      await launched(tester, id, LaunchReply.waiting);
      await launched(tester, id, LaunchReply.failed);
      expect(find.textContaining('waiting on the PC'), findsNothing);
      expect(find.textContaining('Couldn\'t open'), findsNothing);
    });

    testWidgets('going back takes a long message along, off the remote',
        (tester) async {
      // Snackbars outlive routes: the 8 s "waiting" one would land over the
      // remote's mouse buttons, just when they're needed to answer the
      // prompt at the PC.
      await open(tester, (c) => AppsScreen(client: c));
      client.caps = const {'launch': 1};
      final id = await tapApp(tester, 'Netflix');
      await launched(tester, id, LaunchReply.waiting);
      expect(find.textContaining('Netflix is waiting'), findsOneWidget);
      nav.currentState!.pop();
      await tester.pumpAndSettle();
      expect(find.text('home'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('an older server, or a launch from before a reconnect: no '
        'more than "Opening…"', (tester) async {
      await open(tester, (c) => AppsScreen(client: c)); // no caps.launch
      var id = await tapApp(tester, 'YouTube');
      await launched(tester, id, LaunchReply.failed);
      expect(find.textContaining('Couldn\'t open'), findsNothing);

      client.caps = const {'launch': 1};
      id = await tapApp(tester, 'Netflix');
      client.session++; // the link dropped and came back
      client.emit(ConnState.connected);
      await launched(tester, id, LaunchReply.failed);
      expect(find.textContaining('Couldn\'t open'), findsNothing);
    });
  });

  group('Macros', () {
    const a = Macro(label: 'Alpha', steps: [MacroStep(type: 'key', value: 'a')]);
    const b = Macro(label: 'Beta', steps: [
      MacroStep(type: 'key', value: 'b'),
      MacroStep(type: 'delay', value: '500'),
    ]);
    const notes = Macro(label: 'Notes', steps: [
      MacroStep(type: 'launch', value: 'notepad.exe'),
      MacroStep(type: 'key', value: 'enter'),
    ]);

    // A connected client whose server answers launches.
    FakeClient replier() => FakeClient()
      ..state = ConnState.connected
      ..caps = const {'jp': 1, 'launch': 1};

    /// Starts [m] on [c]; read the outcome once `done` is set.
    ({List<String> waits, bool Function() done, String? Function() why})
        start(FakeClient c, Macro m, {MacroStop? stop}) {
      final waits = <String>[];
      var done = false;
      String? why;
      runMacro(c, m, stop: stop, onLaunchWait: (t, s) => waits.add('$t $s'))
          .then((r) {
        why = r;
        done = true;
      });
      return (waits: waits, done: () => done, why: () => why);
    }

    // A reply comes in a microtask; then a snackbar swap animates. Not
    // pumpAndSettle while a run is live: its tile spinner never settles,
    // so that would run the clock past the 60 s cap.
    Future<void> frames(WidgetTester tester) async {
      await tester.pump(Duration.zero);
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('delete offers Undo that restores it in place',
        (tester) async {
      await settings.saveMacros([a, b]);
      await open(tester, (c) => MacrosScreen(client: c));
      await tester.longPress(find.text('Alpha'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(settings.macros.map((m) => m.label), ['Beta']);
      expect(find.text('Deleted "Alpha"'), findsOneWidget);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(settings.macros.map((m) => m.label), ['Alpha', 'Beta']);

      // The Undo bar times out on its own.
      await tester.longPress(find.text('Beta'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.text('Deleted "Beta"'), findsNothing);
    });

    testWidgets('a second tap while running does not start another run',
        (tester) async {
      await settings.saveMacros([a, b]);
      await open(tester, (c) => MacrosScreen(client: c));
      await tester.tap(find.text('Beta'));
      await tester.pump();
      await tester.tap(find.text('Beta'));
      await tester.pump();
      expect(client.sent, ['key:b']);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('Beta is still running.'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.tap(find.text('Beta'));
      await tester.pump(const Duration(milliseconds: 700));
      expect(client.sent, ['key:b', 'key:b']);
      await tester.pumpAndSettle();
    });

    test('a run stops when its connection ends, even if another starts',
        () async {
      final c = FakeClient()..state = ConnState.connected;
      const m = Macro(label: 'Slow', steps: [
        MacroStep(type: 'key', value: 'a'),
        MacroStep(type: 'delay', value: '200'),
        MacroStep(type: 'key', value: 'f4', mods: ['alt']),
      ]);
      final run = runMacro(c, m);
      await Future.delayed(const Duration(milliseconds: 100));
      c.session++; // the link dropped and came back (maybe to another PC)
      await run;
      expect(c.sent, ['key:a']);
    });

    group('launch steps', () {
      testWidgets('an older server: no waiting, just as before',
          (tester) async {
        final c = FakeClient()..state = ConnState.connected;
        final run = start(c, notes);
        await tester.pump(const Duration(milliseconds: 80));
        expect(c.sent, ['launch:notepad.exe', 'key:enter']);
        await tester.pump(const Duration(milliseconds: 80));
        expect(run.done(), isTrue);
        expect(run.why(), isNull);
        expect(run.waits, isEmpty);
      });

      testWidgets('waits for the launch; waiting keeps waiting, ok goes on',
          (tester) async {
        final c = replier();
        final run = start(c, notes);
        await tester.pump(const Duration(seconds: 2));
        expect(c.sent, ['launch:notepad.exe']); // no Enter on a prompt
        final id = c.lastLaunchId;

        c.launched(id + 1, LaunchReply.ok); // someone else's launch
        c.launched(id, LaunchReply.waiting);
        await tester.pump(const Duration(seconds: 30));
        expect(c.sent, ['launch:notepad.exe']);
        expect(run.waits, ['notepad.exe waiting']);
        expect(run.done(), isFalse);

        c.launched(id, LaunchReply.ok);
        await tester.pump(Duration.zero);
        expect(run.waits, ['notepad.exe waiting', 'notepad.exe ok']);
        await tester.pump(const Duration(milliseconds: 80));
        expect(c.sent, ['launch:notepad.exe', 'key:enter']);
        await tester.pump(const Duration(milliseconds: 80));
        expect(run.done(), isTrue);
        expect(run.why(), isNull);

        // Opened at once: nobody needs telling.
        final again = start(c, notes);
        await tester.pump(const Duration(milliseconds: 10));
        c.launched(c.lastLaunchId, LaunchReply.ok);
        await tester.pump(const Duration(milliseconds: 200));
        expect(again.done(), isTrue);
        expect(again.waits, isEmpty);
        expect(c.sent.where((s) => s == 'key:enter'), hasLength(2));
      });

      testWidgets('failed, already and busy stop the macro, naming the target',
          (tester) async {
        const why = {
          LaunchReply.failed: 'Stopped: couldn\'t open notepad.exe on the PC.',
          LaunchReply.already: 'Stopped: notepad.exe is still opening on '
              'the PC. Check for a prompt there.',
          LaunchReply.busy: 'Stopped: the PC is still opening other apps, '
              'so notepad.exe didn\'t open. Try again in a moment.',
        };
        for (final MapEntry(key: state, value: msg) in why.entries) {
          final c = replier();
          final run = start(c, notes);
          await tester.pump(const Duration(milliseconds: 500));
          c.launched(c.lastLaunchId, state);
          await tester.pump(const Duration(milliseconds: 200));
          expect(run.done(), isTrue, reason: state);
          expect(run.why(), msg);
          expect(c.sent, ['launch:notepad.exe'], reason: state);
        }
      });

      testWidgets('gives up after 60 s, waiting or not', (tester) async {
        for (final say in [false, true]) {
          final c = replier();
          final run = start(c, notes);
          await tester.pump(const Duration(seconds: 1));
          if (say) c.launched(c.lastLaunchId, LaunchReply.waiting);
          await tester.pump(const Duration(seconds: 58));
          expect(run.done(), isFalse);
          await tester.pump(const Duration(seconds: 2));
          expect(run.done(), isTrue);
          expect(run.why(), 'Stopped: notepad.exe didn\'t open in time.');
          expect(c.sent, ['launch:notepad.exe']);
          // A reply after the cap changes nothing.
          c.launched(c.lastLaunchId, LaunchReply.ok);
          await tester.pump(const Duration(milliseconds: 200));
          expect(c.sent, ['launch:notepad.exe']);
        }
      });

      testWidgets('a dropped or changed connection stops it quietly',
          (tester) async {
        for (final drop in [true, false]) {
          final c = replier();
          final run = start(c, notes);
          await tester.pump(const Duration(seconds: 1));
          if (drop) {
            c.emit(ConnState.connecting);
          } else {
            c.session++; // already back (maybe to another PC)
            c.emit(ConnState.connected);
          }
          await tester.pump(const Duration(milliseconds: 200));
          expect(run.done(), isTrue);
          expect(run.why(), isNull);
          c.emit(ConnState.connected);
          c.launched(c.lastLaunchId, LaunchReply.ok);
          await tester.pump(const Duration(milliseconds: 200));
          expect(c.sent, ['launch:notepad.exe']);
        }
      });

      testWidgets('the Macros screen says it is waiting, then why it stopped',
          (tester) async {
        await settings.saveMacros([notes]);
        await open(tester, (c) => MacrosScreen(client: c));
        client.caps = const {'launch': 1};

        await tester.tap(find.text('Notes'));
        await frames(tester);
        expect(client.sent, ['launch:notepad.exe']);
        client.launched(client.lastLaunchId, LaunchReply.waiting);
        await frames(tester);
        expect(
            find.text(
                'notepad.exe is waiting on the PC. Answer the prompt there.'),
            findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);

        client.launched(client.lastLaunchId, LaunchReply.failed);
        await frames(tester);
        expect(find.text('Stopped: couldn\'t open notepad.exe on the PC.'),
            findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(client.sent, ['launch:notepad.exe']);

        // Waited on, then opened: it says so and carries on.
        await tester.tap(find.text('Notes'));
        await frames(tester);
        client.launched(client.lastLaunchId, LaunchReply.waiting);
        await frames(tester);
        client.launched(client.lastLaunchId, LaunchReply.ok);
        await frames(tester);
        expect(find.text('notepad.exe is open on the PC.'), findsOneWidget);
        expect(client.sent, ['launch:notepad.exe', 'launch:notepad.exe',
            'key:enter']);
        await tester.pumpAndSettle();
      });

      testWidgets('going back takes the waiting message along, off the remote',
          (tester) async {
        await settings.saveMacros([notes]);
        await open(tester, (c) => MacrosScreen(client: c));
        client.caps = const {'launch': 1};
        await tester.tap(find.text('Notes'));
        await frames(tester);
        client.launched(client.lastLaunchId, LaunchReply.waiting);
        await frames(tester);
        expect(find.textContaining('is waiting on the PC'), findsOneWidget);

        nav.currentState!.pop();
        await tester.pumpAndSettle();
        expect(find.text('home'), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
        // Nor does the run's later news land on the remote.
        client.launched(client.lastLaunchId, LaunchReply.failed);
        await frames(tester);
        expect(find.byType(SnackBar), findsNothing);
      });

      testWidgets('a run waiting at the PC still shows after leaving and '
          'coming back; its news goes to the screen up now', (tester) async {
        await settings.saveMacros([notes]);
        await open(tester, (c) => MacrosScreen(client: c));
        client.caps = const {'launch': 1};
        await tester.tap(find.text('Notes'));
        await frames(tester);
        client.launched(client.lastLaunchId, LaunchReply.waiting);
        await frames(tester);

        // Off to the trackpad to answer the prompt, then back.
        nav.currentState!.pop();
        await tester.pumpAndSettle();
        nav.currentState!.push(MaterialPageRoute(
            builder: (_) => MacrosScreen(client: client)));
        await frames(tester);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);

        client.launched(client.lastLaunchId, LaunchReply.failed);
        await frames(tester);
        expect(find.text('Stopped: couldn\'t open notepad.exe on the PC.'),
            findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        await tester.pumpAndSettle();
      });

      testWidgets('news from the PC waits out a delete\'s Undo and the editor',
          (tester) async {
        const alpha =
            Macro(label: 'Alpha', steps: [MacroStep(type: 'key', value: 'a')]);
        await settings.saveMacros([notes, alpha]);
        await open(tester, (c) => MacrosScreen(client: c));
        client.caps = const {'launch': 1};

        // A delete while the launch waits: its Undo bar stays put.
        await tester.tap(find.text('Notes'));
        await frames(tester);
        await tester.longPress(find.text('Alpha'));
        await frames(tester);
        await tester.tap(find.text('Delete'));
        await frames(tester);
        expect(find.text('Deleted "Alpha"'), findsOneWidget);
        client.launched(client.lastLaunchId, LaunchReply.waiting);
        await frames(tester);
        client.launched(client.lastLaunchId, LaunchReply.ok);
        await frames(tester);
        expect(find.text('Deleted "Alpha"'), findsOneWidget);
        expect(find.textContaining('notepad.exe is'), findsNothing);
        // Once it's done, the latest news.
        await tester.tap(find.text('Undo'));
        await frames(tester);
        expect(settings.macros.map((m) => m.label), ['Notes', 'Alpha']);
        expect(find.text('notepad.exe is open on the PC.'), findsOneWidget);
        expect(find.textContaining('is waiting'), findsNothing);
        await tester.pumpAndSettle();

        // Not over the editor: after it.
        await tester.tap(find.text('Notes'));
        await frames(tester);
        await tester.longPress(find.text('Alpha'));
        await frames(tester);
        await tester.tap(find.text('Edit "Alpha"'));
        await frames(tester);
        client.launched(client.lastLaunchId, LaunchReply.failed);
        await frames(tester);
        expect(find.byType(MacroEditorScreen), findsOneWidget);
        expect(find.textContaining('Stopped'), findsNothing);
        nav.currentState!.pop();
        await frames(tester);
        expect(find.byType(MacroEditorScreen), findsNothing);
        expect(find.text('Stopped: couldn\'t open notepad.exe on the PC.'),
            findsOneWidget);
        await tester.pumpAndSettle();
      });
    });

    group('stop', () {
      const slow = Macro(label: 'Slow', steps: [
        MacroStep(type: 'key', value: 's'),
        MacroStep(type: 'delay', value: '5000'),
        MacroStep(type: 'key', value: 't'),
      ]);

      // These end with no pump past the run's delays or the 60 s launch
      // cap: a stop that left a timer behind fails the test on its own.

      testWidgets('before a step: nothing (more) is sent', (tester) async {
        final c = FakeClient()..state = ConnState.connected;
        const m = Macro(label: 'Two', steps: [
          MacroStep(type: 'key', value: 'a'),
          MacroStep(type: 'text', value: 'hi'),
          MacroStep(type: 'key', value: 'b'),
        ]);
        final early = start(c, m, stop: MacroStop()..stop());
        await tester.pump(Duration.zero);
        expect(early.done(), isTrue);
        expect(early.why(), isNull);
        expect(c.sent, isEmpty);

        // Mid-pause after the first step.
        final stop = MacroStop();
        final run = start(c, m, stop: stop);
        await tester.pump(const Duration(milliseconds: 30));
        expect(c.sent, ['key:a']);
        stop.stop();
        expect(stop.stopped, isTrue);
        await tester.pump(Duration.zero);
        expect(run.done(), isTrue);
        expect(run.why(), isNull);
        expect(c.sent, ['key:a']);
      });

      testWidgets('mid-delay: it ends at once, no later keys', (tester) async {
        final c = FakeClient()..state = ConnState.connected;
        final stop = MacroStop();
        final run = start(c, slow, stop: stop);
        await tester.pump(const Duration(seconds: 1));
        expect(c.sent, ['key:s']);
        expect(run.done(), isFalse);
        stop.stop();
        await tester.pump(Duration.zero);
        expect(run.done(), isTrue);
        expect(run.why(), isNull);
        expect(c.sent, ['key:s']);
      });

      testWidgets('mid-wait on a launch: it ends at once and lets go',
          (tester) async {
        for (final said in [false, true]) {
          final c = replier();
          final stop = MacroStop();
          final run = start(c, notes, stop: stop);
          await tester.pump(const Duration(seconds: 1));
          if (said) c.launched(c.lastLaunchId, LaunchReply.waiting);
          await tester.pump(const Duration(seconds: 1));
          expect(run.waits, [if (said) 'notepad.exe waiting']);
          expect(c.launchListened, isTrue);
          expect(c.listened, isTrue);

          stop.stop();
          await tester.pump(Duration.zero);
          expect(run.done(), isTrue, reason: 'said: $said');
          expect(run.why(), isNull);
          expect(c.launchListened, isFalse);
          expect(c.listened, isFalse);

          // The launch was sent; whatever the PC says of it now is ignored.
          c.launched(c.lastLaunchId, LaunchReply.ok);
          c.launched(c.lastLaunchId, LaunchReply.failed);
          await tester.pump(const Duration(milliseconds: 200));
          expect(c.sent, ['launch:notepad.exe']);
          expect(run.waits, [if (said) 'notepad.exe waiting']);
          expect(run.why(), isNull);
        }
      });

      testWidgets('an older server: between steps and mid-delay',
          (tester) async {
        final c = FakeClient()..state = ConnState.connected; // no replies
        const m = Macro(label: 'Notes', steps: [
          MacroStep(type: 'launch', value: 'notepad.exe'),
          MacroStep(type: 'delay', value: '1000'),
          MacroStep(type: 'key', value: 'enter'),
        ]);
        final stop = MacroStop();
        final run = start(c, m, stop: stop);
        await tester.pump(const Duration(milliseconds: 300));
        expect(c.sent, ['launch:notepad.exe']);
        stop.stop();
        await tester.pump(Duration.zero);
        expect(run.done(), isTrue);
        expect(run.why(), isNull);

        // In the pause after the launch, before the Enter.
        final stop2 = MacroStop();
        final again = start(c, notes, stop: stop2);
        await tester.pump(const Duration(milliseconds: 30));
        stop2.stop();
        await tester.pump(Duration.zero);
        expect(again.done(), isTrue);
        await tester.pump(const Duration(milliseconds: 200));
        expect(c.sent, ['launch:notepad.exe', 'launch:notepad.exe']);
      });

      testWidgets('a tap on a running macro stops it; a double tap does not',
          (tester) async {
        final semantics = tester.ensureSemantics();
        await settings.saveMacros([slow, a]);
        await open(tester, (c) => MacrosScreen(client: c));
        expect(find.text('Tap to run · long-press to edit'), findsOneWidget);
        expect(find.byIcon(Icons.stop_rounded), findsNothing);
        expect(find.bySemanticsLabel(RegExp('^Stop ')), findsNothing);

        await tester.tap(find.text('Slow'));
        await tester.pump(const Duration(milliseconds: 400));
        // Under 500 ms after the start tap: the same tap, doubled.
        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(find.text('Slow is still running.'), findsOneWidget);
        expect(client.sent, ['key:s']);
        // Running, the tile is its stop button.
        expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.text('Tap a running button to stop it'), findsOneWidget);
        expect(find.text('Tap to run · long-press to edit'), findsNothing);
        expect(
            tester.getSemantics(find.bySemanticsLabel('Stop Slow')),
            isSemantics(
                label: 'Stop Slow', isButton: true, hasTapAction: true));
        expect(find.bySemanticsLabel(RegExp('^Stop Alpha')), findsNothing);

        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(find.text('Stopped Slow.'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byIcon(Icons.stop_rounded), findsNothing);
        expect(find.bySemanticsLabel(RegExp('^Stop ')), findsNothing);
        expect(find.text('Tap to run · long-press to edit'), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        expect(client.sent, ['key:s']);

        // A tap now runs it again.
        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(client.sent, ['key:s', 'key:s']);
        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(find.text('Stopped Slow.'), findsOneWidget);
        await tester.pumpAndSettle();
        semantics.dispose();
      });

      for (final talkBack in [false, true]) {
        testWidgets(
            'the waiting message offers Stop'
            '${talkBack ? ' (TalkBack: its bar hides at once)' : ''}',
            (tester) async {
          if (talkBack) {
            tester.platformDispatcher.accessibilityFeaturesTestValue =
                const FakeAccessibilityFeatures(accessibleNavigation: true);
            addTearDown(
                tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
          }
          await settings.saveMacros([notes]);
          await open(tester, (c) => MacrosScreen(client: c));
          client.caps = const {'launch': 1};
          await tester.tap(find.text('Notes'));
          await frames(tester);
          expect(find.text('Stop'), findsNothing); // "Running…": no action
          client.launched(client.lastLaunchId, LaunchReply.waiting);
          await frames(tester);
          expect(
              find.text(
                  'notepad.exe is waiting on the PC. Answer the prompt there.'),
              findsOneWidget);

          await tester.tap(find.widgetWithText(SnackBarAction, 'Stop'));
          await frames(tester);
          expect(
              find.text('Stopped Notes. The prompt may still be up on the PC.'),
              findsOneWidget);
          expect(find.textContaining('is waiting on the PC'), findsNothing);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(client.launchListened, isFalse);

          // The PC's later word changes nothing, and isn't news.
          client.launched(client.lastLaunchId, LaunchReply.ok);
          await frames(tester);
          expect(client.sent, ['launch:notepad.exe']);
          expect(find.textContaining('is open on the PC'), findsNothing);
          expect(
              find.text('Stopped Notes. The prompt may still be up on the PC.'),
              findsOneWidget);
          await tester.pumpAndSettle();
        });
      }

      testWidgets('a run from an earlier visit stops from a later one',
          (tester) async {
        await settings.saveMacros([notes]);
        await open(tester, (c) => MacrosScreen(client: c));
        client.caps = const {'launch': 1};
        await tester.tap(find.text('Notes'));
        await frames(tester);
        client.launched(client.lastLaunchId, LaunchReply.waiting);
        await frames(tester);

        // Off to the trackpad, then back.
        nav.currentState!.pop();
        await tester.pumpAndSettle();
        nav.currentState!.push(MaterialPageRoute(
            builder: (_) => MacrosScreen(client: client)));
        await frames(tester);
        expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
        expect(find.text('Tap a running button to stop it'), findsOneWidget);

        await tester.tap(find.text('Notes'));
        await frames(tester);
        expect(
            find.text('Stopped Notes. The prompt may still be up on the PC.'),
            findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('Tap to run · long-press to edit'), findsOneWidget);
        expect(client.launchListened, isFalse);
        client.launched(client.lastLaunchId, LaunchReply.ok);
        await frames(tester);
        expect(client.sent, ['launch:notepad.exe']);
        await tester.pumpAndSettle();
      });

      testWidgets('a doubled stop tap stops it; it does not run it again',
          (tester) async {
        await settings.saveMacros([slow]);
        await open(tester, (c) => MacrosScreen(client: c));
        await tester.tap(find.text('Slow'));
        await tester.pump(const Duration(seconds: 1));
        await tester.tap(find.text('Slow'));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(find.text('Slow')); // the stop tap, doubled
        await frames(tester);
        expect(find.text('Stopped Slow.'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        await tester.pump(const Duration(seconds: 6));
        expect(client.sent, ['key:s']);

        // Later, a tap runs it again.
        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(client.sent, ['key:s', 'key:s']);
        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(find.text('Stopped Slow.'), findsOneWidget);
        await tester.pumpAndSettle();
      });

      testWidgets('a run stops with the link down, mid-delay', (tester) async {
        await settings.saveMacros([slow]);
        await open(tester, (c) => MacrosScreen(client: c));
        await tester.tap(find.text('Slow'));
        await tester.pump(const Duration(seconds: 1));
        client.emit(ConnState.connecting);
        await tester.pump();
        expect(find.byIcon(Icons.stop_rounded), findsOneWidget);

        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(find.text('Stopped Slow.'), findsOneWidget);
        expect(find.text('Not connected to a PC.'), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);

        // Stopped, a tap says the link is down.
        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(find.text('Not connected to a PC.'), findsOneWidget);
        expect(client.sent, ['key:s']);
        await tester.pumpAndSettle();
      });

      testWidgets('an edit of a running macro: its run goes on, stoppable '
          'from the edited button', (tester) async {
        await settings.saveMacros([slow, a]);
        await open(tester, (c) => MacrosScreen(client: c));
        await tester.tap(find.text('Slow'));
        await tester.pump(const Duration(seconds: 1));
        await tester.longPress(find.text('Slow'));
        await frames(tester);
        await tester.tap(find.text('Edit "Slow"'));
        await frames(tester);
        await tester.tap(find.text('Save'));
        await frames(tester);
        expect(settings.macros.first, isNot(same(slow))); // the editor's copy
        expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
        expect(find.text('Tap a running button to stop it'), findsOneWidget);

        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(find.text('Stopped Slow.'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('Tap to run · long-press to edit'), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        expect(client.sent, ['key:s']);
        await tester.pumpAndSettle();
      });

      testWidgets('deleting a running macro stops it; Undo brings back the '
          'button, not the run', (tester) async {
        await settings.saveMacros([slow, a]);
        await open(tester, (c) => MacrosScreen(client: c));
        await tester.tap(find.text('Slow'));
        await tester.pump(const Duration(seconds: 1));
        await tester.longPress(find.text('Slow'));
        await frames(tester);
        await tester.tap(find.text('Delete'));
        await frames(tester);
        expect(find.text('Deleted "Slow"'), findsOneWidget);
        expect(find.text('Tap to run · long-press to edit'), findsOneWidget);

        await tester.tap(find.text('Undo'));
        await frames(tester);
        expect(settings.macros.map((m) => m.label), ['Slow', 'Alpha']);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        await tester.pump(const Duration(seconds: 5));
        expect(client.sent, ['key:s']);
        await tester.pumpAndSettle();
      });

      testWidgets('Stop on the waiting message still answers once its run '
          'has ended on its own', (tester) async {
        await settings.saveMacros([notes]);
        await open(tester, (c) => MacrosScreen(client: c));
        client.caps = const {'launch': 1};
        await tester.tap(find.text('Notes'));
        await frames(tester);
        client.launched(client.lastLaunchId, LaunchReply.waiting);
        await frames(tester);
        client.emit(ConnState.connecting); // the run ends, quietly
        await frames(tester);
        expect(find.byType(CircularProgressIndicator), findsNothing);

        await tester.tap(find.widgetWithText(SnackBarAction, 'Stop'));
        await frames(tester);
        expect(
            find.text('Stopped Notes. The prompt may still be up on the PC.'),
            findsOneWidget);
        await tester.pumpAndSettle();
      });

      for (final talkBack in [false, true]) {
        testWidgets(
            'the waiting message\'s Stop '
            '${talkBack ? 'stays with TalkBack on' : 'times out'}',
            (tester) async {
          if (talkBack) {
            tester.platformDispatcher.accessibilityFeaturesTestValue =
                const FakeAccessibilityFeatures(accessibleNavigation: true);
            addTearDown(
                tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
          }
          await settings.saveMacros([notes]);
          await open(tester, (c) => MacrosScreen(client: c));
          client.caps = const {'launch': 1};
          await tester.tap(find.text('Notes'));
          await frames(tester);
          client.launched(client.lastLaunchId, LaunchReply.waiting);
          await frames(tester);
          await tester.pump(const Duration(seconds: 10));
          await frames(tester);
          expect(find.widgetWithText(SnackBarAction, 'Stop'),
              talkBack ? findsOneWidget : findsNothing);

          await tester.tap(find.text('Notes')); // stops it either way
          await frames(tester);
          expect(
              find.text('Stopped Notes. The prompt may still be up on the PC.'),
              findsOneWidget);
          // That answer has no action: it goes on its own.
          await tester.pump(const Duration(seconds: 6));
          await frames(tester);
          expect(find.byType(SnackBar), findsNothing);
          await tester.pumpAndSettle();
        });
      }

      testWidgets('a tile keeps one semantics node through a run',
          (tester) async {
        final semantics = tester.ensureSemantics();
        await settings.saveMacros([slow]);
        await open(tester, (c) => MacrosScreen(client: c));
        final idle = tester.getSemantics(find.text('Slow'));
        expect(
            idle,
            isSemantics(
                label: 'Slow',
                isButton: false,
                hasTapAction: true,
                hasLongPressAction: true));

        await tester.tap(find.text('Slow'));
        await tester.pump(const Duration(milliseconds: 100));
        // Running, but a tap isn't a stop yet: still just the button.
        final fresh = tester.getSemantics(find.text('Slow'));
        expect(fresh.id, idle.id);
        expect(
            fresh,
            isSemantics(
                label: 'Slow',
                isButton: false,
                hasTapAction: true,
                hasLongPressAction: true));

        await tester.pump(const Duration(seconds: 1));
        final running = tester.getSemantics(find.text('Slow'));
        expect(running.id, idle.id);
        expect(running,
            isSemantics(label: 'Stop Slow', isButton: true, hasTapAction: true));

        await tester.tap(find.text('Slow'));
        await frames(tester);
        final after = tester.getSemantics(find.text('Slow'));
        expect(after.id, idle.id);
        expect(
            after,
            isSemantics(
                label: 'Slow',
                isButton: false,
                hasTapAction: true,
                hasLongPressAction: true));
        await tester.pumpAndSettle();
        semantics.dispose();
      });

      testWidgets('a short run never offers a stop: no glyph, no hint, no '
          'Stop for a screen reader', (tester) async {
        final semantics = tester.ensureSemantics();
        const quick = Macro(label: 'Quick', steps: [
          MacroStep(type: 'key', value: 'q'),
          MacroStep(type: 'delay', value: '300'), // done at ~370 ms
        ]);
        await settings.saveMacros([quick]);
        await open(tester, (c) => MacrosScreen(client: c));
        await tester.tap(find.text('Quick'));
        await tester.pump();
        // The spinner, around its own icon.
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.byIcon(Icons.bolt), findsOneWidget);
        for (var ms = 0; ms < 700; ms += 10) {
          expect(find.byIcon(Icons.stop_rounded), findsNothing, reason: '$ms');
          expect(find.text('Tap to run · long-press to edit'), findsOneWidget,
              reason: '$ms');
          expect(find.text('Tap a running button to stop it'), findsNothing,
              reason: '$ms');
          expect(find.bySemanticsLabel(RegExp('^Stop ')), findsNothing,
              reason: '$ms');
          expect(
              tester.getSemantics(find.text('Quick')),
              isSemantics(
                  label: 'Quick',
                  isButton: false,
                  hasTapAction: true,
                  hasLongPressAction: true),
              reason: '$ms');
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(client.sent, ['key:q']);
        await tester.pumpAndSettle();
        semantics.dispose();
      });

      testWidgets('the stop comes at 500 ms: the glyph, Stop for a screen '
          'reader, and the hint', (tester) async {
        final semantics = tester.ensureSemantics();
        await settings.saveMacros([slow, a]);
        await open(tester, (c) => MacrosScreen(client: c));
        await tester.tap(find.text('Slow'));
        await tester.pump(const Duration(milliseconds: 499));
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.byIcon(Icons.bolt), findsNWidgets(2)); // its own, Alpha's
        expect(find.byIcon(Icons.stop_rounded), findsNothing);
        expect(find.text('Tap to run · long-press to edit'), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp('^Stop ')), findsNothing);
        expect(
            tester.getSemantics(find.text('Slow')),
            isSemantics(
                label: 'Slow',
                isButton: false,
                hasTapAction: true,
                hasLongPressAction: true));

        await tester.pump(const Duration(milliseconds: 1));
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
        expect(find.byIcon(Icons.bolt), findsOneWidget); // Alpha's
        expect(find.text('Tap a running button to stop it'), findsOneWidget);
        expect(find.text('Tap to run · long-press to edit'), findsNothing);
        expect(
            tester.getSemantics(find.text('Slow')),
            isSemantics(
                label: 'Stop Slow', isButton: true, hasTapAction: true));
        expect(find.bySemanticsLabel(RegExp('^Stop Alpha')), findsNothing);

        // And it is one: a tap now stops it.
        await tester.tap(find.text('Slow'));
        await frames(tester);
        expect(find.text('Stopped Slow.'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        await tester.pump(const Duration(seconds: 5));
        expect(client.sent, ['key:s']);
        await tester.pumpAndSettle();
        semantics.dispose();
      });

      testWidgets('a stop says what a launch already sent may still do on '
          'the PC', (tester) async {
        const opener = Macro(label: 'Notes', steps: [
          MacroStep(type: 'launch', value: 'notepad.exe'),
          MacroStep(type: 'delay', value: '5000'),
          MacroStep(type: 'key', value: 'enter'),
        ]);
        await settings.saveMacros([opener]);
        await open(tester, (c) => MacrosScreen(client: c));
        client.caps = const {'launch': 1};

        // Sent, and no word on it yet: it may still open.
        await tester.tap(find.text('Notes'));
        await frames(tester);
        expect(client.sent, ['launch:notepad.exe']);
        await tester.tap(find.text('Notes'));
        await frames(tester);
        expect(
            find.text('Stopped Notes. notepad.exe may still open on the PC.'),
            findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(client.launchListened, isFalse);
        // Its late word is no news.
        client.launched(client.lastLaunchId, LaunchReply.ok);
        await frames(tester);
        expect(find.textContaining('is open on the PC'), findsNothing);
        expect(client.sent, ['launch:notepad.exe']);

        // Waiting on a prompt there: the prompt may still be up.
        await tester.tap(find.text('Notes'));
        await frames(tester);
        client.launched(client.lastLaunchId, LaunchReply.waiting);
        await frames(tester);
        await tester.tap(find.text('Notes'));
        await frames(tester);
        expect(
            find.text('Stopped Notes. The prompt may still be up on the PC.'),
            findsOneWidget);

        // Opened (after a prompt or not): nothing more to say.
        for (final prompted in [true, false]) {
          await tester.tap(find.text('Notes'));
          await frames(tester);
          if (prompted) {
            client.launched(client.lastLaunchId, LaunchReply.waiting);
            await frames(tester);
          }
          client.launched(client.lastLaunchId, LaunchReply.ok);
          await frames(tester);
          expect(find.byType(CircularProgressIndicator), findsOneWidget,
              reason: 'prompted: $prompted'); // in its delay
          await tester.tap(find.text('Notes'));
          await frames(tester);
          expect(find.text('Stopped Notes.'), findsOneWidget,
              reason: 'prompted: $prompted');
        }

        // An older server doesn't answer launches: nothing is in flight.
        client.caps = const {};
        await tester.tap(find.text('Notes'));
        await frames(tester);
        expect(client.sent.last, 'launch:notepad.exe');
        expect(client.launchListened, isFalse);
        await tester.tap(find.text('Notes'));
        await frames(tester);
        expect(find.text('Stopped Notes.'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        await tester.pump(const Duration(seconds: 6));
        expect(client.sent.where((s) => s == 'key:enter'), isEmpty);
        expect(client.sent.where((s) => s == 'launch:notepad.exe'),
            hasLength(5));
        await tester.pumpAndSettle();
      });
    });

    testWidgets('an edit saves over the macro it opened, not its old slot',
        (tester) async {
      await settings.saveMacros([a, b]);
      await open(tester, (c) => MacrosScreen(client: c));
      await tester.longPress(find.text('Beta'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit "Beta"'));
      await tester.pumpAndSettle();
      // Meanwhile Alpha goes away (e.g. a delete's Undo landing late).
      await settings.saveMacros([settings.macros[1]]);
      await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Gamma');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(settings.macros.map((m) => m.label), ['Gamma']);
    });
  });

  group('parseKeyCombo', () {
    String? p(String s) {
      final r = parseKeyCombo(s);
      return r == null ? null : [...r.mods, r.key].join('+');
    }

    test('reads keys, names and typed-out combos', () {
      expect(p('C'), 'c');
      expect(p(' F4 '), 'f4');
      expect(p('Page Down'), 'pagedown');
      expect(p('menu_key'), 'menu_key');
      expect(p('Ctrl+Shift+Esc'), 'ctrl+shift+esc');
      expect(p('control + alt + del'), 'ctrl+alt+del');
      expect(p('ctrl+'), 'ctrl++');
      expect(p('ctrl++'), 'ctrl++');
      expect(p('+'), '+');
      expect(p('win'), 'win');
      expect(p('cmd+space'), 'win+space');
    });

    test('rejects what the PC cannot press', () {
      expect(p(''), isNull);
      expect(p('pgdwn'), isNull);
      expect(p('a+b'), isNull);
      expect(p('ctrl+nope'), isNull);
    });
  });

  group('Macro editor', () {
    const m = Macro(label: 'Copy', steps: [
      MacroStep(type: 'key', value: 'c', mods: ['ctrl']),
      MacroStep(type: 'text', value: 'hi'),
    ]);

    testWidgets('back without edits leaves at once', (tester) async {
      await open(tester, (_) => const MacroEditorScreen(initial: m));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(MacroEditorScreen), findsNothing);
    });

    testWidgets('back with edits asks; Keep editing stays, Discard leaves',
        (tester) async {
      await open(tester, (_) => const MacroEditorScreen(initial: m));
      await tester.enterText(find.widgetWithText(TextField, 'Copy'), 'Copy2');
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Discard changes?'), findsOneWidget);
      await tester.tap(find.text('Keep editing'));
      await tester.pumpAndSettle();
      expect(find.byType(MacroEditorScreen), findsOneWidget);

      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(find.byType(MacroEditorScreen), findsNothing);
      expect(find.text('home'), findsOneWidget);
    });

    testWidgets('step delete can be undone; Save still returns the macro',
        (tester) async {
      Macro? result;
      client = FakeClient();
      await tester.pumpWidget(MaterialApp(
          navigatorKey: nav, home: const Scaffold(body: Text('home'))));
      unawaited(nav.currentState!
          .push<Macro>(MaterialPageRoute(
              builder: (_) => const MacroEditorScreen(initial: m)))
          .then((v) => result = v));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.delete_outline).first);
      await tester.pumpAndSettle();
      expect(find.text('Ctrl + C'), findsNothing);
      expect(find.text('Step removed'), findsOneWidget);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('Ctrl + C'), findsOneWidget);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Discard changes?'), findsNothing);
      expect(result!.steps.map((s) => s.summary), ['Ctrl + C', 'Type  "hi"']);
    });

    testWidgets('step sheet shows why Done is refused, and scrolls',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(640, 360);
      addTearDown(tester.view.reset);
      await open(tester, (_) => const MacroEditorScreen(initial: null));
      await tester.tap(find.text('Add step'));
      await tester.pumpAndSettle();
      // Landscape phone with the keyboard up.
      tester.view.viewInsets = const FakeViewPadding(bottom: 200);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('Done'));
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.text('Enter a key (e.g. c, f4, enter).'), findsOneWidget);
      expect(find.text('Step'), findsOneWidget); // sheet still open

      await tester.enterText(find.widgetWithText(TextField, 'Key'), 'pgdn');
      await tester.pump();
      expect(find.text('Enter a key (e.g. c, f4, enter).'), findsNothing);
      await tester.ensureVisible(find.text('Done'));
      await tester.tap(find.text('Done'));
      tester.view.viewInsets = FakeViewPadding.zero; // keyboard goes away
      await tester.pumpAndSettle();
      expect(find.text('Step'), findsNothing);
      expect(find.text('Pgdn'), findsOneWidget);
    });
  });

  group('Gamepad', () {
    Future<void> openPad(WidgetTester tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(640, 360);
      addTearDown(tester.view.reset);
      await open(tester, (c) => GamepadScreen(client: c));
    }

    Future<void> closePad(WidgetTester tester) async {
      nav.currentState!.pop();
      await tester.pumpAndSettle();
    }

    Future<void> hw(WidgetTester tester, String type, String key, double v) async {
      await messenger().handlePlatformMessage(
          'xyz.luan/gamepads',
          const StandardMethodCodec().encodeMethodCall(
              MethodCall('onGamepadEvent', {
            'gamepadId': '7',
            'time': 0,
            'type': type,
            'key': key,
            'value': v,
          })),
          (_) {});
      await tester.pump(const Duration(milliseconds: 40));
    }

    List<Object?> capture() => [
          for (final c in volumeCalls)
            if (c.method == 'setPadCapture') c.arguments
        ];

    testWidgets('forwards a physical controller with the plugin key names',
        (tester) async {
      await openPad(tester);
      expect(capture(), [true]);

      await hw(tester, 'button', 'KEYCODE_BUTTON_A', 1.0);
      expect(client.pads.last[0], _a);
      expect(find.textContaining('Controller connected'), findsOneWidget);
      await hw(tester, 'button', 'KEYCODE_BUTTON_A', 0.0);
      expect(client.pads.last[0], 0);

      // The plugin already reports +1 as up for sticks and the hat.
      await hw(tester, 'analog', 'AXIS_Y', 1.0);
      expect(client.pads.last[4], 32767);
      await hw(tester, 'analog', 'AXIS_RZ', -1.0);
      expect(client.pads.last[6], -32767);
      await hw(tester, 'analog', 'AXIS_HAT_Y', 1.0);
      expect(client.pads.last[0], _up);
      await hw(tester, 'analog', 'AXIS_HAT_Y', -1.0);
      expect(client.pads.last[0], _down);
      await hw(tester, 'analog', 'AXIS_HAT_Y', 0.0);
      await hw(tester, 'button', 'KEYCODE_DPAD_LEFT', 1.0);
      expect(client.pads.last[0], _left);
      await hw(tester, 'button', 'KEYCODE_DPAD_LEFT', 0.0);

      // Digital L2 survives an analog trigger event.
      await hw(tester, 'button', 'KEYCODE_BUTTON_L2', 1.0);
      expect(client.pads.last[1], 255);
      await hw(tester, 'analog', 'AXIS_LTRIGGER', 0.0);
      expect(client.pads.last[1], 255);
      await hw(tester, 'button', 'KEYCODE_BUTTON_L2', 0.0);
      expect(client.pads.last[1], 0);

      await closePad(tester);
      expect(capture(), [true, false]);
      // Leaving restores the normal system UI (manual + all bars), not
      // edge-to-edge.
      final ui = platformCalls
          .where((c) => c.method.startsWith('SystemChrome.setEnabledSystemUI'))
          .last;
      expect(ui.method, 'SystemChrome.setEnabledSystemUIOverlays');
      expect(ui.arguments, [
        'SystemUiOverlay.top',
        'SystemUiOverlay.bottom',
      ]);
    });

    testWidgets('reopening during the close animation keeps capture on',
        (tester) async {
      await openPad(tester);
      nav.currentState!.pop();
      await tester.pump(const Duration(milliseconds: 50)); // still animating
      nav.currentState!.push(
          MaterialPageRoute(builder: (_) => GamepadScreen(client: client)));
      await tester.pumpAndSettle();
      // The old screen's dispose ran after the new initState: it must not
      // switch capture (or landscape) back off under the open pad.
      expect(capture(), [true, true]);
      await closePad(tester);
      expect(capture(), [true, true, false]);
    });

    testWidgets('d-pad presses diagonals and rolls between directions',
        (tester) async {
      await openPad(tester);
      final up = tester.getCenter(find.byIcon(Icons.keyboard_arrow_up));
      final right = tester.getCenter(find.byIcon(Icons.keyboard_arrow_right));
      final centre = Offset(up.dx, right.dy);

      final g = await tester.startGesture(centre + const Offset(40, -40));
      await tester.pump(const Duration(milliseconds: 40));
      expect(client.pads.last[0], _up | _right);
      await g.moveTo(centre + const Offset(50, 0));
      await tester.pump(const Duration(milliseconds: 40));
      expect(client.pads.last[0], _right);
      await g.moveTo(centre + const Offset(-50, 5));
      await tester.pump(const Duration(milliseconds: 40));
      expect(client.pads.last[0], _left);
      await g.up();
      await tester.pump(const Duration(milliseconds: 40));
      expect(client.pads.last[0], 0);
      await closePad(tester);
    });

    testWidgets('sticks stay clear of the face buttons and d-pad at 640x360',
        (tester) async {
      await openPad(tester);
      final sticks = find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_AnalogStick');
      expect(sticks, findsNWidgets(2));
      final left = tester.getRect(sticks.at(0));
      final right = tester.getRect(sticks.at(1));
      // The d-pad's touch box is 150 wide around its cross; X is 58 wide.
      final dpadLeft =
          tester.getCenter(find.byIcon(Icons.keyboard_arrow_up)).dx - 75;
      final xLeft = tester.getCenter(find.text('X')).dx - 29;
      expect(left.right, lessThanOrEqualTo(dpadLeft - 8));
      expect(right.right, lessThanOrEqualTo(xLeft - 8));
      await closePad(tester);
    });

    testWidgets('a control still held is re-sent after a reconnect',
        (tester) async {
      await openPad(tester);
      await hw(tester, 'button', 'KEYCODE_BUTTON_A', 1.0);
      expect(client.pads.last[0], _a);
      final before = client.pads.length;
      // The link blips; the PC released everything when it dropped.
      client.emit(ConnState.connecting);
      await tester.pump(const Duration(milliseconds: 40));
      client.emit(ConnState.connected);
      await tester.pump(const Duration(milliseconds: 40));
      expect(client.pads.length, greaterThan(before));
      expect(client.pads.last[0], _a);
      await hw(tester, 'button', 'KEYCODE_BUTTON_A', 0.0);
      await closePad(tester);
    });

    testWidgets('no reply explains a link/server problem, not the driver',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(640, 360);
      addTearDown(tester.view.reset);
      client = FakeClient()..state = ConnState.connected;
      client.padSilent = true;
      await tester.pumpWidget(MaterialApp(
          navigatorKey: nav, home: GamepadScreen(client: client)));
      await tester.pumpAndSettle();
      expect(find.text('The PC didn\'t answer'), findsOneWidget);
      expect(find.text('Gamepad driver not available'), findsNothing);

      client.padSilent = false;
      client.padOk = false;
      client.padError = 'ViGEmBus not installed';
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.text('Gamepad driver not available'), findsOneWidget);
      expect(find.text('ViGEmBus not installed'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('JawnPlay', () {
    late JawnPlayController jp;

    // Spinners never settle, so step through the route transition instead.
    Future<void> step(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    /// Pushes a JawnPlayScreen whose controller runs on the test's fake
    /// clock (holds, countdowns and the moving position all read it).
    Future<void> openJp(WidgetTester tester,
        {bool caps = true,
        bool connected = true,
        bool Function()? autoPresent}) async {
      client = FakeClient();
      if (connected) client.state = ConnState.connected;
      if (caps) client.caps = const {'jp': 1};
      jp = JawnPlayController(client,
          now: () => tester.binding.clock.now(), autoPresent: autoPresent);
      addTearDown(jp.dispose);
      await tester.pumpWidget(MaterialApp(
          navigatorKey: nav, home: const Scaffold(body: Text('home'))));
      nav.currentState!.push(MaterialPageRoute(
          builder: (_) => JawnPlayScreen(client: client, controller: jp)));
      await step(tester);
    }

    Future<void> closeJp(WidgetTester tester) async {
      nav.currentState!.pop();
      await step(tester);
    }

    int polls() => client.jps.where((m) => m['cmd'] == 'state').length;
    int lastPoll() =>
        client.jps.lastWhere((m) => m['cmd'] == 'state')['id'] as int;
    List<String> cmds() => [
          for (final m in client.jps)
            if (m['cmd'] != 'state') m['cmd'] as String
        ];
    Map<String, dynamic> lastCmd() =>
        client.jps.lastWhere((m) => m['cmd'] != 'state');

    // Stream events arrive in a microtask; elapsing (even zero) runs it
    // before the frame, where a bare pump() may only run it afterwards.
    Future<void> reply(WidgetTester tester, Map<String, dynamic> m) async {
      client.jpReply(m);
      await tester.pump(Duration.zero);
    }

    Future<void> answer(WidgetTester tester, Map<String, dynamic> state) =>
        reply(tester,
            {'cmd': 'state', 'id': lastPoll(), 'ok': true, 'state': state});

    Future<void> refuse(WidgetTester tester, String err, [String msg = '']) =>
        reply(tester, {
          'cmd': 'state',
          'id': lastPoll(),
          'ok': false,
          'err': err,
          'msg': msg,
        });

    Map<String, dynamic> snap([Map<String, dynamic> over = const {}]) => {
          'api': 1,
          'ver': '0.6.0',
          'st': 'playing',
          'title': 'Severance',
          'ep': 'S02E05 · Trojan\'s Horse',
          'pos': 754000,
          'dur': 2950000,
          'rate': 1.0,
          'vol': 80,
          'muted': false,
          'fs': false,
          'streaming': false,
          'preparing': false,
          'prev': true,
          'next': true,
          'intro': false,
          'upnext': null,
          'modal': null,
          'cont': null,
          'last_op': null,
          ...over,
        };

    FilledButton button(WidgetTester tester, IconData icon) =>
        tester.widget<FilledButton>(find.ancestor(
            of: find.byIcon(icon), matching: find.byType(FilledButton)));

    testWidgets('an old PC server: update JawnRemote, no polling',
        (tester) async {
      await openJp(tester, caps: false);
      expect(find.text('Update JawnRemote on your PC'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(polls(), 0);

      // The link comes back to an updated server: straight to JawnPlay.
      client.caps = const {'jp': 1};
      client.session++;
      client.emit(ConnState.connected);
      await tester.pump();
      expect(polls(), 1);
      expect(find.text('Connecting to JawnPlay…'), findsOneWidget);
    });

    testWidgets('each status has its screen; Get / Open JawnPlay',
        (tester) async {
      await openJp(tester);
      expect(find.text('Connecting to JawnPlay…'), findsOneWidget);
      expect(polls(), 1);

      await refuse(tester, 'not_installed');
      expect(find.text('JawnPlay isn\'t on this PC'), findsOneWidget);
      await tester.tap(find.text('Get JawnPlay'));
      await tester.pump();
      expect(client.sent, ['launch:https://jawnston.com/jawnplay/']);

      await tester.pump(const Duration(seconds: 1));
      expect(polls(), 2);
      await refuse(tester, 'old');
      expect(find.text('Update JawnPlay to use phone control'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await refuse(tester, 'attention');
      expect(find.text('JawnPlay needs you on the PC'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await refuse(tester, 'starting', 'waiting_qbit');
      expect(find.text('Starting JawnPlay…'), findsOneWidget);
      expect(find.text('Waiting for qBittorrent…'), findsOneWidget);

      await tester.pump(const Duration(seconds: 1));
      await refuse(tester, 'not_running');
      expect(find.text('JawnPlay isn\'t open'), findsOneWidget);
      await tester.tap(find.text('Open JawnPlay'));
      await tester.pump();
      expect(cmds(), ['launch']);
      expect(find.text('Starting JawnPlay…'), findsOneWidget);
      // It hasn't said hello yet: "not running" right after doesn't bounce
      // back to the Open button.
      await tester.pump(const Duration(seconds: 1));
      await refuse(tester, 'not_running');
      expect(find.text('Starting JawnPlay…'), findsOneWidget);

      await tester.pump(const Duration(seconds: 1));
      await answer(
          tester,
          snap({
            'st': 'idle',
            'title': '',
            'ep': '',
            'cont': 'Continue · Severance S02E05 · 12:34',
          }));
      expect(find.text('Nothing playing'), findsOneWidget);
      await tester.tap(find.text('Continue · Severance S02E05 · 12:34'));
      await tester.pump();
      expect(cmds(), ['launch', 'play_continue']);
    });

    testWidgets('Get JawnPlay says when the PC holds it up or can\'t open it',
        (tester) async {
      await openJp(tester);
      client.caps = const {'jp': 1, 'launch': 1};
      await refuse(tester, 'not_installed');
      Future<void> frames() async {
        await tester.pump(Duration.zero); // the reply, then the notice
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      const opening = 'Opening the JawnPlay download page on the PC…';
      const prompt = 'The PC is showing a prompt. Answer it there.';
      const failed = 'Couldn\'t open the download page on the PC.';
      await tester.tap(find.text('Get JawnPlay'));
      await frames();
      expect(find.text(opening), findsOneWidget);
      final id = client.lastLaunchId;

      client.launched(id + 1, LaunchReply.failed); // not this launch
      await frames();
      expect(find.text(failed), findsNothing);

      client.launched(id, LaunchReply.waiting);
      await frames();
      expect(find.text(prompt), findsOneWidget);
      client.launched(id, LaunchReply.failed);
      await frames();
      expect(find.text(failed), findsOneWidget);
      expect(find.text(prompt), findsNothing);

      // Opened, already opening, or the PC too busy: "Opening…" was enough.
      for (final state in [
        LaunchReply.ok,
        LaunchReply.already,
        LaunchReply.busy,
      ]) {
        await tester.pump(const Duration(seconds: 3)); // past the repeat filter
        await refuse(tester, 'not_installed');
        await tester.tap(find.text('Get JawnPlay'));
        await frames();
        expect(find.text(opening), findsOneWidget, reason: state);
        client.launched(client.lastLaunchId, state);
        await frames();
        expect(find.text(opening), findsOneWidget, reason: state);
        expect(find.text(failed), findsNothing, reason: state);
        expect(find.text(prompt), findsNothing, reason: state);
      }
    });

    testWidgets('one poll in flight; stale and late replies are dropped',
        (tester) async {
      await openJp(tester);
      final first = lastPoll();
      await tester.pump(const Duration(seconds: 3));
      expect(polls(), 1, reason: 'never a second poll while one is out');
      // Not the current poll's id: ignored.
      await reply(tester,
          {'cmd': 'state', 'id': first + 100, 'ok': true, 'state': snap()});
      expect(jp.status, JpStatus.checking);

      // 4.5 s without an answer: give up on it and ask again.
      await tester.pump(const Duration(milliseconds: 1600));
      expect(polls(), 2);
      expect(jp.busy, isTrue);
      // The first poll's answer turning up now is stale too.
      await reply(tester,
          {'cmd': 'state', 'id': first, 'ok': true, 'state': snap()});
      expect(jp.status, JpStatus.checking);

      await answer(tester, snap());
      expect(jp.status, JpStatus.ready);
      expect(jp.busy, isFalse);
      expect(find.text('Severance'), findsOneWidget);
      expect(find.text('S02E05 · Trojan\'s Horse'), findsOneWidget);
      // The next poll goes about a second after the answer.
      await tester.pump(const Duration(milliseconds: 900));
      expect(polls(), 2);
      await tester.pump(const Duration(milliseconds: 200));
      expect(polls(), 3);

      // "busy" keeps the last state; three in a row say so.
      for (var i = 0; i < 3; i++) {
        await refuse(tester, 'busy');
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text('The PC is busy. Waiting for JawnPlay…'),
          findsOneWidget);
      expect(find.text('Severance'), findsOneWidget);
      await answer(tester, snap());
      expect(find.text('The PC is busy. Waiting for JawnPlay…'), findsNothing);

      // Link down: no polls, the banner; back up: a poll straight away.
      client.emit(ConnState.connecting);
      await tester.pump();
      final before = polls();
      await tester.pump(const Duration(seconds: 6));
      expect(polls(), before);
      expect(find.text('Reconnecting… taps won\'t reach the PC'),
          findsOneWidget);
      await tester.tap(find.byIcon(Icons.forward_10));
      await tester.pump();
      expect(cmds(), isEmpty);
      client.emit(ConnState.connected);
      await tester.pump();
      expect(polls(), before + 1);

      // Leaving stops polling.
      await closeJp(tester);
      final atClose = polls();
      await tester.pump(const Duration(seconds: 5));
      expect(polls(), atClose);
    });

    testWidgets('seek bar seeks on release; prev/next follow the state',
        (tester) async {
      await openJp(tester);
      await answer(tester,
          snap({'st': 'paused', 'pos': 0, 'dur': 100000, 'prev': false}));
      expect(button(tester, Icons.skip_previous).onPressed, isNull);
      expect(button(tester, Icons.skip_next).onPressed, isNotNull);

      await tester.drag(find.byType(Slider).first, const Offset(100, 0));
      await tester.pump();
      expect(cmds(), ['seek_to'], reason: 'one seek, on release only');
      final ms = lastCmd()['ms'] as int;
      expect(ms, greaterThan(50000));
      expect(jp.position, ms);
      // A poll from before the seek landed doesn't yank the thumb back.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester,
          snap({'st': 'paused', 'pos': 0, 'dur': 100000, 'prev': false}));
      expect(jp.position, ms);

      await tester.tap(find.byIcon(Icons.replay_10));
      await tester.pump();
      expect(lastCmd(), containsPair('ms', -10000));
      expect(jp.position, ms - 10000);

      // A refused command shows why; a PC dialog gets the banner.
      await tester.tap(find.byIcon(Icons.skip_next));
      await tester.pump();
      await reply(tester, {
        'cmd': 'next',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'nothing',
        'msg': '',
      });
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('There\'s no next episode.'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.skip_next));
      await tester.pump();
      await reply(tester, {
        'cmd': 'next',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'dialog',
        'msg': 'Add torrent',
      });
      expect(find.text('JawnPlay has a dialog open on the PC: Add torrent'),
          findsOneWidget);

      // A deferred command that fails later reports via last_op.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'st': 'paused', 'dur': 100000}));
      await tester.tap(find.byIcon(Icons.skip_next));
      await tester.pump();
      await reply(tester, {
        'cmd': 'next',
        'id': lastCmd()['id'],
        'ok': true,
        'queued': true,
        'op': 7,
        'state': snap({'st': 'paused', 'dur': 100000}),
      });
      await tester.pump(const Duration(seconds: 1));
      await answer(
          tester,
          snap({
            'st': 'paused',
            'dur': 100000,
            'last_op': {
              'op': 7,
              'cmd': 'next',
              'ok': false,
              'msg': 'That episode isn\'t downloaded',
            },
          }));
      // The previous snackbar slides out before this one comes in.
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('That episode isn\'t downloaded'), findsOneWidget);
    });

    testWidgets('Watch again plays; play/pause is optimistic, never toggle',
        (tester) async {
      await openJp(tester);
      await answer(tester, snap({'st': 'ended', 'pos': 2950000}));
      await tester.tap(find.text('Watch again'));
      await tester.pump();
      expect(cmds(), ['play']);
      expect(jp.st, 'playing');
      expect(jp.position, 0);
      expect(find.byIcon(Icons.pause), findsOneWidget);

      // libvlc hasn't caught up yet: a poll still saying "ended" is ignored…
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'st': 'ended', 'pos': 2950000}));
      expect(jp.st, 'playing');
      // …for 1.5 s, or until one agrees.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'st': 'paused', 'pos': 1000}));
      expect(jp.st, 'paused');

      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      expect(cmds(), ['play', 'play', 'pause']);
    });

    testWidgets('position moves on its own while playing', (tester) async {
      await openJp(tester);
      await answer(tester, snap({'pos': 10000, 'rate': 1.5}));
      await tester.pump(const Duration(milliseconds: 800));
      expect(jp.position, 10000 + 1200);
      expect(find.text('0:11'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.pause));
      await tester.pump();
      final paused = jp.position;
      await tester.pump(const Duration(milliseconds: 800));
      expect(jp.position, paused);
    });

    testWidgets('volume: one send in flight, the rest merged',
        (tester) async {
      await openJp(tester);
      await answer(tester, snap({'vol': 80}));

      // Rapid +5s: the first goes, the rest pile up until it's answered.
      await tester.tap(find.byIcon(Icons.volume_up));
      await tester.pump();
      jp.volBy(5);
      jp.volBy(5);
      await tester.pump();
      expect(cmds(), ['vol_by']);
      expect(lastCmd()['d'], 5);
      expect(jp.volume, 95);
      expect(find.text('95%'), findsOneWidget);
      await reply(tester,
          {'cmd': 'vol_by', 'id': lastCmd()['id'], 'ok': true});
      expect(cmds(), ['vol_by', 'vol_by']);
      expect(lastCmd()['d'], 10);

      // A slider drag mid-flight: only the latest value, then the final
      // non-quiet one.
      jp.volSet(100, quiet: true);
      jp.volSet(110, quiet: true);
      jp.volSet(120);
      expect(cmds(), ['vol_by', 'vol_by']);
      await reply(tester, {
        'cmd': 'vol_by',
        'id': lastCmd()['id'],
        'ok': true,
        'state': snap({'vol': 95}),
      });
      expect(jp.volume, 120, reason: 'still held while the set is out');
      expect(cmds(), ['vol_by', 'vol_by', 'vol_set']);
      expect(lastCmd(), containsPair('v', 120));
      expect(lastCmd(), containsPair('quiet', false));
      // An older snapshot doesn't undo it.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'vol': 95}));
      expect(jp.volume, 120);
      await reply(tester, {
        'cmd': 'vol_set',
        'id': lastCmd()['id'],
        'ok': true,
        'state': snap({'vol': 120}),
      });
      expect(jp.volume, 120);

      // Mute is explicit, not a toggle.
      await tester.tap(find.byIcon(Icons.volume_mute));
      await tester.pump();
      expect(lastCmd(), containsPair('on', true));
      expect(find.byIcon(Icons.volume_off), findsOneWidget);
    });

    testWidgets('the rocker drives JawnPlay while it answers, then is handed '
        'back', (tester) async {
      final pcVolume = <String>[];
      final hw = HardwareVolume()..onVolume = pcVolume.add;
      Future<void> rocker(String method) async {
        await messenger().handlePlatformMessage(
            'jawnremote/volume',
            const StandardMethodCodec().encodeMethodCall(MethodCall(method)),
            (_) {});
        await tester.pump();
      }

      await openJp(tester);
      await rocker('volumeUp'); // JawnPlay hasn't answered: the PC's volume
      expect(pcVolume, ['up']);
      await answer(tester, snap({'vol': 80}));
      await rocker('volumeDown');
      expect(pcVolume, ['up']);
      expect(cmds(), ['vol_by']);
      expect(lastCmd()['d'], -5);
      expect(jp.volume, 75);

      await closeJp(tester);
      await rocker('volumeDown');
      expect(pcVolume, ['up', 'down']);
      expect(cmds(), ['vol_by']);
      hw.onVolume = null;
    });

    testWidgets('up next counts down in media time; Play now / Cancel',
        (tester) async {
      await openJp(tester);
      const up = {'label': 'S02E06 · Attila', 'left_ms': 8200};
      await answer(tester, snap({'upnext': up}));
      expect(find.text('S02E06 · Attila'), findsOneWidget);
      expect(find.text('Plays in 9 s'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Plays in 8 s'), findsOneWidget);

      // Paused: the countdown stops with the video.
      await answer(tester,
          snap({'st': 'paused', 'upnext': {...up, 'left_ms': 7000}}));
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('Plays in 7 s'), findsOneWidget);

      await tester.tap(find.text('Play now'));
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(cmds(), ['upnext_play', 'upnext_cancel']);
    });

    testWidgets('Skip intro, Up next and Preparing turn up under the '
        'transport, which stays put', (tester) async {
      // A portrait phone: one column.
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(400 * 3, 860 * 3);
      addTearDown(tester.view.reset);
      await openJp(tester);
      await answer(tester, snap());
      final fwd = find.byIcon(Icons.forward_10);
      final seek = find.byType(Slider).first;
      final fwdAt = tester.getRect(fwd);
      final seekAt = tester.getRect(seek);

      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({
        'intro': true,
        'preparing': true,
        'upnext': {'label': 'S02E06 · Attila', 'left_ms': 8200},
      }));
      expect(tester.getRect(fwd), fwdAt);
      expect(tester.getRect(seek), seekAt);
      for (final card in ['Skip intro', 'Preparing stream…', 'UP NEXT']) {
        expect(tester.getRect(find.text(card)).top, greaterThan(fwdAt.bottom),
            reason: card);
      }

      // ... and gone again: still put.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap());
      expect(find.text('Skip intro'), findsNothing);
      expect(tester.getRect(fwd), fwdAt);
    });

    testWidgets('chips, Skip intro and Preparing send their commands',
        (tester) async {
      await openJp(tester);
      await answer(tester, snap({'intro': true, 'preparing': true}));
      await tester.tap(find.text('Skip intro'));
      await tester.pump();
      await tester.tap(find.text('Cancel')); // the stream being prepared
      await tester.pump();
      await tester.ensureVisible(find.text('Subtitles'));
      await tester.tap(find.text('Subtitles'));
      await tester.pump();
      await tester.tap(find.text('Audio'));
      await tester.pump();
      await tester.tap(find.text('Fullscreen'));
      await tester.pump();
      expect(cmds(), [
        'skip_intro',
        'cancel_stream',
        'cycle_sub',
        'cycle_audio',
        'fullscreen',
      ]);
      expect(lastCmd(), containsPair('on', true));
    });

    testWidgets('preparing over a finished episode: its own controls stand down',
        (tester) async {
      await openJp(tester);
      Finder enabled(Finder f) => find.ancestor(
          of: f,
          matching: find.byWidgetPredicate(
              (w) => w is ButtonStyleButton && w.onPressed != null));
      Slider slider() => tester.widget<Slider>(find.byType(Slider).first);

      await answer(
          tester, snap({'st': 'ended', 'pos': 2950000, 'preparing': true}));
      expect(find.text('Cancel'), findsOneWidget); // the stream being prepared
      expect(find.text('Watch again'), findsOneWidget);
      expect(enabled(find.text('Watch again')), findsNothing);
      expect(enabled(find.byIcon(Icons.replay_10)), findsNothing);
      expect(enabled(find.byIcon(Icons.forward_10)), findsNothing);
      expect(slider().onChanged, isNull);
      await tester.tap(find.text('Watch again'), warnIfMissed: false);
      await tester.tap(find.byIcon(Icons.replay_10), warnIfMissed: false);
      await tester.pump();
      expect(cmds(), isEmpty);
      // Cancel still works.
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(cmds(), ['cancel_stream']);

      // Prepared away (or cancelled): the finished episode is usable again.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'st': 'ended', 'pos': 2950000}));
      expect(enabled(find.text('Watch again')), findsOneWidget);
      expect(enabled(find.byIcon(Icons.replay_10)), findsOneWidget);
      expect(slider().onChanged, isNotNull);

      // Preparing over something still playing leaves its controls alone.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'st': 'playing', 'preparing': true}));
      expect(enabled(find.byIcon(Icons.pause)), findsOneWidget);
      expect(enabled(find.byIcon(Icons.forward_10)), findsOneWidget);
      expect(slider().onChanged, isNotNull);
    });

    testWidgets('a launch that fails goes back to Open JawnPlay',
        (tester) async {
      await openJp(tester);
      await refuse(tester, 'not_running');
      await tester.tap(find.text('Open JawnPlay'));
      await tester.pump();
      expect(find.text('Starting JawnPlay…'), findsOneWidget);
      // Found, but it wouldn't start: no 10 s of "Starting…" under a
      // snackbar saying it didn't.
      await reply(tester, {
        'cmd': 'launch',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'error',
        'msg': 'Couldn\'t start JawnPlay',
      });
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('JawnPlay isn\'t open'), findsOneWidget);
      expect(find.text('Couldn\'t start JawnPlay'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await refuse(tester, 'not_running');
      expect(find.text('JawnPlay isn\'t open'), findsOneWidget);

      // Too busy to try: the same.
      await tester.tap(find.text('Open JawnPlay'));
      await tester.pump();
      await reply(tester, {
        'cmd': 'launch',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'busy',
        'msg': '',
      });
      expect(find.text('JawnPlay isn\'t open'), findsOneWidget);

      // A poll saying it is starting (opened on the PC meanwhile) stands.
      await tester.tap(find.text('Open JawnPlay'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await refuse(tester, 'starting', 'launching');
      await reply(tester, {
        'cmd': 'launch',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'expired',
        'msg': '',
      });
      expect(find.text('Starting JawnPlay…'), findsOneWidget);
    });

    testWidgets('a refused seek or Watch again shows the real position at once',
        (tester) async {
      await openJp(tester);
      // Paused, so the position stays put between the steps below.
      await answer(tester, snap({'st': 'paused', 'pos': 720000}));
      jp.seekTo(2700000);
      await tester.pump();
      expect(jp.position, 2700000);
      await reply(tester, {
        'cmd': 'seek_to',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'not_downloaded',
        'msg': 'Only ready up to 31:20',
        'state': snap({'st': 'paused', 'pos': 721000}),
      });
      expect(jp.position, 721000, reason: 'the state the refusal carries');
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Only ready up to 31:20'), findsOneWidget);

      // Refused with no state (the PC was busy): back to the last snapshot.
      jp.seekBy(10000);
      await tester.pump();
      expect(jp.position, 731000);
      await reply(tester, {
        'cmd': 'seek_by',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'busy',
        'msg': '',
      });
      expect(jp.position, 721000);

      // Watch again refused: the position doesn't sit at 0:00 for 1.5 s.
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'st': 'ended', 'pos': 2950000}));
      await tester.tap(find.text('Watch again'));
      await tester.pump();
      expect(jp.position, 0);
      await reply(tester, {
        'cmd': 'play',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'not_ready',
        'msg': '',
        'state': snap({'st': 'ended', 'pos': 2950000}),
      });
      expect(jp.st, 'ended');
      expect(jp.position, 2950000);
    });

    testWidgets('a snapshot from before a volume or seek send keeps its hold',
        (tester) async {
      // Paused throughout, so the position stays put.
      Map<String, dynamic> at(Map<String, dynamic> over) =>
          snap({'st': 'paused', 'pos': 100000, ...over});
      await openJp(tester);
      await answer(tester, at({'vol': 80}));
      await tester.pump(const Duration(seconds: 1)); // poll P goes out
      final p = lastPoll();

      // +5 goes out as A; -5 waits for it. Back at 80 as far as the user is
      // concerned.
      jp.volBy(5);
      jp.volBy(-5);
      expect(cmds(), ['vol_by']);
      final a = lastCmd()['id'];
      expect(jp.volume, 80);
      // P predates A: its 80 only agrees by chance.
      await reply(tester,
          {'cmd': 'state', 'id': p, 'ok': true, 'state': at({'vol': 80})});
      // A's own state (85) mustn't show while the -5 is on its way.
      await reply(tester, {
        'cmd': 'vol_by',
        'id': a,
        'ok': true,
        'state': at({'vol': 85}),
      });
      expect(cmds(), ['vol_by', 'vol_by']);
      expect(lastCmd()['d'], -5);
      expect(jp.volume, 80);
      await reply(tester, {
        'cmd': 'vol_by',
        'id': lastCmd()['id'],
        'ok': true,
        'state': at({'vol': 80}),
      });
      expect(jp.volume, 80);

      // The same for a seek: 50 s goes out, 90 s waits for it.
      await tester.pump(const Duration(seconds: 1));
      final p2 = lastPoll();
      jp.seekTo(50000);
      jp.seekTo(90000);
      final s1 = lastCmd()['id'];
      await reply(tester, {
        'cmd': 'state',
        'id': p2,
        'ok': true,
        'state': at({'pos': 90000}),
      });
      await reply(tester, {
        'cmd': 'seek_to',
        'id': s1,
        'ok': true,
        'state': at({'pos': 50000}),
      });
      expect(lastCmd(), containsPair('ms', 90000));
      expect(jp.position, 90000);
    });

    testWidgets('deferred refusals and unknown commands read sensibly',
        (tester) async {
      await openJp(tester);
      await answer(tester, snap());
      await tester.tap(find.byIcon(Icons.skip_next));
      await tester.pump();
      await reply(tester, {
        'cmd': 'next',
        'id': lastCmd()['id'],
        'ok': true,
        'queued': true,
        'op': 7,
        'state': snap(),
      });
      await tester.pump(const Duration(seconds: 1));
      await answer(
          tester,
          snap({
            'modal': 'Settings',
            'last_op': {
              'op': 7,
              'cmd': 'next',
              'ok': false,
              'err': 'dialog',
              'msg': 'Settings',
            },
          }));
      await tester.pump(const Duration(milliseconds: 100));
      // The banner, and the snackbar saying why the skip didn't happen.
      expect(find.text('JawnPlay has a dialog open on the PC: Settings'),
          findsNWidgets(2));

      // A newer phone asking an older JawnPlay: "Unknown command" alone
      // doesn't say what to do.
      jp.cycleAudio();
      await reply(tester, {
        'cmd': 'cycle_audio',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'unknown_cmd',
        'msg': 'Unknown command',
        'state': snap(),
      });
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Update JawnPlay on the PC to use that.'),
          findsOneWidget);
      expect(find.text('Unknown command'), findsNothing);
    });

    testWidgets('buffering: the position stands still and the header says so',
        (tester) async {
      await openJp(tester);
      await answer(tester, snap({'pos': 1390000, 'buffering': true}));
      await tester.pump(const Duration(milliseconds: 800));
      expect(jp.position, 1390000);
      expect(find.text('BUFFERING'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 200));
      await answer(tester, snap({'pos': 1390000}));
      await tester.pump(const Duration(milliseconds: 800));
      expect(jp.position, 1390800);
      expect(find.text('PLAYING'), findsOneWidget);
    });

    testWidgets('buffering while parked (paused) reads BUFFERING, not over ENDED',
        (tester) async {
      await openJp(tester);
      const up = {'label': 'S02E06 · Attila', 'left_ms': 8200};
      // Not something JawnPlay reports, but ENDED wins: Watch again stays.
      await answer(tester, snap({'st': 'ended', 'buffering': true}));
      expect(find.text('ENDED'), findsOneWidget);
      expect(find.text('BUFFERING'), findsNothing);
      expect(find.text('Watch again'), findsOneWidget);

      // Parked for a reload or waiting for the download: JawnPlay says
      // "paused" with buffering on.
      await tester.pump(const Duration(seconds: 1));
      await answer(
          tester,
          snap({
            'st': 'paused',
            'pos': 1390000,
            'buffering': true,
            'streaming': true,
            'upnext': up,
          }));
      expect(find.text('BUFFERING · STREAMING'), findsOneWidget);
      expect(find.textContaining('PAUSED'), findsNothing);
      expect(find.text('Plays in 9 s'), findsOneWidget);

      // Play retries at once; still stalled, so nothing moves on its own.
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      expect(cmds(), ['play']);
      expect(jp.st, 'playing');
      expect(find.text('BUFFERING · STREAMING'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 800));
      expect(jp.position, 1390000);
      expect(find.text('Plays in 9 s'), findsOneWidget);
    });

    testWidgets('unavailable: restart JawnPlay, no Open button, then it recovers',
        (tester) async {
      const why = 'Phone control couldn\'t start in JawnPlay. Restart '
          'JawnPlay on the PC.';
      Finder card() => find.text('Phone control isn\'t working in JawnPlay');
      await openJp(tester);
      await refuse(tester, 'not_running');
      await tester.tap(find.text('Open JawnPlay'));
      await tester.pump();
      expect(cmds(), ['launch']);
      expect(find.text('Starting JawnPlay…'), findsOneWidget);
      // JawnPlay is open but its phone control didn't start: launch would
      // only bring the window up, so the PC says so at once.
      await reply(tester, {
        'cmd': 'launch',
        'id': lastCmd()['id'],
        'ok': false,
        'err': 'unavailable',
        'msg': why,
      });
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Starting JawnPlay…'), findsNothing);
      expect(card(), findsOneWidget);
      expect(find.text('Restart JawnPlay on the PC.'), findsOneWidget);
      expect(find.text('Open JawnPlay'), findsNothing);
      expect(find.text(why), findsNothing, reason: 'the card says it');

      // Polls keep saying so: that isn't "busy", and polling carries on.
      final before = polls();
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 1));
        expect(polls(), before + i + 1);
        await refuse(tester, 'unavailable', why);
      }
      expect(jp.busy, isFalse);
      expect(find.text('The PC is busy. Waiting for JawnPlay…'), findsNothing);
      expect(card(), findsOneWidget);

      // Restarted on the PC: back by itself.
      await tester.pump(const Duration(seconds: 1));
      await refuse(tester, 'starting', 'launching');
      expect(find.text('Starting JawnPlay…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap());
      expect(find.text('Severance'), findsOneWidget);
    });

    testWidgets('a snapshot from before a mute or play/pause keeps its hold',
        (tester) async {
      List<int> ids(String cmd) => [
            for (final m in client.jps)
              if (m['cmd'] == cmd) m['id'] as int
          ];
      Future<void> ok(int id, String cmd, Map<String, dynamic> state) =>
          reply(tester, {'cmd': cmd, 'id': id, 'ok': true, 'state': state});
      Future<void> busy(int id, String cmd) => reply(tester,
          {'cmd': cmd, 'id': id, 'ok': false, 'err': 'busy', 'msg': ''});

      await openJp(tester);
      await answer(tester, snap({'muted': false}));
      await tester.pump(const Duration(seconds: 1)); // poll P goes out
      final p = lastPoll();

      // Mute, then unmute again before anything answers.
      jp.toggleMute();
      jp.toggleMute();
      final m = ids('mute');
      expect([for (final x in client.jps) if (x['cmd'] == 'mute') x['on']],
          [true, false]);
      expect(jp.muted, isFalse);
      // P predates both: its "unmuted" only agrees by chance.
      await ok(p, 'state', snap({'muted': false}));
      // The first mute's state shows it muted; the unmute is on its way.
      await ok(m[0], 'mute', snap({'muted': true}));
      expect(jp.muted, isFalse);
      expect(find.byIcon(Icons.volume_mute), findsOneWidget);
      // The unmute's own state lags (libvlc applies it a moment later).
      await ok(m[1], 'mute', snap({'muted': true}));
      expect(jp.muted, isFalse);
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'muted': false}));
      expect(jp.muted, isFalse);

      // The same for play/pause: pause, then play again.
      await tester.pump(const Duration(seconds: 1)); // poll P2 goes out
      final p2 = lastPoll();
      jp.playPause();
      jp.playPause();
      expect(cmds().sublist(cmds().length - 2), ['pause', 'play']);
      final pause = ids('pause').last, play = ids('play').last;
      expect(jp.st, 'playing');
      await ok(p2, 'state', snap());
      await ok(pause, 'pause', snap({'st': 'paused'}));
      expect(jp.st, 'playing');
      expect(find.byIcon(Icons.pause), findsOneWidget);
      await ok(play, 'play', snap({'st': 'paused'}));
      expect(jp.st, 'playing');
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap());
      expect(jp.st, 'playing');

      // An earlier command refused: the latest one's hold stands, and no
      // "busy" snackbar, since the newer command is already on its way.
      await tester.pump(const Duration(seconds: 2));
      await answer(tester, snap({'muted': false}));
      jp.toggleMute(); // on
      jp.toggleMute(); // off
      jp.toggleMute(); // on
      final m3 = ids('mute').sublist(2);
      await busy(m3[0], 'mute');
      expect(jp.muted, isTrue);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('The PC is busy. Try that again.'), findsNothing);
      await ok(m3[1], 'mute', snap({'muted': false}));
      expect(jp.muted, isTrue);
      // The latest one refused: its hold goes, and the snapshot shows.
      await busy(m3[2], 'mute');
      expect(jp.muted, isFalse);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('The PC is busy. Try that again.'), findsOneWidget);

      // A refusal that carries state shows it at once.
      jp.playPause(); // pause
      await reply(tester, {
        'cmd': 'pause',
        'id': ids('pause').last,
        'ok': false,
        'err': 'not_ready',
        'msg': '',
        'state': snap({'st': 'idle', 'title': '', 'ep': ''}),
      });
      expect(jp.st, 'idle');
      expect(find.text('Nothing playing'), findsOneWidget);
    });

    testWidgets('a poll sent after a mute settles it, even with no reply',
        (tester) async {
      await openJp(tester);
      await answer(tester, snap({'muted': false}));
      jp.toggleMute(); // its reply never turns up
      expect(jp.muted, isTrue);
      // The next poll went after it on the same first-in-first-out lane, so
      // its snapshot is newer: one that agrees ends the hold…
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'muted': true}));
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'muted': false}));
      expect(jp.muted, isFalse, reason: 'unmuted on the PC meanwhile');

      // …and one that doesn't is ignored only for the usual 1.5 s.
      jp.toggleMute();
      expect(jp.muted, isTrue);
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'muted': false}));
      expect(jp.muted, isTrue);
      await tester.pump(const Duration(seconds: 1));
      await answer(tester, snap({'muted': false}));
      expect(jp.muted, isFalse);
    });

    group('showing it on the TV', () {
      List<Map<String, dynamic>> presents() =>
          [for (final m in client.jps) if (m['cmd'] == 'present') m];
      var op = 0;

      /// JawnPlay takes command [id]: done, or [queued] to run in a moment.
      Future<void> accept(WidgetTester tester, int id, String cmd,
              {bool queued = false, Map<String, dynamic>? state}) =>
          reply(tester, {
            'cmd': cmd,
            'id': id,
            'ok': true,
            if (queued) 'queued': true,
            if (queued) 'op': ++op,
            'state': state ?? snap(),
          });

      /// Taps [f]; the id of what that sent.
      Future<int> press(WidgetTester tester, Finder f) async {
        await tester.ensureVisible(f);
        await tester.tap(f);
        await tester.pump();
        return lastCmd()['id'] as int;
      }

      Future<void> refuseCmd(WidgetTester tester, int id, String cmd,
              String err) =>
          reply(tester,
              {'cmd': cmd, 'id': id, 'ok': false, 'err': err, 'msg': ''});

      /// A poll's snapshot says JawnPlay has run the last queued command
      /// ([cmd]): [ok], or refused with [err] and [msg].
      Future<void> ran(WidgetTester tester, String cmd,
              {bool ok = true,
              String err = '',
              String msg = '',
              Map<String, dynamic>? state}) =>
          answer(tester, {
            ...state ?? snap(),
            'last_op': {
              'op': op,
              'cmd': cmd,
              'ok': ok,
              'msg': msg,
              if (!ok) 'err': err,
            },
          });

      testWidgets('what the phone starts or resumes comes to the front once '
          'JawnPlay takes it', (tester) async {
        await openJp(tester);
        await answer(tester, snap());

        // Another episode: nothing until JawnPlay has run it (queued, then
        // seen done), then to the front, full screen.
        var id = await press(tester, find.byIcon(Icons.skip_next));
        expect(presents(), isEmpty);
        await accept(tester, id, 'next', queued: true);
        await ran(tester, 'next');
        expect(cmds(), ['next', 'present']);
        expect(presents().last, containsPair('fs', true));

        id = await press(tester, find.byIcon(Icons.skip_previous));
        await accept(tester, id, 'prev', queued: true);
        await ran(tester, 'prev');
        expect(cmds().sublist(2), ['prev', 'present']);
        expect(presents().last, containsPair('fs', true));

        // Up next's Play now.
        await tester.pump(const Duration(seconds: 1));
        await answer(
            tester,
            snap({
              'upnext': {'label': 'S02E06 · Attila', 'left_ms': 8200},
            }));
        id = await press(tester, find.text('Play now'));
        await accept(tester, id, 'upnext_play', queued: true);
        await ran(tester, 'upnext_play');
        expect(cmds().sublist(4), ['upnext_play', 'present']);
        expect(presents().last, containsPair('fs', true));

        // Continue watching, from nothing playing.
        const cont = 'Continue · Severance S02E05 · 12:34';
        final idle = snap({'st': 'idle', 'title': '', 'ep': ''});
        await tester.pump(const Duration(seconds: 1));
        await answer(tester, {...idle, 'cont': cont});
        id = await press(tester, find.text(cont));
        await accept(tester, id, 'play_continue', queued: true, state: idle);
        await ran(tester, 'play_continue');
        expect(cmds().sublist(6), ['play_continue', 'present']);
        expect(presents().last, containsPair('fs', true));

        // Watch again starts it over: full screen too.
        await tester.pump(const Duration(seconds: 1));
        await answer(tester, snap({'st': 'ended', 'pos': 2950000}));
        id = await press(tester, find.text('Watch again'));
        await accept(tester, id, 'play', state: snap({'pos': 0}));
        expect(cmds().sublist(8), ['play', 'present']);
        expect(presents().last, containsPair('fs', true));

        // Resuming: to the front as it is, full screen or not.
        await tester.pump(const Duration(seconds: 1));
        await answer(tester, snap({'st': 'paused'}));
        id = await press(tester, find.byIcon(Icons.play_arrow));
        await accept(tester, id, 'play');
        expect(cmds().sublist(10), ['play', 'present']);
        expect(presents().last, containsPair('fs', false));
        expect(presents(), hasLength(6));

        // Pausing, and everything else, leaves the PC's windows alone.
        id = await press(tester, find.byIcon(Icons.pause));
        await accept(tester, id, 'pause', state: snap({'st': 'paused'}));
        id = await press(tester, find.text('Subtitles'));
        await accept(tester, id, 'cycle_sub', state: snap({'st': 'paused'}));
        id = await press(tester, find.text('Fullscreen'));
        await accept(tester, id, 'fullscreen',
            state: snap({'st': 'paused', 'fs': true}));
        expect(presents(), hasLength(6));

        // Refused: nothing comes forward.
        id = await press(tester, find.byIcon(Icons.play_arrow));
        await refuseCmd(tester, id, 'play', 'busy');
        for (final err in ['nothing', 'busy', 'not_downloaded', 'dialog']) {
          jp.next();
          await refuseCmd(tester, lastCmd()['id'] as int, 'next', err);
        }
        jp.playContinue();
        await refuseCmd(tester, lastCmd()['id'] as int, 'play_continue',
            'nothing');
        expect(presents(), hasLength(6));
        expect(cmds().last, 'play_continue');
      });

      testWidgets('never while JawnPlay isn\'t answering', (tester) async {
        await openJp(tester);
        jp.showOnTv(); // no answer yet
        expect(presents(), isEmpty);
        await answer(tester, snap());

        // JawnPlay closed after taking the skip: nothing to bring forward.
        final id = await press(tester, find.byIcon(Icons.skip_next));
        await tester.pump(const Duration(seconds: 1));
        await refuse(tester, 'not_running');
        expect(find.text('JawnPlay isn\'t open'), findsOneWidget);
        await reply(tester,
            {'cmd': 'next', 'id': id, 'ok': true, 'queued': true, 'op': 1});
        jp.showOnTv();
        expect(presents(), isEmpty);
        expect(cmds(), ['next']);

        // The link went down and up before the reply: nothing carries over.
        await tester.pump(const Duration(seconds: 1));
        await answer(tester, snap());
        final id2 = await press(tester, find.byIcon(Icons.skip_next));
        client.emit(ConnState.connecting);
        await tester.pump();
        jp.showOnTv(); // the link is down
        client.emit(ConnState.connected);
        await tester.pump();
        await accept(tester, id2, 'next', queued: true);
        expect(presents(), isEmpty);
        expect(cmds(), ['next', 'next']);
      });

      testWidgets('with the setting off nothing comes forward on its own; Show '
          'on TV still works', (tester) async {
        var on = false;
        await openJp(tester, autoPresent: () => on);
        await answer(tester, snap({'st': 'paused'}));
        var id = await press(tester, find.byIcon(Icons.play_arrow));
        await accept(tester, id, 'play');
        id = await press(tester, find.byIcon(Icons.skip_next));
        await accept(tester, id, 'next', queued: true);
        await ran(tester, 'next');
        expect(presents(), isEmpty);

        await press(tester, find.text('Show on TV'));
        expect(presents(), hasLength(1));
        expect(lastCmd(), containsPair('cmd', 'present'));
        expect(lastCmd(), containsPair('fs', false));

        // Switched on: it applies from the next one.
        on = true;
        jp.prev();
        await accept(tester, lastCmd()['id'] as int, 'prev', queued: true);
        await ran(tester, 'prev');
        expect(presents(), hasLength(2));
        expect(presents().last, containsPair('fs', true));
      });

      testWidgets('the Settings switch: on by default, saved, and followed by '
          'the JawnPlay screen', (tester) async {
        const label = 'Bring JawnPlay to the front when playing from the phone';
        expect(settings.jawnPlayToFront, isTrue);
        await open(tester, (_) => const SettingsScreen());
        await tester.scrollUntilVisible(find.text(label), 100);
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(settings.jawnPlayToFront, isFalse);
        final saved = Settings();
        await saved.load();
        expect(saved.jawnPlayToFront, isFalse);
        nav.currentState!.pop();
        await tester.pumpAndSettle();

        // A JawnPlay screen of the app's own (no controller handed in).
        client.caps = const {'jp': 1};
        nav.currentState!.push(
            MaterialPageRoute(builder: (_) => JawnPlayScreen(client: client)));
        await step(tester);
        await answer(tester, snap());
        var id = await press(tester, find.byIcon(Icons.skip_next));
        await accept(tester, id, 'next', queued: true);
        await ran(tester, 'next');
        expect(presents(), isEmpty);

        await settings.setJawnPlayToFront(true);
        id = await press(tester, find.byIcon(Icons.skip_next));
        await accept(tester, id, 'next', queued: true);
        await ran(tester, 'next');
        expect(presents(), hasLength(1));
        expect(presents().last, containsPair('fs', true));
        nav.currentState!.pop();
        await step(tester);
      });

      testWidgets('a JawnPlay from before present: asked once a link, quietly',
          (tester) async {
        final notes = <String>[];
        await openJp(tester);
        jp.notices.listen(notes.add);
        final old = snap({'ver': '0.5.3'});
        await answer(tester, old);
        expect(find.text('Show on TV'), findsOneWidget);

        jp.next();
        await accept(tester, lastCmd()['id'] as int, 'next',
            queued: true, state: old);
        await ran(tester, 'next', state: old);
        await reply(tester, {
          'cmd': 'present',
          'id': presents().single['id'],
          'ok': false,
          'err': 'unknown_cmd',
          'msg': 'Unknown command',
          'state': old,
        });
        await tester.pump(const Duration(milliseconds: 100));
        expect(notes, isEmpty, reason: 'nobody asked for it');
        expect(find.text('Show on TV'), findsNothing);
        jp.prev();
        await accept(tester, lastCmd()['id'] as int, 'prev',
            queued: true, state: old);
        expect(presents(), hasLength(1));
        await tester.pump(const Duration(seconds: 1));
        await answer(tester, old);
        expect(find.text('Show on TV'), findsNothing);

        // JawnPlay updated meanwhile, same link: worth asking again.
        final updated = snap({'ver': '0.6.0'});
        await tester.pump(const Duration(seconds: 1));
        await answer(tester, updated);
        expect(find.text('Show on TV'), findsOneWidget);
        // Asked for: says what to do, and goes.
        await press(tester, find.text('Show on TV'));
        expect(presents(), hasLength(2));
        await reply(tester, {
          'cmd': 'present',
          'id': presents().last['id'],
          'ok': false,
          'err': 'unknown_cmd',
          'msg': 'Unknown command',
          'state': updated,
        });
        await tester.pump(const Duration(milliseconds: 100));
        expect(notes, ['Update JawnPlay on the PC to use that.']);
        expect(find.text('Update JawnPlay on the PC to use that.'),
            findsOneWidget);
        expect(find.text('Show on TV'), findsNothing);

        // A new link (maybe to an updated PC): asked again.
        client.session++;
        client.emit(ConnState.connected);
        await tester.pump();
        await answer(tester, updated);
        expect(find.text('Show on TV'), findsOneWidget);
        jp.next();
        await accept(tester, lastCmd()['id'] as int, 'next',
            queued: true, state: updated);
        await ran(tester, 'next', state: updated);
        expect(presents(), hasLength(3));
      });

      testWidgets('couldn\'t come to the front: a taskbar hint, once a minute '
          'on its own, always for Show on TV', (tester) async {
        final notes = <String>[];
        await openJp(tester);
        jp.notices.listen(notes.add);
        await answer(tester, snap());
        Future<void> front(Object? front, {bool asked = false}) async {
          if (asked) {
            jp.showOnTv();
          } else {
            jp.next();
            await accept(tester, lastCmd()['id'] as int, 'next', queued: true);
            await ran(tester, 'next');
          }
          await reply(tester, {
            'cmd': 'present',
            'id': presents().last['id'],
            'ok': true,
            'hwnd': 1312,
            'pid': 4242,
            'front': ?front,
            'state': snap(),
          });
        }

        await front(true);
        await front(null); // a PC server that doesn't bring windows forward
        expect(notes, isEmpty);
        await front(false);
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text(JawnPlayController.frontHint), findsOneWidget);
        expect(notes, [JawnPlayController.frontHint]);

        // Not after every episode.
        await tester.pump(const Duration(seconds: 10));
        await front(false);
        await tester.pump(const Duration(seconds: 40));
        await front(false);
        expect(notes, hasLength(1));
        // Show on TV was asked for: it says how that went.
        await front(false, asked: true);
        expect(notes, hasLength(2));
        // Its hint counts toward the minute.
        await tester.pump(const Duration(seconds: 30));
        await front(false);
        expect(notes, hasLength(2));
        await tester.pump(const Duration(seconds: 31));
        await front(false);
        expect(notes, hasLength(3));
        expect(presents(), hasLength(8));
      });

      testWidgets('front:false says why: a locked PC gets its own hint, no '
          'window or a server snag gets none', (tester) async {
        final notes = <String>[];
        await openJp(tester);
        jp.notices.listen(notes.add);
        await answer(tester, snap());
        Future<void> front(String? why, {bool asked = false}) async {
          if (asked) {
            jp.showOnTv();
          } else {
            jp.next();
            await accept(tester, lastCmd()['id'] as int, 'next', queued: true);
            await ran(tester, 'next');
          }
          await reply(tester, {
            'cmd': 'present',
            'id': presents().last['id'],
            'ok': true,
            'hwnd': 1312,
            'pid': 4242,
            'front': false,
            'front_why': ?why,
            'state': snap(),
          });
        }

        // Nothing to click, nothing to say: no JawnPlay window to show (the
        // next poll tells), or the PC's server hit a snag. Not even for Show
        // on TV, and the minute isn't used up.
        await front('gone');
        await front('error');
        await front('gone', asked: true);
        expect(notes, isEmpty);
        await front('locked');
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text(JawnPlayController.lockedHint), findsOneWidget);
        expect(notes, [JawnPlayController.lockedHint]);
        // The same once-a-minute limit as the taskbar hint, shared with it.
        await tester.pump(const Duration(seconds: 10));
        await front('refused');
        await front('locked');
        expect(notes, hasLength(1));
        await tester.pump(const Duration(seconds: 51));
        // An unknown reason reads as refused.
        await front('something_new');
        expect(notes, [
          JawnPlayController.lockedHint,
          JawnPlayController.frontHint,
        ]);
        await front('locked', asked: true);
        expect(notes.last, JawnPlayController.lockedHint);
        expect(notes, hasLength(3));
      });

      testWidgets('a queued command: to the front once JawnPlay has run it, '
          'and not if it failed', (tester) async {
        final notes = <String>[];
        await openJp(tester);
        jp.notices.listen(notes.add);
        await answer(tester, snap());

        // Taken, but it runs on JawnPlay's GUI thread next, which starting a
        // stream can tie up past a present's 1 s expiry: the present waits
        // for a snapshot showing it done, and a poll goes now to fetch one.
        final before = polls();
        var id = await press(tester, find.byIcon(Icons.skip_next));
        await accept(tester, id, 'next', queued: true);
        expect(presents(), isEmpty);
        expect(polls(), before + 1);
        await refuse(tester, 'expired'); // still busy with it
        expect(presents(), isEmpty);
        await tester.pump(const Duration(seconds: 1));
        await ran(tester, 'next');
        expect(presents(), hasLength(1));
        expect(presents().last, containsPair('fs', true));
        // Later snapshots still say so: not again.
        await tester.pump(const Duration(seconds: 1));
        await ran(tester, 'next');
        expect(presents(), hasLength(1));

        // It didn't go through: nothing comes forward (no full screen for
        // what was on before), and the phone says why.
        id = await press(tester, find.byIcon(Icons.skip_next));
        await accept(tester, id, 'next', queued: true);
        await ran(tester, 'next',
            ok: false,
            err: 'not_downloaded',
            msg: 'Episode still downloading: 40%');
        await tester.pump(const Duration(milliseconds: 100));
        expect(presents(), hasLength(1));
        expect(notes, ['Episode still downloading: 40%']);

        // Two in a row, the first's outcome never reported (the second's
        // took its place): both have run, so one present for them.
        id = await press(tester, find.byIcon(Icons.skip_next));
        final id2 = await press(tester, find.byIcon(Icons.skip_previous));
        await accept(tester, id, 'next', queued: true); // a poll goes
        await accept(tester, id2, 'prev', queued: true);
        expect(presents(), hasLength(1));
        await ran(tester, 'prev');
        expect(presents(), hasLength(2));
        expect(presents().last, containsPair('fs', true));

        // A present that never ran (expired behind something else, or the
        // PC's server gave up waiting) goes once more, quietly.
        await reply(tester, {
          'cmd': 'present',
          'id': presents().last['id'],
          'ok': false,
          'err': 'expired',
          'msg': 'Request expired',
        });
        expect(presents(), hasLength(3));
        expect(presents().last, containsPair('fs', true));
        await reply(tester, {
          'cmd': 'present',
          'id': presents().last['id'],
          'ok': false,
          'err': 'busy',
          'msg': '',
        });
        await tester.pump(const Duration(milliseconds: 100));
        expect(presents(), hasLength(3));
        expect(notes, hasLength(1));
      });

      testWidgets('the screen hidden: nothing to poll with, so the present '
          'goes without waiting', (tester) async {
        await openJp(tester);
        await answer(tester, snap());

        // Hidden after JawnPlay took it: the present waiting on its outcome
        // goes now (JawnPlay still runs it after the command).
        var id = await press(tester, find.byIcon(Icons.skip_next));
        await accept(tester, id, 'next', queued: true);
        expect(presents(), isEmpty);
        jp.stop();
        expect(presents(), hasLength(1));
        expect(presents().last, containsPair('fs', true));

        // Hidden before JawnPlay's reply: it goes with the reply, rather
        // than whenever the screen is next seen.
        jp.start();
        await answer(tester, snap());
        id = await press(tester, find.byIcon(Icons.skip_previous));
        jp.stop();
        await accept(tester, id, 'prev', queued: true);
        expect(presents(), hasLength(2));
        jp.start();
        await ran(tester, 'prev');
        expect(presents(), hasLength(2));
      });

      testWidgets('Show on TV with nothing playing, and while a stream '
          'prepares', (tester) async {
        await openJp(tester);
        final idle = snap({'st': 'idle', 'title': '', 'ep': ''});
        await answer(tester, idle);
        expect(find.text('Nothing playing'), findsOneWidget);
        await press(tester, find.text('Show on TV'));
        expect(presents(), hasLength(1));
        expect(presents().last, containsPair('fs', false));

        const cont = 'Continue · Severance S02E05 · 12:34';
        await tester.pump(const Duration(seconds: 1));
        await answer(tester, {...idle, 'preparing': true, 'cont': cont});
        expect(find.text('Preparing stream…'), findsOneWidget);
        expect(find.text(cont), findsOneWidget);
        await press(tester, find.text('Show on TV'));
        expect(presents(), hasLength(2));
        expect(presents().last, containsPair('fs', false));
      });
    });

    testWidgets('landscape and small portrait phones: nothing overflows',
        (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(800 * 3, 360 * 3);
      tester.view.padding = const FakeViewPadding(top: 24 * 3);
      addTearDown(tester.view.reset);
      await openJp(tester);
      await answer(
          tester,
          snap({
            'title': 'A very long movie title that goes on and on and on',
            'streaming': true,
            'intro': true,
            'preparing': true,
            'modal': 'Add torrent',
            'upnext': {'label': 'S02E06 · Attila', 'left_ms': 8200},
          }));
      client.emit(ConnState.connecting); // and the link-down banner
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('JawnPlay has a dialog open on the PC: Add torrent'),
          findsOneWidget);

      tester.view.physicalSize = const Size(320 * 3, 568 * 3);
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Fullscreen'));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });
}
