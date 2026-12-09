// Uji perilaku stream kemajuan instalasi: EventChannel `oagents/progress`
// difake lewat setMockStreamHandler resmi flutter_test (legal di lingkungan
// test — beda dari release-AOT). Installasi rootfs di-mock pada channel
// `oagents/runtime` supaya installRootfs() memancarkan event dari fake stream.
//
// Kasus kontrak:
//  * event Map {stage:'downloading',pct:45,detail:'...'} → stream installRootfs
//    memancarkan RuntimeStage.downloading, pct 45;
//  * stage tak dikenal 'foo' → tidak melempar, didegradasi stage idle (raw);
//  * pct di-clamp ke rentang 0..100 (140 → 100, -5 → 0);
//  * event string JSON (Kotlin lama) juga diterima;
//  * event non-JSON/non-Map → didegradasi idle tanpa memutus stream.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/services/runtime_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late RuntimeBridge bridge;

  setUp(() {
    bridge = RuntimeBridge();
    // Ack mulai instalasi sukses agar yield* progressEvents() dijalankan.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), (
      MethodCall call,
    ) async {
      expect(call.method, 'installRootfs');
      expect(call.arguments, isA<Map<Object?, Object?>>());
      return <String, dynamic>{'ok': true};
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(const EventChannel('oagents/progress'), null);
  });

  /// Helper: memasang fake EventChannel `oagents/progress` yang memancarkan
  /// [events] begitu stream didengarkan, lalu menutup stream.
  void fakeProgress(List<Object?> events) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      const EventChannel('oagents/progress'),
      MockStreamHandler.inline(
        onCancel: (_) {},
        onListen: (_, MockStreamHandlerEventSink sink) {
          for (final e in events) {
            sink.success(e);
          }
          sink.endOfStream();
        },
      ),
    );
  }

  group('installRootfs — event Map dari EventChannel progress', () {
    test(
        'event {stage:downloading, pct:45, detail} → RuntimeStage.downloading '
        'pct 45', () async {
      fakeProgress([
        <String, dynamic>{
          'stage': 'downloading',
          'pct': 45,
          'detail': 'rootfs 12/28 MB',
        },
      ]);
      final received = <ProgressEvent>[];
      await for (final e in bridge.installRootfs()) {
        received.add(e);
      }
      expect(received, hasLength(1));
      expect(received.single.stage, RuntimeStage.downloading);
      expect(received.single.pct, 45);
      expect(received.single.detail, 'rootfs 12/28 MB');
    });

    test('beberapa event berurutan terbaca sebagai stream kemajuan', () async {
      fakeProgress([
        <String, dynamic>{'stage': 'downloading', 'pct': 10},
        <String, dynamic>{'stage': 'verifying', 'pct': 100},
        <String, dynamic>{'stage': 'ready', 'pct': 100},
      ]);
      final stages = <RuntimeStage>[];
      final pcts = <int>[];
      await for (final e in bridge.installRootfs()) {
        stages.add(e.stage);
        pcts.add(e.pct);
      }
      expect(stages, [
        RuntimeStage.downloading,
        RuntimeStage.verifying,
        RuntimeStage.ready,
      ]);
      expect(pcts, [10, 100, 100]);
    });
  });

  group('stage tak dikenal & bentuk aneh — tidak boleh lempar', () {
    test("stage 'foo' tak dikenal → tidak throw, stage idle/raw", () async {
      fakeProgress([
        <String, dynamic>{'stage': 'foo', 'pct': 45, 'detail': 'aneh'},
      ]);
      final received = <ProgressEvent>[];
      await for (final e in bridge.installRootfs()) {
        received.add(e);
      }
      expect(received, hasLength(1));
      expect(received.single.stage, RuntimeStage.idle);
      expect(received.single.pct, 45);
      expect(received.single.detail, 'aneh');
    });

    test('event string JSON (Kotlin lama) diterima sebagai event valid',
        () async {
      fakeProgress([
        '{"stage":"downloading","pct":45,"detail":"via string JSON"}',
      ]);
      final received = <ProgressEvent>[];
      await for (final e in bridge.installRootfs()) {
        received.add(e);
      }
      expect(received, hasLength(1));
      expect(received.single.stage, RuntimeStage.downloading);
      expect(received.single.pct, 45);
      expect(received.single.detail, 'via string JSON');
    });

    test('event non-Map non-JSON → didegradasi idle tanpa memutus stream',
        () async {
      fakeProgress([
        'crash',
        <String, dynamic>{'stage': 'downloading', 'pct': 45},
      ]);
      final received = <ProgressEvent>[];
      await for (final e in bridge.installRootfs()) {
        received.add(e);
      }
      // Event pertama didegradasi idle pct 0; event kedua tetap terkirim.
      expect(received, hasLength(2));
      expect(received[0].stage, RuntimeStage.idle);
      expect(received[0].pct, 0);
      expect(received[1].stage, RuntimeStage.downloading);
      expect(received[1].pct, 45);
    });
  });

  group('pct di-clamp 0..100', () {
    test('pct 140 → 100 dan pct -5 → 0', () async {
      fakeProgress([
        <String, dynamic>{'stage': 'downloading', 'pct': 140},
        <String, dynamic>{'stage': 'downloading', 'pct': -5},
      ]);
      final pcts = <int>[];
      await for (final e in bridge.installRootfs()) {
        pcts.add(e.pct);
      }
      expect(pcts, [100, 0]);
    });

    test('pct desimal 45.6 → dibulatkan 46', () async {
      fakeProgress([
        <String, dynamic>{'stage': 'verifying', 'pct': 45.6},
      ]);
      final received = <ProgressEvent>[];
      await for (final e in bridge.installRootfs()) {
        received.add(e);
      }
      expect(received.single.pct, 46);
    });
  });

  group('progressEvents() langsung (tanpa installRootfs)', () {
    test('stream publik membaca event yang sama', () async {
      // C4/D1: progressEvents() kini broadcast puna — pemanggilan pertama
      // progressEvents() menyalakan listener native SEKALI (sink tunggal
      // Kotlin). Urutan benar: mock dipasang → subscriber broadcast
      // dipasang → progressEvents() dipanggil (menyalakan listener →
      // onListen mock memancar event → subscriber menerima).
      fakeProgress([
        <String, dynamic>{'stage': 'downloading', 'pct': 45},
      ]);
      final received = <ProgressEvent>[];
      // Subscriber broadcast dipasang SEBELUM listener native aktif
      // (pemanggilan progressEvents() di bawah yang menyalakannya).
      final sub = bridge.progressEvents().listen(received.add);
      // Pemanggilan pertama ini menyalakan listener native → event
      // mengalir ke sub; stream broadcast tidak pernah selesai (jangan
      // await first tanpa batas — cukup drain event pertama lewat
      // microtask + delay).
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(received, isNotEmpty);
      expect(received.first.stage, RuntimeStage.downloading);
      expect(received.first.pct, 45);
    });
  });
}
