import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/remote_client.dart';

/// Bottom keyboard panel: modifier toggles, special keys, and a text field
/// that captures typing (sent live to the PC).
///
/// While the phone's own keyboard is up the special-key rows fold away (the
/// two together leave almost no trackpad); hiding it brings them back.
class KeyboardBar extends StatefulWidget {
  final RemoteClient client;

  /// True while the phone's soft keyboard is on screen.
  final bool imeVisible;

  /// Let the phone keyboard swipe/glide type, suggest and autocorrect. Off
  /// gives raw key-by-key typing (Android then treats the field like a
  /// visible password: no glide typing, no suggestion strip, nothing learned).
  final bool suggestions;

  const KeyboardBar({
    super.key,
    required this.client,
    this.imeVisible = false,
    this.suggestions = true,
  });

  @override
  State<KeyboardBar> createState() => _KeyboardBarState();
}

class _KeyboardBarState extends State<KeyboardBar> {
  // Past this many characters the field is cut back to its last few words
  // (between words only), keeping enough context for the phone keyboard's
  // auto-space before the next swiped word.
  static const _maxField = 160;
  static const _keepTail = 48;

  static const _modOrder = ['ctrl', 'alt', 'shift', 'win'];
  static const _modLabels = {
    'ctrl': 'Ctrl',
    'alt': 'Alt',
    'shift': 'Shift',
    'win': 'Win',
  };

  // Keys a hardware keyboard (or an IME that sends real key events) can press
  // that would otherwise just move the cursor inside the field.
  static final Map<LogicalKeyboardKey, String> _hwKeys = {
    LogicalKeyboardKey.arrowLeft: 'left',
    LogicalKeyboardKey.arrowRight: 'right',
    LogicalKeyboardKey.arrowUp: 'up',
    LogicalKeyboardKey.arrowDown: 'down',
    LogicalKeyboardKey.escape: 'escape',
    LogicalKeyboardKey.tab: 'tab',
    LogicalKeyboardKey.home: 'home',
    LogicalKeyboardKey.end: 'end',
    LogicalKeyboardKey.pageUp: 'pageup',
    LogicalKeyboardKey.pageDown: 'pagedown',
    LogicalKeyboardKey.delete: 'delete',
    LogicalKeyboardKey.insert: 'insert',
    LogicalKeyboardKey.f1: 'f1',
    LogicalKeyboardKey.f2: 'f2',
    LogicalKeyboardKey.f3: 'f3',
    LogicalKeyboardKey.f4: 'f4',
    LogicalKeyboardKey.f5: 'f5',
    LogicalKeyboardKey.f6: 'f6',
    LogicalKeyboardKey.f7: 'f7',
    LogicalKeyboardKey.f8: 'f8',
    LogicalKeyboardKey.f9: 'f9',
    LogicalKeyboardKey.f10: 'f10',
    LogicalKeyboardKey.f11: 'f11',
    LogicalKeyboardKey.f12: 'f12',
  };

  final _controller = TextEditingController();
  late final _focus = FocusNode(onKeyEvent: _onKey);

  /// What the PC has been sent since the last reset: its caret sits right
  /// after this text.
  String _prev = '';
  final Set<String> _mods = {};

  RemoteClient get c => widget.client;

  @override
  void initState() {
    super.initState();
    c.caretMoved.addListener(_reset);
  }

  @override
  void didUpdateWidget(KeyboardBar old) {
    super.didUpdateWidget(old);
    if (!identical(old.client, widget.client)) {
      old.client.caretMoved.removeListener(_reset);
      widget.client.caretMoved.addListener(_reset);
      _reset();
    }
  }

  @override
  void dispose() {
    c.caretMoved.removeListener(_reset);
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final k = e.logicalKey;
    // With nothing in the field (on open, after Enter), Backspace can't change
    // the text, so _onChanged never sees it. Gboard & co. send it as a key
    // event instead — forward that one.
    if (k == LogicalKeyboardKey.backspace && _controller.text.isEmpty) {
      _special('backspace');
      return KeyEventResult.handled;
    }
    final hw = HardwareKeyboard.instance;
    final held = <String>[
      if (hw.isControlPressed) 'ctrl',
      if (hw.isAltPressed) 'alt',
      if (hw.isShiftPressed) 'shift',
      if (hw.isMetaPressed) 'win',
    ];
    var name = _hwKeys[k];
    // Ctrl/Alt/Win + a character key from a hardware keyboard is a PC
    // shortcut (Ctrl+C, Alt+F…), not an edit of this field.
    if (name == null && (hw.isControlPressed || hw.isAltPressed || hw.isMetaPressed)) {
      final label = k.keyLabel;
      if (label.length == 1 && label.trim().isNotEmpty) name = label.toLowerCase();
    }
    if (name == null) return KeyEventResult.ignored;
    _special(name, held);
    return KeyEventResult.handled;
  }

