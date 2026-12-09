// Uji widget layar RuntimeScreen — UI kemajuan hasil commit c57e814:
//  (a) persen besar "45%" + bar determinate value 0.45 saat unduh;
//  (b) label tahap "Memverifikasi checksum" saat stage verifying;
//  (c) setelah instalasi selesai tidak ada "100%" menggantung — kartu
//      progress hilang dan kartu lingkungan kembali "Terpasang";
//  (d) tombol Mulai Server saat _busy → kartu "Menjalankan…" + bar
//      indeterminate (value null), tombol nonaktif sampai selesai.
//
// RuntimeBridge difake dengan subclass override — pola yang sama dengan
// test/screens/chat_screen_test.dart (_DummyBridge): rootfsStatus,
// serverStatus, installRootfs dan startServer di-override sehingga tidak
// ada kanal native yang tersentuh; event kemajuan dikendalikan test lewat
// StreamController biasa (emit per event, lalu tutup stream).
//
// Catatan: mem-fake lewat TestDefaultBinaryMessengerBinding.setMockStreamHandler
// pada EventChannel `oagents/progress` + testWidgets terbukti menggantungkan
// suite pada Flutter 3.24.5 di lingkungan ini — event tiba dan tampil, tapi
// test tidak pernah mencapai "completed" (harus dibunuh timeout). Karena itu
// dipilih subclass fake bridge yang deterministik.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/screens/runtime_screen.dart';
import 'package:oagents/services/runtime_bridge.dart';
import 'package:provider/provider.dart';

/// Fake bridge: metode yang dibaca RuntimeScreen di-override total.
/// installRootfs mengembalikan stream yang dikendalikan test lewat
/// [emit] dan [selesaikan] supaya tiap event sempat dirender layar.
class _FakeRuntimeBridge extends RuntimeBridge {
  _FakeRuntimeBridge({RootfsStatus? rootfs, ServerStatus? server})
      : rootfs = rootfs ??
            const RootfsStatus(
              installed: false,
              version: '',
              sizeMB: 0,
              ok: true,
            ),
        server = server ??
            const ServerStatus(running: false, pid: 0, port: 0, upMs: 0);

  final RootfsStatus rootfs;
  final ServerStatus server;

  /// Gerbang startServer: bila terisi, panggilan startServer menunggu
  /// gerbang ini selesai — meniru native yang lambat supaya _busy terlihat.
  Completer<void>? startGate;

  /// Jawaban isBundled() — default false (tidak ada bundel).
  bool bundled = false;

  /// Penghitung panggilan installRootfs — dipakai tes pemasangan
  /// otomatis (harus tepat sekali, tidak berulang oleh poll).
  int installCalls = 0;

  StreamController<ProgressEvent>? _progress;

  @override
  Future<RootfsStatus> rootfsStatus() async => rootfs;

  @override
  Future<ServerStatus> serverStatus() async => server;

  @override
  Future<bool> isBundled() async => bundled;

  @override
  Stream<ProgressEvent> installRootfs({
    String? rootfsUrl,
    String? opencodeUrl,
    String? version,
  }) {
    installCalls++;
    final c = StreamController<ProgressEvent>();
    _progress = c;
    return c.stream;
  }

  @override
  Future<ServerStatus> startServer({
    int port = RuntimeBridge.defaultPort,
    String? workDir,
    Map<String, String>? extraEnv,
  }) async {
    final gate = startGate;
    if (gate != null) {
      await gate.future;
    }
    // ready:true — kontrak baru: native menyatakan server siap sehingga
    // layar tidak mem-poll 20×1 dtk di test (poll diuji file terpisah).
    return const ServerStatus(
      running: true,
      pid: 4321,
      port: 4096,
      upMs: 0,
      ready: true,
    );
  }

  /// Test memancarkan satu event kemajuan ke layar.
  void emit(ProgressEvent e) => _progress?.add(e);

  /// Menutup stream instalasi (setara endOfStream dari native).
  void selesaikan() => _progress?.close();
}

Widget _app(RuntimeBridge bridge) => Provider<RuntimeBridge>.value(
      value: bridge,
      child: const MaterialApp(home: RuntimeScreen()),
    );

/// Cari tombol aksi berlabel [label] lewat leluhur ButtonStyleButton-nya
/// (FilledButton.icon / .tonalIcon dibangun dari subclass privat yang tidak
/// bisa dicari langsung sebagai FilledButton — pola chat_screen_test.dart).
ButtonStyleButton _tombol(WidgetTester tester, String label) =>
    tester.widget<ButtonStyleButton>(find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
    ));

