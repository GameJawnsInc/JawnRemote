import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/click_modifiers.dart';
import '../services/remote_client.dart';
import '../services/settings.dart';

/// The touch surface. Translates touch gestures into mouse events:
///  - one finger drag  -> move cursor
///  - one finger tap    -> left click
///  - two finger tap    -> right click
///  - three finger tap  -> middle click
///  - two finger drag   -> scroll
///  - tap, then touch again and hold still a moment (a buzz) -> the left
///    button stays down while that finger drags (selection, scrubbing)
///
/// Short, precise moves get extra care:
///  - Landing: a finger's first wobble is held back, and only goes out once
///    the finger has clearly set off. A tap never nudges the cursor off what
///    it is clicking: whatever it moved is taken back before the click.
///  - Lifting: a finger that came to rest and then lifts rolls its contact
///    patch a dp or two. That last drift is taken back, so the cursor (or a
///    dragged seek bar) stays where it was aimed.
///  - Gain: with a PC that places the cursor itself
///    ([RemoteClient.exactMoves]), gain follows the finger's speed (slow =
///    fine control, fast = reach) and Windows' acceleration stays out of it.
class Trackpad extends StatefulWidget {
  final RemoteClient client;
  final Settings settings;

  /// Held Ctrl / Shift / Alt / Win: one-shot ones let go after a click.
  final ClickModifiers? modifiers;

  const Trackpad({
    super.key,
    required this.client,
    required this.settings,
    this.modifiers,
  });

  /// PC logical pixels per dp of finger travel, by finger speed (dp/ms),
  /// before the Pointer speed setting; linear in between, flat past the
  /// ends. Matched to Windows' own acceleration on a 300% 4K screen at the
  /// default speed (1.4), so throws go as far as they used to, while slow
  /// moves get one steady gain instead of a different one per packet.
  static const List<(double, double)> exactCurve = [
    (0.1, 0.75),
    (0.3, 0.85),
    (0.6, 1.1),
    (1.0, 1.6),
    (2.0, 3.0),
    (3.0, 3.9),
    (4.5, 4.6),
  ];

  static double exactGain(double speed) {
    const c = exactCurve;
    if (speed <= c.first.$1) return c.first.$2;
    for (var i = 1; i < c.length; i++) {
      final (v1, g1) = c[i];
      if (speed <= v1) {
        final (v0, g0) = c[i - 1];
        return g0 + (g1 - g0) * (speed - v0) / (v1 - v0);
      }
    }
    return c.last.$2;
  }

  @override
  State<Trackpad> createState() => _TrackpadState();
}

/// One move event of a single finger: what the finger did (dp) and what went
/// out to the PC for it, so motion can be taken back.
class _Step {
  final Duration at;
  final Offset finger;
  final double ux, uy; // logical px (exact) or mouse counts (relative)
  final bool exact;
  const _Step(this.at, this.finger, this.ux, this.uy, this.exact);
}

// Landing: past this far (dp) from where it came down, a finger has set off;
// short of it after _settle, the motion so far was wobble and is dropped.
const double _kSlop = 4;
const Duration _kSettle = Duration(milliseconds: 120);
// A one-finger tap: shorter and stiller than this. (A quick 2 mm nudge used
// to count as a click.)
const double _kTapDist = 8;
const int _kTapMs = 250;
// Tap and drag: the second touch comes down this soon after the tap and
// stays within _kDragStill of where it landed for _kDragHoldMs. A touch that
// sets off at once (tap an icon, then head off into the app) stays a move.
const int _kTapGapMs = 280;
const int _kDragHoldMs = 140;
const double _kDragStill = 6;
// Lifting: if the finger moved no more than _kRestDist over the _kLiftRest
// before the last _kLiftTail, the up to _kTailMax it moved in that tail was
// the lift rolling the contact patch.
const Duration _kLiftTail = Duration(milliseconds: 30);
const Duration _kLiftRest = Duration(milliseconds: 120);
const double _kRestDist = 1.5;
const double _kTailMax = 4;

class _TrackpadState extends State<Trackpad> {
  final Map<int, Offset> _positions = {};
  int _maxPointers = 0;
  double _moved = 0; // path length, for multi-finger taps
  bool _dragging = false;
  bool _armDrag = false;
  Timer? _dragTimer;
  Duration? _lastTapUpAt; // event time of the last one-finger tap click
  Offset? _lastCentroid;
  double _ax = 0, _ay = 0, _scrollY = 0, _scrollX = 0;
  bool _touching = false;

  // One finger: where and when it came down, how far it got from there.
  Offset _origin = Offset.zero;
  Duration _downAt = Duration.zero;
  Duration _lastAt = Duration.zero;
  double _maxDist = 0;
  bool _live = false; // past the landing: motion goes out as it comes
  Offset _held = Offset.zero; // landing motion not sent yet
  double _speed = 0; // smoothed finger speed, dp/ms
  final ListQueue<_Step> _steps = ListQueue<_Step>();

