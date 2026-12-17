import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jawnremote/app_scope.dart';
import 'package:jawnremote/models/host.dart';
import 'package:jawnremote/screens/connect_screen.dart';
import 'package:jawnremote/screens/jawnplay_screen.dart';
import 'package:jawnremote/screens/presentation_screen.dart';
import 'package:jawnremote/screens/remote_screen.dart';
import 'package:jawnremote/services/click_modifiers.dart';
import 'package:jawnremote/services/discovery.dart';
import 'package:jawnremote/services/file_transfer.dart';
import 'package:jawnremote/services/remote_client.dart';
import 'package:jawnremote/services/settings.dart';
import 'package:jawnremote/widgets/keyboard_bar.dart';
import 'package:jawnremote/widgets/trackpad.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A RemoteClient that never touches the network: tests drive its state and
/// read back what the UI sent.
class FakeClient extends RemoteClient {
  final List<String> sent = [];
  final List<String> connects = [];
  int disconnects = 0;
  String fakePin = '';
  bool reconnecting = false;
  bool strugglingNow = false;

  @override
  String get pin => fakePin;
  @override
  bool get isReconnecting => reconnecting && state == ConnState.connecting;
  @override
  bool get struggling => strugglingNow && state == ConnState.connecting;

  void emit(ConnState s) {
    state = s;
    notifyListeners();
  }

  @override
  Future<void> connect(String host, int port, String pin) async {
    connects.add('$host:$port/$pin');
    fakePin = pin;
    authError = '';
    emit(ConnState.connecting);
  }

  @override
  void disconnect() {
    disconnects++;
    super.disconnect();
  }

  @override
  void key(String k, [List<String> mods = const []]) =>
      sent.add(mods.isEmpty ? 'key:$k' : 'key:${[...mods, k].join('+')}');
  @override
  void text(String s) => sent.add('text:$s');
  @override
  void click([String b = 'left']) {
    sent.add('click:$b');
    log.add('click:$b');
    super.click(b); // no socket: only bumps caretMoved
  }
  @override
  void scroll(int dy, [int dx = 0]) => sent.add('scroll:$dy,$dx');
  // Pointer motion, apart from [sent]: 'm:dx,dy' relative, 'x:dx,dy' exact
  // (exact ones also in [exact], unrounded). [log] has both, in order.
  final List<String> moves = [];
  final List<Offset> exact = [];
  final List<String> log = [];
  @override
  void move(int dx, int dy) {
    moves.add('m:$dx,$dy');
    log.add('m:$dx,$dy');
  }

  @override
  void moveExact(double dx, double dy) {
    final e = 'x:${dx.toStringAsFixed(2)},${dy.toStringAsFixed(2)}';
    moves.add(e);
    exact.add(Offset(dx, dy));
    log.add(e);
  }

  @override
  void mouseDown([String b = 'left']) {
    sent.add('down:$b');
    super.mouseDown(b);
  }

  @override
  void mouseUp([String b = 'left']) => sent.add('up:$b');
  @override
  void keyDown(String k) => sent.add('kd:$k');
  @override
  void keyUp(String k) => sent.add('ku:$k');
}

class FakeDiscovery extends Discovery {
  final _ctl = StreamController<DiscoveredServer>.broadcast();
  @override
  Stream<DiscoveredServer> get stream => _ctl.stream;
  @override
  Future<void> start({int port = 8770}) async {}
  @override
  Future<void> stop() async {}
  void add(DiscoveredServer s) => _ctl.add(s);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const volume = MethodChannel('jawnremote/volume');
  final volumeCalls = <MethodCall>[];

  late Settings settings;
  late FakeClient client;
  late FakeDiscovery discovery;
  final nav = GlobalKey<NavigatorState>();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    settings = Settings();
    await settings.load();
    client = FakeClient();
    discovery = FakeDiscovery();
    volumeCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(volume, (call) async {
      volumeCalls.add(call);
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(volume, null);
  });

  Future<void> pumpApp(WidgetTester tester, Widget home) async {
    await tester.pumpWidget(AppScope(
      settings: settings,
      client: client,
      discovery: discovery,
      fileTransfer: FileTransfer(client),
      child: MaterialApp(navigatorKey: nav, home: home),
    ));
  }