  void _onChanged(String value) {
    // The PC's caret sits right after the text this field has sent, so an
    // edit is replayed from its first changed character: erase the old tail,
    // type the new one. Besides plain typing that covers the phone keyboard
    // rewriting text it already sent — a swiped word swapped for another
    // suggestion, autocorrect on space, a whole word deleted at once.
    final n = math.min(value.length, _prev.length);
    var cp = 0;
    while (cp < n && value.codeUnitAt(cp) == _prev.codeUnitAt(cp)) {
      cp++;
    }
    // Never split an emoji's surrogate pair.
    if (cp > 0 && _isHighSurrogate(value.codeUnitAt(cp - 1))) cp--;
    final removed = _prev.substring(cp).runes.length;
    final inserted = value.substring(cp);

    // One typed character, Enter or Backspace.
    final singleKey = (removed == 0 && inserted.runes.length == 1) ||
        (removed == 1 && inserted.isEmpty);
    if (_mods.isNotEmpty && singleKey) {
      // Modifier shortcut, e.g. Ctrl+C, Shift+Enter, Ctrl+Backspace. The key
      // was for the PC, not this field.
      _special(inserted.isEmpty
          ? 'backspace'
          : inserted == '\n'
              ? 'enter'
              : inserted == ' '
                  ? 'space'
                  : inserted.toLowerCase());
      return;
    }

    for (var i = 0; i < removed; i++) {
      c.key('backspace');
    }
    if (inserted.isNotEmpty) {
      final parts = inserted.split('\n');
      for (var i = 0; i < parts.length; i++) {
        if (parts[i].isNotEmpty) c.text(parts[i]);
        if (i < parts.length - 1) c.key('enter');
      }
    }

    if (inserted.contains('\n')) {
      _reset(); // a fresh line: nothing before it to edit
    } else {
      _prev = value;
      _trimIfLong();
    }
  }

  static bool _isHighSurrogate(int u) => u >= 0xD800 && u <= 0xDBFF;

  /// Cut a long field back to its last few words. Only between words with the
  /// caret at the end: under an active composition the keyboard would commit
  /// or restart mid-word.
  void _trimIfLong() {
    final v = _controller.value;
    final t = v.text;
    if (t.length <= _maxField) return;
    if (v.composing.isValid && !v.composing.isCollapsed) return;
    if (!v.selection.isCollapsed || v.selection.baseOffset != t.length) return;
    var cut = t.indexOf(' ', t.length - _keepTail);
    if (cut < 0) cut = t.length - _keepTail;
    if (cut > 0 && _isHighSurrogate(t.codeUnitAt(cut - 1))) cut--;
    final tail = t.substring(cut);
    _prev = tail;
    _controller.value = TextEditingValue(
        text: tail, selection: TextSelection.collapsed(offset: tail.length));
  }

  /// Forget what was typed (the PC's caret moved, or a key changed its text
  /// in a way the field can't mirror). The phone keyboard then has nothing to
  /// autocorrect or replace.
  void _reset() {
    _prev = '';
    if (_controller.text.isNotEmpty) _controller.clear();
  }

  /// A key for the PC: the sticky modifiers (plus any [held] on a hardware
  /// keyboard) apply, then disarm.
  void _special(String key, [List<String> held = const []]) {
    c.key(key, {..._mods, ...held}.toList());
    if (_mods.isNotEmpty) setState(_mods.clear);
    _reset();
  }

  /// Fire a fixed combo (e.g. Ctrl+C), independent of the sticky modifiers.
  void _combo(String key, List<String> mods) {
    c.key(key, mods);
    if (_mods.isNotEmpty) setState(_mods.clear);
    _reset();
  }

  void _toggleMod(String m) {
    setState(() {
      if (!_mods.add(m)) _mods.remove(m);
    });
    // The next key is a shortcut: don't let the phone keyboard fold it into
    // the word before it.
    _reset();
  }

  void _toggleIme() {
    if (widget.imeVisible) {
      SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    } else if (_focus.hasFocus) {
      SystemChannels.textInput.invokeMethod<void>('TextInput.show');
    } else {
      _focus.requestFocus();
    }
  }