  RemoteClient get c => widget.client;
  Settings get s => widget.settings;
  bool get _exact => s.exactPointer && c.exactMoves;

  Offset _centroid() {
    double x = 0, y = 0;
    for (final p in _positions.values) {
      x += p.dx;
      y += p.dy;
    }
    final n = _positions.length;
    return n == 0 ? Offset.zero : Offset(x / n, y / n);
  }

  void _down(PointerDownEvent e) {
    _positions[e.pointer] = e.position;
    _maxPointers = math.max(_maxPointers, _positions.length);
    if (_positions.length == 1) {
      _moved = 0;
      _origin = e.position;
      _downAt = _lastAt = e.timeStamp;
      _maxDist = 0;
      _live = false;
      _held = Offset.zero;
      _speed = 0;
      _steps.clear();
      if (s.tapDrag &&
          _lastTapUpAt != null &&
          e.timeStamp - _lastTapUpAt! <
              const Duration(milliseconds: _kTapGapMs)) {
        _armDrag = true;
        _dragTimer?.cancel();
        _dragTimer =
            Timer(const Duration(milliseconds: _kDragHoldMs), _engageDrag);
      }
    }
    if (_positions.length >= 2) {
      _lastCentroid = _centroid();
      _disarmDrag(); // two fingers: a right-click or a scroll, not a drag
    }
    if (!_touching) setState(() => _touching = true);
  }

  void _disarmDrag() {
    _armDrag = false;
    _dragTimer?.cancel();
    _dragTimer = null;
  }

  /// The second touch of a tap-and-drag stayed put long enough: hold the
  /// left button down (a buzz says so) until the finger lifts.
  void _engageDrag() {
    _dragTimer = null;
    if (!_armDrag || _dragging || _maxPointers != 1) return;
    _armDrag = false;
    if (_maxDist > _kDragStill) return;
    _dragging = true;
    c.mouseDown('left');
    HapticFeedback.lightImpact();
    if (mounted) setState(() {});
  }

  void _move(PointerMoveEvent e) {
    if (!_positions.containsKey(e.pointer)) return;
    _positions[e.pointer] = e.position;
    if (_positions.length >= 2) {
      final cen = _centroid();
      if (_lastCentroid != null) {
        final d = cen - _lastCentroid!;
        _moved += d.distance;
        _handleScroll(d);
      }
      _lastCentroid = cen;
    } else if (_maxPointers == 1) {
      _oneFingerMove(e);
    }
  }

  void _oneFingerMove(PointerMoveEvent e) {
    final d = e.delta;
    _moved += d.distance;
    final far = (e.position - _origin).distance;
    if (far > _maxDist) _maxDist = far;
    if (_armDrag && _maxDist > _kDragStill) _disarmDrag(); // set off: a move

    final dtMs = ((e.timeStamp - _lastAt).inMicroseconds / 1000.0)
        .clamp(0.5, 100.0)
        .toDouble();
    _lastAt = e.timeStamp;
    final v = d.distance / dtMs;
    _speed += (v - _speed) * (1 - math.exp(-dtMs / 20.0));

    var out = (0.0, 0.0);
    if (_live) {
      out = _send(d);
    } else {
      _held += d;
      if (far > _kSlop) {
        _live = true;
        out = _send(_held);
        _held = Offset.zero;
      } else if (e.timeStamp - _downAt >= _kSettle) {
        _live = true; // came down and stayed: the wobble so far is dropped
        _held = Offset.zero;
      }
    }
    _steps.addLast(_Step(e.timeStamp, d, out.$1, out.$2, _exact));
    // Kept for the lift (the last ~150 ms) and for a tap (under 250 ms).
    while (_steps.length > 1 &&
        e.timeStamp - _steps.first.at > const Duration(milliseconds: 400)) {
      _steps.removeFirst();
    }
  }

  /// Send [d] dp of finger motion. Returns what went out.
  (double, double) _send(Offset d) {
    final sens = s.sensitivity;
    if (_exact) {
      final g = sens * Trackpad.exactGain(_speed);
      final ux = d.dx * g, uy = d.dy * g;
      if (ux != 0 || uy != 0) c.moveExact(ux, uy);
      return (ux, uy);
    }
    // Relative counts; Windows applies its pointer speed/acceleration.
    var accel = 1.0 + d.distance * 0.03;
    if (accel > 2.5) accel = 2.5;
    _ax += d.dx * sens * accel;
    _ay += d.dy * sens * accel;
    final sx = _ax.truncate();
    final sy = _ay.truncate();
    if (sx != 0 || sy != 0) {
      c.move(sx, sy);
      _ax -= sx;
      _ay -= sy;
    }
    return (sx.toDouble(), sy.toDouble());
  }

