import 'dart:async';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// A tonal button that steps once on a tap and repeats while held —
/// natural for nudging the volume.
///
/// Both go through the gesture arena, so a scroll that starts on the button
/// (it sits in scroll views) wins and nothing fires: a tap steps when it's
/// let go, and a hold only starts repeating once the finger has stayed put
/// for [_holdAfter], like any long press.
///
/// To a screen reader it is one button named [label], and its tap steps
/// once. The hold is kept out of the semantics tree: it would be a second,
/// nameless focus stop. A tooltip would compete with the hold for the long
/// press, so [label] names the icon instead.
class HoldRepeatButton extends StatefulWidget {
  final IconData icon;
  final String label;
  final VoidCallback onFire;
  const HoldRepeatButton(
      {super.key,
      required this.icon,
      required this.label,
      required this.onFire});
  @override
  State<HoldRepeatButton> createState() => _HoldRepeatButtonState();
}

class _HoldRepeatButtonState extends State<HoldRepeatButton> {
  static const Duration _holdAfter = Duration(milliseconds: 350);
  static const Duration _every = Duration(milliseconds: 110);

  Timer? _repeat; // set while held

  void _startHold() {
    widget.onFire(); // the hold's first step
    _repeat?.cancel();
    setState(() {
      _repeat = Timer.periodic(_every, (_) => widget.onFire());
    });
  }

  void _stop() {
    if (_repeat == null) return;
    _repeat!.cancel();
    _repeat = null;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _repeat?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Winning as a long press cancels the button's own tap, and its pressed
    // look with it: keep that look while the hold repeats.
    final cs = Theme.of(context).colorScheme;
    final held = _repeat == null
        ? null
        : FilledButton.styleFrom(
            backgroundColor: Color.alphaBlend(
                cs.onSecondaryContainer.withValues(alpha: 0.1),
                cs.secondaryContainer));
    return Padding(
      padding: const EdgeInsets.all(4),
      child: SizedBox(
        height: 54,
        // The long press reports nothing for a pointer cancelled after it
        // has started: the raw pointer events stop the repeat either way.
        child: Listener(
          onPointerUp: (_) => _stop(),
          onPointerCancel: (_) => _stop(),
          child: RawGestureDetector(
            excludeFromSemantics: true, // the button's own tap serves them
            gestures: {
              LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                  LongPressGestureRecognizer>(
                () => LongPressGestureRecognizer(
                    duration: _holdAfter, debugOwner: this),
                (r) => r
                  ..onLongPressStart = ((_) => _startHold())
                  ..onLongPressEnd = ((_) => _stop()),
              ),
            },
            child: FilledButton.tonal(
              onPressed: widget.onFire, // a tap (or a screen reader's tap)
              style: held,
              child: Icon(widget.icon, size: 26, semanticLabel: widget.label),
            ),
          ),
        ),
      ),
    );
  }
}
