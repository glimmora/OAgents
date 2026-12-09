import 'package:flutter/foundation.dart';

/// Tahap siklus hidup runtime lingkungan (rootfs + server opencode).
/// Tahap `repair` (kontrak baru: perbaikan lingkungan via repairEnvironment)
/// tidak termuat sebagai nilai enum — event mentahnya tetap dibawa
/// [ProgressEvent.rawStage] dan ditampilkan apa adanya oleh UI.
enum RuntimeStage {
  idle,
  downloading,
  verifying,
  extracting,
  installing,
  booting,
  ready,
  error,
}

/// Label Indonesia untuk tiap tahap — dipakai kartu status runtime.
String stageLabel(RuntimeStage stage) {
  switch (stage) {
    case RuntimeStage.idle:
      return 'Menganggur';
    case RuntimeStage.downloading:
      return 'Mengunduh rootfs';
    case RuntimeStage.verifying:
      return 'Memverifikasi checksum';
    case RuntimeStage.extracting:
      return 'Mengekstrak arsip';
    case RuntimeStage.installing:
      return 'Memasang opencode';
    case RuntimeStage.booting:
      return 'Menjalankan server';
    case RuntimeStage.ready:
      return 'Siap';
    case RuntimeStage.error:
      return 'Galat';
  }
}

/// Parser tahap dari string event `oagents/progress` maupun hasil metode.
/// Tahap tak dikenal → [RuntimeStage.idle]; nama mentahnya tetap dibawa
/// [ProgressEvent.rawStage] supaya UI bisa menampilkan nama mentahnya
/// (bukan kosong / "Menganggur" yang menyesatkan).
RuntimeStage stageFromString(String? raw) {
  switch (raw?.toLowerCase()) {
    case 'downloading':
      return RuntimeStage.downloading;
    // "importing" SENGAJA tidak dipetakan: dipakai fallback idle +
    // rawStage supaya displayLabel memberi "Mengimpor paket" (lihat
    // displayLabel) — bukan "Mengunduh rootfs" yang menyesatkan.
    case 'verifying':
      return RuntimeStage.verifying;
    case 'extracting':
      return RuntimeStage.extracting;
    case 'installing':
      return RuntimeStage.installing;
    case 'booting':
      return RuntimeStage.booting;
    case 'ready':
      return RuntimeStage.ready;
    case 'error':
      return RuntimeStage.error;
    default:
      return RuntimeStage.idle;
  }
}

/// Format jumlah byte menjadi teks manusiawi Bahasa Indonesia
/// (kB/MB/GB, koma desimal; 1 kB = 1024 B). Mengembalikan null bila
/// [bytes] null/negatif — pemanggil (UI) memutuskan fallback tampilannya.
/// Contoh: `formatBytes(13000000)` → `'12,4 MB'`.
///
/// [decimal] memakai basis 1000 (konvensi SI kecepatan jaringan) alih-alih
/// 1024 — dipakai [ProgressEvent.speedText] supaya 1.800.000 B/s tampil
/// '1,8 MB/s', bukan '1,7 MB/s' (ukuran berkas tetap basis 1024).
String? formatBytes(int? bytes, {bool decimal = false}) {
  if (bytes == null || bytes < 0) return null;
  const units = ['B', 'kB', 'MB', 'GB', 'TB'];
  final step = decimal ? 1000.0 : 1024.0;
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= step && unit < units.length - 1) {
    value /= step;
    unit++;
  }
  final text = value >= 100 || unit == 0
      ? value.round().toString()
      : value.toStringAsFixed(1);
  return '${text.replaceAll('.', ',')} ${units[unit]}';
}

/// Snapshot status pemasangan rootfs + biner opencode (metode `rootfsStatus`).
@immutable
class RootfsStatus {
  const RootfsStatus({
    required this.installed,
    required this.version,
    required this.sizeMB,
    required this.ok,
    this.sizeBytes,
    this.bundled = false,
    this.agentBrowserVersion,
    this.python3Version,
  });

  factory RootfsStatus.fromJson(Map<String, dynamic> json) {
    return RootfsStatus(
      installed: json['installed'] == true,
      version: _asString(json['version']),
      sizeMB: _asDouble(json['sizeMB']),
      ok: json['ok'] == true,
      sizeBytes: _asIntOrNull(json['sizeBytes']),
      bundled: json['bundled'] == true,
      agentBrowserVersion: _asStringOrNull(json['agentBrowserVersion']),
      python3Version: _asStringOrNull(json['python3Version']),
    );
  }

