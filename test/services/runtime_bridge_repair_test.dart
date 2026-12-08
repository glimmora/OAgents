// Uji unit RuntimeBridge.repairEnvironment & RuntimeBridge.serverLogTail —
// kontrak Kotlin baru (pola mock kanal sama dengan runtime_bridge_test.dart
// lewat TestDefaultBinaryMessengerBinding, tanpa mockito, tanpa jaringan).
//
// Kasus kontrak:
//  * repairEnvironment balasan {ok, actions:[...]} Map → RepairResult
//    membawa daftar aksi;
//  * actions kosong / absent → list kosong (lingkungan sehat);
//  * balasan string JSON (Kotlin lama) juga diterima;
//  * {ok:false, error} → BridgeException berisi pesan error;
//  * serverLogTail balasan {ok, lines:[...]} → list baris apa adanya;
//  * lines string JSON juga terparse; null/aneh → BridgeException.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/services/runtime_bridge.dart';

typedef _Reply = (String, Map<String, dynamic>, Object? Function()?);

void _mockRuntime(List<_Reply> replies) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), (
    MethodCall call,
  ) async {
    for (final r in replies) {
      if (call.method == r.$1) {
        final build = r.$3;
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

  group('RuntimeBridge — repairEnvironment', () {
    test('{ok, actions} Map → RepairResult membawa daftar aksi', () async {
      _mockRuntime([
        (
          'repairEnvironment',
          <String, dynamic>{},
          () => <String, dynamic>{
                'ok': true,
                'actions': [
                  'set-exec-bit /rootfs/bin/opencode',
                  'relink opencode → librt.so',
                  'restart server',
                ],
              }
        ),
      ]);
      final res = await bridge.repairEnvironment();
      expect(res.ok, isTrue);
      expect(res.actions, hasLength(3));
      expect(res.actions.first, 'set-exec-bit /rootfs/bin/opencode');
      expect(res.actions.last, 'restart server');
    });

    test('actions kosong → list kosong (lingkungan sehat)', () async {
      _mockRuntime([
        (
          'repairEnvironment',
          <String, dynamic>{},
          () => <String, dynamic>{'ok': true, 'actions': <String>[]},
        ),
      ]);
      final res = await bridge.repairEnvironment();
      expect(res.ok, isTrue);
      expect(res.actions, isEmpty);
    });

    test('actions absent (tidak dikirim) → list kosong aman', () async {
      _mockRuntime([
        (
          'repairEnvironment',
          <String, dynamic>{},
          () => <String, dynamic>{'ok': true}
        ),
      ]);
      final res = await bridge.repairEnvironment();
      expect(res.actions, isEmpty);
    });

    test('balasan string JSON (kontrak toleran) → terparse sama', () async {
      _mockRuntime([
        (
          'repairEnvironment',
          <String, dynamic>{},
          () => '{"ok":true,"actions":["chmod +x opencode"]}',
        ),
      ]);
      final res = await bridge.repairEnvironment();
      expect(res.ok, isTrue);
      expect(res.actions, ['chmod +x opencode']);
    });

    test('actions sebagai elemen non-String → di-map ke string', () async {
      _mockRuntime([
        (
          'repairEnvironment',
          <String, dynamic>{},
          () => <String, dynamic>{
                'ok': true,
                'actions': <dynamic>[1, true],
              }
        ),
      ]);
      final res = await bridge.repairEnvironment();
      expect(res.actions, ['1', 'true']);
    });

    test('{ok:false, error} → BridgeException berisi pesan', () async {
      _mockRuntime([
        (
          'repairEnvironment',
          <String, dynamic>{},
          () => <String, dynamic>{
                'ok': false,
                'error': 'rootfs tidak ditemukan',
              }
        ),
      ]);
      await expectLater(
        bridge.repairEnvironment(),
        throwsA(
          isA<BridgeException>().having(
            (e) => e.message,
            'message',
            contains('rootfs tidak ditemukan'),
          ),
        ),
      );
    });

    test('hasil null → BridgeException (kontrak map wajib)', () async {
      _mockRuntime([('repairEnvironment', <String, dynamic>{}, null)]);
      await expectLater(
        bridge.repairEnvironment(),
        throwsA(isA<BridgeException>()),
      );
    });
  });

  group('RuntimeBridge — serverLogTail', () {
    test('{ok, lines} Map → list baris apa adanya', () async {
      _mockRuntime([
        (
          'serverLogTail',
          {'lines': 100},
          () => <String, dynamic>{
                'ok': true,
                'lines': ['line-1', 'line-2', 'line-3'],
              }
        ),
      ]);
      final tail = await bridge.serverLogTail();
      expect(tail.ok, isTrue);
      expect(tail.lines, ['line-1', 'line-2', 'line-3']);
    });

    test('argumen lines diteruskan ke native', () async {
      late Map<Object?, Object?> seenArgs;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), (
        MethodCall call,
      ) async {
        if (call.method == 'serverLogTail') {
          seenArgs = call.arguments as Map<Object?, Object?>;
          return <String, dynamic>{'ok': true, 'lines': <String>[]};
        }
        fail('Metode tidak terduga: ${call.method}');
      });
      await bridge.serverLogTail(lines: 50);
      expect(seenArgs['lines'], 50);
    });

    test('lines kosong → list kosong (belum ada log)', () async {
      _mockRuntime([
        (
          'serverLogTail',
          {'lines': 100},
          () => <String, dynamic>{'ok': true, 'lines': <String>[]},
        ),
      ]);
      final tail = await bridge.serverLogTail();
      expect(tail.lines, isEmpty);
    });

    test('balasan string JSON → baris terparse (kontrak toleran)', () async {
      _mockRuntime([
        (
          'serverLogTail',
          {'lines': 100},
          () => '{"ok":true,"lines":["opencode listening on 4096"]}',
        ),
      ]);
      final tail = await bridge.serverLogTail();
      expect(tail.ok, isTrue);
      expect(tail.lines, ['opencode listening on 4096']);
    });

    test('{ok:false, error} → BridgeException', () async {
      _mockRuntime([
        (
          'serverLogTail',
          {'lines': 100},
          () => <String, dynamic>{
                'ok': false,
                'error': 'log tidak tersedia',
              }
        ),
      ]);
      await expectLater(
        bridge.serverLogTail(),
        throwsA(
          isA<BridgeException>().having(
            (e) => e.message,
            'message',
            contains('log tidak tersedia'),
          ),
        ),
      );
    });

    test('hasil null → BridgeException', () async {
      _mockRuntime([
        ('serverLogTail', {'lines': 100}, null),
      ]);
      await expectLater(
        bridge.serverLogTail(),
        throwsA(isA<BridgeException>()),
      );
    });
  });
}
