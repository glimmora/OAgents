import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint, immutable;
import 'package:flutter/services.dart';

import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/services/credential_store.dart';

/// Pembungkus kanal native `oagents/runtime` + event `oagents/progress`.
///
/// Semua hasil JSON dari Kotlin divalidasi menjadi tipe aman
/// (lihat BRIDGE_CONTRACT.md); galat dikembalikan sebagai data —
/// kelas ini TIDAK PERNAH menampilkan popup notifikasi.
class RuntimeBridge {
  RuntimeBridge({MethodChannel? methodChannel, EventChannel? eventChannel})
      : _methods = methodChannel ?? const MethodChannel('oagents/runtime'),
        _events = eventChannel ?? const EventChannel('oagents/progress');

  final MethodChannel _methods;
  final EventChannel _events;

  /// Menyimpan kredensial untuk disuntik sebagai env saat [startServer].
  CredentialStore? credentials;

  /// Versi opencode + URL unduhan: default terkunci di Kotlin (env.lock —
  /// rootfs Debian 13 arm64 + opencode glibc 2.4.1); Dart hanya meneruskan
  /// bila pengguna menggantinya (mirror/proksi).
  static const int defaultPort = 4096;

  // ---------------------------------------------------------------- status

  /// `rootfsStatus` — cek rootfs + biner opencode terpasang.
  ///
  /// Seluruh map native diteruskan utuh ke [RootfsStatus.fromJson] — key
  /// opsional `agentBrowserVersion` / `python3Version` (String, absent bila
  /// komponen tidak terpasang) ikut terbawa tanpa mapping manual.
  Future<RootfsStatus> rootfsStatus() async {
    final raw = await _invoke('rootfsStatus');
    return RootfsStatus.fromJson(_ensureMap(raw));
  }

  /// `isBundled` — cek apakah berkas rootfs dibundel di dalam APK (assets),
  /// dipakai layar runtime untuk memasang otomatis tanpa unduh.
  ///
  /// Konsisten dengan `rootfsStatus`: hasil Map ATAU string-JSON (lama) sama
  ///-sama diterima lewat `_ensureMapOrNull`. Kunci `bundled` diutamakan,
  /// fallback `ok` untuk Kotlin yang hanya membalas `{ok:true}`. Semua
  /// kegagalan kanal (Kotlin belum mendaftarkan metode / PlatformException /
  /// null / format aneh) didegradasi menjadi `false` + satu baris log —
  /// jalan pintas ini tidak boleh mematikan layar runtime.
  Future<bool> isBundled() async {
    try {
      final map = _ensureMapOrNull(await _invoke('isBundled'));
      if (map == null) return false;
      // Kunci `bundled` eksplisit menang; fallback `ok` hanya bila kunci
      // utama tidak dikirim (Kotlin lama membalas {ok:true} saja).
      final bundled = map['bundled'];
      if (bundled != null) return bundled == true;
      return map['ok'] == true;
    } catch (e) {
      debugPrint('isBundled tidak tersedia dari native: $e');
      return false;
    }
  }

  /// `installRootfs` — unduh → verifikasi → ekstrak → pasang.
  /// Mengembalikan Stream event kemajuan dari `oagents/progress`.
  ///
  /// Channel progress di-SUBSCRIBE PERTAMA, sebelum invoke: Kotlin hanya
  /// membalas method SETELAH seluruh instalasi selesai — subscribe setelah
  /// ack membuat semua event progress terbuang (bug K2 audit 2026-12-07:
  /// bar 0% beku + `await for` menggantung). Stream ditutup dari sisi Dart
  /// setelah balasan + jendela drain pendek.
  Stream<ProgressEvent> installRootfs({
    String? rootfsUrl,
    String? opencodeUrl,
    String? version,
  }) {
    // Args dikirim sebagai Map biasa (bukan string JSON) — sesuai kontrak
    // codec StandardMessageCodec.
    final args = <String, dynamic>{
      if (rootfsUrl != null) 'rootfsUrl': rootfsUrl,
      if (opencodeUrl != null) 'opencodeUrl': opencodeUrl,
      if (version != null) 'version': version,
    };
    final controller = StreamController<ProgressEvent>();
    StreamSubscription<ProgressEvent>? sub;
    sub = progressEvents().listen(controller.add);
    unawaited(() async {
      try {
        final ack = _ensureMap(await _invoke('installRootfs', args));
        // Event terakhir dikirim sesaat sebelum balasan metode; beri jendela
        // drain singkat supaya tidak terpotong saat controller ditutup.
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (ack['ok'] == false) {
          throw BridgeException(
            ack['error']?.toString() ??
                ack['detail']?.toString() ??
                'installRootfs gagal',
          );
        }
      } catch (e, st) {
        controller.addError(e, st);
      } finally {
        await sub?.cancel();
        await controller.close();
      }
    }());
    return controller.stream;
  }