  final bool installed;
  final String version;
  final double sizeMB;
  final bool ok;

  /// Ukuran rootfs dalam byte penuh (Long Kotlin) — null bila Kotlin versi
  /// lama belum mengirimnya (toleran absen). [sizeMB] lama tetap dipakai
  /// untuk kompatibilitas.
  final int? sizeBytes;

  /// Rootfs dibundel di dalam APK (assets) — sinyal untuk UI memasang
  /// otomatis saat app dibuka tanpa mengunduh. Default false; nilai bukan
  /// bool (mis. string "true") ditolak demi aman.
  final bool bundled;

  /// Versi agent-browser terpasang di rootfs — null bila Kotlin tidak
  /// mengirim key-nya (tidak terpasang / Kotlin versi lama). Nilai apa pun
  /// yang ada di-map ke string, bukan dilempar.
  final String? agentBrowserVersion;

  /// Versi python3 terpasang di rootfs — null bila absent (kontrak sama
  /// dengan [agentBrowserVersion]).
  final String? python3Version;

  static String _asString(Object? v) => v == null ? '' : v.toString();

  /// String opsional: null/absent → null (bukan ''), nilai ada → string
  /// apa pun tipenya — pola toleran yang sama dengan [_asString] tapi
  /// mempertahankan "tidak dikirim" sebagai null.
  static String? _asStringOrNull(Object? v) => v?.toString();
  static double _asDouble(Object? v) =>
      v is num ? v.toDouble() : double.tryParse(v.toString()) ?? 0;

  static int? _asIntOrNull(Object? v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString());
  }
}

/// Snapshot status server opencode (metode `serverStatus` / `startServer`).
@immutable
class ServerStatus {
  const ServerStatus({
    required this.running,
    required this.pid,
    required this.port,
    required this.upMs,
    this.alive = false,
    this.lastDetail = '',
    this.restarts = 0,
    this.version = '',
    this.ready = false,
  });

  factory ServerStatus.fromJson(Map<String, dynamic> json) {
    // `serverStatus` mengirim `running`; `startServer` (kontrak bridge)
    // mengirim `ok` — keduanya berarti server hidup.
    // C4/D3: bila key `healthy` dikirim, proses hidup TAPI healthcheck
    // /api/info gagal tidak dianggap running penuh (dulu kartu bilang
    // "siap menerima permintaan" padahal /api/info 401/5xx — prompt
    // dikirim lalu gagal membingungkan).
    final runningRaw = json['running'] == true || json['ok'] == true;
    final running = json.containsKey('healthy')
        ? (runningRaw && json['healthy'] == true)
        : runningRaw;
    return ServerStatus(
      running: running,
      pid: _asInt(json['pid']),
      port: _asInt(json['port']),
      upMs: _asInt(json['upMs']),
      // Kontrak Kotlin baru: `alive` (proses hidup menurut supervisor),
      // `lastDetail` (detail healthcheck terakhir), `restarts` (jumlah
      // auto-restart). Semua default aman bila absent — Kotlin lama yang
      // hanya mengirim {running,pid,port,upMs} tetap kompatibel.
      alive: json['alive'] == true,
      lastDetail: _asString(json['lastDetail']),
      restarts: _asInt(json['restarts']),
      // `startServer` (kontrak baru) mengirim `version` + `ready`; string
      // JSON kosong berarti tidak dikirim (Kotlin lama). `ready` eksplisit
      // (true/false) dihormati; key absent (Kotlin lama) → ikut [running].
      version: _asString(json['version']),
      ready: json.containsKey('ready')
          ? json['ready'] == true
          : (json['running'] == true || json['ok'] == true),
    );
  }

  final bool running;
  final int pid;
  final int port;
  final int upMs;

  /// Proses server masih hidup menurut supervisor Kotlin (kontrak baru) —
  /// false bila field absent (Kotlin lama, cukup memakai [running]).
  final bool alive;

  /// Detail healthcheck terakhir dari Kotlin (mis. pesan galat `/api/info`)
  /// — kosong bila absent. Dipakai log galat saat server gagal start.
  final String lastDetail;

