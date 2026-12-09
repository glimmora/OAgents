// Uji OpencodeClient lewat RuntimeBridge ASLI dengan mock method-channel
// resmi flutter_test pada kanal `oagents/runtime` (nama sama → registrasi
// handler bekerja tanpa menyentuh channel const internal bridge). Tidak ada
// jaringan dan tidak ada server — semua respons httpProxy difake sebagai
// Map hasil channel, sesuai kontrak baru bridge.
//
// File ini TIDAK menimpa opencode_client_test.dart lama (nama berbeda).
// Cakupan: mapping ProxyResponse status/body 200, body non-JSON, galat
// status, dan aliran SSE followLog yang diparse oleh parser publik.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/api_result.dart';
import 'package:oagents/services/opencode_client.dart';
import 'package:oagents/services/runtime_bridge.dart';

/// Log permintaan HTTP (method, path, body) untuk assertion.
class ProxyCallRecorder {
  final List<(String, String, String?)> calls = <(String, String, String?)>[];
}

/// Helper: memasang handler mock `oagents/runtime` yang merekam permintaan
/// (method HTTP + path) dan membalas httpProxy dari antrean [responses].
/// Bila antrean habis, membalas 404 supaya followLog berhenti (bukan loop
/// abadi) dan permintaan berikutnya tetap tercatat.
ProxyCallRecorder fakeProxyResponses(List<(int, String)> responses) {
  final rec = ProxyCallRecorder();
  final queue = List<(int, String)>.from(responses);
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), (
    MethodCall call,
  ) async {
    if (call.method == 'httpProxy') {
      final args = call.arguments as Map<Object?, Object?>;
      rec.calls.add((
        args['method']?.toString() ?? '',
        args['path']?.toString() ?? '',
        args['body']?.toString(),
      ));
      if (queue.isEmpty) {
        return <String, dynamic>{'status': 404, 'body': 'antrean habis'};
      }
      final (status, body) = queue.removeAt(0);
      return <String, dynamic>{'status': status, 'body': body};
    }
    fail('Metode native tidak terduga di mock: ${call.method}');
  });
  return rec;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late RuntimeBridge bridge;
  late OpencodeClient client;

  setUp(() {
    bridge = RuntimeBridge();
    // Jeda retry nol supaya followLog tidak menunggu 2 detik nyata.
    client = OpencodeClient(
      bridge: bridge,
      followRetryDelay: const Duration(milliseconds: 1),
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('oagents/runtime'), null);
  });

  group('httpProxy mapping status 200 body — permintaan klien', () {
    test('getInfo 200 body JSON objek → ApiOk berisi map', () async {
      fakeProxyResponses([
        (200, '{"version":"2.4.1","name":"opencode"}'),
      ]);
      final res = await client.getInfo();
      expect(res, isA<ApiOk<Map<String, dynamic>>>());
      expect(res.orNull!['version'], '2.4.1');
    });

    test('klien mengirim GET /api/info ke channel proxy', () async {
      final rec = fakeProxyResponses([
        (200, '{"version":"2.4.1"}'),
      ]);
      await client.getInfo();
      expect(rec.calls.single.$1, 'GET');
      expect(rec.calls.single.$2, '/api/info');
    });

    test(
        'ProxyResponse status 200 body string polos → ApiErr "bukan JSON '
        'valid" (mapping tetap jalan, body utuh sampai klien)', () async {
      fakeProxyResponses([
        (200, 'plain-text-bukan-json'),
      ]);
      final res = await client.getInfo();
      expect(res, isA<ApiErr<Map<String, dynamic>>>());
      expect((res as ApiErr<Map<String, dynamic>>).message,
          contains('bukan JSON valid'));
    });

    test('status 401 → ApiErr autentikasi dengan code 401', () async {
      fakeProxyResponses([
        (401, 'unauthorized'),
      ]);
      final res = await client.getInfo();
      final err = res as ApiErr<Map<String, dynamic>>;
      expect(err.code, 401);
      expect(err.message, contains('Autentikasi server opencode gagal'));
      expect(err.fallback, isEmpty);
    });

    test('status 500 → ApiErr galat HTTP + potongan body di pesan', () async {
      fakeProxyResponses([
        (500, 'internal error'),
      ]);
      final res = await client.getInfo();
      final err = res as ApiErr<Map<String, dynamic>>;
      expect(err.code, 500);
      expect(err.message, contains('500'));
    });

    test('status 204 body kosong (wait) → ApiOk(true)', () async {
      fakeProxyResponses([
        (204, ''),
      ]);
      final res = await client.waitForSession('s1');
      expect(res.orDefault, isTrue);
    });
  });

  group('createSession — mapping body 200 ke sessionID', () {
    test('body {sessionID} 200 → ApiOk id', () async {
      fakeProxyResponses([
        (200, '{"sessionID":"ses_123"}'),
      ]);
      final res = await client.createSession();
      expect(res.orDefault, 'ses_123');
    });

    test('body {} 200 tanpa sessionID → ApiErr "tanpa sessionID"', () async {
      fakeProxyResponses([
        (200, '{}'),
      ]);
      final res = await client.createSession();
      expect(res, isA<ApiErr<String>>());
      expect((res as ApiErr<String>).message, contains('sessionID'));
    });
  });

  group('listSessions — mapping status/body', () {
    test('200 array polos → SessionSummary terparse', () async {
      fakeProxyResponses([
        (
          200,
          '[{"id":"a1","title":"Riset","updatedAt":1730000000000},'
              '{"sessionID":"b2","name":"Debug"}]'
        ),
      ]);
      final res = await client.listSessions();
      final list = res.orDefault;
      expect(list, hasLength(2));
      expect(list[0].id, 'a1');
      expect(list[0].title, 'Riset');
    });

    test('200 format {sessions:[...]} juga terparse', () async {
      fakeProxyResponses([
        (200, '{"sessions":[{"id":"x","title":"Pagi"},{"id":"y"}]}'),
      ]);
      final res = await client.listSessions();
      expect(res.orDefault, hasLength(2));
      expect(res.orDefault.first.title, 'Pagi');
    });
  });

  group('followLog — SSE stream parse tanpa server', () {
    test('event SSE dari body 200 terparse dan kursor after maju', () async {
      // Percobaan pertama 503 (retry), kedua 200 dengan event seq 42.
      final sse = 'event: session.execution.partial\n'
          'data: {"seq":42,"delta":"Ha"}\n\n';
      final rec = fakeProxyResponses([
        (503, 'unavailable'),
        (200, sse),
      ]);
      final events = <Map<String, dynamic>>[];
      final retryDetails = <String>[];
      final sub =
          client.followLog('s1', onRetry: retryDetails.add).listen(events.add);
      while (events.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      // Permintaan ulang berikutnya membawa kursor after=42.
      while (!rec.calls.any((c) => c.$2.contains('after=42'))) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await sub.cancel();
      expect(events.first['event'], 'session.execution.partial');
      expect(events.first['json']!['delta'], 'Ha');
      expect(rec.calls.first.$2, '/api/session/s1/log?follow=true');
      expect(retryDetails, isNotEmpty); // 503 pertama tercatat sebagai retry.
    });

    test('404 pertama → stream berhenti tanpa event', () async {
      final rec = fakeProxyResponses([
        (404, ''),
      ]);
      final events = <Map<String, dynamic>>[];
      await for (final ev in client.followLog('s-hilang')) {
        events.add(ev);
      }
      expect(events, isEmpty);
      expect(rec.calls.single.$2, contains('/api/session/s-hilang/log'));
    });

    test('beberapa event SSE dalam satu body terparse berurutan', () async {
      final sse = 'event: session.execution.started\n'
          'data: {"seq":1}\n\n'
          'event: session.execution.partial\n'
          'data: {"seq":2,"delta":"teks"}\n\n';
      final rec = fakeProxyResponses([
        (200, sse),
      ]);
      final events = <Map<String, dynamic>>[];
      final sub = client.followLog('s2').listen(events.add);
      while (events.length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await sub.cancel();
      expect(events.map((e) => e['event']), [
        'session.execution.started',
        'session.execution.partial',
      ]);
      expect(events[1]['json']!['delta'], 'teks');
      expect(rec.calls.first.$2, '/api/session/s2/log?follow=true');
    });
  });

  group('sendPrompt — body POST terformat benar', () {
    test('POST prompt membawa body JSON {text, resume}', () async {
      final rec = fakeProxyResponses([
        (200, '{"infoID":"i1"}'),
      ]);
      final res = await client.sendPrompt('s1', 'Halo agent');
      expect(res, isA<ApiOk<Map<String, dynamic>>>());
      final call = rec.calls.single;
      expect(call.$1, 'POST');
      expect(call.$2, '/api/session/s1/prompt');
      expect(call.$3, contains('Halo agent'));
      expect(call.$3, contains('"resume":true'));
    });
  });
}