  /// Event `oagents/progress` mentah sebagai stream bertipe aman.
  ///
  /// C4/D1: BROADCAST STREAM PUNA — Kotlin hanya punya SATU field sink;
  /// kalau beberapa pemanggil listen langsung ke EventChannel (layar +
  /// installRootfs + impor), sink terakhir MENIMPA sebelumnya dan
  /// cancel salah satu meng-nol-kan sink → langganan permanen layar
  /// mati setelah pemasangan/impor pertama (boot log tak pernah muncul
  /// lagi). Solusi: satu langganan broadcast di sini, semua pemanggil
  /// menerima stream yang sama dan bebas subscribe/cancel tanpa saling
  /// membunuh.
  Stream<ProgressEvent> progressEvents() {
    // Panggilan pertama membuat langganan broadcast; panggilan berikutnya
    // mengembalikan stream yang sama (identitas map controller).
    // Langganan EventChannel sengaja TIDAK dibatalkan selama app hidup
    // (sink tunggal di Kotlin) — controller broadcast yang dikonsumsi
    // ulang tiap layar.
    _progressBroadcast ??= StreamController<ProgressEvent>.broadcast();
    if (!_progressListenStarted) {
      _progressListenStarted = true;
      _events.receiveBroadcastStream().listen(
        (raw) {
          // Kompatibilitas Kotlin lama: event bisa berupa string JSON —
          // diterjemahkan; non-Map non-JSON didegradasi idle pct 0
          // (tanpa memutus stream).
          final map = _ensureMapOrNull(raw);
          if (map != null) {
            _progressBroadcast?.add(ProgressEvent.fromJson(map));
          } else {
            _progressBroadcast?.add(
              const ProgressEvent(stage: RuntimeStage.idle, pct: 0, detail: ''),
            );
          }
        },
        onError: (Object e) {
          debugPrint('progressEvents kanal error: $e');
        },
        cancelOnError: false,
      );
    }
    return _progressBroadcast!.stream;
  }

  StreamController<ProgressEvent>? _progressBroadcast;
  bool _progressListenStarted = false;

  /// `importBundle` — pasang paket OFFLINE "rootfs+opencode.tar.gz" yang
  /// dipilih pengguna dari storage ([path] absolut dari cache file_picker).
  /// Rootfs + opencode terpasang TANPA unduhan; proses terpancarkan lewat
  /// event `oagents/progress` (stage importing/extracting/installing) yang
  /// dibaca pemanggil lewat [progressEvents].
  ///
  /// Balasan native {ok, stage, detail} dikembalikan sebagai Map apa adanya;
  /// kegagalan → BridgeException (baik {ok:false,error} hasil normal maupun
  /// PlatformException kanal — aturan kontrak bridge sama seperti
  /// `startServer`).
  Future<Map<String, dynamic>> importBundle(String path) async {
    final raw = await _invoke('importBundle', <String, dynamic>{'path': path});
    final map = _ensureMapOrNull(raw);
    if (map == null) {
      throw const BridgeException(
        'Hasil native bukan JSON objek — format bridge tidak sesuai kontrak.',
      );
    }
    if (map['ok'] == false) {
      throw BridgeException(
        map['error']?.toString() ?? 'importBundle gagal',
      );
    }
    return map;
  }

  // ---------------------------------------------------------------- server

  /// `startServer` — proot + `opencode serve` dengan env kredensial dari
  /// [CredentialStore]. Dart tidak menulis kredensial ke berkas apa pun.
  Future<ServerStatus> startServer({
    int port = defaultPort,
    String? workDir,
    Map<String, String>? extraEnv,
  }) async {
    final env = <String, String>{
      ...?await credentials?.readAllEnv(),
      ...?extraEnv,
    };
    final raw = await _invoke('startServer', <String, dynamic>{
      'port': port,
      'env': env,
      if (workDir != null) 'workDir': workDir,
    });
    final map = _ensureMap(raw);
    // Kontrak bridge aturan 4: kegagalan dikembalikan {ok:false, error}
    // sebagai hasil normal — bukan PlatformException.
    if (map['ok'] == false) {
      throw BridgeException(map['error']?.toString() ?? 'startServer gagal');
    }
    // fromJson toleran kontrak lama {ok,pid,port} & baru
    // {ok,pid,port,ready,version,upMs} — key baru absent → default aman.
    return ServerStatus.fromJson(map);
  }

  /// `stopServer` — SIGTERM pid tree proot.
  Future<bool> stopServer() async {
    final raw = await _invoke('stopServer');
    final map = _ensureMap(raw);
    // C4/D9: sertakan sebab kegagalan (dulu cuma "gagal berhenti" tanpa
    // kenapa — field error native ditelan).
    if (map['ok'] != true && map['error'] != null) {
      throw BridgeException(map['error'].toString());
    }
    return map['ok'] == true;
  }

