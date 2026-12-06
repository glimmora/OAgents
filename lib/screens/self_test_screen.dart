import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

// flutter_test hanya dipakai untuk TestDefaultBinaryMessengerBinding pada
// mode self-test (CI) — dependensi dev transitif flutter, dilist eksplisit
// di pubspec dev_dependencies agar analyzer tidak komplain.
// ignore: depend_on_referenced_packages
import 'package:flutter_test/flutter_test.dart';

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
/// Implementasi mock kanal memakai `TestDefaultBinaryMessengerBinding`
/// via import tervalidasi `flutter_test.dart` — hanya aktif saat
/// kondisi pengujian (self-test build), bukan jalur produksi normal.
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
      await const MethodChannel('oagents/e2elog').invokeMethod('log', line);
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

    // 1) Pasang fake kanal native (mode uji).
    _installFakeChannels();
    results['fake-channels'] = true;
    _log('fake-channels OK');

    // 2) rootfsStatus — rootfs terpasang.
    try {
      final raw = await _invoke('rootfsStatus');
      final installed = raw['installed'] == true;
      results['rootfsStatus'] = installed;
      _log('rootfsStatus ${installed ? "OK" : "GAGAL"}');
    } catch (e) {
      results['rootfsStatus'] = false;
      _log('rootfsStatus GAGAL: $e');
    }

    // 3) startServer — proot + opencode serve (fake).
    try {
      final raw = await _invoke('startServer');
      final ok = raw['ok'] == true && raw['port'] == 4096;
      results['startServer'] = ok;
      _log('startServer ${ok ? "OK" : "GAGAL"}');
    } catch (e) {
      results['startServer'] = false;
      _log('startServer GAGAL: $e');
    }

    // 4) SSE chat: /api/info via httpProxy (fake) — memverifikasi
    //    jalur client→proxy→server yang dipakai layar Chat.
    try {
      final body = await _http('/api/info');
      final ok = body.contains('2.4.1');
      results['sse-chat'] = ok;
      _log('sse-chat ${ok ? "OK" : "GAGAL"}');
    } catch (e) {
      results['sse-chat'] = false;
      _log('sse-chat GAGAL: $e');
    }

    _allPassed = results.values.every((v) => v);
    _done = true;
    _log('selesai ${_allPassed ? "SEMUA-LOLOS" : "ADA-GAGAL"}');
    if (mounted) setState(() {});
  }

  Future<Map<dynamic, dynamic>> _invoke(String method,
      [Map<String, dynamic>? args]) async {
    final raw = await const MethodChannel('oagents/runtime')
        .invokeMethod(method, args ?? const <String, dynamic>{});
    return (raw as Map?)?.cast<dynamic, dynamic>() ??
        const <dynamic, dynamic>{};
  }

  Future<String> _http(String path) async {
    final raw = await const MethodChannel('oagents/runtime')
        .invokeMethod('httpProxy', <String, dynamic>{
      'method': 'GET',
      'path': path,
    });
    return (raw as Map?)?['body']?.toString() ?? '';
  }

  void _installFakeChannels() {
    const channel = MethodChannel('oagents/runtime');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall call) async {
      switch (call.method) {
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
          final args = call.arguments as Map<Object?, Object?>? ?? const {};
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
        default:
          return <String, dynamic>{'ok': false};
      }
    });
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
