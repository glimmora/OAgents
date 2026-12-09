// C8: UJI INTEGRASI CHAT END-TO-END DALAM DART — format SSE PERSIS server
// opencode asli (openapi.json):
//   * POST /api/session → {data:{id:…}} (envelope data)
//   * POST /api/session/:id/prompt body {text} → 200
//   * GET /api/session/:id/log?follow=true → SSE: `event: <type>` +
//     `data: {type, data:{…}}` (SessionLogItem envelope)
//   * POST /api/session/:id/wait → 204
// Rantai yang diuji: FakeBridge.httpProxy (SSE asli) → OpencodeClient ASLI
// (SseParser + sseEventToMap) → ChatController ASLI (_onLogEvent) →
// pesan assistant streaming "echo: halo" muncul + selesai (tidak pending).
// Ini membuktikan app MERESPON saat chat dipakai, dengan format event yang
// dikirim opencode sungguhan.
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/services/chat_controller.dart';
import 'package:oagents/services/opencode_client.dart';
import 'package:oagents/services/runtime_bridge.dart';

/// Fake bridge: hanya httpProxy yang di-mock — sisanya OpencodeClient asli.
class _SseBridge extends RuntimeBridge {
  _SseBridge(this.sseBody);

  final String sseBody;

  @override
  Future<ProxyResponse> httpProxy({
    required String method,
    required String path,
    Map<String, String> headers = const {},
    String? body,
  }) async {
    if (path.contains('/api/session/') && path.contains('/log')) {
      return ProxyResponse(status: 200, body: sseBody);
    }
    if (path.startsWith('/api/session/') && path.endsWith('/prompt')) {
      return const ProxyResponse(
        status: 200,
        body: '{"data":{"id":"msg_1"}}',
      );
    }
    if (path.startsWith('/api/session/') && path.endsWith('/wait')) {
      return const ProxyResponse(status: 204, body: '');
    }
    if (method == 'POST' && path.startsWith('/api/session')) {
      // Buat sesi — envelope {data:{id}} ala server asli.
      return const ProxyResponse(
        status: 200,
        body: '{"data":{"id":"sess-1","title":"uji"}}',
      );
    }
    if (path.startsWith('/api/info')) {
      return const ProxyResponse(
        status: 200,
        body: '{"data":{"version":"2.4.1"}}',
      );
    }
    return const ProxyResponse(status: 200, body: '{}');
  }

  @override
  Future<ServerStatus> serverStatus() async => const ServerStatus(
        running: true,
        pid: 1,
        port: 4096,
        upMs: 10,
        alive: true,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
      'C8: SSE opencode asli (text.delta + envelope) → ChatController '
      'menampilkan balasan agent streaming + selesai', () async {
    const prompt = 'halo-berapa-1-tambah-1';
    const reply = 'echo: halo-berapa-1-tambah-1';
    // SSE PERSIS openapi.json: event: <type>; data: {type, data:{…}}.
    // text.delta membawa field delta (teks parsial).
    final sse = [
      'event: session.execution.started',
      'data: {"type":"session.execution.started","data":{"sessionID":"sess-1"}}',
      '',
      'event: session.text.started',
      'data: {"type":"session.text.started","data":{"sessionID":"sess-1","assistantMessageID":"m1","ordinal":0}}',
      '',
      'event: session.text.delta',
      'data: {"type":"session.text.delta","data":{"sessionID":"sess-1","assistantMessageID":"m1","ordinal":0,"delta":"$reply"}}',
      '',
      'event: session.text.ended',
      'data: {"type":"session.text.ended","data":{"sessionID":"sess-1","assistantMessageID":"m1","ordinal":0}}',
      '',
      'event: session.execution.succeeded',
      'data: {"type":"session.execution.succeeded","data":{"sessionID":"sess-1"}}',
      '',
      '',
    ].join('\n');

    final bridge = _SseBridge(sse);
    final client = OpencodeClient(
      bridge: bridge,
      followRetryDelay: const Duration(milliseconds: 5),
    );
    final controller = ChatController(client: client);
    // Prefs di-mock (channel native tidak ada di test env).
    SharedPreferences.setMockInitialValues(const <String, Object>{});
    await controller.ensurePrefsLoaded(
      await SharedPreferences.getInstance(),
    );

    // Buka sesi (ensureSession → createSession + followLog aktif).
    await controller.ensureSession();
    expect(controller.sessionId, 'sess-1',
        reason: 'sesi terbentuk dari envelope {data:{id}}');

    // Pesan user + prompt terkirim.
    await controller.sendPrompt(prompt);
    expect(
      controller.messages.any((m) => m.text.contains(prompt)),
      isTrue,
      reason: 'pesan user tampil',
    );

    // Balasan agent mengalir dari SSE (delta) — tunggu event diproses.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final assistant = controller.messages
        .where((m) => m.role.toString().contains('assistant'))
        .toList();
    expect(
      assistant.any((m) => m.text.contains(reply)),
      isTrue,
      reason: 'balasan agent "$reply" muncul dari text.delta',
    );
    // Pesan assistant tidak menggantung pending setelah execution.succeeded.
    expect(
      assistant.where((m) => m.text.contains(reply)).every((m) => !m.pending),
      isTrue,
      reason: 'tidak pending setelah execution.succeeded',
    );
    await controller.stopFollowing();
  });
}