void main() {
  testWidgets('downloading pct 45 → teks "45%" + bar determinate value 0.45',
      (tester) async {
    final bridge = _FakeRuntimeBridge();
    await tester.pumpWidget(_app(bridge));
    await tester.pump(); // postFrameCallback: _refreshAll → kartu status terisi
    // Sebelum instalasi tidak ada persen apa pun.
    expect(find.text('45%'), findsNothing);
    await tester.tap(find.text('Pasang Lingkungan'));
    await tester.pump(); // _install dimulai, kartu progress muncul (0%)
    bridge.emit(const ProgressEvent(
      stage: RuntimeStage.downloading,
      rawStage: 'downloading',
      pct: 45,
      detail: 'rootfs 12/28 MB',
      downloaded: 12400000,
      total: 28800000,
      bps: 1800000,
    ));
    await tester.pump();
    expect(find.text('45%'), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, 0.45);
    // Label tahap Indonesia + baris detail ikut tampil di kartu.
    expect(find.text('Mengunduh rootfs'), findsOneWidget);
    expect(find.text('rootfs 12/28 MB'), findsOneWidget);
    // Baris angka manusiawi (info): byte terunduh/total + kecepatan —
    // kontrak "semua info jelas": formatBytes 12.400.000 → '11,8 MB',
    // 28.800.000 → '27,5 MB'; speedText basis 1000: 1.800.000 B/s →
    // '1,8 MB/s'. Baris angka yang sama juga tercatat di log bootstrap →
    // findsWidgets (bukan satu).
    expect(
      find.textContaining('11,8 MB / 27,5 MB'),
      findsWidgets,
    );
    expect(find.textContaining('1,8 MB/s'), findsWidgets);
    bridge.selesaikan();
    await tester.pump();
    await tester.pumpWidget(const SizedBox()); // unmount → poll timer batal
    await tester.pump();
  });

  testWidgets(
    'downloading tanpa field byte (Kotlin lama) → fallback baris detail '
    'ber-persen dipakai sebagai baris angka',
    (tester) async {
      final bridge = _FakeRuntimeBridge();
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      await tester.tap(find.text('Pasang Lingkungan'));
      await tester.pump();
      // Event gaya lama: hanya pct + detail "rootfs 45%" (tanpa byte).
      bridge.emit(const ProgressEvent(
        stage: RuntimeStage.downloading,
        rawStage: 'downloading',
        pct: 45,
        detail: 'rootfs 45%',
      ));
      await tester.pump();
      expect(find.text('45%'), findsOneWidget);
      // Detail ber-angka dipromosikan ke baris info persis sekali —
      // baris detail tidak dicetak dobel (angka sudah mewakilinya).
      expect(find.text('rootfs 45%'), findsOneWidget);
      bridge.selesaikan();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'kartu server berjalan → baris info "Port · PID · aktif" telas jelas',
    (tester) async {
      // Server hidup 5 menit di port 4096, pid 1234.
      final bridge = _FakeRuntimeBridge(
        rootfs: const RootfsStatus(
          installed: true,
          version: '2.4.1',
          sizeMB: 78,
          ok: true,
        ),
        server: const ServerStatus(
          running: true,
          pid: 1234,
          port: 4096,
          upMs: 5 * 60 * 1000,
        ),
      );
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      // Kontrak "semua info jelas": port, PID, uptime sebagai baris angka.
      expect(find.textContaining('Port 4096'), findsOneWidget);
      expect(find.textContaining('PID 1234'), findsOneWidget);
      expect(find.textContaining('aktif 00:05:00'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'kartu server berhenti / data null → tanpa baris info kosong',
    (tester) async {
      final bridge = _FakeRuntimeBridge();
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      // serverStatus() null dari fake default masih menunggu — cukup
      // pastikan tidak ada teks kosong di seluruh layar; server berhenti
      // tidak merender baris "Port null" dsb.
      expect(find.text(''), findsNothing);
      expect(find.textContaining('Tidak berjalan'), findsOneWidget);
      expect(find.textContaining('Port —'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
      'stage verifying → label "Memverifikasi checksum" tampil di kartu',
      (tester) async {
    final bridge = _FakeRuntimeBridge();
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Pasang Lingkungan'));
    await tester.pump();
    bridge.emit(const ProgressEvent(
      stage: RuntimeStage.verifying,
      rawStage: 'verifying',
      pct: 100,
      detail: 'sha256 rootfs ok',
    ));
    await tester.pump();
    expect(find.text('Memverifikasi checksum'), findsOneWidget);
    expect(find.text('sha256 rootfs ok'), findsOneWidget);
    bridge.selesaikan();
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'stream selesai → kartu progress hilang, tanpa "100%" menggantung '
      '(kartu lingkungan kembali "Terpasang")', (tester) async {
    final bridge = _FakeRuntimeBridge(
      rootfs: const RootfsStatus(
        installed: true,
        version: '2.4.1',
        sizeMB: 78,
        ok: true,
      ),
    );
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    // Kartu lingkungan terpasang menampilkan ukuran jelas: tanpa
    // sizeBytes, sizeMB 78 → '78,0 MB' (label ukuran manusiawi).
    expect(find.textContaining('78,0 MB'), findsOneWidget);
    expect(find.textContaining('Terpasang — opencode 2.4.1'), findsOneWidget);
    await tester.tap(find.text('Pasang Lingkungan'));
    await tester.pump();
    // C3 (v0.3.7): lingkungan sudah terpasang → dialog Timpa muncul;
    // tekan Timpa supaya instalasi sungguhan (fake) berjalan.
    expect(find.text('Timpa lingkungan?'), findsOneWidget);
    await tester.tap(find.text('Timpa'));
    await tester.pump();
    bridge.emit(const ProgressEvent(
      stage: RuntimeStage.downloading,
      rawStage: 'downloading',
      pct: 80,
      detail: 'rootfs 40/56 MB',
    ));
    await tester.pump();
    expect(find.text('80%'), findsOneWidget);
    // Event terakhir 100%+ready TIDAK dirender sebagai kartu menggantung:
    // stage 'ready' tidak termasuk tahap "installing" sehingga kartu langsung
    // disembunyikan — persis perilaku anti-"100% menggantung" yang diuji.
    bridge.emit(const ProgressEvent(
      stage: RuntimeStage.ready,
      rawStage: 'ready',
      pct: 100,
      detail: '',
    ));
    await tester.pump();
    // …lalu setelah stream selesai + finally, tidak boleh menggantung.
    bridge.selesaikan();
    await tester.pump();
    await tester.pump();
    expect(find.text('100%'), findsNothing);
    expect(find.text('80%'), findsNothing);
    // Bar progress kartu instalasi disembunyikan setelah selesai.
    expect(find.byType(LinearProgressIndicator), findsNothing);
    // Kartu lingkungan kembali menampilkan status sesungguhnya.
    expect(find.textContaining('Terpasang — opencode 2.4.1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
    'kartu lingkungan sizeBytes (Kotlin baru) → ukuran byte terformat jelas',
    (tester) async {
      // 246.800.000 byte ≈ 235,4 MB — ukuran realistis rootfs terpasang.
      final bridge = _FakeRuntimeBridge(
        rootfs: const RootfsStatus(
          installed: true,
          version: '2.4.1',
          sizeMB: 235,
          ok: true,
          sizeBytes: 246800000,
        ),
      );
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      // sizeBytes menang atas sizeMB: baris info "Terpasang — opencode
      // 2.4.1 · 235 MB" (235,36 MB → pembulatan 235, ≥100 tanpa desimal).
      expect(
        find.textContaining('Terpasang — opencode 2.4.1 · 235 MB'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
      'tombol Mulai Server saat _busy → kartu "Menjalankan…" + bar '
      'indeterminate (value null), tombol nonaktif lalu aktif kembali',
      (tester) async {
    final bridge = _FakeRuntimeBridge(
      rootfs: const RootfsStatus(
        installed: true,
        version: '2.4.1',
        sizeMB: 78,
        ok: true,
      ),
    )..startGate = Completer<void>();
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Mulai Server'));
    await tester.pump();
    // Kartu sibuk tampil dengan bar indeterminate (value == null).
    expect(find.text('Menjalankan…'), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, isNull);
    // Busy-guard: tombol aksi nonaktif selama menunggu native.
    expect(_tombol(tester, 'Mulai Server').onPressed, isNull);
    expect(_tombol(tester, 'Pasang Lingkungan').onPressed, isNull);
    // Native selesai → kartu sibuk hilang, tombol aktif kembali.
    bridge.startGate!.complete();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('Menjalankan…'), findsNothing);
    expect(_tombol(tester, 'Mulai Server').onPressed, isNotNull);
    // Kontrak baru: startServer menjawab ready:true → server berjalan,
    // log "Server berjalan — Port · PID · aktif" tercetak di Log bootstrap
    // (bukan menunggu polling 20×1 dtk; serverStatus fake melaporkan
    // mati sehingga kartu server kembali dari refresh _refreshServer).
    expect(find.textContaining('Server berjalan — Port 4096'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  // ------------------------------------------------- pemasangan otomatis

  testWidgets(
    'bundled && !installed → pemasangan otomatis terpicu sekali saat '
    'pembukaan (kartu unduhan 0% + bar tampil)',
    (tester) async {
      final bridge = _FakeRuntimeBridge(
        rootfs: const RootfsStatus(
          installed: false,
          version: '',
          sizeMB: 0,
          ok: true,
          bundled: true,
        ),
      );
      await tester.pumpWidget(_app(bridge));
      await tester.pump(); // postFrameCallback → _refreshAll → auto-install
      // Pemasangan terpicu tepat sekali: _maybeAutoInstall menandai tried
      // sebelum invoke sehingga poll 5 detik tidak memicu ulang.
      expect(bridge.installCalls, 1);
      // Kartu progress instalasi existing: label tahap + 0% + bar.
      expect(find.text('Mengunduh rootfs'), findsOneWidget);
      expect(find.text('0%'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      // Baris info kartu lingkungan: bundel siap memasang otomatis.
      expect(
        find.textContaining('Bundel siap — memasang otomatis'),
        findsOneWidget,
      );
      // Poll 5 detik tidak menambah panggilan instalasi.
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 5));
      expect(bridge.installCalls, 1);
      // Selesaikan stream supaya layar bersih sebelum unmount.
      bridge.selesaikan();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'bundled false && tidak ada bundel → pemasangan otomatis TIDAK terpicu',
    (tester) async {
      final bridge = _FakeRuntimeBridge(); // rootfs default: bundled false
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      await tester.pump(); // fallback isBundled() (false) juga selesai
      expect(bridge.installCalls, 0);
      // Kartu progress tidak muncul: masih menunggu pengguna.
      expect(find.text('0%'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'field bundled kosong (Kotlin lama) → fallback isBundled() true '
    'memantik pemasangan otomatis',
    (tester) async {
      // rootfsStatus tidak membawa field bundled → layar bertanya lewat
      // isBundled() yang membalas true.
      final bridge = _FakeRuntimeBridge()
        ..bundled = true; // rootfs.bundled masih false (field kosong)
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      await tester.pump(); // _maybeAutoInstall → fallback isBundled()
      expect(bridge.installCalls, 1);
      expect(find.text('Mengunduh rootfs'), findsOneWidget);
      expect(find.text('0%'), findsOneWidget);
      bridge.selesaikan();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'bundled && installed → tidak memasang ulang otomatis',
    (tester) async {
      // Rootfs sudah terpasang dan bundel tetap ada — tidak boleh ada
      // instalasi ulang saat app dibuka.
      final bridge = _FakeRuntimeBridge(
        rootfs: const RootfsStatus(
          installed: true,
          version: '2.4.1',
          sizeMB: 78,
          ok: true,
          bundled: true,
        ),
      );
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      await tester.pump(); // _maybeAutoInstall mengecek: sudah terpasang
      expect(bridge.installCalls, 0);
      expect(find.text('0%'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      // Kartu lingkungan tetap menampilkan Terpasang, bukan baris bundel.
      expect(find.textContaining('Bundel siap'), findsNothing);
      expect(
        find.textContaining('Terpasang — opencode 2.4.1'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  // ----------------------------- versi komponen rootfs (kontrak baru)

  testWidgets(
    'rootfs dengan agentBrowserVersion + python3Version → baris kecil '
    '"agent-browser … · python3 …" tampil di kartu lingkungan',
    (tester) async {
      final bridge = _FakeRuntimeBridge(
        rootfs: const RootfsStatus(
          installed: true,
          version: '2.4.1',
          sizeMB: 78,
          ok: true,
          agentBrowserVersion: '0.45.0',
          python3Version: '3.12.16',
        ),
      );
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      // Baris status lama utuh, baris versi komponen menyusul di bawahnya.
      expect(find.textContaining('Terpasang — opencode 2.4.1'), findsOneWidget);
      expect(find.textContaining('agent-browser 0.45.0'), findsOneWidget);
      expect(find.textContaining('python3 3.12.16'), findsOneWidget);
      // Gabungan satu baris gaya konsisten (pemisah " · ").
      expect(
        find.textContaining('agent-browser 0.45.0 · python3 3.12.16'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'rootfs hanya agentBrowserVersion → hanya komponen itu tampil '
    '(python3 tidak dirender teksnya)',
    (tester) async {
      final bridge = _FakeRuntimeBridge(
        rootfs: const RootfsStatus(
          installed: true,
          version: '2.4.1',
          sizeMB: 78,
          ok: true,
          agentBrowserVersion: '0.45.0',
        ),
      );
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      expect(find.textContaining('agent-browser 0.45.0'), findsOneWidget);
      expect(find.textContaining('python3'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'rootfs tanpa kedua field versi (Kotlin lama) → tanpa baris versi '
    '(perilaku lama tidak berubah)',
    (tester) async {
      final bridge = _FakeRuntimeBridge(
        rootfs: const RootfsStatus(
          installed: true,
          version: '2.4.1',
          sizeMB: 78,
          ok: true,
        ),
      );
      await tester.pumpWidget(_app(bridge));
      await tester.pump();
      expect(find.textContaining('Terpasang — opencode 2.4.1'), findsOneWidget);
      expect(find.textContaining('agent-browser'), findsNothing);
      expect(find.textContaining('python3'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
}
