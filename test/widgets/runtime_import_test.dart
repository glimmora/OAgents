// Uji widget tombol "Impor paket…" (impor paket offline rootfs+opencode
// dari storage). Kanal file_picker di-mock lewat
// TestDefaultBinaryMessengerBinding.setMockMethodCallHandler — method 'any'
// mengembalikan hasil berisi path fake; RuntimeBridge difake subclass —
// pola yang sama dengan runtime_progress_ui_test.dart (_FakeRuntimeBridge).
import 'dart:io' show Platform;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/screens/runtime_screen.dart';
import 'package:oagents/services/runtime_bridge.dart';
import 'package:provider/provider.dart';

/// Kanal file_picker PERSIS seperti file_picker_io.dart — codec
/// JSONMethodCodec di desktop (host test = linux → JSONMethodCodec).
final MethodChannel kFilePickerChannel = MethodChannel(
  'miguelruivo.flutter.plugins.filepicker',
  Platform.isLinux || Platform.isWindows || Platform.isMacOS
      ? const JSONMethodCodec()
      : const StandardMethodCodec(),
);

/// Path fake yang dijamin tidak ada → dialog menampilkan ukuran
/// "tidak diketahui" tanpa menyentuh berkas sungguhan.
const String kFakePath = '/tmp/oagents-import-test-fake/rootfs+opencode.tar.gz';

/// Fake bridge: metode yang dibaca RuntimeScreen di-override total;
/// importBundle mencatat panggilan (hitungan + path) untuk asersi.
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

  /// Bila true, importBundle melempar BridgeException (impor gagal).
  bool importShouldFail = false;

  int importCalls = 0;
  final List<String> importPaths = <String>[];

  @override
  Future<RootfsStatus> rootfsStatus() async => rootfs;

  @override
  Future<ServerStatus> serverStatus() async => server;

  @override
  Future<bool> isBundled() async => false;

  @override
  Stream<ProgressEvent> progressEvents() => const Stream<ProgressEvent>.empty();

  @override
  Future<Map<String, dynamic>> importBundle(String path) async {
    importCalls++;
    importPaths.add(path);
    if (importShouldFail) {
      throw const BridgeException(
        'SHA256 rootfs paket impor tak cocok: aa11 != bb22',
      );
    }
    return <String, dynamic>{
      'ok': true,
      'stage': 'installing',
      'detail': 'rootfs 2.4.1 terpasang (impor)',
    };
  }
}

/// Mock kanal file_picker: method 'any' → [path] (null = pengguna batal).
void _mockFilePicker({String? path}) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(kFilePickerChannel, (MethodCall call) async {
    expect(call.method, 'any');
    if (path == null) return null;
    return <Map<String, dynamic>>[
      {'path': path, 'name': 'rootfs+opencode.tar.gz', 'size': 77777777},
    ];
  });
}

Widget _app(RuntimeBridge bridge) => Provider<RuntimeBridge>.value(
      value: bridge,
      child: const MaterialApp(home: RuntimeScreen()),
    );

/// Cari tombol berlabel [label] lewat leluhur ButtonStyleButton-nya
/// (pola runtime_progress_ui_test.dart / chat_screen_test.dart).
ButtonStyleButton _tombol(WidgetTester tester, String label) =>
    tester.widget<ButtonStyleButton>(find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
    ));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // Registrant plugin di host linux memasang FilePickerLinux (zenity/
    // process, bukan kanal) — paksa instance IO berbasis kanal agar mock
    // TestDefaultBinaryMessenger di bawah terpakai deterministik.
    FilePickerIO.registerWith();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(kFilePickerChannel, null);
  });

  testWidgets('rootfs belum terpasang → tombol "Impor paket…" tampil',
      (tester) async {
    final bridge = _FakeRuntimeBridge();
    await tester.pumpWidget(_app(bridge));
    await tester.pump(); // postFrameCallback: _refreshAll → status terisi
    expect(find.text('Impor paket…'), findsOneWidget);
    await tester.pumpWidget(const SizedBox()); // unmount → poll timer batal
    await tester.pump();
  });

  testWidgets(
      'rootfs sudah terpasang → tombol "Impor paket…" tetap tampil & aktif '
      '(pemulihan rootfs rusak: impor menghapus rootfs lama lalu pasang ulang)',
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
    expect(find.text('Impor paket…'), findsOneWidget);
    expect(_tombol(tester, 'Impor paket…').onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox()); // unmount → poll timer batal
    await tester.pump();
  });

  testWidgets(
      'tekan tombol → dialog konfirmasi → impor terpanggil 1× dengan path',
      (tester) async {
    final bridge = _FakeRuntimeBridge();
    _mockFilePicker(path: kFakePath);
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Impor paket…'));
    await tester.pump(); // dialog konfirmasi muncul
    expect(find.text('Impor paket offline?'), findsOneWidget);
    expect(
        find.textContaining('Ekstraksi butuh beberapa menit'), findsOneWidget);
    // Path fake tidak ada → ukuran "tidak diketahui" (tanpa crash).
    expect(find.textContaining('Ukuran: tidak diketahui'), findsOneWidget);
    await tester.tap(find.text('Impor'));
    await tester.pump(); // dialog tutup → _busy → importBundle await
    expect(bridge.importCalls, 1);
    expect(bridge.importPaths, [kFakePath]);
    // Drain 250 ms + refresh akhir: tombol aktif kembali, log mencatat.
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.pump();
    expect(_tombol(tester, 'Impor paket…').onPressed, isNotNull);
    expect(find.textContaining('Impor paket selesai'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('file picker batal (null) → impor tidak terpanggil',
      (tester) async {
    final bridge = _FakeRuntimeBridge();
    _mockFilePicker(); // null = pengguna membatalkan pemilih berkas
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Impor paket…'));
    await tester.pump();
    await tester.pump();
    expect(bridge.importCalls, 0);
    expect(find.text('Impor paket offline?'), findsNothing);
    expect(_tombol(tester, 'Impor paket…').onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
      'impor gagal (SHA salah) → pesan galat tampil + tombol aktif kembali',
      (tester) async {
    final bridge = _FakeRuntimeBridge()..importShouldFail = true;
    _mockFilePicker(path: kFakePath);
    await tester.pumpWidget(_app(bridge));
    await tester.pump();
    await tester.tap(find.text('Impor paket…'));
    await tester.pump(); // dialog
    await tester.tap(find.text('Impor'));
    await tester.pump(); // importBundle throw → kartu galat
    expect(bridge.importCalls, 1);
    // Pesan galat idiom existing: kartu "Galat runtime" + baris log.
    expect(find.textContaining('SHA256 rootfs paket impor'), findsWidgets);
    // Drain 250 ms + refresh: busy lepas di finally → tombol aktif lagi.
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.pump();
    expect(_tombol(tester, 'Impor paket…').onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