  Widget _modChip(String m) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: ChoiceChip(
          label: Text(_modLabels[m]!),
          selected: _mods.contains(m),
          onSelected: (_) => _toggleMod(m),
        ),
      );

  Widget _btn(String label, String key, {double w = 50}) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: SizedBox(
          width: w,
          child: OutlinedButton(
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(vertical: 10),
              foregroundColor: Colors.white,
            ),
            onPressed: () => _special(key),
            child: Text(label, style: const TextStyle(fontSize: 13)),
          ),
        ),
      );

  /// A one-tap shortcut button (sends a fixed combo regardless of sticky mods).
  Widget _shortcut(String label, String key, List<String> mods) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: FilledButton.tonal(
          style: FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            visualDensity: VisualDensity.compact,
          ),
          onPressed: () => _combo(key, mods),
          child: Text(label, style: const TextStyle(fontSize: 13)),
        ),
      );

  Widget _scrollRow(List<Widget> children) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(children: children),
      );

  List<Widget> _specialRows() => [
        // Modifiers (sticky — tap one, then a key) + the two big standalones.
        _scrollRow([
          for (final m in _modOrder) _modChip(m),
          const SizedBox(width: 10),
          _btn('Esc', 'escape'),
          _btn('Tab', 'tab'),
        ]),
        const SizedBox(height: 6),
        // Function keys (respect the sticky modifiers, e.g. Alt+F4).
        _scrollRow([for (var i = 1; i <= 12; i++) _btn('F$i', 'f$i', w: 46)]),
        const SizedBox(height: 6),
        // Navigation + editing cluster.
        _scrollRow([
          _btn('←', 'left', w: 46),
          _btn('↑', 'up', w: 46),
          _btn('↓', 'down', w: 46),
          _btn('→', 'right', w: 46),
          const SizedBox(width: 10),
          _btn('Home', 'home', w: 58),
          _btn('End', 'end'),
          _btn('PgUp', 'pageup', w: 58),
          _btn('PgDn', 'pagedown', w: 58),
          const SizedBox(width: 10),
          _btn('Ins', 'insert'),
          _btn('Del', 'delete'),
          _btn('⌫', 'backspace', w: 46),
          _btn('⏎', 'enter', w: 46),
        ]),
        const SizedBox(height: 6),
        // One-tap shortcuts.
        _scrollRow([
          _shortcut('Copy', 'c', ['ctrl']),
          _shortcut('Cut', 'x', ['ctrl']),
          _shortcut('Paste', 'v', ['ctrl']),
          _shortcut('Undo', 'z', ['ctrl']),
          _shortcut('Redo', 'y', ['ctrl']),
          _shortcut('Select all', 'a', ['ctrl']),
          _shortcut('Alt+Tab', 'tab', ['alt']),
        ]),
        const SizedBox(height: 6),
      ];

  @override
  Widget build(BuildContext context) {
    const accent = Color(0xFF4F8CFF);
    final armed = [
      for (final m in _modOrder)
        if (_mods.contains(m)) _modLabels[m]!
    ];
    return Container(
      color: const Color(0xFF11161D),
      padding: const EdgeInsets.only(top: 6, bottom: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!widget.imeVisible) ..._specialRows(),
          Padding(
            padding: const EdgeInsets.only(left: 10, right: 4),
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: _controller,
                  focusNode: _focus,
                  autofocus: true,
                  minLines: 1,
                  maxLines: 3,
                  keyboardType: TextInputType.multiline,
                  // Suggestions on is what lets Gboard/SwiftKey/Samsung glide
                  // type here; off makes Android treat the field as a visible
                  // password (raw keys only).
                  autocorrect: widget.suggestions,
                  enableSuggestions: widget.suggestions,
                  enableIMEPersonalizedLearning: widget.suggestions,
                  smartDashesType: SmartDashesType.disabled,
                  smartQuotesType: SmartQuotesType.disabled,
                  textCapitalization: TextCapitalization.none,
                  onChanged: _onChanged,
                  decoration: InputDecoration(
                    isDense: true,
                    border: const OutlineInputBorder(),
                    hintText: 'Type here — keys go to the PC',
                    // Armed modifiers stay in sight while the special keys
                    // are folded away under the phone keyboard.
                    prefixIcon: armed.isEmpty
                        ? const Icon(Icons.keyboard_alt_outlined, size: 18)
                        : Center(
                            widthFactor: 1,
                            child: Padding(
                              padding:
                                  const EdgeInsets.only(left: 12, right: 6),
                              child: Text('${armed.join('+')}+',
                                  style: const TextStyle(
                                      color: accent,
                                      fontWeight: FontWeight.w600)),
                            ),
                          ),
                    prefixIconConstraints:
                        const BoxConstraints(minWidth: 40, minHeight: 36),
                  ),
                ),
              ),
              IconButton(
                tooltip: widget.imeVisible
                    ? 'Hide phone keyboard (show special keys)'
                    : 'Show phone keyboard',
                icon: Icon(widget.imeVisible
                    ? Icons.keyboard_hide_outlined
                    : Icons.keyboard_outlined),
                onPressed: _toggleIme,
              ),
            ]),
          ),
        ],
      ),
    );
  }
}
