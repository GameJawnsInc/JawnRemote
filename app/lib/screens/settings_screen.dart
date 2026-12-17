import 'package:flutter/material.dart';
import '../app_scope.dart';
import '../models/feature.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final s = scope.settings;
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListenableBuilder(
        listenable: s,
        builder: (context, _) => ListView(
          children: [
            ListTile(
              title: const Text('Pointer speed'),
              subtitle: Slider(
                min: 0.4,
                max: 3.0,
                divisions: 26,
                value: s.sensitivity.clamp(0.4, 3.0),
                label: s.sensitivity.toStringAsFixed(1),
                onChanged: s.setSensitivity,
              ),
            ),
            ListTile(
              title: const Text('Scroll speed'),
              subtitle: Slider(
                min: 1,
                max: 15,
                divisions: 14,
                value: s.scrollSpeed.clamp(1, 15),
                label: s.scrollSpeed.toStringAsFixed(0),
                onChanged: s.setScrollSpeed,
              ),
            ),
            SwitchListTile(
              title: const Text('Natural scrolling'),
              subtitle: const Text('Content follows your fingers'),
              value: s.naturalScroll,
              onChanged: s.setNaturalScroll,
            ),
            SwitchListTile(
              title: const Text('Tap to click'),
              value: s.tapToClick,
              onChanged: s.setTapToClick,
            ),
            SwitchListTile(
              title: const Text('Tap, then hold to drag'),
              subtitle: const Text(
                  'Tap, then touch again and hold still a moment: a buzz, and '
                  'the left button stays down while you drag. Touching again '
                  'and moving straight off is always just a move.'),
              value: s.tapDrag,
              onChanged: s.tapToClick ? s.setTapDrag : null,
            ),
            SwitchListTile(
              title: const Text('Exact pointer'),
              subtitle: const Text(
                  'The PC cursor goes exactly as far as your finger says, '
                  'without Windows\' pointer acceleration on top, so short '
                  'moves are steady. Needs the latest PC server.'),
              value: s.exactPointer,
              onChanged: s.setExactPointer,
            ),
            SwitchListTile(
              title: const Text('Ctrl / Shift / Alt / Win for clicks'),
              subtitle: const Text(
                  'A row over the mouse buttons. Tap one for the next click; '
                  'double-tap or hold it to keep it down. Needs the latest PC '
                  'server.'),
              value: s.clickModifiers,
              onChanged: s.setClickModifiers,
            ),
            SwitchListTile(
              title: const Text('Swipe typing & suggestions'),
              subtitle: const Text(
                  'Lets your phone keyboard glide type, suggest and autocorrect '
                  'in the Keyboard panel. Turn off for raw key-by-key typing '
                  '(passwords, code).'),
              value: s.keyboardSuggestions,
              onChanged: s.setKeyboardSuggestions,
            ),
            SwitchListTile(
              title: const Text('Keep screen on'),
              subtitle: const Text('While the remote is open'),
              value: s.keepScreenOn,
              onChanged: s.setKeepScreenOn,
            ),
            SwitchListTile(
              title: const Text(
                  'Bring JawnPlay to the front when playing from the phone'),
              subtitle: const Text(
                  'So it shows on the PC\'s screen or TV, full screen for '
                  'something new. Show on TV on the JawnPlay screen works '
                  'either way.'),
              value: s.jawnPlayToFront,
              onChanged: s.setJawnPlayToFront,
            ),
            ListTile(
              title: const Text('Device name'),
              subtitle: Text(s.deviceName),
              trailing: const Icon(Icons.edit_outlined),
              onTap: () async {
                final ctrl = TextEditingController(text: s.deviceName);
                final v = await showDialog<String>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Device name'),
                    content: TextField(controller: ctrl, autofocus: true),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('Cancel')),
                      FilledButton(
                          onPressed: () => Navigator.pop(ctx, ctrl.text),
                          child: const Text('Save')),
                    ],
                  ),
                );
                if (v != null) s.setDeviceName(v);
              },
            ),
            const Divider(height: 24),
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 4, 20, 0),
              child: Text('Toolbar buttons',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 4, 20, 8),
              child: Text(
                'Show only what you use — hidden buttons disappear from the bar along the bottom of the remote.',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final f in kFeatures)
                    FilterChip(
                      label: Text(f.label),
                      selected: s.isFeatureVisible(f.key),
                      onSelected: (v) => s.setFeatureVisible(f.key, v),
                    ),
                ],
              ),
            ),
            const Divider(height: 24),
            const Padding(
              padding: EdgeInsets.all(20),
              child: Text(
                'JawnRemote connects to the JawnRemote PC server over Wi-Fi.',
                style: TextStyle(color: Colors.white38, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
