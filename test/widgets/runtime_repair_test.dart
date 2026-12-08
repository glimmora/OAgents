// Uji widget layar RuntimeScreen — fitur kontrak Kotlin baru:
//  (a) tombol "Perbaiki Lingkungan" (Repair): dipanggil → aksi perbaikan
//      tampil di Log bootstrap; status server direfresh setelah selesai;
//      tombol di-disabled saat _busy (gating);
//  (b) tombol "Lihat Log Server" → serverLogTail → dialog scrollable
//      menampilkan 100 baris terakhir (judul + Tutup);
//  (c) Mulai Server dengan balasan ready:false → layar POLL serverStatus
//      sampai running sebelum mencetak log "Server berjalan — Port…";
//      bila polling gagal → log galat + lastDetail.
//
// RuntimeBridge difake dengan subclass override — pola yang sama dengan
// runtime_progress_ui_test.dart (_FakeRuntimeBridge): semua metode yang
// dibaca layar di-override sehingga tidak ada kanal native yang tersentuh.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/screens/runtime_screen.dart';
import 'package:oagents/services/runtime_bridge.dart';
import 'package:provider/provider.dart';

/// Fake bridge: metode yang dibaca RuntimeScreen di-override total.
class _FakeRuntimeBridge extends RuntimeBridge {
  _FakeRuntimeBridge({RootfsStatus? rootfs})
      : rootfs = rootfs ??
            const RootfsStatus(
              installed: true,
              version: '2.4.1',
              sizeMB: 78,
              ok: true,
            );

  final RootfsStatus rootfs;

  /// Status server yang dilaporkan serverStatus() — mutable supaya test
  /// bisa mengubah jawaban antar polling (mati → hidup).
  ServerStatus server = const ServerStatus(
    running: false,
    pid: 0,
    port: 0,
    upMs: 0,
    lastDetail: 'healthcheck /api/info gagal: connection refused',
  );

  /// Balasan startServer: null → BridgeException; selain itu di-return.
  ServerStatus? startReply;

  /// Gerbang startServer: bila terisi, panggilan menunggu gerbang ini.
  Completer<void>? startGate;

  /// Penghitung panggilan per metode.
  int repairCalls = 0;
  int logTailCalls = 0;
  int statusCalls = 0;
  int startCalls = 0;

  /// Jawaban repairEnvironment — default 2 aksi.
  RepairResult repairReply = const RepairResult(
    ok: true,
    actions: ['set-exec-bit /rootfs/bin/opencode', 'relink librt.so'],
  );

  /// Jawaban serverLogTail.
  ServerLogTail logTailReply = const ServerLogTail(
    ok: true,
    lines: ['opencode listening on 127.0.0.1:4096', 'ready'],
  );

  /// Gerbang repairEnvironment: bila terisi, panggilan menunggu gerbang
  /// (meniru native lambat supaya _busy terlihat di uji gating).
  Completer<void>? repairGate;

  /// Stream progress yang dikendalikan test (langganan permanen layar).
  final StreamController<ProgressEvent> progress =
      StreamController<ProgressEvent>.broadcast();

  @override
  Future<RootfsStatus> rootfsStatus() async => rootfs;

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
    final gate = startGate;
    if (gate != null) {
      await gate.future;
    }
    final reply = startReply;
    if (reply == null) {
      throw const BridgeException('proot gagal dimulai');
    }
    return reply;
  }

  @override
  Future<RepairResult> repairEnvironment() async {
    repairCalls++;
    final gate = repairGate;
    if (gate != null) {
      await gate.future;
    }
    return repairReply;
  }

  @override
  Future<ServerLogTail> serverLogTail({int lines = 100}) async {
    logTailCalls++;
    return logTailReply;
  }

  @override
  Stream<ProgressEvent> progressEvents() => progress.stream;
}

Widget _app(RuntimeBridge bridge) => Provider<RuntimeBridge>.value(
      value: bridge,
      child: const MaterialApp(home: RuntimeScreen()),
    );

ButtonStyleButton _tombol(WidgetTester tester, String label) =>
    tester.widget<ButtonStyleButton>(find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
    ));