  /// Undo what [steps] sent. Exact moves add up exactly on the PC, so one
  /// move back does it. Relative ones are replayed backwards packet by
  /// packet: Windows' acceleration scales each by its size, so the same sizes
  /// come back the same distance.
  void _takeBack(Iterable<_Step> steps) {
    double ex = 0, ey = 0;
    for (final st in steps.toList().reversed) {
      if (st.exact) {
        ex += st.ux;
        ey += st.uy;
      } else if (st.ux != 0 || st.uy != 0) {
        c.move(-st.ux.toInt(), -st.uy.toInt());
      }
    }
    if (ex != 0 || ey != 0) c.moveExact(-ex, -ey);
  }

  /// The finger came to rest, then lifted: take back the drift of the lift.
  void _takeBackLiftDrift(Duration upAt) {
    if (upAt - _downAt < _kLiftTail + _kLiftRest) return; // a flick
    var tail = Offset.zero, rest = Offset.zero;
    final tailSteps = <_Step>[];
    for (final st in _steps) {
      final age = upAt - st.at;
      if (age <= _kLiftTail) {
        tail += st.finger;
        tailSteps.add(st);
      } else if (age <= _kLiftTail + _kLiftRest) {
        rest += st.finger;
      }
    }
    if (tailSteps.isEmpty) return;
    if (rest.distance <= _kRestDist && tail.distance <= _kTailMax) {
      _takeBack(tailSteps);
    }
  }

  void _endPointer(PointerEvent e) {
    if (_positions.remove(e.pointer) == null) return;
    // Re-baseline on the fingers still down, or lifting one of three reads
    // as a centroid jump (a stray scroll that also cancels the middle click).
    _lastCentroid = _positions.length >= 2 ? _centroid() : null;
    if (_positions.isEmpty) _finish(e.timeStamp, cancelled: e is PointerCancelEvent);
  }

  void _finish(Duration upAt, {bool cancelled = false}) {
    _dragTimer?.cancel();
    _dragTimer = null;
    final durMs = (upAt - _downAt).inMilliseconds;
    final one = _maxPointers == 1;
    final tap = one
        ? _maxDist < _kTapDist && durMs < _kTapMs
        : _moved < 12 && durMs < 300;
    final mods = widget.modifiers;
    if (_dragging) {
      if (!cancelled) _takeBackLiftDrift(upAt);
      c.mouseUp('left');
      _dragging = false;
      mods?.afterClick();
    } else if (cancelled) {
      // The system took the touch (a notification shade pull): no click.
    } else if (tap && (!one || s.tapToClick)) {
      // Click where the finger came down, not where its wobble went.
      _takeBack(_steps);
      c.click(switch (_maxPointers) { 1 => 'left', 2 => 'right', _ => 'middle' });
      mods?.afterClick();
      if (one) _lastTapUpAt = upAt;
    } else if (one) {
      _takeBackLiftDrift(upAt);
    }
    _maxPointers = 0;
    _moved = 0;
    _armDrag = false;
    _steps.clear();
    _ax = _ay = _scrollY = _scrollX = 0;
    if (mounted && _touching) setState(() => _touching = false);
  }

  void _handleScroll(Offset d) {
    final k = s.scrollSpeed;
    final dir = s.naturalScroll ? 1.0 : -1.0;
    _scrollY += d.dy * k * dir;
    // Windows' WHEEL is +up (against screen Y) but HWHEEL is +right (with
    // screen X), so X takes the opposite sign to scroll the same way as Y.
    _scrollX -= d.dx * k * dir;
    final wy = _scrollY.truncate();
    final wx = _scrollX.truncate();
    if (wy != 0 || wx != 0) {
      c.scroll(wy, wx);
      _scrollY -= wy;
      _scrollX -= wx;
    }
  }

  @override
  void dispose() {
    _dragTimer?.cancel();
    // Torn down mid drag-lock (the link dropped and the view changed): don't
    // leave the PC's left button held.
    if (_dragging) c.mouseUp('left');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _down,
      onPointerMove: _move,
      onPointerUp: _endPointer,
      onPointerCancel: _endPointer,
      child: Container(
        color: const Color(0xFF151A21),
        width: double.infinity,
        height: double.infinity,
        // Lit while tap-and-drag holds the left button down.
        foregroundDecoration: _dragging
            ? BoxDecoration(
                border: Border.all(color: const Color(0xFF4F8CFF), width: 2))
            : null,
        child: Center(
          child: AnimatedOpacity(
            opacity: _touching ? 0.0 : 1.0,
            duration: const Duration(milliseconds: 200),
            // Shrinks with a squeezed trackpad instead of overflowing.
            child: const FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.touch_app_outlined,
                      size: 46, color: Colors.white24),
                  SizedBox(height: 12),
                  Text('Drag to move  •  Tap to click',
                      style: TextStyle(color: Colors.white38)),
                  SizedBox(height: 4),
                  Text('Two fingers: right-click or scroll',
                      style: TextStyle(color: Colors.white24, fontSize: 12)),
                  SizedBox(height: 2),
                  Text('Tap, then touch and hold to drag',
                      style: TextStyle(color: Colors.white24, fontSize: 12)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