  /// `serverStatus` — healthcheck `/api/info` oleh Kotlin.
  Future<ServerStatus> serverStatus() async {
    final raw = await _invoke('serverStatus');
    return ServerStatus.fromJson(_ensureMap(raw));
  }

  /// `repairEnvironment` — kontrak baru: Kotlin memeriksa & memperbaiki
  /// lingkungan (izin bit, symlink/hardlink biner, integritas arsip,
  /// restart server yang mati). Balasan `{ok, actions:[String]}` — daftar
  /// aksi perbaikan yang dilakukan (bisa kosong = tidak ada yang perlu
  /// diperbaiki). Kegagalan kanal → BridgeException (aturan kontrak sama).
  ///
  /// Event kemajuan tahap `repair` (detail per aksi) terpancar lewat
  /// `oagents/progress` — pemanggil membacanya lewat [progressEvents].
  Future<RepairResult> repairEnvironment() async {
    final raw = await _invoke('repairEnvironment');
    final map = _ensureMap(raw);
    if (map['ok'] == false) {
      throw BridgeException(
        map['error']?.toString() ?? 'repairEnvironment gagal',
      );
    }
    return RepairResult.fromJson(map);
  }

  /// `serverLogTail` — kontrak baru: N baris terakhir log server opencode
  /// dari native. Balasan `{ok, lines:[String]}`; lines kosong bila belum
  /// ada log. Kegagalan kanal → BridgeException (aturan kontrak sama).
  Future<ServerLogTail> serverLogTail({int lines = 100}) async {
    final raw = await _invoke(
      'serverLogTail',
      <String, dynamic>{'lines': lines},
    );
    final map = _ensureMap(raw);
    if (map['ok'] == false) {
      throw BridgeException(
        map['error']?.toString() ?? 'serverLogTail gagal',
      );
    }
    return ServerLogTail.fromJson(map);
  }

  // ------------------------------------------------------------------ exec

  /// Hasil `execInRootfs`.
  Future<ExecResult> execInRootfs(String cmd, {int timeoutMs = 30000}) async {
    final raw = await _invoke('execInRootfs', <String, dynamic>{
      'cmd': cmd,
      'timeoutMs': timeoutMs,
    });
    final map = _ensureMap(raw);
    return ExecResult(
      ok: map['ok'] == true,
      exitCode: _toInt(map['exitCode']),
      stdout: map['stdout']?.toString() ?? '',
      // C4/D9: bila gagal tanpa stderr, sebutkan error native (dulu
      // galat asli "ok:false, error" tidak pernah terlihat pengguna).
      stderr: (map['stderr']?.toString() ?? '').isNotEmpty
          ? map['stderr'].toString()
          : map['error']?.toString() ?? '',
    );
  }

  /// `httpProxy` — proxy ke 127.0.0.1:PORT; satu-satunya jalan jaringan
  /// Dart ke server opencode (Dart tidak boleh buka soket lokal sendiri).
  Future<ProxyResponse> httpProxy({
    required String method,
    required String path,
    Map<String, String> headers = const {},
    String? body,
  }) async {
    final raw = await _invoke('httpProxy', <String, dynamic>{
      'method': method,
      'path': path,
      if (body != null) 'body': body,
      'headers': headers,
    });
    final map = _ensureMap(raw);
    return ProxyResponse(
      status: _toInt(map['status']),
      body: map['body']?.toString() ?? '',
      contentLength: _toIntOrNull(map['contentLength']),
    );
  }

  // ---------------------------------------------------------------- helpers

  Future<dynamic> _invoke(String method, [Map<String, dynamic>? args]) async {
    try {
      return await _methods.invokeMethod<dynamic>(method, args ?? const {});
    } on PlatformException catch (e) {
      throw BridgeException(e.message ?? e.code);
    } on TypeError catch (e) {
      throw BridgeException('Tipe hasil native tidak sesuai: $e');
    } catch (e) {
      throw BridgeException('Kegagalan kanal native: $e');
    }
  }

  /// Menormalkan hasil native menjadi Map — toleran terhadap dua konvensi
  /// Kotlin: hasil JSONObject sebagai Map (baru) atau string JSON (lama).
  /// Bila [raw] null → BridgeException; bila hasil decode bukan objek →
  /// BridgeException dengan pesan kontrak + tipe runtime untuk diagnostik.
  static Map<String, dynamic> _ensureMap(dynamic raw) {
    final map = _ensureMapOrNull(raw);
    if (map != null) return map;
    if (raw == null) {
      throw const BridgeException('Kanal native mengirim null');
    }
    throw BridgeException(
      'Hasil native bukan JSON objek — format bridge tidak sesuai kontrak. '
      '(tipe diterima: ${raw.runtimeType})',
    );
  }