  /// Like pumpAndSettle, but the connecting/searching spinners never settle.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  const desk = RemoteHost(
      name: 'Desk', ip: '10.0.0.5', pin: '1111', mac: 'AA:BB:CC:DD:EE:FF');

  /// Pushes a RemoteScreen over a blank home page (so it can be popped).
  Future<void> openRemote(WidgetTester tester,
      {RemoteHost host = desk}) async {
    await pumpApp(tester, const Scaffold(body: Text('home')));
    nav.currentState!
        .push(MaterialPageRoute(builder: (_) => RemoteScreen(host: host)));
    await settle(tester);
  }

  group('RemoteScreen', () {
    testWidgets('wrong PIN -> re-enter (keyboard submit) saves the new PIN',
        (tester) async {
      await openRemote(tester);
      expect(client.connects, ['10.0.0.5:8770/1111']);
      client.serverName = 'DESKTOP-X';
      client.emit(ConnState.connected);
      await settle(tester);
      expect(settings.hosts.single.pin, '1111');

      // The PC's PIN changed: a reconnect is refused.
      client.authError = 'bad_pin';
      client.emit(ConnState.authFailed);
      await settle(tester);
      expect(find.text('Wrong PIN'), findsOneWidget);
      await tester.tap(find.text('Re-enter PIN'));
      await settle(tester);
      final field = find.descendant(
          of: find.byType(AlertDialog), matching: find.byType(TextField));
      expect(tester.widget<TextField>(field).controller!.text, '1111');
      await tester.enterText(field, ' 2222 ');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await settle(tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(client.connects.last, '10.0.0.5:8770/2222');

      client.emit(ConnState.connected);
      await settle(tester);
      expect(settings.hosts.single.pin, '2222');
      expect(settings.hosts.single.name, 'DESKTOP-X');
    });

    testWidgets('lockout shows Too many tries + Try again with the same PIN',
        (tester) async {
      await openRemote(tester);
      client.authError = 'locked';
      client.emit(ConnState.authFailed);
      await settle(tester);
      expect(find.text('Too many tries'), findsOneWidget);
      expect(find.text('Wrong PIN'), findsNothing);
      expect(find.text('Re-enter PIN'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      await tester.pump();
      expect(client.connects.last, '10.0.0.5:8770/1111');
    });

    testWidgets('struggling first connect explains and offers Wake PC',
        (tester) async {
      await openRemote(tester);
      expect(find.text('Connecting…'), findsOneWidget);
      client.lastError = 'Connection refused — is the server running?';
      client.strugglingNow = true;
      client.emit(ConnState.connecting);
      await tester.pump();
      expect(find.text('Can\'t reach Desk'), findsOneWidget);
      expect(
          find.text('Connection refused — is the server running?\n'
              'Still trying 10.0.0.5:8770…'),
          findsOneWidget);
      expect(find.text('Wake PC'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });

    testWidgets('error Retry reconnects with the PIN in use', (tester) async {
      await openRemote(tester);
      client.lastError = 'Invalid port.';
      client.emit(ConnState.error);
      await tester.pump();
      await tester.tap(find.text('Retry'));
      await tester.pump();
      expect(client.connects.last, '10.0.0.5:8770/1111');
    });

    testWidgets('back needs a second press while connected; arrow leaves',
        (tester) async {
      await openRemote(tester);
      client.emit(ConnState.connected);
      await settle(tester);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(RemoteScreen), findsOneWidget);
      expect(find.text('Press back again to disconnect'), findsOneWidget);
      expect(client.disconnects, 0);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(RemoteScreen), findsNothing);
      expect(client.disconnects, 1);

      // The app-bar arrow is deliberate: one tap.
      nav.currentState!.push(
          MaterialPageRoute(builder: (_) => const RemoteScreen(host: desk)));
      await settle(tester);
      client.emit(ConnState.connected);
      await settle(tester);
      await tester.tap(find.byType(BackButton));
      await settle(tester);
      expect(find.byType(RemoteScreen), findsNothing);
    });

    testWidgets('the back hint does not follow you to the host list',
        (tester) async {
      await openRemote(tester);
      client.emit(ConnState.connected);
      await settle(tester);
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Press back again to disconnect'), findsOneWidget);
      await tester.tap(find.byType(BackButton)); // left with the arrow instead
      await settle(tester);
      expect(find.text('home'), findsOneWidget);
      expect(find.text('Press back again to disconnect'), findsNothing);
    });

    testWidgets('landscape: lockout screen scrolls instead of clipping',
        (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(800 * 3, 360 * 3);
      tester.view.padding = const FakeViewPadding(top: 24 * 3);
      addTearDown(tester.view.reset);
      await openRemote(tester);
      client.authError = 'locked';
      client.emit(ConnState.authFailed);
      await settle(tester);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Re-enter PIN'));
      await tester.tap(find.text('Re-enter PIN'));
      await settle(tester);
      expect(find.byType(AlertDialog), findsOneWidget);
    });

    testWidgets('back leaves at once while not connected', (tester) async {
      await openRemote(tester);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(RemoteScreen), findsNothing);
    });

    testWidgets('keep screen on follows the setting and clears on exit',
        (tester) async {
      await openRemote(tester);
      List<Object?> keepOn() => [
            for (final c in volumeCalls)
              if (c.method == 'setKeepScreenOn') c.arguments
          ];
      expect(keepOn(), [true]);
      await settings.setKeepScreenOn(false);
      await tester.pump();
      expect(keepOn(), [true, false]);
      await settings.setKeepScreenOn(true);
      await tester.pump();
      nav.currentState!.pop();
      await settle(tester);
      expect(keepOn(), [true, false, true, false]);
    });

    testWidgets('opening a PC during the close animation keeps its session',
        (tester) async {
      await openRemote(tester);
      List<Object?> keepOn() => [
            for (final c in volumeCalls)
              if (c.method == 'setKeepScreenOn') c.arguments
          ];
      nav.currentState!.pop();
      await tester.pump(const Duration(milliseconds: 50)); // mid-transition
      nav.currentState!.push(MaterialPageRoute(
          builder: (_) => const RemoteScreen(
              host: RemoteHost(name: 'Other', ip: '10.0.0.6', pin: '2222'))));
      await settle(tester); // the first screen is disposed in here
      expect(client.connects.last, '10.0.0.6:8770/2222');
      expect(client.disconnects, 0);
      expect(keepOn().last, true);
      nav.currentState!.pop();
      await settle(tester);
      expect(client.disconnects, 1);
      expect(keepOn().last, false);
    });

    testWidgets('hiding Keyboard in Settings closes its open panel',
        (tester) async {
      await openRemote(tester);
      client.emit(ConnState.connected);
      await settle(tester);
      await tester.tap(find.text('Keyboard'));
      await settle(tester);
      expect(find.byType(KeyboardBar), findsOneWidget);
      await settings.setFeatureVisible('keyboard', false);
      await settle(tester);
      expect(find.byType(KeyboardBar), findsNothing);
    });

    testWidgets('small phone + soft keyboard: panels cap, trackpad keeps room',
        (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(360 * 3, 800 * 3);
      tester.view.padding = const FakeViewPadding(top: 24 * 3, bottom: 48 * 3);
      addTearDown(tester.view.reset);
      await openRemote(tester);
      client.emit(ConnState.connected);
      await settle(tester);
      await tester.tap(find.text('Media'));
      await settle(tester);
      await tester.tap(find.text('Keyboard'));
      await settle(tester);
      // The IME comes up (and the nav-bar inset goes under it).
      tester.view.viewInsets = const FakeViewPadding(bottom: 290 * 3);
      tester.view.padding = const FakeViewPadding(top: 24 * 3);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byType(Trackpad)).height, greaterThan(120));

      // Without the IME the mouse buttons clear the nav bar (SafeArea).
      tester.view.viewInsets = FakeViewPadding.zero;
      tester.view.padding = const FakeViewPadding(top: 24 * 3, bottom: 48 * 3);
      await tester.tap(find.text('Keyboard'));
      await tester.tap(find.text('Media'));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(tester.getBottomLeft(find.text('Left')).dy, lessThan(800 - 48));
    });

    testWidgets('special keys fold away while the phone keyboard is up',
        (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(360 * 3, 800 * 3);
      addTearDown(tester.view.reset);
      await openRemote(tester);
      client.emit(ConnState.connected);
      await settle(tester);
      await tester.tap(find.text('Media'));
      await tester.tap(find.text('Keyboard'));
      await settle(tester);
      expect(find.text('F1'), findsOneWidget);
      expect(find.text('Ctrl'), findsOneWidget);

      tester.view.viewInsets = const FakeViewPadding(bottom: 300 * 3);
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('F1'), findsNothing);
      expect(find.text('Ctrl'), findsNothing);
      expect(find.text('Copy'), findsNothing);
      // The field stays in view (the media row is what scrolls away).
      final field = tester.getRect(find.byType(TextField));
      expect(field.bottom, lessThanOrEqualTo(800 - 300));
      expect(field.top, greaterThan(tester.getRect(find.byType(Trackpad)).bottom - 1));

      tester.view.viewInsets = FakeViewPadding.zero; // keyboard dismissed
      await settle(tester);
      expect(find.text('F1'), findsOneWidget);
    });

    testWidgets('the feature bar sits along the bottom and stays put',
        (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(400 * 3, 860 * 3);
      tester.view.padding = const FakeViewPadding(top: 24 * 3, bottom: 48 * 3);
      addTearDown(tester.view.reset);
      await openRemote(tester);
      client.emit(ConnState.connected);
      await settle(tester);
      final media = find.text('Media');
      final at = tester.getRect(media);
      // To within a hair: the label turns bold (and rescales) while active.
      void stays() {
        final now = tester.getRect(media);
        expect(now.top, moreOrLessEquals(at.top, epsilon: 0.5));
        expect(now.left, moreOrLessEquals(at.left, epsilon: 0.5));
      }

      // Under the trackpad and the mouse buttons, clear of the nav bar.
      expect(at.top, greaterThan(tester.getRect(find.byType(Trackpad)).bottom));
      expect(at.top, greaterThan(tester.getRect(find.text('Left')).bottom));
      expect(at.bottom, lessThan(860 - 48));
      expect(at.bottom, greaterThan(860 - 48 - 72));
      // Its panels open above it: it doesn't move under the thumb.
      await tester.tap(media);
      await settle(tester);
      await tester.tap(find.text('Keyboard'));
      await settle(tester);
      stays();
      expect(tester.getRect(find.byType(TextField)).bottom, lessThan(at.top));
      expect(tester.getRect(find.byIcon(Icons.skip_next)).bottom,
          lessThan(at.top));
      await tester.tap(find.text('Keyboard'));
      await tester.tap(media);
      await settle(tester);
      stays();
      expect(tester.takeException(), isNull);
    });

    testWidgets('the JawnPlay button opens the JawnPlay remote',
        (tester) async {
      await openRemote(tester);
      client.emit(ConnState.connected);
      await settle(tester);
      await tester.tap(find.text('JawnPlay'));
      await settle(tester);
      expect(find.byType(JawnPlayScreen), findsOneWidget);
      // This PC's server predates the JawnPlay relay (no caps.jp).
      expect(find.text('Update JawnRemote on your PC'), findsOneWidget);
      nav.currentState!.pop();
      await settle(tester);
      expect(find.byType(JawnPlayScreen), findsNothing);
      expect(find.byType(RemoteScreen), findsOneWidget);
    });

    testWidgets('the Swipe typing setting reaches the text field',
        (tester) async {
      await openRemote(tester);
      client.emit(ConnState.connected);
      await settle(tester);
      await tester.tap(find.text('Keyboard'));
      await settle(tester);
      TextField field() => tester.widget<TextField>(find.byType(TextField));
      expect(field().enableSuggestions, isTrue);
      expect(field().autocorrect, isTrue);
      await settings.setKeyboardSuggestions(false);
      await settle(tester);
      expect(field().enableSuggestions, isFalse);
      expect(field().autocorrect, isFalse);
    });
  });

  group('KeyboardBar', () {
    Future<void> pumpBar(WidgetTester tester,
        {ValueNotifier<bool>? ime}) async {
      ime ??= ValueNotifier(false);
      await pumpApp(
          tester,
          Scaffold(
              body: Align(
                  alignment: Alignment.bottomCenter,
                  child: ValueListenableBuilder<bool>(
                      valueListenable: ime,
                      builder: (_, up, _) =>
                          KeyboardBar(client: client, imeVisible: up)))));
      await settle(tester);
    }

    String fieldText(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField)).controller!.text;

    testWidgets('phone-keyboard rewrites replay from the first changed letter',
        (tester) async {
      await pumpBar(tester);
      final field = find.byType(TextField);
      // A swiped word arrives whole...
      await tester.enterText(field, 'hello');
      // ...then the user picks another suggestion for it.
      await tester.enterText(field, 'hallo');
      // Autocorrect on space rewrites the next word.
      await tester.enterText(field, 'hallo teh');
      await tester.enterText(field, 'hallo the ');
      // A whole word deleted at once.
      await tester.enterText(field, 'hallo ');
      expect(client.sent, [
        'text:hello',
        ...List.filled(4, 'key:backspace'),
        'text:allo',
        'text: teh',
        'key:backspace',
        'key:backspace',
        'text:he ',
        ...List.filled(4, 'key:backspace'),
      ]);
    });

    testWidgets('emoji are replaced whole, never half a surrogate pair',
        (tester) async {
      await pumpBar(tester);
      final field = find.byType(TextField);
      await tester.enterText(field, 'a😀');
      await tester.enterText(field, 'a😁');
      await tester.enterText(field, 'a');
      expect(client.sent, [
        'text:a😀',
        'key:backspace',
        'text:😁',
        'key:backspace',
      ]);
    });

    testWidgets('a click on the PC drops the typing context', (tester) async {
      await pumpBar(tester);
      final field = find.byType(TextField);
      await tester.enterText(field, 'teh');
      client.click(); // e.g. a trackpad tap: the PC caret may have moved
      await tester.pump();
      expect(fieldText(tester), '');
      // Autocorrect can no longer backspace over text at the new caret.
      await tester.enterText(field, 'the ');
      expect(client.sent, ['text:teh', 'click:left', 'text:the ']);
    });

    testWidgets('a long field is cut back between words', (tester) async {
      await pumpBar(tester);
      final field = find.byType(TextField);
      final long = List.filled(20, 'word').join(' '); // 99 chars
      await tester.enterText(field, long);
      await tester.enterText(field, '$long $long');
      final kept = fieldText(tester);
      expect(kept.length, lessThan(60));
      expect(kept, startsWith(' '));
      expect('$long $long', endsWith(kept));
      client.sent.clear();
      await tester.enterText(field, '${kept}x');
      expect(client.sent, ['text:x']);
    });

    testWidgets('hardware arrows and Ctrl shortcuts go to the PC',
        (tester) async {
      await pumpBar(tester);
      await tester.enterText(find.byType(TextField), 'ab');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      expect(fieldText(tester), ''); // the PC caret moved
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(client.sent, ['text:ab', 'key:left', 'key:ctrl+c']);
    });

    testWidgets('with the phone keyboard up only the field shows',
        (tester) async {
      final ime = ValueNotifier(false);
      await pumpBar(tester, ime: ime);
      await tester.tap(find.text('Ctrl'));
      await tester.pump();
      ime.value = true;
      await tester.pump();
      expect(find.text('Esc'), findsNothing);
      expect(find.text('Ctrl'), findsNothing);
      // The armed modifier is still shown, and still applies.
      expect(find.text('Ctrl+'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'l');
      await tester.pump();
      expect(client.sent, ['key:ctrl+l']);
      expect(find.text('Ctrl+'), findsNothing);
      expect(fieldText(tester), '');
    });

    testWidgets('empty-field Backspace key event reaches the PC',
        (tester) async {
      await pumpBar(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      expect(client.sent, ['key:backspace']);
      // Sticky modifiers apply too, then disarm.
      await tester.tap(find.text('Ctrl'));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      expect(client.sent,
          ['key:backspace', 'key:ctrl+backspace', 'key:backspace']);
    });

    testWidgets('sticky modifiers combine with Enter and Backspace',
        (tester) async {
      await pumpBar(tester);
      final field = find.byType(TextField);
      await tester.enterText(field, 'ab');
      expect(client.sent, ['text:ab']);

      await tester.tap(find.text('Ctrl'));
      await tester.pump();
      expect(fieldText(tester), ''); // arming a modifier starts fresh
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace); // Ctrl+Backspace
      await tester.tap(find.text('Shift'));
      await tester.pump();
      await tester.enterText(field, '\n'); // Shift+Enter
      await tester.tap(find.text('Ctrl'));
      await tester.pump();
      await tester.enterText(field, 'V'); // Ctrl+V, whatever the case
      expect(fieldText(tester), ''); // the shortcut's key isn't kept
      await tester.enterText(field, 'x'); // modifiers are disarmed again
      expect(client.sent, [
        'text:ab',
        'key:ctrl+backspace',
        'key:shift+enter',
        'key:ctrl+v',
        'text:x',
      ]);
    });
  });

  group('Click modifiers', () {
    testWidgets('Shift for the next click, then it lets go', (tester) async {
      await openRemote(tester);
      client.caps = {'hold': 1};
      client.emit(ConnState.connected);
      await settle(tester);
      client.sent.clear();
      await tester.tap(find.text('Shift'));
      await tester.pump();
      expect(client.sent, ['kd:shift']);
      await tester.tap(find.text('Left'));
      await tester.pump();
      expect(client.sent, ['kd:shift', 'click:left', 'ku:shift']);

      // Tapped twice quickly: kept down (a lock shows) across clicks.
      client.sent.clear();
      await tester.tap(find.text('Shift'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('Shift'));
      await tester.pump();
      expect(find.byIcon(Icons.lock), findsOneWidget);
      await tester.tap(find.text('Left'));
      await tester.tap(find.text('Right'));
      await tester.pump();
      expect(client.sent, ['kd:shift', 'click:left', 'click:right']);
      await tester.tap(find.text('Shift')); // off again
      await tester.pump();
      expect(client.sent.last, 'ku:shift');
      expect(find.byIcon(Icons.lock), findsNothing);

      // A long press locks too.
      await tester.longPress(find.text('Ctrl'));
      await tester.pump();
      expect(client.sent.last, 'kd:ctrl');
      expect(find.byIcon(Icons.lock), findsOneWidget);

      // Leaving the remote lets go of it on the PC.
      nav.currentState!.pop();
      await settle(tester);
      expect(client.sent.last, 'ku:ctrl');
    });

    testWidgets('no modifier row for a server that cannot hold keys',
        (tester) async {
      await openRemote(tester);
      client.emit(ConnState.connected); // caps: none
      await settle(tester);
      expect(find.text('Left'), findsOneWidget);
      expect(find.text('Shift'), findsNothing);

      client.caps = {'hold': 1};
      client.emit(ConnState.connected);
      await settle(tester);
      expect(find.text('Shift'), findsOneWidget);
      await settings.setClickModifiers(false);
      await settle(tester);
      expect(find.text('Shift'), findsNothing);
    });

    test('a dropped link shows held modifiers off (the PC let go itself)',
        () {
      client.state = ConnState.connected;
      final mods = ClickModifiers(client);
      mods.tap('alt');
      expect(client.sent, ['kd:alt']);
      expect(mods.of('alt'), ModLatch.once);
      client.emit(ConnState.connecting);
      expect(mods.of('alt'), ModLatch.off);
      expect(client.sent, ['kd:alt'], reason: 'no key-up sent into the void');
      mods.dispose();
    });
  });

  group('Trackpad', () {
    Future<void> pumpPad(WidgetTester tester) async {
      await pumpApp(
          tester,
          Scaffold(
              body: Trackpad(client: client, settings: settings)));
    }

    testWidgets('horizontal scroll goes the same way as vertical',
        (tester) async {
      await pumpPad(tester);
      Future<List<String>> drag(Offset by) async {
        client.sent.clear();
        final a = await tester.startGesture(const Offset(100, 300), pointer: 1);
        final b = await tester.startGesture(const Offset(160, 300), pointer: 2);
        for (var i = 0; i < 4; i++) {
          await a.moveBy(by);
          await b.moveBy(by);
        }
        await a.up();
        await b.up();
        await tester.pump(const Duration(milliseconds: 400));
        return List.of(client.sent);
      }

      // Traditional: fingers right -> scroll right (+HWHEEL), like fingers
      // down -> scroll down (-WHEEL).
      final right = await drag(const Offset(10, 0));
      expect(right, isNotEmpty);
      expect(right.every((e) => RegExp(r'^scroll:0,\d+$').hasMatch(e)), isTrue,
          reason: '$right');
      final down = await drag(const Offset(0, 10));
      expect(down.every((e) => RegExp(r'^scroll:-\d+,0$').hasMatch(e)), isTrue,
          reason: '$down');

      await settings.setNaturalScroll(true);
      final natural = await drag(const Offset(10, 0));
      expect(
          natural.every((e) => RegExp(r'^scroll:0,-\d+$').hasMatch(e)), isTrue,
          reason: '$natural');
    });

    testWidgets('lifting one of three fingers is not a scroll; tap = middle',
        (tester) async {
      await pumpPad(tester);
      final a = await tester.startGesture(const Offset(100, 300), pointer: 1);
      final b = await tester.startGesture(const Offset(160, 300), pointer: 2);
      final c = await tester.startGesture(const Offset(130, 360), pointer: 3);
      await c.up();
      await a.moveBy(const Offset(1, 0)); // jitter on a remaining finger
      await b.moveBy(const Offset(0, 1));
      await a.up();
      await b.up();
      await tester.pump(const Duration(milliseconds: 400));
      // Jitter may scroll a hair, but no jump (was ~120 units = a notch) and
      // the three-finger tap still counts.
      expect(client.sent.last, 'click:middle');
      for (final e in client.sent.where((e) => e.startsWith('scroll:'))) {
        final v = e.substring(7).split(',').map(int.parse);
        expect(v.every((n) => n.abs() < 10), isTrue, reason: e);
      }
    });

    Duration ms(int v) => Duration(milliseconds: v);
    var nextPointer = 10;
    Future<TestGesture> touch(WidgetTester tester, Offset at, int t) async {
      final g = await tester.createGesture(pointer: nextPointer++);
      await g.down(at, timeStamp: ms(t));
      return g;
    }

    Offset exactSum() =>
        client.exact.fold(Offset.zero, (a, b) => a + b);

    testWidgets('tap, then touching again and moving straight off is a move',
        (tester) async {
      await pumpPad(tester);
      final tap = await touch(tester, const Offset(100, 300), 0);
      await tap.up(timeStamp: ms(80));
      expect(client.sent, ['click:left']);
      // Off into the app at once: no drag of the taskbar icon.
      final g = await touch(tester, const Offset(100, 300), 180);
      for (var i = 1; i <= 6; i++) {
        await g.moveTo(Offset(100 + 8.0 * i, 300), timeStamp: ms(180 + 8 * i));
      }
      await tester.pump(ms(300));
      await g.up(timeStamp: ms(500));
      await tester.pump();
      expect(client.sent, ['click:left']);
      expect(client.moves, isNotEmpty);
    });

    testWidgets('tap, then touch and hold still: the left button drags',
        (tester) async {
      await pumpPad(tester);
      final tap = await touch(tester, const Offset(100, 300), 0);
      await tap.up(timeStamp: ms(80));
      final g = await touch(tester, const Offset(101, 300), 180);
      await tester.pump(ms(100));
      expect(client.sent, ['click:left'], reason: 'not held long enough yet');
      await tester.pump(ms(60));
      expect(client.sent, ['click:left', 'down:left']);
      await g.moveTo(const Offset(160, 300), timeStamp: ms(420));
      await g.moveTo(const Offset(200, 330), timeStamp: ms(440));
      await g.up(timeStamp: ms(600));
      await tester.pump();
      expect(client.sent, ['click:left', 'down:left', 'up:left']);
      expect(client.moves, isNotEmpty);

      // Switched off: the same hold is just a touch (a second click).
      client.sent.clear();
      await settings.setTapDrag(false);
      final t2 = await touch(tester, const Offset(100, 300), 1000);
      await t2.up(timeStamp: ms(1080));
      final h = await touch(tester, const Offset(100, 300), 1180);
      await tester.pump(ms(200));
      await h.up(timeStamp: ms(1400));
      await tester.pump();
      expect(client.sent, ['click:left', 'click:left']);
    });

    testWidgets('a tap clicks where the finger came down', (tester) async {
      client.caps = {'mp': 1};
      await pumpPad(tester);
      final g = await touch(tester, const Offset(100, 300), 0);
      await g.moveTo(const Offset(106, 302), timeStamp: ms(30)); // wobble
      await g.up(timeStamp: ms(90));
      await tester.pump();
      expect(client.log.length, 3, reason: '${client.log}');
      expect(client.log.last, 'click:left');
      expect(client.exact.first.dx, greaterThan(0)); // it did move...
      expect(exactSum().distance, lessThan(1e-9)); // ...and came back first
    });

    testWidgets('a quick short nudge moves instead of clicking',
        (tester) async {
      await pumpPad(tester);
      final g = await touch(tester, const Offset(100, 300), 0);
      await g.moveTo(const Offset(105, 300), timeStamp: ms(40));
      await g.moveTo(const Offset(110, 300), timeStamp: ms(80));
      await g.up(timeStamp: ms(120));
      await tester.pump();
      expect(client.sent, isEmpty);
      expect(client.moves, isNotEmpty);
    });

    testWidgets('landing wobble stays on the phone', (tester) async {
      client.caps = {'mp': 1};
      await pumpPad(tester);
      final g = await touch(tester, const Offset(100, 300), 0);
      await g.moveTo(const Offset(102, 301), timeStamp: ms(20));
      await g.moveTo(const Offset(103, 302), timeStamp: ms(60));
      await g.moveTo(const Offset(102, 302), timeStamp: ms(130)); // settled
      expect(client.moves, isEmpty);
      await g.moveTo(const Offset(112, 302), timeStamp: ms(200));
      expect(client.exact.single.dx, greaterThan(0));
      expect(client.exact.single.dy, 0);
      await g.up(timeStamp: ms(260));
      await tester.pump();
      expect(client.moves.length, 1);
      expect(client.sent, isEmpty); // too long for a tap
    });

    testWidgets('the drift of a lift is taken back once the finger rested',
        (tester) async {
      client.caps = {'mp': 1};
      await pumpPad(tester);
      final g = await touch(tester, const Offset(100, 300), 0);
      await g.moveTo(const Offset(140, 300), timeStamp: ms(40));
      // Rests on the target, then rolls a little as it lifts.
      await g.moveTo(const Offset(141, 301.5), timeStamp: ms(300));
      await g.up(timeStamp: ms(310));
      await tester.pump();
      expect(client.exact.length, 3, reason: '${client.moves}');
      expect(client.exact[2], -client.exact[1]);
      expect(exactSum(), client.exact[0]);
    });

    testWidgets('a finger still moving as it lifts keeps all its motion',
        (tester) async {
      client.caps = {'mp': 1};
      await pumpPad(tester);
      final g = await touch(tester, const Offset(100, 300), 0);
      for (var i = 1; i <= 20; i++) {
        await g.moveTo(Offset(100 + 3.0 * i, 300), timeStamp: ms(10 * i));
      }
      await g.up(timeStamp: ms(200));
      await tester.pump();
      expect(client.exact.every((d) => d.dx > 0), isTrue,
          reason: '${client.moves}');
    });

    testWidgets('older server: whole relative counts, taken back the same way',
        (tester) async {
      settings.sensitivity = 2.0;
      await pumpPad(tester);
      final g = await touch(tester, const Offset(100, 300), 0);
      await g.moveTo(const Offset(103, 300), timeStamp: ms(10));
      await g.moveTo(const Offset(107, 301), timeStamp: ms(20));
      await g.up(timeStamp: ms(60));
      await tester.pump();
      expect(client.exact, isEmpty);
      expect(client.moves.every((m) => m.startsWith('m:')), isTrue);
      // Replayed backwards packet by packet, then the click.
      final out = client.log.where((e) => e.startsWith('m:')).toList();
      expect(out.length, 2, reason: '${client.log}');
      final back = out.sublist(1).first;
      expect(back.startsWith('m:-'), isTrue, reason: '${client.log}');
      expect(client.log.last, 'click:left');
    });

    test('exact gain: one steady gain when slow, more reach when fast', () {
      expect(Trackpad.exactGain(0), 0.75);
      expect(Trackpad.exactGain(0.05), 0.75);
      expect(Trackpad.exactGain(1.0), closeTo(1.6, 1e-9));
      expect(Trackpad.exactGain(20), 4.6);
      var last = 0.0;
      for (var v = 0.0; v < 6; v += 0.05) {
        final g = Trackpad.exactGain(v);
        expect(g, greaterThanOrEqualTo(last));
        last = g;
      }
    });

    testWidgets('a one-shot modifier lets go after a trackpad click or drag',
        (tester) async {
      client.state = ConnState.connected;
      final mods = ClickModifiers(client);
      addTearDown(mods.dispose);
      await pumpApp(
          tester,
          Scaffold(
              body: Trackpad(
                  client: client, settings: settings, modifiers: mods)));
      mods.tap('shift');
      final g = await touch(tester, const Offset(100, 300), 0);
      await g.up(timeStamp: ms(60));
      await tester.pump();
      expect(client.sent, ['kd:shift', 'click:left', 'ku:shift']);

      mods.tap('ctrl');
      final d = await touch(tester, const Offset(100, 300), 150); // drag
      await tester.pump(ms(200));
      await d.moveTo(const Offset(150, 300), timeStamp: ms(400));
      await d.up(timeStamp: ms(500));
      await tester.pump();
      expect(client.sent.sublist(3),
          ['kd:ctrl', 'down:left', 'up:left', 'ku:ctrl']);
    });
  });

  group('ConnectScreen', () {
    const a = RemoteHost(name: 'Desk', ip: '10.0.0.5', pin: '1111');
    const b = RemoteHost(name: 'Laptop', ip: '10.0.0.7');

    testWidgets('Remove can be undone', (tester) async {
      await settings.upsertHost(b);
      await settings.upsertHost(a); // [Desk, Laptop]
      await pumpApp(tester, const ConnectScreen());
      await settle(tester);
      await tester.tap(find.byTooltip('Options').first);
      await settle(tester);
      await tester.tap(find.text('Remove'));
      await settle(tester);
      expect(settings.hosts.map((h) => h.name), ['Laptop']);
      expect(find.text('Removed Desk'), findsOneWidget);
      await tester.tap(find.text('Undo'));
      await settle(tester);
      expect(settings.hosts.map((h) => h.name), ['Desk', 'Laptop']);
      expect(settings.hosts.first.pin, '1111');

      // Not undone: the snackbar still goes away by itself.
      await tester.tap(find.byTooltip('Options').last);
      await settle(tester);
      await tester.tap(find.text('Remove'));
      await settle(tester);
      expect(find.text('Removed Laptop'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await settle(tester);
      expect(find.text('Removed Laptop'), findsNothing);
      expect(settings.hosts.map((h) => h.name), ['Desk']);
    });

    testWidgets('saved PC shows online; silent PCs expire (not while covered)',
        (tester) async {
      await settings.upsertHost(a);
      await pumpApp(tester, const ConnectScreen());
      await settle(tester);
      expect(find.textContaining('make sure the PC server is running'),
          findsOneWidget);

      discovery.add(DiscoveredServer('DESK', '10.0.0.5', 8770));
      discovery.add(DiscoveredServer('Other', '10.0.0.9', 8770));
      await tester.pump();
      expect(find.text('Online · 10.0.0.5:8770'), findsOneWidget);
      expect(find.text('Other'), findsOneWidget);

      // Covered by another screen: nothing expires.
      nav.currentState!.push(MaterialPageRoute(
          builder: (_) => const Scaffold(body: Text('covered'))));
      await settle(tester);
      await tester.runAsync(
          () => Future.delayed(const Duration(milliseconds: 7300)));
      await tester.pump(const Duration(seconds: 3));
      nav.currentState!.pop();
      await settle(tester);
      expect(find.text('Other'), findsOneWidget);

      // Back on top: both went quiet 7+ s ago -> dropped.
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('Other'), findsNothing);
      expect(find.text('10.0.0.5:8770'), findsOneWidget);
    });

    testWidgets('only the online saved PC answering: no scary hint',
        (tester) async {
      await settings.upsertHost(a);
      await pumpApp(tester, const ConnectScreen());
      await settle(tester);
      discovery.add(DiscoveredServer('DESK', '10.0.0.5', 8770));
      await tester.pump();
      expect(find.text('Looking for other PCs…'), findsOneWidget);
    });
  });

  group('AddHostDialog', () {
    RemoteHost? got;
    Finder field(String label) => find.widgetWithText(TextField, label);

    Future<void> openDialog(WidgetTester tester) async {
      await tester.tap(find.text('open'));
      await settle(tester);
    }

    Future<void> pumpOpener(WidgetTester tester) async {
      got = null;
      await pumpApp(
          tester,
          Builder(
              builder: (context) => Scaffold(
                  body: TextButton(
                      onPressed: () async => got = await showDialog<RemoteHost>(
                          context: context,
                          builder: (_) => const AddHostDialog()),
                      child: const Text('open')))));
    }

    testWidgets('rejects an empty IP and an out-of-range port',
        (tester) async {
      await pumpOpener(tester);
      await openDialog(tester);
      await tester.tap(find.text('Connect'));
      await settle(tester);
      expect(find.text('Enter the PC\'s IP address'), findsOneWidget);
      expect(find.byType(AddHostDialog), findsOneWidget);

      await tester.enterText(field('IP address'), '10.0.0.5');
      await tester.pump();
      expect(find.text('Enter the PC\'s IP address'), findsNothing);
      await tester.enterText(field('Port'), '70000');
      await tester.tap(find.text('Connect'));
      await settle(tester);
      expect(find.text('Port must be 1–65535'), findsOneWidget);
      expect(find.byType(AddHostDialog), findsOneWidget);
      expect(got, isNull);
    });

    testWidgets('splits a pasted ip:port, keeps a typed name, submits on Done',
        (tester) async {
      await pumpOpener(tester);
      await openDialog(tester);
      await tester.enterText(field('IP address'), ' 10.0.0.5:9000 ');
      await tester.enterText(field('Name'), 'Living Room');
      await tester.enterText(field('PIN'), '4321');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle(tester);
      expect(find.byType(AddHostDialog), findsNothing);
      expect(got, isNotNull);
      expect(got!.ip, '10.0.0.5');
      expect(got!.port, 9000);
      expect(got!.pin, '4321');
      expect(got!.name, 'Living Room');
      expect(got!.customName, isTrue);

      // The untouched default name stays auto-upgradable.
      await openDialog(tester);
      await tester.enterText(field('IP address'), '10.0.0.6');
      await tester.tap(find.text('Connect'));
      await settle(tester);
      expect(got!.port, 8770);
      expect(got!.name, 'My PC');
      expect(got!.customName, isFalse);
    });
  });

  group('PresentationScreen', () {
    testWidgets('warns and sends nothing while the link is down',
        (tester) async {
      await pumpApp(tester, const SizedBox());
      nav.currentState!.push(MaterialPageRoute(
          builder: (_) => PresentationScreen(client: client)));
      await settle(tester);
      expect(find.text('Disconnected from the PC'), findsOneWidget);
      await tester.tap(find.text('Next'));
      await tester.pump();
      expect(client.sent, isEmpty);

      client.emit(ConnState.connecting);
      await tester.pump();
      expect(find.text('Reconnecting… taps won\'t reach the PC'),
          findsOneWidget);

      client.emit(ConnState.connected);
      await tester.pump();
      expect(find.textContaining('reach the PC'), findsNothing);
      expect(find.text('Disconnected from the PC'), findsNothing);
      await tester.tap(find.text('Next'));
      await tester.pump();
      expect(client.sent, ['key:pagedown']);
    });

    testWidgets('landscape: the banner does not overflow the big buttons',
        (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(800 * 3, 360 * 3);
      tester.view.padding = const FakeViewPadding(top: 24 * 3);
      addTearDown(tester.view.reset);
      client.emit(ConnState.connecting);
      await pumpApp(tester, const SizedBox());
      nav.currentState!.push(MaterialPageRoute(
          builder: (_) => PresentationScreen(client: client)));
      await settle(tester);
      expect(find.text('Reconnecting… taps won\'t reach the PC'),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
