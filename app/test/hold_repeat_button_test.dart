import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jawnremote/widgets/hold_repeat_button.dart';

void main() {
  var fired = 0;

  // In a scroll view, as on the JawnPlay screen and in the Media panel.
  Future<void> pumpButton(WidgetTester tester) async {
    fired = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Column(children: [
            HoldRepeatButton(
                icon: Icons.volume_up,
                label: 'Volume up',
                onFire: () => fired++),
            const SizedBox(height: 2000),
          ]),
        ),
      ),
    ));
  }

  Offset centre(WidgetTester tester) =>
      tester.getCenter(find.byIcon(Icons.volume_up));

  testWidgets('a tap steps once', (tester) async {
    await pumpButton(tester);
    await tester.tap(find.byIcon(Icons.volume_up));
    await tester.pump();
    expect(fired, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(fired, 1);
  });

  testWidgets('a hold steps, then repeats until let go', (tester) async {
    await pumpButton(tester);
    final g = await tester.startGesture(centre(tester));
    await tester.pump(const Duration(milliseconds: 300));
    expect(fired, 0, reason: 'not a hold yet');
    await tester.pump(const Duration(milliseconds: 100));
    expect(fired, 1);
    await tester.pump(const Duration(milliseconds: 600));
    expect(fired, 6, reason: 'every 110 ms after the first');
    await g.up();
    await tester.pump(const Duration(seconds: 1));
    expect(fired, 6, reason: 'stops when let go, and no tap on top');

    // A cancelled pointer stops it too.
    final h = await tester.startGesture(centre(tester));
    await tester.pump(const Duration(milliseconds: 500));
    expect(fired, 8);
    await h.cancel();
    await tester.pump(const Duration(seconds: 1));
    expect(fired, 8);
  });

  testWidgets('a scroll that starts on it fires nothing', (tester) async {
    await pumpButton(tester);
    final top = tester.getTopLeft(find.byType(HoldRepeatButton)).dy;
    await tester.timedDrag(find.byIcon(Icons.volume_up), const Offset(0, -300),
        const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(fired, 0);
    expect(tester.getTopLeft(find.byType(HoldRepeatButton)).dy,
        lessThan(top - 200),
        reason: 'it scrolled');
  });

  testWidgets('a screen reader finds one named button, and its tap steps once',
      (tester) async {
    final handle = tester.ensureSemantics();
    await pumpButton(tester);
    expect(find.semantics.byAction(SemanticsAction.longPress), findsNothing,
        reason: 'the hold is no second, nameless focus stop');
    final named = find.semantics.byLabel('Volume up');
    expect(named, findsOne);
    expect(
        named.evaluate().single,
        isSemantics(
            label: 'Volume up',
            isButton: true,
            hasTapAction: true,
            hasLongPressAction: false));

    tester.semantics.tap(named);
    await tester.pump(const Duration(seconds: 1));
    expect(fired, 1);
    handle.dispose();
  });
}
