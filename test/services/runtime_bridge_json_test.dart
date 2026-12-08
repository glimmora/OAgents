// Uji perilaku RuntimeBridge terhadap bentuk hasil kanal native `oagents/runtime`
// (kontrak toleran _ensureMap): hasil boleh Map (Kotlin baru) ATAU string JSON
// (Kotlin lama). Test berperilaku — hanya lewat mock method-channel resmi
// flutter_test, tanpa mengetahui detail implementasi internal bridge.
//
// Kasus per kontrak baru:
//  (a) handler kembalikan Map            → bridge terima normal;
//  (b) handler kembalikan STRING JSON     → di-decode, bukan "Hasil native
//      bukan JSON objek"; {ok:false,error:"x"} pada metode yang memeriksa
//      ok (startServer) tetap menghasilkan error 'x' yang benar;
//  (c) handler kembalikan String non-JSON→ BridgeException dengan pesan jelas;
//  (d) handler kembalikan null            → BridgeException.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/services/runtime_bridge.dart';

/// Data yang dikembalikan handler mock untuk satu nama metode: nama metode +
/// builder hasil native (dipanggil tiap kali metode itu dipanggil).
typedef _Reply = (String, Object? Function()?);

/// Helper: mendaftarkan handler mock di MethodChannel `oagents/runtime`
/// (nama sama dengan yang dipakai bridge → registrasi handler bekerja karena
/// const MethodChannel dengan nama identik berbagi messenger/codec).
void _mockRuntime(List<_Reply> replies) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), (
    MethodCall call,
  ) async {
    for (final r in replies) {
      if (call.method == r.$1) {
        final build = r.$2;
        return build == null ? null : build();
      }
    }
    fail('Metode native tidak terdaftar di mock: ${call.method}');
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late RuntimeBridge bridge;

  setUp(() {
    bridge = RuntimeBridge();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), null);
  });

  group('rootfsStatus — toleran terhadap bentuk hasil', () {
    test('(a) hasil Map → RootfsStatus terisi penuh', () async {
      _mockRuntime([
        (
          'rootfsStatus',
          () => <String, dynamic>{
                'installed': true,
                'version': '2.4.1',
                'sizeMB': 78.5,
                'ok': true,
              }
        ),
      ]);
      final s = await bridge.rootfsStatus();
      expect(s.installed, isTrue);
      expect(s.version, '2.4.1');
      expect(s.sizeMB, 78.5);
      expect(s.ok, isTrue);
    });

    test('(b) hasil string JSON sukses → terparse seperti Map', () async {
      _mockRuntime([
        (
          'rootfsStatus',
          () => '{"installed":true,"version":"2.4.1",'
              '"sizeMB":80,"ok":true}',
        ),
      ]);
      final s = await bridge.rootfsStatus();
      expect(s.installed, isTrue);
      expect(s.version, '2.4.1');
      expect(s.sizeMB, 80);
      expect(s.ok, isTrue);
    });

    test('(c) hasil string non-JSON → BridgeException berisi pesan kontrak',
        () async {
      _mockRuntime([('rootfsStatus', () => 'crash')]);
      await expectLater(
        bridge.rootfsStatus(),
        throwsA(
          isA<BridgeException>()
              .having((e) => e.message, 'message', contains('bukan JSON objek'))
              .having((e) => e.message, 'message', isNot(contains('null'))),
        ),
      );
    });

    test('(d) hasil null → BridgeException (bukan status kosong diam-diam)',
        () async {
      _mockRuntime([('rootfsStatus', () => null)]);
      await expectLater(
        bridge.rootfsStatus(),
        throwsA(isA<BridgeException>()),
      );
    });
  });

  group('rootfsStatus — key versi komponen opsional (kontrak baru)', () {
    test('(a) kedua key ada → RootfsStatus membawa keduanya', () async {
      _mockRuntime([
        (
          'rootfsStatus',
          () => <String, dynamic>{
                'installed': true,
                'version': '2.4.1',
                'sizeMB': 78.5,
                'ok': true,
                'agentBrowserVersion': '0.45.0',
                'python3Version': '3.12.16',
              }
        ),
      ]);
      final s = await bridge.rootfsStatus();
      expect(s.installed, isTrue);
      expect(s.agentBrowserVersion, '0.45.0');
      expect(s.python3Version, '3.12.16');
    });

    test('(b) hanya satu key → field lain null (absent), bukan kosong',
        () async {
      _mockRuntime([
        (
          'rootfsStatus',
          () => <String, dynamic>{
                'installed': true,
                'version': '2.4.1',
                'sizeMB': 78.5,
                'ok': true,
                'agentBrowserVersion': '0.45.0',
              }
        ),
      ]);
      final s = await bridge.rootfsStatus();
      expect(s.agentBrowserVersion, '0.45.0');
      expect(s.python3Version, isNull);
    });

    test('(c) tanpa kedua key (Kotlin lama) → keduanya null, data intak',
        () async {
      _mockRuntime([
        (
          'rootfsStatus',
          () => <String, dynamic>{
                'installed': true,
                'version': '2.4.1',
                'sizeMB': 78.5,
                'ok': true,
              }
        ),
      ]);
      final s = await bridge.rootfsStatus();
      expect(s.agentBrowserVersion, isNull);
      expect(s.python3Version, isNull);
      expect(s.version, '2.4.1');
      expect(s.sizeMB, 78.5);
    });
  });

  group('serverStatus — toleran terhadap bentuk hasil', () {
    test('(a) hasil Map → ServerStatus running lengkap', () async {
      _mockRuntime([
        (
          'serverStatus',
          () => <String, dynamic>{
                'running': true,
                'pid': 4321,
                'port': 4096,
                'upMs': 3661000,
              }
        ),
      ]);
      final s = await bridge.serverStatus();
      expect(s.running, isTrue);
      expect(s.pid, 4321);
      expect(s.port, 4096);
      expect(s.uptimeLabel, '01:01:01');
    });

    test('(b) hasil string JSON → tetap jadi ServerStatus valid', () async {
      _mockRuntime([
        (
          'serverStatus',
          () => '{"running":true,"pid":77,"port":4096,"upMs":5400000}',
        ),
      ]);
      final s = await bridge.serverStatus();
      expect(s.running, isTrue);
      expect(s.pid, 77);
      expect(s.uptimeLabel, '01:30:00');
    });

    test(
        '(b2) string JSON galat {ok:false,error} dari serverStatus → '
        'ServerStatus tidak running, bukan throw', () async {
      _mockRuntime([
        (
          'serverStatus',
          () => '{"ok":false,"error":"x"}',
        ),
      ]);
      final s = await bridge.serverStatus();
      // serverStatus (healthcheck) mengembalikan data — ok:false berarti
      // server mati; error disimpan sebagai data tambahan bila model membaca.
      expect(s.running, isFalse);
    });

    test('(c) hasil string non-JSON → BridgeException pesan jelas', () async {
      _mockRuntime([('serverStatus', () => 'crash')]);
      await expectLater(
        bridge.serverStatus(),
        throwsA(
          isA<BridgeException>().having(
            (e) => e.message,
            'message',
            contains('bukan JSON objek'),
          ),
        ),
      );
    });

    test('(d) hasil null → BridgeException', () async {
      _mockRuntime([('serverStatus', () => null)]);
      await expectLater(bridge.serverStatus(), throwsA(isA<BridgeException>()));
    });
  });

  group('httpProxy — toleran terhadap bentuk hasil', () {
    test('(a) hasil Map {status,body} → ProxyResponse utuh', () async {
      _mockRuntime([
        (
          'httpProxy',
          () => <String, dynamic>{'status': 200, 'body': '{"version":"2.4.1"}'},
        ),
      ]);
      final r = await bridge.httpProxy(method: 'GET', path: '/api/info');
      expect(r.status, 200);
      expect(r.body, '{"version":"2.4.1"}');
      expect(r.isOk, isTrue);
    });

    test('(b) hasil string JSON → ProxyResponse tetap terbentuk', () async {
      _mockRuntime([
        (
          'httpProxy',
          () => '{"status":200,"body":"{\\"version\\":\\"2.4.1\\"}"}'
        ),
      ]);
      final r = await bridge.httpProxy(method: 'GET', path: '/api/info');
      expect(r.status, 200);
      expect(r.body, '{"version":"2.4.1"}');
      expect(r.isOk, isTrue);
    });

    test('(c) hasil string non-JSON "crash" → BridgeException pesan jelas',
        () async {
      _mockRuntime([('httpProxy', () => 'crash')]);
      await expectLater(
        bridge.httpProxy(method: 'GET', path: '/api/info'),
        throwsA(
          isA<BridgeException>().having(
            (e) => e.message,
            'message',
            contains('bukan JSON objek'),
          ),
        ),
      );
    });

    test('(d) hasil null → BridgeException', () async {
      _mockRuntime([('httpProxy', () => null)]);
      await expectLater(
        bridge.httpProxy(method: 'GET', path: '/api/info'),
        throwsA(isA<BridgeException>()),
      );
    });
  });

  group('startServer — galat berbentuk string JSON tetap terbaca', () {
    test(
        '(b) {ok:false,error:"x"} sebagai string → BridgeException "x" '
        'bukan "startServer gagal" generik', () async {
      _mockRuntime([
        (
          'startServer',
          () => '{"ok":false,"error":"x"}',
        ),
      ]);
      await expectLater(
        bridge.startServer(),
        throwsA(
          isA<BridgeException>()
              .having((e) => e.message, 'message', 'x')
              .having(
                  (e) => e.message, 'message', isNot(contains('bukan JSON'))),
        ),
      );
    });
  });

  group('args dikirim sebagai Map ke native', () {
    test('installRootfs meneruskan map argumen (bukan string JSON)', () async {
      late Map<Object?, Object?> seenArgs;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), (
        MethodCall call,
      ) async {
        if (call.method == 'installRootfs') {
          seenArgs = call.arguments as Map<Object?, Object?>;
          return <String, dynamic>{'ok': true};
        }
        fail('Metode tidak terduga: ${call.method}');
      });
      final events = <ProgressEvent>[];
      final sub = bridge.installRootfs(version: '2.4.1').listen(events.add);
      // Kasih satu putaran event-loop agar request mulai selesai tanpa harus
      // menunggu event progress (channel event belum di-mock di test ini).
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await sub.cancel();
      expect(seenArgs['version'], '2.4.1');
      expect(seenArgs, isA<Map<Object?, Object?>>());
    });

    test('httpProxy mengirim method/path/headers sebagai Map', () async {
      late Map<Object?, Object?> seenArgs;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), (
        MethodCall call,
      ) async {
        if (call.method == 'httpProxy') {
          seenArgs = call.arguments as Map<Object?, Object?>;
          return <String, dynamic>{'status': 200, 'body': ''};
        }
        fail('Metode tidak terduga: ${call.method}');
      });
      await bridge.httpProxy(
        method: 'GET',
        path: '/api/info',
        headers: {'Accept': 'application/json'},
      );
      // Args sampai ke native sebagai Map ter-encode — bukan string JSON.
      expect(seenArgs['method'], 'GET');
      expect(seenArgs['path'], '/api/info');
      expect(seenArgs['headers'], {'Accept': 'application/json'});
      expect(seenArgs, isA<Map<Object?, Object?>>());
    });
  });
}
