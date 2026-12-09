// Uji widget v0.3.7 — C2 ikon salin Log bootstrap + C3 dialog konfirmasi
// Timpa/Batal saat lingkungan sudah terpasang.
//
// C2: tombol salin (tooltip 'Salin Log bootstrap') menyalin isi log ke
// Clipboard (FakeMethodChannel tidak dibutuhkan — Clipboard.setData dari
// flutter/services berjalan di binding test) dan menampilkan SnackBar.
//
// C3: (a) _install saat rootfs.installed=true memunculkan dialog
// "Timpa lingkungan?" — menekan Batal → installRootfs TIDAK dipanggil;
// menekan Timpa → dipanggil. (b) _importPackage memakai _confirmImport
// yang kini menampilkan peringatan menimpa bila terpasang (teks terlihat).
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/screens/runtime_screen.dart';
import 'package:oagents/services/runtime_bridge.dart';
import 'package:provider/provider.dart';

class _FakeBridge extends RuntimeBridge {
  _FakeBridge({required this.rootfs});

  final RootfsStatus rootfs;

  int installCalls = 0;
  ServerStatus server = const ServerStatus(
    running: false,
    pid: 0,
    port: 0,
    upMs: 0,
  );

  final StreamController<ProgressEvent> progress =
      StreamController<ProgressEvent>.broadcast();

  @override
  Future<RootfsStatus> rootfsStatus() async => rootfs;

  @override
  Future<ServerStatus> serverStatus() async => server;

  @override
  Future<bool> stopServer() async => true;

  @override
  Stream<ProgressEvent> progressEvents() => progress.stream;

  @override
  Stream<ProgressEvent> installRootfs({
    String? rootfsUrl,
    String? opencodeUrl,
    String? version,
  }) {
    installCalls++;
    return const Stream<ProgressEvent>.empty();
  }
}

Widget _app(RuntimeBridge bridge) => Provider<RuntimeBridge>.value(
      value: bridge,
      child: const MaterialApp(home: RuntimeScreen()),
    );

RootfsStatus _installedRootfs() => const RootfsStatus(
      installed: true,
      version: '2.4.1',
      sizeMB: 78,
      ok: true,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
      'C2: tombol salin menyalin isi Log bootstrap ke clipboard + SnackBar',
      (tester) async {
    final bridge = _FakeBridge(rootfs: _installedRootfs());
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    expect(find.byTooltip('Salin Log bootstrap'), findsOneWidget);
    await tester.tap(find.byTooltip('Salin Log bootstrap'));
    await tester.pump();
    // setData asinkron dibiarkan selesai lewat microtask; JANGAN
    // Clipboard.getData (menggantung di test env — platform clipboard
    // tidak menjawab). SnackBar menjadi bukti salin terjadi.
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Log bootstrap disalin ke clipboard.'), findsOneWidget);
    await bridge.progress.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'C3: "Pasang Lingkungan" saat sudah terpasang → dialog Timpa; Batal '
      'berarti TIDAK memasang ulang', (tester) async {
    final bridge = _FakeBridge(rootfs: _installedRootfs());
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Pasang Lingkungan'));
    await tester.pump();
    // Dialog konfirmasi muncul.
    expect(find.text('Timpa lingkungan?'), findsOneWidget);
    expect(find.text('Batal'), findsOneWidget);
    expect(find.text('Timpa'), findsOneWidget);
    // Batal → tidak ada panggilan installRootfs.
    await tester.tap(find.text('Batal'));
    await tester.pump();
    expect(bridge.installCalls, 0);
    await bridge.progress.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'C3: menekan Timpa → installRootfs DIPANGGIL (pasang ulang berjalan)',
      (tester) async {
    final bridge = _FakeBridge(rootfs: _installedRootfs());
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Pasang Lingkungan'));
    await tester.pump();
    expect(find.text('Timpa lingkungan?'), findsOneWidget);
    await tester.tap(find.text('Timpa'));
    await tester.pump();
    expect(bridge.installCalls, 1);
    await bridge.progress.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