  /// Jumlah auto-restart yang dilakukan Kotlin (kontrak baru) — 0 default.
  final int restarts;

  /// Versi opencode yang dilaporkan native — kosong bila absent.
  final String version;

  /// Balasan `startServer` baru: server siap menerima permintaan. Default
  /// mengikuti [running] supaya kontrak lama (tanpa key) tetap berarti siap.
  final bool ready;

  /// Durasi hidup server sebagai teks ringkas (mm:dd/jam) untuk kartu status.
  String get uptimeLabel {
    if (upMs <= 0) return '—';
    final secs = upMs ~/ 1000;
    final h = secs ~/ 3600;
    final m = (secs % 3600) ~/ 60;
    final s = secs % 60;
    return '${h.toString().padLeft(2, '0')}:'
        '${m.toString().padLeft(2, '0')}:'
        '${s.toString().padLeft(2, '0')}';
  }

  static int _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString()) ?? 0;
  }

  static String _asString(Object? v) => v == null ? '' : v.toString();
}

/// Satu event kemajuan instalasi dari EventChannel `oagents/progress`.
@immutable
class ProgressEvent {
  const ProgressEvent({
    required this.stage,
    this.rawStage = '',
    required this.pct,
    required this.detail,
    this.downloaded,
    this.total,
    this.bps,
  });

  factory ProgressEvent.fromJson(Map<String, dynamic> json) {
    final rawStage = json['stage']?.toString() ?? '';
    return ProgressEvent(
      stage: stageFromString(rawStage),
      rawStage: rawStage,
      pct: _clampPct(json['pct']),
      detail: json['detail']?.toString() ?? '',
      downloaded: _asIntOrNull(json['downloaded']),
      total: _asIntOrNull(json['total']),
      bps: _asIntOrNull(json['bps']),
    );
  }

  final RuntimeStage stage;

  /// Nama tahap mentah persis dari Kotlin (mis. `patching`) — dipakai UI
  /// saat [stage] tidak termuat di enum (idle fallback), supaya nama tahap
  /// baru tetap tampil apa adanya, bukan kosong.
  final String rawStage;

  final int pct;
  final String detail;

  /// Byte terunduh (Long Kotlin, kunci `downloaded`) — null bila event tidak
  /// membawanya (tahap non-unduh / Kotlin lama).
  final int? downloaded;

  /// Total byte unduhan (kunci `total`) — null bila tidak dikirim; Kotlin
  /// mengirim -1 bila server tidak memberi Content-Length (lihat
  /// `connection.contentLengthLong`).
  final int? total;

  /// Kecepatan unduh dalam byte per detik (kunci `bps`) — null bila absent.
  final int? bps;

  /// `downloaded` terformat manusiawi ('12,4 MB') — null bila absent.
  String? get downloadedText => formatBytes(downloaded);

  /// `total` terformat manusiawi ('73,2 MB') — null bila absent.
  String? get totalText => formatBytes(total);

  /// Kecepatan terformat ('1,8 MB/s') — null bila [bps] absent.
  /// Memakai basis 1000 (konvensi kecepatan jaringan) lewat
  /// `formatBytes(..., decimal: true)`.
  String? get speedText {
    final text = formatBytes(bps, decimal: true);
    return text == null ? null : '$text/s';
  }

  /// Label tampilan: label Indonesia untuk tahap yang dikenal, atau nama
  /// mentahnya bila tahap tidak termuat di enum (fallback idle).
  /// S1: "importing" (impor paket offline) → "Mengimpor paket" supaya
  /// baris log boot/log progres tidak bocor bahasa Inggris mentah.
  String get displayLabel => stage == RuntimeStage.idle && rawStage.isNotEmpty
      ? (rawStage == 'importing' ? 'Mengimpor paket' : rawStage)
      : stageLabel(stage);

  static int _clampPct(Object? v) {
    final d = v is num ? v.toDouble() : double.tryParse(v.toString()) ?? 0;
    if (d.isNaN) return 0;
    return d.clamp(0, 100).round();
  }

  static int? _asIntOrNull(Object? v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString());
  }
}

/// Galat dari kanal native bila Kotlin mengembalikan `{ok:false, error:...}`.
@immutable
class BridgeError {
  const BridgeError(this.message);

  final String message;
}