  /// Versi [_ensureMap] yang mengembalikan null (tanpa lempar) untuk event
  /// progress: event tak dikenal didegradasi diam-diam, stream tidak putus.
  static Map<String, dynamic>? _ensureMapOrNull(dynamic raw) {
    if (raw is Map<String, dynamic>) return raw;
    if (raw is Map) return raw.map((k, v) => MapEntry(k.toString(), v));
    if (raw is String) {
      // Kotlin lama mengirim string JSON — coba decode ke objek.
      final decoded = _tryDecodeJson(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
    }
    return null;
  }

  /// Decode JSON aman: null bila string kosong/rusak/bukan JSON.
  static dynamic _tryDecodeJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      return jsonDecode(trimmed);
    } catch (_) {
      return null;
    }
  }

  static int _toInt(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString()) ?? 0;
  }

  /// Seperti [_toInt] tetapi null bila [v] null / tak terparse — dipakai
  /// untuk field opsional (mis. `contentLength` httpProxy) supaya Kotlin
  /// lama yang belum mengirimnya tidak dipaksa jadi 0.
  static int? _toIntOrNull(dynamic v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString());
  }
}

/// Eksepsi bridge — membungkus `{ok:false, error}` dari Kotlin.
class BridgeException implements Exception {
  const BridgeException(this.message);
  final String message;

  @override
  String toString() => 'BridgeException: $message';
}

/// Hasil `execInRootfs` — exitCode/stdout/stderr sebagai tipe aman.
class ExecResult {
  const ExecResult({
    required this.ok,
    required this.exitCode,
    required this.stdout,
    required this.stderr,
  });

  final bool ok;
  final int exitCode;
  final String stdout;
  final String stderr;
}

/// Hasil `httpProxy` — status HTTP + body string.
class ProxyResponse {
  const ProxyResponse({
    required this.status,
    required this.body,
    this.contentLength,
  });

  final int status;
  final String body;

  /// `Content-Length` dari respons server (byte) — null bila Kotlin versi
  /// lama belum mengirimnya (toleran absen, tidak dipaksa 0).
  final int? contentLength;

  bool get isOk => status >= 200 && status < 300;
}

/// Hasil `repairEnvironment` — daftar aksi perbaikan yang dilakukan native.
@immutable
class RepairResult {
  const RepairResult({required this.ok, required this.actions});

  factory RepairResult.fromJson(Map<String, dynamic> json) {
    return RepairResult(
      ok: json['ok'] == true,
      actions: _asStringList(json['actions']),
    );
  }

  final bool ok;

  /// Nama aksi perbaikan yang dilakukan Kotlin — kosong berarti lingkungan
  /// sehat dan tidak ada yang perlu diperbaiki. Setiap string apa adanya
  /// dari native (teks Indonesia), ditampilkan ke Log bootstrap.
  final List<String> actions;

  /// Parser toleran: list string native bisa dikirim sebagai List apa pun
  /// (elemen non-String di-map ke string, bukan dilempar — pola _ensureMap).
  static List<String> _asStringList(dynamic v) {
    if (v is List) {
      return [for (final item in v) item.toString()];
    }
    if (v is String) {
      // Kotlin lama membungkus list sebagai string JSON — coba decode.
      final decoded = _tryDecodeJson(v);
      if (decoded is List) {
        return [for (final item in decoded) item.toString()];
      }
    }
    return const <String>[];
  }

  /// Decode JSON aman (pola _tryDecodeJson di RuntimeBridge): null bila
  /// string kosong/rusak/bukan JSON.
  static dynamic _tryDecodeJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      return jsonDecode(trimmed);
    } catch (_) {
      return null;
    }
  }
}

/// Hasil `serverLogTail` — baris terakhir log server opencode.
@immutable
class ServerLogTail {
  const ServerLogTail({required this.ok, required this.lines});

  factory ServerLogTail.fromJson(Map<String, dynamic> json) {
    return ServerLogTail(
      ok: json['ok'] == true,
      lines: _asStringList(json['lines']),
    );
  }

  final bool ok;

  /// Baris log terakhir dari native (urutan sesuai log asli). Kosong bila
  /// server belum menghasilkan log apa pun.
  final List<String> lines;

  static List<String> _asStringList(dynamic v) {
    if (v is List) {
      return [for (final item in v) item.toString()];
    }
    if (v is String) {
      final decoded = _tryDecodeJson(v);
      if (decoded is List) {
        return [for (final item in decoded) item.toString()];
      }
    }
    return const <String>[];
  }

  /// Decode JSON aman (pola _tryDecodeJson di RuntimeBridge): null bila
  /// string kosong/rusak/bukan JSON.
  static dynamic _tryDecodeJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      return jsonDecode(trimmed);
    } catch (_) {
      return null;
    }
  }
}
