import 'dart:convert';

/// One step in a macro: a key combo, typed text, an app/URL launch, or a pause.
class MacroStep {
  final String type; // 'key' | 'text' | 'launch' | 'delay'
  final String value; // key name / text / launch target / milliseconds
  final List<String> mods; // modifiers for a 'key' step: ctrl/alt/shift/win

  const MacroStep({required this.type, this.value = '', this.mods = const []});

  MacroStep copyWith({String? type, String? value, List<String>? mods}) =>
      MacroStep(
        type: type ?? this.type,
        value: value ?? this.value,
        mods: mods ?? this.mods,
      );

  Map<String, dynamic> toJson() => {'type': type, 'value': value, 'mods': mods};

  factory MacroStep.fromJson(Map<String, dynamic> j) => MacroStep(
        type: (j['type'] ?? 'key').toString(),
        value: (j['value'] ?? '').toString(),
        mods: ((j['mods'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(),
      );

  /// Short human-readable description for the editor's step list.
  String get summary {
    switch (type) {
      case 'key':
        final combo = [...mods.map(_cap), if (value.isNotEmpty) _cap(value)];
        return combo.isEmpty ? 'Key' : combo.join(' + ');
      case 'text':
        return 'Type  "$value"';
      case 'launch':
        return 'Launch  $value';
      case 'delay':
        return 'Wait  ${value.isEmpty ? '0' : value} ms';
      default:
        return type;
    }
  }

  static String _cap(String s) =>
      s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}';
}

/// Named keys the PC server knows (server/input_win.py `VK`). It also accepts
/// them with spaces, dashes or underscores ("page down"). Any single
/// character is a key too.
const Set<String> kKeyNames = {
  'enter', 'return', 'backspace', 'bksp', 'tab', 'escape', 'esc', 'space',
  'left', 'up', 'right', 'down', 'delete', 'del', 'insert', 'ins',
  'home', 'end', 'pageup', 'pagedown', 'pgup', 'pgdn', 'pgdown',
  'capslock', 'caps', 'numlock', 'scrolllock', 'pause',
  'printscreen', 'prtsc', 'printscr', 'prtscn', 'apps', 'menu_key',
  'ctrl', 'control', 'lctrl', 'rctrl', 'alt', 'lalt', 'ralt',
  'shift', 'lshift', 'rshift', 'win', 'lwin', 'rwin', 'meta',
  'volumeup', 'volumedown', 'volumemute', 'mute',
  'medianext', 'mediaprev', 'mediastop', 'mediaplaypause', 'playpause',
  'browserback', 'browserforward',
  'f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8', 'f9', 'f10', 'f11', 'f12',
  'f13', 'f14', 'f15', 'f16', 'f17', 'f18', 'f19', 'f20', 'f21', 'f22',
  'f23', 'f24',
};

const Map<String, String> _modAliases = {
  'ctrl': 'ctrl', 'control': 'ctrl', 'ctl': 'ctrl',
  'alt': 'alt', 'option': 'alt',
  'shift': 'shift',
  'win': 'win', 'windows': 'win', 'meta': 'win', 'cmd': 'win', 'super': 'win',
};

/// Reads what was typed into a macro step's Key field: a key name or one
/// character, optionally with modifiers in front ("Ctrl+Shift+Esc", "ctrl +").
/// Returns null when it isn't something the PC can press.
({String key, Set<String> mods})? parseKeyCombo(String raw) {
  var t = raw.trim().toLowerCase();
  if (t.isEmpty) return null;
  final mods = <String>{};
  String key;
  if (t.length == 1) {
    key = t;
  } else {
    // A trailing '+' is the plus key itself ("ctrl++" or "ctrl+").
    final plusKey = t.endsWith('+');
    if (plusKey) t = t.substring(0, t.length - 1);
    final parts = t.split('+').map((p) => p.trim()).toList();
    if (plusKey) {
      if (parts.last.isEmpty) parts.removeLast(); // "ctrl++"
      key = '+';
    } else {
      key = parts.removeLast();
    }
    for (final p in parts) {
      final m = _modAliases[p];
      if (m == null) return null; // only one key per step
      mods.add(m);
    }
  }
  if (key.runes.length != 1 && !kKeyNames.contains(key)) {
    final norm = key.replaceAll(RegExp(r'[\s_-]'), '');
    if (!kKeyNames.contains(norm)) return null;
    key = norm;
  }
  return (key: key, mods: mods);
}

/// A user-defined button: a label/icon/color and an ordered list of steps that
/// fire over the existing key/text/launch protocol when tapped.
class Macro {
  final String label;
  final String icon; // keyword (see widgets/macro_style.dart)
  final String color; // RRGGBB hex
  final List<MacroStep> steps;

  const Macro({
    required this.label,
    this.icon = 'bolt',
    this.color = '4F8CFF',
    this.steps = const [],
  });

  Macro copyWith({
    String? label,
    String? icon,
    String? color,
    List<MacroStep>? steps,
  }) =>
      Macro(
        label: label ?? this.label,
        icon: icon ?? this.icon,
        color: color ?? this.color,
        steps: steps ?? this.steps,
      );

  Map<String, dynamic> toJson() => {
        'label': label,
        'icon': icon,
        'color': color,
        'steps': steps.map((s) => s.toJson()).toList(),
      };

  factory Macro.fromJson(Map<String, dynamic> j) => Macro(
        label: (j['label'] ?? '').toString(),
        icon: (j['icon'] ?? 'bolt').toString(),
        color: (j['color'] ?? '4F8CFF').toString(),
        steps: ((j['steps'] as List?) ?? const [])
            .map((e) => MacroStep.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  String encode() => jsonEncode(toJson());

  static Macro? decode(String s) {
    try {
      return Macro.fromJson(jsonDecode(s) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }
}
