// Uji unit RuntimeBridge.importBundle — impor paket offline
// "rootfs+opencode.tar.gz". Pola mock kanal sama dengan
// runtime_bridge_test.dart (TestDefaultBinaryMessengerBinding, tanpa mockito).
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/services/runtime_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('oagents/runtime');
  late RuntimeBridge bridge;
  Object? capturedArgs;

  setUp(() {
    bridge = RuntimeBridge();
    capturedArgs = null;
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  void mock(Future<Object?>? Function(MethodCall call) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, handler);
  }

  group('RuntimeBridge — importBundle', () {
    test('argumen path diteruskan & ok-map dibalik apa adanya', () async {
      mock((call) async {
        expect(call.method, 'importBundle');
        capturedArgs = call.arguments;
        return <String, dynamic>{
          'ok': true,
          'stage': 'installing',
          'detail': 'rootfs 2.4.1 terpasang (impor)',
        };
      });
      final reply = await bridge.importBundle('/cache/rootfs+opencode.tar.gz');
      // Argumen {path} dikirim sebagai Map biasa (kontrak codec).
      expect(capturedArgs, isA<Map>());
      expect(
        (capturedArgs as Map<Object?, Object?>)['path'],
        '/cache/rootfs+opencode.tar.gz',
      );
      expect(reply['ok'], true);
      expect(reply['detail'], 'rootfs 2.4.1 terpasang (impor)');
    });

    test('hasil {ok:false, error} → BridgeException berisi pesan error',
        () async {
      mock((call) async => <String, dynamic>{
            'ok': false,
            'error': 'SHA256 rootfs paket impor tak cocok: aa11 != bb22',
          });
      await expectLater(
        bridge.importBundle('/cache/bad.tar.gz'),
        throwsA(
          isA<BridgeException>().having(
            (e) => e.message,
            'message',
            contains('SHA256 rootfs paket impor tak cocok'),
          ),
        ),
      );
    });

    test('hasil null → BridgeException (kontrak map wajib)', () async {
      mock((call) async => null);
      await expectLater(
        bridge.importBundle('/cache/x.tar.gz'),
        throwsA(isA<BridgeException>()),
      );
    });

    test('PlatformException kanal → BridgeException', () async {
      mock((call) async => throw PlatformException(
            code: 'RUNTIME_ERROR',
            message: 'berkas paket impor tidak ada: /cache/x.tar.gz',
          ));
      await expectLater(
        bridge.importBundle('/cache/x.tar.gz'),
        throwsA(
          isA<BridgeException>().having(
            (e) => e.message,
            'message',
            contains('berkas paket impor tidak ada'),
          ),
        ),
      );
    });
  });
}