void main() {
  testWidgets(
      'tombol "Perbaiki Lingkungan" tampil & aktif; dipanggil → aksi '
      'tampil di Log bootstrap + status direfresh', (tester) async {
    final bridge = _FakeRuntimeBridge();
    await tester.pumpWidget(_app(bridge));
    await tester.pump(); // postFrameCallback: refresh + langganan progress
    expect(find.text('Perbaiki Lingkungan'), findsOneWidget);
    expect(_tombol(tester, 'Perbaiki Lingkungan').onPressed, isNotNull);
    expect(bridge.repairCalls, 0);

    await tester.tap(find.text('Perbaiki Lingkungan'));
    await tester.pump();
    expect(bridge.repairCalls, 1);
    // Aksi perbaikan tampil di Log bootstrap.
    expect(
      find.textContaining('set-exec-bit /rootfs/bin/opencode'),
      findsOneWidget,
    );
    expect(find.textContaining('relink librt.so'), findsOneWidget);
    // Ringkasan jumlah tindakan.
    expect(
        find.textContaining('Perbaiki selesai — 2 tindakan'), findsOneWidget);
    // Status server direfresh setelah perbaikan (serverStatus dipanggil).
    expect(bridge.statusCalls, greaterThanOrEqualTo(1));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'repair balasan actions kosong → log "lingkungan sehat" tanpa aksi',
      (tester) async {
    final bridge = _FakeRuntimeBridge()
      ..repairReply = const RepairResult(ok: true, actions: []);
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Perbaiki Lingkungan'));
    await tester.pump();
    expect(bridge.repairCalls, 1);
    expect(
      find.textContaining('lingkungan sehat, tidak ada tindakan'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'gating: tombol Repair di-disabled saat _busy (perbaikan berjalan)',
      (tester) async {
    final bridge = _FakeRuntimeBridge()..repairGate = Completer<void>();
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Perbaiki Lingkungan'));
    await tester.pump();
    // Kartu sibuk "Memperbaiki…" tampil; semua tombol aksi nonaktif.
    expect(find.text('Memperbaiki…'), findsOneWidget);
    expect(_tombol(tester, 'Perbaiki Lingkungan').onPressed, isNull);
    expect(_tombol(tester, 'Mulai Server').onPressed, isNull);
    expect(_tombol(tester, 'Lihat Log Server').onPressed, isNull);
    // Kedua panggilan berikut tidak boleh terjadi saat sibuk.
    bridge.repairGate!.complete();
    await tester.pump();
    await tester.pump();
    expect(_tombol(tester, 'Perbaiki Lingkungan').onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'tombol "Lihat Log Server" → dialog menampilkan baris log + Tutup',
      (tester) async {
    final bridge = _FakeRuntimeBridge();
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    expect(find.text('Lihat Log Server'), findsOneWidget);
    await tester.tap(find.text('Lihat Log Server'));
    await tester.pump();
    expect(bridge.logTailCalls, 1);
    // Dialog muncul dengan baris log + judul + tombol Tutup.
    expect(find.text('Log server opencode'), findsOneWidget);
    expect(find.textContaining('opencode listening on 127.0.0.1:4096'),
        findsOneWidget);
    expect(find.text('Tutup'), findsOneWidget);
    // Tutup dialog → kembali ke layar runtime.
    await tester.tap(find.text('Tutup'));
    await tester.pump();
    expect(find.text('Log server opencode'), findsNothing);
    // Pembacaan log tercatat di Log bootstrap.
    expect(
      find.textContaining('Log server dibaca (2 baris terakhir)'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'Mulai Server ready:false → polling serverStatus sampai running baru '
      'log "Server berjalan — Port · PID · aktif"', (tester) async {
    final bridge = _FakeRuntimeBridge()
      ..startReply = const ServerStatus(
        running: true,
        pid: 4321,
        port: 4096,
        upMs: 0,
        ready: false, // native belum siap → layar harus polling.
      );
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Mulai Server'));
    await tester.pump();
    // Polling 1 dtk: server masih mati (default fake) → belum ada log.
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('Server berjalan — Port'), findsNothing);
    // Server menyala — polling berikutnya (detik ke-2) menemukan running.
    bridge.server = const ServerStatus(
      running: true,
      pid: 4321,
      port: 4096,
      upMs: 2000,
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(
      find.textContaining('Server berjalan — Port 4096 · PID 4321'),
      findsOneWidget,
    );
    // Tidak ada log galat polling.
    expect(find.textContaining('Galat: server tidak mencapai'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'Mulai Server polling gagal (maks percobaan) → log galat + lastDetail',
      (tester) async {
    final bridge = _FakeRuntimeBridge()
      ..startReply = const ServerStatus(
        running: true,
        pid: 4321,
        port: 4096,
        upMs: 0,
        ready: false,
      );
    // serverStatus selalu mati + lastDetail galat koneksi.
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Mulai Server'));
    await tester.pump();
    // 20 percobaan polling × 1 dtk semuanya gagal.
    for (var i = 0; i < 21; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pump();
    await tester.pump();
    expect(
      find.textContaining('Galat: server tidak mencapai berjalan'),
      findsOneWidget,
    );
    // lastDetail dari Kotlin tampil sebagai alasan (kartu galat + baris
    // log — dua lokasi, sama-sama bukti detail terbaca).
    expect(
      find.textContaining('healthcheck /api/info gagal'),
      findsWidgets,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'event progress tahap "repair"/"booting" (langganan permanen) masuk '
      'Log bootstrap tanpa tombol install berjalan', (tester) async {
    final bridge = _FakeRuntimeBridge();
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    // Emit event repair mentah (stage tak termuat enum → rawStage tampil).
    bridge.progress.add(const ProgressEvent(
      stage: RuntimeStage.idle,
      rawStage: 'repair',
      pct: 40,
      detail: 'memeriksa bit eksekusi opencode',
    ));
    await tester.pump();
    expect(find.textContaining('repair 40%'), findsOneWidget);
    expect(
        find.textContaining('memeriksa bit eksekusi opencode'), findsOneWidget);
    // Event booting juga tercatat (native memancarkan saat server start).
    bridge.progress.add(const ProgressEvent(
      stage: RuntimeStage.booting,
      rawStage: 'booting',
      pct: 10,
      detail: 'menjalankan proot',
    ));
    await tester.pump();
    expect(find.textContaining('Menjalankan server 10%'), findsOneWidget);
    await bridge.progress.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
