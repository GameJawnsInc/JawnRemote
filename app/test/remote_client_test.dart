import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jawnremote/services/remote_client.dart';

import 'support/fake_pc.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakePc pc;
  late RemoteClient client;

  setUp(() async {
    pc = await FakePc.start();
    client = RemoteClient();
  });

  tearDown(() async {
    client.dispose();
    await pc.close();
  });

  Map<String, dynamic>? welcomeOk(Map<String, dynamic> m, Socket s) =>
      m['t'] == 'hello' ? {'t': 'welcome', 'ok': true, 'server': 'PC'} : null;

  test('rejected PIN stays authFailed (socket close does not clobber it)',
      () async {
    pc.onMsg = (m, s) {
      if (m['t'] != 'hello') return null;
      pc.send(s, {'t': 'welcome', 'ok': false, 'err': 'locked'});
      s.destroy(); // the server hangs up too
      return null;
    };
    await client.connect('127.0.0.1', pc.port, '1234');
    expect(await waitFor(() => client.state == ConnState.authFailed), isTrue);
    await Future.delayed(const Duration(milliseconds: 800));
    expect(client.state, ConnState.authFailed);
    expect(client.authError, 'locked');
    expect(client.pin, '1234');
    expect(pc.connections, 1, reason: 'no auto-reconnect after a rejection');

    // A fresh connect() clears the rejection.
    pc.onMsg = welcomeOk;
    await client.connect('127.0.0.1', pc.port, '5678');
    expect(await waitFor(() => client.isConnected), isTrue);
    expect(client.authError, '');
    expect(client.pin, '5678');
    expect(client.everConnected, isTrue);
  });

  test('fetchClipboard returns text, empty text, and coalesces', () async {
    var clip = 'hello from the PC';
    pc.onMsg = (m, s) {
      if (m['t'] == 'clipget') return {'t': 'clip', 's': clip};
      return welcomeOk(m, s);
    };
    await client.connect('127.0.0.1', pc.port, '');
    expect(await waitFor(() => client.isConnected), isTrue);

    final a = client.fetchClipboard();
    final b = client.fetchClipboard();
    expect(await a, 'hello from the PC');
    expect(await b, 'hello from the PC');
    expect(pc.count('clipget'), 1);
    expect(client.pcClipboard, 'hello from the PC');

    clip = '';
    expect(await client.fetchClipboard(), '');
  });

  test('no reply: fetchClipboard -> null, padConnect -> padNoReply',
      () async {
    pc.onMsg = welcomeOk; // ignores clipget / padconnect (old server)
    await client.connect('127.0.0.1', pc.port, '');
    expect(await waitFor(() => client.isConnected), isTrue);
    final clip = client.fetchClipboard();
    final pad = client.padConnect();
    expect(client.padNoReply, isFalse);
    expect(await clip, isNull);
    expect(await pad, isFalse);
    expect(client.padNoReply, isTrue);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('padstatus clears padNoReply', () async {
    pc.onMsg = (m, s) {
      if (m['t'] == 'padconnect') {
        return {'t': 'padstatus', 'ok': false, 'err': 'ViGEmBus missing'};
      }
      return welcomeOk(m, s);
    };
    await client.connect('127.0.0.1', pc.port, '');
    expect(await waitFor(() => client.isConnected), isTrue);
    client.padNoReply = true;
    expect(await client.padConnect(), isFalse);
    expect(client.padNoReply, isFalse);
    expect(client.padError, 'ViGEmBus missing');
  });

  test('invalid port is an error, not an endless retry', () async {
    await client.connect('127.0.0.1', 70000, '');
    expect(client.state, ConnState.error);
    expect(client.lastError, 'Invalid port.');
    await Future.delayed(const Duration(milliseconds: 400));
    expect(client.state, ConnState.error);
  });

  test('"ip:port" typed as the host is an error', () async {
    await client.connect('192.168.1.20:8770', 8770, '');
    expect(client.state, ConnState.error);
    expect(client.lastError, contains('address'));
  });

  test('refused first connect keeps retrying and reports struggling',
      () async {
    final port = pc.port;
    await pc.close(); // nothing listens there any more
    await client.connect('127.0.0.1', port, '');
    expect(client.struggling, isFalse);
    expect(await waitFor(() => client.struggling), isTrue);
    expect(client.state, ConnState.connecting);
    expect(client.lastError, contains('refused'));
    expect(client.everConnected, isFalse);
    client.disconnect();
    expect(client.struggling, isFalse);
    pc = await FakePc.start(); // for tearDown
  });

  test('a connect that finishes after disconnect() is dropped', () async {
    pc.onMsg = welcomeOk;
    final pending = client.connect('127.0.0.1', pc.port, '');
    client.disconnect();
    await pending;
    await Future.delayed(const Duration(milliseconds: 300));
    expect(client.state, ConnState.disconnected);
    expect(pc.count('hello'), 0);
  });

  test('a superseded attempt does not replace the newer one', () async {
    final other = await FakePc.start();
    other.onMsg = welcomeOk;
    pc.onMsg = welcomeOk;
    final first = client.connect('127.0.0.1', other.port, '');
    final second = client.connect('127.0.0.1', pc.port, '');
    await Future.wait([first, second]);
    expect(await waitFor(() => client.isConnected), isTrue);
    await Future.delayed(const Duration(milliseconds: 300));
    expect(other.count('hello'), 0, reason: 'stale attempt must not say hello');
    expect(pc.count('hello'), 1);
    expect(client.isConnected, isTrue);
    await other.close();
  });

  test('server that never answers the hello is explained', () async {
    await client.connect('127.0.0.1', pc.port, ''); // no onMsg -> no welcome
    expect(
        await waitFor(() => client.lastError.contains("didn't answer"),
            timeout: const Duration(seconds: 10)),
        isTrue);
    expect(client.state, ConnState.connecting);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('something that hangs up on the hello is explained', () async {
    pc.onMsg = (m, s) {
      s.destroy();
      return null;
    };
    await client.connect('127.0.0.1', pc.port, '');
    expect(await waitFor(() => client.struggling), isTrue);
    expect(client.lastError, contains('closed the connection'));
  });

  test('dropped link after a session reconnects', () async {
    pc.onMsg = welcomeOk;
    await client.connect('127.0.0.1', pc.port, '');
    expect(await waitFor(() => client.isConnected), isTrue);
    pc.sockets.first.destroy();
    expect(await waitFor(() => client.isReconnecting), isTrue);
    expect(await waitFor(() => client.isConnected), isTrue);
    expect(pc.connections, 2);
    expect(client.struggling, isFalse);
  });

  test('a character split across two reads arrives intact', () async {
    pc.onMsg = welcomeOk;
    await client.connect('127.0.0.1', pc.port, '');
    expect(await waitFor(() => client.isConnected), isTrue);
    final sock = pc.sockets.single;
    // Two frames in one write, the second cut inside the emoji's bytes.
    final bytes = utf8.encode('{"t":"apps","apps":[]}\n'
        '{"t":"clip","s":"café \u{1F600} ok"}\n');
    final cut = bytes.length - 8;
    sock.add(bytes.sublist(0, cut));
    await sock.flush();
    await Future.delayed(const Duration(milliseconds: 150));
    expect(client.pcClipboard, '');
    sock.add(bytes.sublist(cut));
    await sock.flush();
    expect(await waitFor(() => client.pcClipboard.isNotEmpty), isTrue);
    expect(client.pcClipboard, 'café \u{1F600} ok');
  });

  group('big frames', () {
    // A JawnPlay library page: up to ~260 KB on one line.
    Map<String, dynamic> libraryFrame(int items, {int id = 7}) => {
          't': 'jp',
          'cmd': 'library',
          'id': id,
          'ok': true,
          'rev': '9f2c4e7a10b3d685',
          'items': [
            for (var i = 0; i < items; i++)
              {
                'k': 'c_${i.toRadixString(16).padLeft(16, '0')}',
                'kind': i.isEven ? 'show' : 'movie',
                'title': 'Title $i · café \u{1F600}',
                'sub': '3 seasons · S02E04 next',
                'st': 'ready',
                'eps': 10,
                'watched': 3,
              },
          ],
        };

    test('one split over 15,000 reads arrives whole, in linear time',
        () async {
      final c = RemoteClient();
      addTearDown(c.dispose);
      final got = <Map<String, dynamic>>[];
      final sub = c.jpFrames.listen(got.add);
      addTearDown(sub.cancel);
      final big = libraryFrame(12000); // ~1.6 MB
      final small = {'t': 'jp', 'cmd': 'state', 'id': 8, 'ok': true};
      // The second frame starts in the big one's last read.
      final bytes =
          utf8.encode('${jsonEncode(big)}\n${jsonEncode(small)}\n');
      expect(bytes.length, greaterThan(1500000));
      // 100-byte reads, made up front so only the client's work is timed.
      final reads = [
        for (var i = 0; i < bytes.length; i += 100)
          Uint8List.fromList(bytes.sublist(
              i, i + 100 > bytes.length ? bytes.length : i + 100)),
      ];
      final sw = Stopwatch()..start();
      for (final r in reads) {
        c.debugReceive(r);
      }
      sw.stop();
      await Future<void>.delayed(Duration.zero);
      expect(got, hasLength(2));
      expect(got.first, big);
      expect(got.last, small);
      // Re-joining everything so far on every read (the quadratic way) is
      // ~11 GB of copying here: about 6 s on the dev PC. Linear is ~0.1 s.
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)),
          reason: 'took ${sw.elapsed}');
    });

    test('lines cut exactly at a read\'s edge, and many in one read', () async {
      final c = RemoteClient();
      addTearDown(c.dispose);
      final got = <Map<String, dynamic>>[];
      final sub = c.jpFrames.listen(got.add);
      addTearDown(sub.cancel);
      final a = utf8.encode('${jsonEncode({'t': 'jp', 'cmd': 'a', 'id': 1})}\n');
      final b = utf8.encode('${jsonEncode({'t': 'jp', 'cmd': 'b', 'id': 2})}\n');
      c.debugReceive(Uint8List.fromList(a)); // ends on its '\n'
      c.debugReceive(Uint8List.fromList(b.sublist(0, 5)));
      c.debugReceive(Uint8List.fromList(b.sublist(5, b.length - 1)));
      c.debugReceive(Uint8List.fromList([0x0A])); // just the '\n'
      c.debugReceive(Uint8List.fromList([...a, ...b, ...a])); // three at once
      c.debugReceive(<int>[...b]); // a plain list works too
      await Future<void>.delayed(Duration.zero);
      expect(got.map((m) => m['cmd']), ['a', 'b', 'a', 'b', 'a', 'b']);
    });

    test('a ~300 KB library reply over the socket in small writes',
        () async {
      pc.onMsg = (m, s) => m['t'] == 'hello'
          ? {
              't': 'welcome',
              'ok': true,
              'server': 'PC',
              'caps': {'jp': 1}
            }
          : null;
      await client.connect('127.0.0.1', pc.port, '');
      expect(await waitFor(() => client.isConnected), isTrue);
      final got = <Map<String, dynamic>>[];
      final sub = client.jpFrames.listen(got.add);
      final frame = libraryFrame(2200, id: 41);
      final bytes = utf8.encode('${jsonEncode(frame)}\n');
      expect(bytes.length, greaterThan(300000));
      final sock = pc.sockets.single;
      for (var i = 0; i < bytes.length; i += 3000) {
        sock.add(bytes.sublist(
            i, i + 3000 > bytes.length ? bytes.length : i + 3000));
        if (i % 30000 == 0) await sock.flush();
      }
      await sock.flush();
      expect(await waitFor(() => got.isNotEmpty), isTrue);
      expect(got.single, frame);
      expect(client.isConnected, isTrue);
      await sub.cancel();
    });
  });

  group('JawnPlay', () {
    test('caps come from each welcome; an old server has none', () async {
      var caps = <String, dynamic>{'jp': 1};
      pc.onMsg = (m, s) => m['t'] == 'hello'
          ? {'t': 'welcome', 'ok': true, 'server': 'PC', 'caps': caps}
          : null;
      expect(client.jawnPlaySupported, isFalse);
      await client.connect('127.0.0.1', pc.port, '');
      expect(await waitFor(() => client.isConnected), isTrue);
      expect(client.caps, {'jp': 1});
      expect(client.jawnPlaySupported, isTrue);

      // A reconnect lands on a server without JawnPlay support (reinstalled
      // with an older version): the old caps must not stick.
      pc.onMsg = welcomeOk;
      pc.sockets.first.destroy();
      expect(await waitFor(() => !client.isConnected), isTrue);
      expect(await waitFor(() => client.isConnected), isTrue);
      expect(pc.connections, 2);
      expect(client.caps, isEmpty);
      expect(client.jawnPlaySupported, isFalse);

      // caps.jp must be a version number to count.
      caps = {'jp': 'yes'};
      pc.onMsg = (m, s) => m['t'] == 'hello'
          ? {'t': 'welcome', 'ok': true, 'caps': caps}
          : null;
      client.disconnect();
      await client.connect('127.0.0.1', pc.port, '');
      expect(await waitFor(() => client.isConnected), isTrue);
      expect(client.jawnPlaySupported, isFalse);
    });

    test('jp frames reach jpFrames without notifying listeners', () async {
      pc.onMsg = welcomeOk;
      await client.connect('127.0.0.1', pc.port, '');
      expect(await waitFor(() => client.isConnected), isTrue);
      var notified = 0;
      client.addListener(() => notified++);
      final got = <Map<String, dynamic>>[];
      final sub = client.jpFrames.listen(got.add);
      final reply = {
        't': 'jp',
        'cmd': 'state',
        'id': 3,
        'ok': true,
        'state': {'st': 'playing', 'pos': 1000},
      };
      pc.send(pc.sockets.single, reply);
      pc.send(pc.sockets.single,
          {'t': 'jp', 'cmd': 'next', 'ok': false, 'err': 'nothing'});
      expect(await waitFor(() => got.length == 2), isTrue);
      expect(got.first, reply);
      expect(got.last['err'], 'nothing');
      expect(notified, 0);
      await sub.cancel();
    });

    test('jp() puts the routing keys after the args', () async {
      pc.onMsg = welcomeOk;
      await client.connect('127.0.0.1', pc.port, '');
      expect(await waitFor(() => client.isConnected), isTrue);
      client.jp('state', id: 41);
      client.jp('seek_to', args: {'ms': 754000});
      client.jp('vol_set',
          args: {'v': 120, 'quiet': true, 't': 'key', 'cmd': 'x', 'id': 9},
          id: 7);
      client.jp('poster', args: {'k': 'c_1'}, bulk: true);
      expect(await waitFor(() => pc.count('jp') == 4), isTrue);
      final jp = pc.received.where((m) => m['t'] == 'jp').toList();
      expect(jp[0], {'t': 'jp', 'cmd': 'state', 'id': 41});
      expect(jp[1], {'t': 'jp', 'cmd': 'seek_to', 'ms': 754000});
      expect(jp[2],
          {'t': 'jp', 'cmd': 'vol_set', 'v': 120, 'quiet': true, 'id': 7});
      expect(jp[3], {'t': 'jp', 'cmd': 'poster', 'k': 'c_1', 'lane': 'bulk'});
    });
  });

  test('exact moves and held keys: caps say so; frames carry p and k',
      () async {
    pc.onMsg = (m, s) => m['t'] == 'hello'
        ? {
            't': 'welcome',
            'ok': true,
            'caps': {'mp': 1, 'hold': 1},
          }
        : null;
    expect(client.exactMoves, isFalse);
    expect(client.holdKeys, isFalse);
    await client.connect('127.0.0.1', pc.port, '');
    expect(await waitFor(() => client.isConnected), isTrue);
    expect(client.exactMoves, isTrue);
    expect(client.holdKeys, isTrue);

    client.moveExact(1.23456, -2);
    client.move(3, -4);
    client.keyDown('shift');
    client.keyUp('shift');
    expect(await waitFor(() => pc.count('ku') == 1), isTrue);
    final ms = pc.received.where((m) => m['t'] == 'm').toList();
    expect(ms[0], {'t': 'm', 'x': 1.235, 'y': -2.0, 'p': 1});
    expect(ms[1], {'t': 'm', 'x': 3, 'y': -4}); // relative: no p
    expect(pc.received.where((m) => m['t'] == 'kd').single,
        {'t': 'kd', 'k': 'shift'});

    // An older server: neither.
    pc.onMsg = welcomeOk;
    pc.sockets.first.destroy();
    expect(await waitFor(() => !client.isConnected), isTrue);
    expect(await waitFor(() => client.isConnected), isTrue);
    expect(client.exactMoves, isFalse);
    expect(client.holdKeys, isFalse);
  });

  group('launch replies', () {
    test('every launch carries a fresh id; caps.launch says replies come',
        () async {
      Object? launchCap = 1;
      pc.onMsg = (m, s) => m['t'] == 'hello'
          ? {
              't': 'welcome',
              'ok': true,
              'caps': {'jp': 1, 'launch': launchCap},
            }
          : null;
      expect(client.launchReplies, isFalse);
      await client.connect('127.0.0.1', pc.port, '');
      expect(await waitFor(() => client.isConnected), isTrue);
      expect(client.launchReplies, isTrue);

      final a = client.launch('notepad.exe');
      final b = client.launch('https://example.com/a b');
      expect(b, greaterThan(a));
      expect(await waitFor(() => pc.count('launch') == 2), isTrue);
      final sent = pc.received.where((m) => m['t'] == 'launch').toList();
      expect(sent[0], {'t': 'launch', 'target': 'notepad.exe', 'id': a});
      expect(sent[1],
          {'t': 'launch', 'target': 'https://example.com/a b', 'id': b});

      // A reconnect to an older server: no replies to wait for, and the ids
      // carry on (never one a reply could already be on its way for).
      pc.onMsg = welcomeOk;
      pc.sockets.first.destroy();
      expect(await waitFor(() => !client.isConnected), isTrue);
      expect(await waitFor(() => client.isConnected), isTrue);
      expect(client.launchReplies, isFalse);
      final c = client.launch('x');
      expect(c, greaterThan(b));
      expect(await waitFor(() => pc.count('launch') == 3), isTrue);
      expect(pc.received.lastWhere((m) => m['t'] == 'launch'),
          {'t': 'launch', 'target': 'x', 'id': c});

      // caps.launch must be a version number to count.
      launchCap = 'yes';
      pc.onMsg = (m, s) => m['t'] == 'hello'
          ? {
              't': 'welcome',
              'ok': true,
              'caps': {'launch': launchCap},
            }
          : null;
      client.disconnect();
      await client.connect('127.0.0.1', pc.port, '');
      expect(await waitFor(() => client.isConnected), isTrue);
      expect(client.launchReplies, isFalse);
    });

    test('launched frames reach launchEvents; malformed ones are dropped',
        () async {
      pc.onMsg = (m, s) => m['t'] == 'hello'
          ? {
              't': 'welcome',
              'ok': true,
              'caps': {'launch': 1},
            }
          : null;
      await client.connect('127.0.0.1', pc.port, '');
      expect(await waitFor(() => client.isConnected), isTrue);
      var notified = 0;
      client.addListener(() => notified++);
      final got = <LaunchReply>[];
      final sub = client.launchEvents.listen(got.add);
      final s = pc.sockets.single;
      for (final f in <Map<String, dynamic>>[
        {'t': 'launched', 'id': 1, 'state': 'waiting'},
        {'t': 'launched', 'id': '1', 'state': 'ok'}, // not an id we send
        {'t': 'launched', 'id': 1.5, 'state': 'ok'},
        {'t': 'launched', 'state': 'ok'}, // no id
        {'t': 'launched', 'id': 1, 'state': 'exploded'}, // unknown state
        {'t': 'launched', 'id': 1, 'state': null},
        {'t': 'launched', 'id': 1, 'state': 7},
        {'t': 'launched', 'id': 1}, // no state
        {'t': 'launched', 'id': 1, 'state': 'ok'},
        {'t': 'launched', 'id': 2, 'state': 'failed'},
        {'t': 'launched', 'id': 3, 'state': 'already', 'extra': true},
      ]) {
        pc.send(s, f);
      }
      s.add(utf8.encode('{"t":"launched","id":4,"state":\n')); // cut short
      s.add(utf8.encode('["launched", 4, "ok"]\n')); // not an object
      pc.send(s, {'t': 'launched', 'id': 5, 'state': 'busy'});
      expect(await waitFor(() => got.length == 5), isTrue);
      await Future.delayed(const Duration(milliseconds: 100));
      expect(got, const [
        LaunchReply(1, LaunchReply.waiting),
        LaunchReply(1, LaunchReply.ok),
        LaunchReply(2, LaunchReply.failed),
        LaunchReply(3, LaunchReply.already),
        LaunchReply(5, LaunchReply.busy),
      ]);
      expect(got.map((r) => r.isFinal), [false, true, true, true, true]);
      expect(notified, 0);
      expect(client.isConnected, isTrue);
      await sub.cancel();
    });
  });

  test('a new connect forgets the last PC\'s apps and clipboard', () async {
    pc.onMsg = (m, s) {
      if (m['t'] == 'clipget') return {'t': 'clip', 's': 'secret on PC A'};
      if (m['t'] == 'getapps') {
        return {
          't': 'apps',
          'apps': [
            {'name': 'A tool', 'target': 'a.exe'}
          ]
        };
      }
      return welcomeOk(m, s);
    };
    await client.connect('127.0.0.1', pc.port, '');
    expect(await waitFor(() => client.isConnected), isTrue);
    client.requestApps();
    await client.fetchClipboard();
    expect(await waitFor(() => client.serverApps.isNotEmpty), isTrue);
    final firstSession = client.session;

    client.disconnect();
    await client.connect('127.0.0.1', pc.port, '');
    expect(client.serverApps, isEmpty);
    expect(client.pcClipboard, '');
    expect(await waitFor(() => client.isConnected), isTrue);
    expect(client.session, greaterThan(firstSession));
  });
}
