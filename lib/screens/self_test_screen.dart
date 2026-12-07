import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:oagents/models/api_result.dart';
import 'package:oagents/services/opencode_client.dart';
import 'package:oagents/services/runtime_bridge.dart';

/// Mode uji mandiri (E2E_SELF_TEST=true): aplikasi menjalankan seluruh
/// alur fake-bridge (rootfsStatus → startServer → SSE chat) tanpa
/// interference pengguna, lalu menampilkan hasil tiap langkah di layar.
///
/// Dipakai CI di emulator arm64 asli: runner arm64 tidak dapat menjalankan
/// Flutter SDK x64 (flutter-action gagal "Unable to determine Flutter
/// version ... architecture: arm64"), jadi APK uji dibangun di job x64
/// dengan --dart-define=E2E_SELF_TEST=true; job e2e memasang APK, membuka
/// layar ini, dan membaca teks hasil via `uiautomator dump`.
///
/// Mekanisme fake kanal: SUBCLASS [FakeMethodChannel] yang meng-override
/// `invokeMethod<T>` untuk menjawab dari tabel fake lokal — tanpa
/// `TestDefaultBinaryMessengerBinding`/setMockMethodCallHandler.
/// Binding test itu tidak pernah diinisialisasi di build release-AOT
/// (tidak ada `ensureInitialized`), sehingga langkah pertama self-test
/// langsung melempar dan logcat hanya berisi 'E2E: mulai' → CI timeout
/// 'tidak pernah selesai' (bukti: run 47621831383).
///
/// Kanal fake disuntik lewat constructor `RuntimeBridge(methodChannel: ...)`
/// (sudah tersedia — tidak perlu mengubah file lain). Kanal log
/// 'oagents/e2elog' TETAP native asli supaya hasil masuk logcat di
/// release-AOT; hanya kanal data yang difake.
class SelfTestScreen extends StatefulWidget {
  const SelfTestScreen({super.key});

  @override
  State<SelfTestScreen> createState() => _SelfTestScreenState();
}

class _SelfTestScreenState extends State<SelfTestScreen> {
  final List<String> _lines = <String>[];
  bool _done = false;
  bool _allPassed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  /// Tulis baris hasil ke TIGA kanal keluaran:
  /// (a) teks di layar (uiautomator — butuh UI idle);
  /// (b) [E2ELogPlugin] via MethodChannel 'oagents/e2elog' → Log.i tag
  ///     'OAgentsE2E' — SELALU masuk logcat di mode build apa pun
  ///     (debug maupun release-AOT). Ini kanal utama yang dibaca CI.
  /// (c) debugPrint — hanya efektif di mode debug (engine release tidak
  ///     mem-forward stdout ke logcat; bukti run d0035ac: 0 baris 'flutter:').
  Future<void> _logNative(String line) async {
    try {
      // Kanal ini sengaja TIDAK difake — jalan keluar satu-satunya hasil
      // self-test menuju logcat pada build release-AOT.
      await const MethodChannel('oagents/e2elog').invokeMethod<void>(
        'log',
        line,
      );
    } catch (_) {
      // Channel tak terdaftar (build produksi) — abaikan.
    }
  }

  void _log(String line) {
    // Prefix 'E2E:' agar mudah digrep.
    final full = 'E2E: $line';
    _logNative(full);
    debugPrint(full);
    if (mounted) setState(() => _lines.add(full));
  }

  Future<void> _run() async {
    final results = <String, bool>{};
    _log('mulai');

    // 1) Bangun kanal fake + runtime yang diuji (via injeksi constructor —
    //    aman release-AOT karena tidak menyentuh binaryMessenger global).
    final fake = FakeMethodChannel('oagents/runtime');
    final bridge = RuntimeBridge(methodChannel: fake);
    final client = OpencodeClient(
      bridge: bridge,
      followRetryDelay: const Duration(milliseconds: 20),
    );
    results['fake-channels'] = true;
    _log('fake-channels OK');

    // 2) rootfsStatus — rootfs terpasang (via RuntimeBridge tipe aman).
    try {
      final st = await bridge.rootfsStatus();
      final installed = st.installed && st.version == '2.4.1';
      results['rootfsStatus'] = installed;
      _log('rootfsStatus ${installed ? "OK" : "GAGAL"}');
    } catch (e) {
      results['rootfsStatus'] = false;
      _log('rootfsStatus GAGAL: $e');
    }

    // 3) startServer — proot + opencode serve (fake, via RuntimeBridge).
    try {
      final st = await bridge.startServer();
      final ok = st.running && st.port == 4096;
      results['startServer'] = ok;
      _log('startServer ${ok ? "OK" : "GAGAL"}');
    } catch (e) {
      results['startServer'] = false;
      _log('startServer GAGAL: $e');
    }

    // 4) SSE chat: /api/info + createSession + prompt → event SSE
    //    `session.execution.partial` teks "Halo" — memverifikasi jalur
    //    client→proxy→server→parser yang dipakai layar Chat nyata
    //    (OpencodeClient + ChatController), bukan panggilan kanal mentah.
    try {
      final info = await client.getInfo();
      final versionOk = info.orNull?['version']?.toString() == '2.4.1' ||
          (info.orDefault['version']?.toString() == '2.4.1');
      var sseOk = false;
      final res = await client.sendPrompt('s1', 'Halo');
      if (res is ApiOk) {
        await for (final ev in client
            .followLog(
              's1',
            )
            .timeout(const Duration(seconds: 3))) {
          final json = ev['json'];
          if (ev['event'] == 'session.execution.partial' &&
              json is Map &&
              json['delta']?.toString() == 'Halo') {
            sseOk = true;
            break;
          }
        }
      }
      final ok = versionOk && sseOk;
      results['sse-chat'] = ok;
      _log('sse-chat ${ok ? "OK" : "GAGAL"} '
          '(info:${versionOk ? "OK" : "GAGAL"} sse:${sseOk ? "OK" : "GAGAL"})');
    } catch (e) {
      results['sse-chat'] = false;
      _log('sse-chat GAGAL: $e');
    }

    _allPassed = results.values.every((v) => v);
    _done = true;
    _log('selesai ${_allPassed ? "SEMUA-LOLOS" : "ADA-GAGAL"}');
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final color =
        _done ? (_allPassed ? Colors.green : Colors.red) : Colors.amber;
    return Scaffold(
      appBar: AppBar(title: const Text('E2E Self-Test')),
      body: ListView.builder(
        itemCount: _lines.length,
        itemBuilder: (context, i) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
          child: Text(
            _lines[i],
            key: ValueKey('e2e-line-$i'),
            style: TextStyle(color: color, fontFamily: 'monospace'),
          ),
        ),
      ),
    );
  }
}

