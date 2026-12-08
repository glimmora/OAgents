// Uji widget — B4 auto-fix & auto-retry startServer:
//  (a) startServer balasan retry (marker "mulai ulang" dari Kotlin setelah
//      auto-fix pra-start) → layar memanggil startServer SEKALI lagi
//      otomatis (2 panggilan total) tanpa sentuhan pengguna;
//  (b) retry kedua tetap gagal → galat tampil, TIDAK melingkar (tetap 2
//      panggilan, bukan 3+);
//  (c) galat lain (bukan marker retry) → tidak ada retry.
//
// RuntimeBridge difake dengan subclass override — pola sama dengan
// runtime_repair_test.dart (_FakeRuntimeBridge).
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/screens/runtime_screen.dart';
import 'package:oagents/services/runtime_bridge.dart';
import 'package:provider/provider.dart';

/// Marker retry yang dikirim Kotlin: {ok:false, retry:true, error:
/// "coba mulai ulang sekali lagi setelah perbaikan"} → BridgeException.
const _kRetryMsg = 'coba mulai ulang sekali lagi setelah perbaikan';

class _FakeAutoRetryBridge extends RuntimeBridge {
  _FakeAutoRetryBridge();

  ServerStatus server = const ServerStatus(
    running: false,
    pid: 0,
    port: 0,
    upMs: 0,
    lastDetail: 'belum berjalan',
  );

  /// Skrip jawaban startServer: urutan BridgeException lalu sukses.
  final List<Object> startScript = [];

  int startCalls = 0;
  int statusCalls = 0;

  final StreamController<ProgressEvent> progress =
      StreamController<ProgressEvent>.broadcast();

  @override
  Future<RootfsStatus> rootfsStatus() async => const RootfsStatus(
        installed: true,
        version: '2.4.1',
        sizeMB: 78,
        ok: true,
      );

  @override
  Future<ServerStatus> serverStatus() async {
    statusCalls++;
    return server;
  }

  @override
  Future<ServerStatus> startServer({
    int port = RuntimeBridge.defaultPort,
    String? workDir,
    Map<String, String>? extraEnv,
  }) async {
    startCalls++;
    if (startCalls <= startScript.length) {
      final step = startScript[startCalls - 1];
      if (step is BridgeException) throw step;
      return step as ServerStatus;
    }
    // Selesai skrip → sukses siap.
    server = const ServerStatus(
      running: true,
      pid: 4242,
      port: 4096,
      upMs: 900,
      ready: true,
      version: '2.4.1',
    );
    return server;
  }

  @override
  Future<bool> stopServer() async => true;

  @override
  Stream<ProgressEvent> progressEvents() => progress.stream;
}

Widget _app(RuntimeBridge bridge) => Provider<RuntimeBridge>.value(
      value: bridge,
      child: const MaterialApp(home: RuntimeScreen()),
    );

void main() {
  testWidgets(
      'B4: startServer gagal + marker retry → mulai ulang OTOMATIS '
      '(2 panggilan) lalu "Server berjalan"', (tester) async {
    final bridge = _FakeAutoRetryBridge();
    bridge.startScript.addAll([
      const BridgeException(_kRetryMsg), // percobaan 1 → auto-fix + retry
    ]);
    await tester.pumpWidget(_app(bridge));
    await tester.pump();

    await tester.tap(find.text('Mulai Server'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(bridge.startCalls, 2, reason: 'harus diulang otomatis sekali');
    expect(
      find.textContaining('Auto-fix selesai — mulai ulang server'),
      findsOneWidget,
    );
    expect(find.textContaining('Server berjalan'), findsOneWidget);
    await bridge.progress.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'B4: retry kedua tetap gagal (marker retry lagi) → TIDAK melingkar '
      '(tetap 2 panggilan), galat tampil di layar', (tester) async {
    final bridge = _FakeAutoRetryBridge();
    bridge.startScript.addAll([
      const BridgeException(_kRetryMsg),
      const BridgeException(_kRetryMsg),
    ]);
    await tester.pumpWidget(_app(bridge));
    await tester.pump();

    await tester.tap(find.text('Mulai Server'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(bridge.startCalls, 2, reason: 'maks satu retry — bukan loop');
    expect(find.textContaining(_kRetryMsg), findsWidgets);
    await bridge.progress.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'B4: galat biasa (bukan marker retry) → TANPA retry (1 panggilan)',
      (tester) async {
    final bridge = _FakeAutoRetryBridge();
    bridge.startScript.addAll([
      const BridgeException('rootfs belum terpasang'),
    ]);
    await tester.pumpWidget(_app(bridge));
    await tester.pump();

    await tester.tap(find.text('Mulai Server'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(bridge.startCalls, 1);
    expect(find.textContaining('rootfs belum terpasang'), findsWidgets);
    await bridge.progress.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