/// Subclass [MethodChannel] yang menjawab semua `invokeMethod` dari tabel
/// fake lokal TANPA menyentuh `binaryMessenger` — sehingga aman di build
/// release-AOT (nol dependensi ke binding test apa pun).
///
/// Override cukup di `invokeMethod<T>`: `invokeListMethod` dan
/// `invokeMapMethod` di Flutter SDK mendelegasikan ke `invokeMethod` ini,
/// sehingga ketiganya otomatis tercakup.
///
/// TODO(injeksi-factory): bila nanti ada kode yang MEMBUAT kanal const
/// sendiri (mis. `const MethodChannel('oagents/runtime')` tersembunyi di
/// dalam kelas lain), tambahkan parameter `MethodChannel Function(String
/// name)` (channel factory) pada kelas itu lalu suntik `FakeMethodChannel
/// .new` dari sini. RuntimeBridge/OpencodeClient saat ini sudah menerima
/// injeksi constructor, jadi TODO ini belum diperlukan.
class FakeMethodChannel extends MethodChannel {
  FakeMethodChannel(super.name);

  /// Log semua panggilan yang lewat — untuk diagnostik dan memastikan
  /// kode yang diuji benar-benar memakai kanal fake ini.
  final List<String> calls = <String>[];

  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) {
    calls.add(method);
    return Future<T?>.value(fakeResponse(method, arguments) as T?);
  }

  /// Tabel fake — logika lama setMockMethodCallHandler dipindah ke sini.
  /// Mengembalikan Map hasil sesuai metode yang dipanggil.
  static dynamic fakeResponse(String method, dynamic arguments) {
    switch (method) {
      case 'rootfsStatus':
        return <String, dynamic>{
          'installed': true,
          'version': '2.4.1',
          'sizeMB': 73,
          'ok': true,
        };
      case 'serverStatus':
        return <String, dynamic>{
          'running': true,
          'pid': 4321,
          'port': 4096,
          'upMs': 9000,
        };
      case 'startServer':
        return <String, dynamic>{'ok': true, 'pid': 4321, 'port': 4096};
      case 'stopServer':
        return <String, dynamic>{'ok': true};
      case 'httpProxy':
        return _fakeHttp(arguments);
      default:
        return <String, dynamic>{'ok': false};
    }
  }

  /// Fake httpProxy — respons HTTP sesuai path, termasuk body SSE.
  static dynamic _fakeHttp(dynamic arguments) {
    final args = arguments as Map<Object?, Object?>? ?? const {};
    final path = args['path']?.toString() ?? '';
    if (path == '/api/info') {
      return <String, dynamic>{
        'status': 200,
        'body': '{"version":"2.4.1"}',
      };
    }
    if (path == '/api/session' && args['method'] == 'POST') {
      return <String, dynamic>{
        'status': 200,
        'body': '{"sessionID":"s1"}',
      };
    }
    if (path.startsWith('/api/session/s1/prompt')) {
      return <String, dynamic>{
        'status': 200,
        'body': '{"infoID":"i1"}',
      };
    }
    if (path.startsWith('/api/session/s1/wait')) {
      return <String, dynamic>{'status': 204, 'body': ''};
    }
    if (path.contains('/log')) {
      final sse =
          'event: session.execution.partial\ndata: {"delta":"Halo"}\n\n';
      return <String, dynamic>{'status': 200, 'body': sse};
    }
    return <String, dynamic>{'status': 200, 'body': ''};
  }
}
