import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:provider/provider.dart';

import 'package:oagents/models/runtime_status.dart';
import 'package:oagents/services/runtime_bridge.dart';
import 'package:oagents/theme.dart';
import 'package:oagents/widgets/status_card.dart';

/// Layar runtime: kartu status server + progress instalasi, tombol
/// Pasang/Mulai/Hentikan, kartu log bootstrap — semuanya inline, tanpa popup.
class RuntimeScreen extends StatefulWidget {
  const RuntimeScreen({super.key});

  @override
  State<RuntimeScreen> createState() => _RuntimeScreenState();
}

class _RuntimeScreenState extends State<RuntimeScreen> {
  final List<String> _log = <String>[];

  RootfsStatus? _rootfs;
  ServerStatus? _server;
  RuntimeStage _stage = RuntimeStage.idle;

  /// Nama tahap mentah dari Kotlin bila tidak termuat di enum (fallback).
  String _rawStage = '';

  /// Label bar indeterminate saat tombol aksi menunggu native (Mulai/
  /// Hentikan) — kosong berarti tidak ada bar indeterminate aktif.
  String _busyLabel = '';
  int _pct = 0;
  String _detail = '';
  ProgressEvent? _ev;
  bool _busy = false;
  String? _error;
  Timer? _poll;

  /// Langganan progressEvents PERMANEN — dipasang sekali di initState dan
  /// bertahan selama layar hidup (bukan hanya saat install/impor). Event
  /// tahap `booting`/`repair` dari native masuk Log bootstrap + kartu
  /// progress meski tidak ada aksi install/impor berjalan.
  StreamSubscription<ProgressEvent>? _progressSub;

  /// Gerbang anti-loop: pemasangan otomatis bundel cukup dicoba SEKALI per
  /// hidup layar (disetel sebelum invoke) supaya loop refresh/poll tidak
  /// memicu ulang pemasangan yang gagal.
  bool _autoInstallTried = false;

  RuntimeBridge get _bridge => context.read<RuntimeBridge>();

  @override
  void initState() {
    super.initState();
    // Langganan permanen: event progress native (booting server, repair,
    // instalasi, impor) selalu tercatat di log bootstrap layar ini.
    // Dipasang di postFrameCallback supaya context.read<RuntimeBridge>()
    // aman (provider belum tersedia sebelum frame pertama).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _progressSub ??= _bridgeProgressSafe();
      _refreshAll();
    });
  }

  /// Memasang langganan progressEvents — toleran galat kanal: native yang
  /// belum mendaftarkan EventChannel tidak boleh mematikan layar.
  StreamSubscription<ProgressEvent> _bridgeProgressSafe() {
    try {
      return _bridge.progressEvents().listen(_onPermanentProgress,
          onError: (Object e) {
        debugPrint('progressEvents error: $e');
      });
    } catch (e) {
      debugPrint('progressEvents tidak tersedia: $e');
      return const Stream<ProgressEvent>.empty().listen((_) {});
    }
  }

  /// Handler event progress permanen: `booting`/`repair` (dan tahap lain
  /// saat tidak sedang install/impor) masuk log bootstrap; kartu progress
  /// juga diperbarui supaya pengguna melihat tahap berjalan.
  void _onPermanentProgress(ProgressEvent ev) {
    if (!mounted) return;
    // J2: saat _busy (instalasi/impor sedang berjalan), event progres
    // ditangani langganan lokal install/impor yang memasang _busy=true —
    // langganan permanen ini TIDAK menulis log lagi (dulu tiap baris
    // tercetak 2×: "Mengekstrak 99%" ×16 dsb.).
    if (!_busy) {
      final numbers = _progressNumbers(ev);
      _logAdd(
        '${ev.displayLabel} ${ev.pct}% — '
        '${numbers ?? (ev.detail.isEmpty ? 'berjalan' : ev.detail)}',
      );
    }
    // Event booting/repair hanya memperbarui kartu bila tidak ada
    // instalasi/impor yang sedang mengendalikan progresnya sendiri
    // (idempotent — event duplikat dari stream install tidak dobel).
    if (!_busy || _rawStage.isEmpty) {
      setState(() {
        _stage = ev.stage;
        _rawStage = ev.rawStage;
        _pct = ev.pct;
        _detail = ev.detail;
      });
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    unawaited(_progressSub?.cancel());
    super.dispose();
  }

  void _logAdd(String line) {
    // J2: dedup — baris identik berurutan (progres tidak berubah, mis.
    // "99% — ekstraksi python3: 153,9 MB") tidak dicetak ulang; hanya
    // tetap waktu yang berjalan, isi tidak berubah.
    final dup = _log.isNotEmpty && _log.last.endsWith(' $line');
    if (dup) return;
    final stamp = DateTime.now().toIso8601String().substring(11, 19);
    // C4/D7: dipanggil dari konteks asinkron (impor/start/repair) —
    // setState setelah dispose melontarkan galat.
    if (mounted) {
      setState(() => _log.add('$stamp $line'));
    }
    if (_log.length > 300) {
      _log.removeRange(0, _log.length - 300);
    }
  }

  Future<void> _refreshAll() async {
    await Future.wait([_refreshRootfs(), _refreshServer()]);
    _startPoll();
    await _maybeAutoInstall();
  }

  /// Pemasangan otomatis saat app dibuka: bila rootfs dibundel di dalam
  /// APK namun belum terpasang, pasang tanpa menunggu tombol ditekan.
  ///
  /// Anti-loop: `_autoInstallTried` hanya sekali per hidup layar dan
  /// `_busy` dihormati; bila rootfs sudah terpasang tidak ada yang
  /// dilakukan. Penanda disetel SEBELUM invoke supaya kegagalan pun tidak
  /// mengulang pemasangan lewat poll 5 detik. Kartu progress/persen/MB
  /// ditangani kartu instalasi existing (_install) — tidak ada UI baru.
  Future<void> _maybeAutoInstall() async {
    if (_autoInstallTried || _busy) return;
    final rootfs = _rootfs;
    if (rootfs == null || rootfs.installed) return;
    try {
      var bundled = rootfs.bundled;
      if (!bundled) {
        // Kotlin lama tidak mengirim field `bundled` di rootfsStatus —
        // tanyakan langsung lewat metode terpisah (toleran: false bila
        // metode belum ada).
        bundled = await _bridge.isBundled();
      }
      if (!bundled) return;
      _autoInstallTried = true;
      _logAdd('Bundel terdeteksi — memasang otomatis.');
      await _install();
    } catch (e) {
      debugPrint('Pemasangan otomatis bundel gagal: $e');
    }
  }

  Future<void> _refreshRootfs() async {
    try {
      final s = await _bridge.rootfsStatus();
      if (mounted) {
        setState(() => _rootfs = s);
      }
    } on BridgeException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _refreshServer() async {
    try {
      final s = await _bridge.serverStatus();
      if (mounted) {
        setState(() => _server = s);
      }
    } on BridgeException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  void _startPoll() {
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted) _refreshServer();
    });
  }

  // ------------------------------------------------------------- aksi

  Future<void> _install() async {
    if (_busy) return;
    // C3: lingkungan sudah terpasang → konfirmasi eksplisit Timpa/Batal
    // (pasang ulang = unduh + ekstraksi menimpa rootfs lama; tanpa dialog
    // ini tombol "Pasang Lingkungan" bisa terinjak tanpa sengaja).
    if (_rootfs?.installed == true) {
      final confirmed = await _confirmReinstall();
      if (!confirmed) return;
      if (_busy || !mounted) return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _stage = RuntimeStage.downloading;
      _rawStage = '';
      _pct = 0;
      _detail = 'Memulai pengunduhan rootfs Debian…';
    });
    _logAdd('Pasang lingkungan dimulai.');
    try {
      final stream = _bridge.installRootfs();
      await for (final ev in stream) {
        // Baris angka jelas untuk log: byte/speed bila ada, kalau tidak
        // detail mentahnya (mis. "rootfs 45%").
        // J2: log hanya saat angka/pct berubah (throttle; _logAdd juga
        // men-dedup baris identik berurutan).
        if (ev.pct != _pct || ev.detail != _detail) {
          final numbers = _progressNumbers(ev);
          _logAdd(
            '${ev.displayLabel} ${ev.pct}% — '
            '${numbers ?? (ev.detail.isEmpty ? 'berjalan' : ev.detail)}',
          );
        }
        setState(() {
          _stage = ev.stage;
          _rawStage = ev.rawStage;
          _pct = ev.pct;
          _detail = ev.detail;
          _ev = ev;
        });
      }
      _logAdd('Pemasangan lingkungan selesai.');
    } on BridgeException catch (e) {
      _logAdd('Galat: ${e.message}');
      setState(() {
        _error = e.message;
        _stage = RuntimeStage.error;
      });
    } finally {
      // Jangan biarkan 100% macet terlihat selamanya: reset ke status
      // sesungguhnya dari rootfsStatus() — kartu progress hilang dan kartu
      // lingkungan kembali menampilkan "Terpasang" (bar disembunyikan).
      await _refreshRootfs();
      if (mounted) {
        setState(() {
          _busy = false;
          _stage = _rootfs?.ok == true ? RuntimeStage.ready : RuntimeStage.idle;
          _rawStage = '';
          _pct = 0;
          _detail = '';
          _ev = null;
        });
      }
    }
  }

  /// Label ukuran terpasang: byte penuh (sizeBytes) bila Kotlin baru
  /// mengirimnya, kalau tidak sizeMB lama — selalu terformat manusiawi
  /// (koma desimal Indonesia), tidak pernah string kosong.
  String _rootfsSizeLabel(RootfsStatus rootfs) {
    final bytes = rootfs.sizeBytes;
    if (bytes != null && bytes > 0) {
      return formatBytes(bytes) ?? '—';
    }
    if (rootfs.sizeMB > 0) {
      return '${rootfs.sizeMB.toStringAsFixed(1).replaceAll('.', ',')} MB';
    }
    return '—';
  }

  /// Baris versi komponen rootfs (opsional): "agent-browser 0.45.0 ·
  /// python3 3.12.16" — hanya komponen yang Kotlin kirim versinya; null
  /// bila keduanya absent (perilaku lama, tidak ada baris ekstra).
  String? _rootfsComponentsLabel(RootfsStatus rootfs) {
    final ab = rootfs.agentBrowserVersion;
    final py = rootfs.python3Version;
    final hasAb = ab != null && ab.isNotEmpty;
    final hasPy = py != null && py.isNotEmpty;
    if (!hasAb && !hasPy) return null;
    return [
      if (hasAb) 'agent-browser $ab',
      if (hasPy) 'python3 $py',
    ].join(' · ');
  }

  /// Baris info kartu lingkungan: status lama (Terpasang/Bundel siap) +
  /// baris versi komponen kecil di bawahnya (dipisah newline) bila ada;
  /// tanpa versi → teks persis seperti sebelumnya (perilaku lama utuh).
  String? _rootfsInfoLabel(RootfsStatus rootfs) {
    final base = rootfs.installed
        ? 'Terpasang — opencode ${rootfs.version.isEmpty ? '—' : rootfs.version} · ${_rootfsSizeLabel(rootfs)}'
        : rootfs.bundled
            ? 'Bundel siap — memasang otomatis saat app dibuka.'
            : null;
    final components = _rootfsComponentsLabel(rootfs);
    if (components == null) return base;
    return base == null ? components : '$base\n$components';
  }

  /// Baris angka manusiawi dari event unduh: "12,4 MB / 73,2 MB (1,8 MB/s)".
  /// Getter model (downloadedText/totalText/speedText) bila Kotlin baru
  /// mengirim byte; fallback parse string detail lama ("rootfs 45%" /
  /// "ekstraksi 60%") supaya tetap ada info angka di semua versi bridge.
  String? _progressNumbers(ProgressEvent ev) {
    final d = ev.downloadedText;
    final t = ev.totalText;
    final speed = ev.speedText;
    if (d != null && t != null) {
      return '$d / $t${speed != null ? ' ($speed)' : ''}';
    }
    if (d != null && speed != null) {
      return '$d ($speed)';
    }
    return _pctFromDetail(ev.detail) != null ? ev.detail : null;
  }

  /// Deteksi apakah detail lama berupa "something NN%" (Kotlin lama
  /// mengirim detail seperti "rootfs 45%") — dipakai apa adanya sebagai
  /// baris angka.
  static final RegExp _pctDetailRe = RegExp(r'\d+%\s*$');

  String? _pctFromDetail(String detail) =>
      detail.isEmpty ? null : (_pctDetailRe.hasMatch(detail) ? detail : null);

  /// Baris detail pada kartu progress: bila baris angka fallback sama
  /// persis dengan detail mentah (Kotlin lama), detail tidak dicetak
  /// dobel — baris angka sudah mewakilinya.
  String _progressDetailLine(ProgressEvent? ev, String? numbers) {
    final detail = ev?.detail ?? _detail;
    if (numbers != null && numbers == detail) return '';
    return detail.isEmpty ? 'Proses berjalan…' : detail;
  }

  /// Judul kartu progress: tahap enum dikenal → label Indonesia; tahap baru
  /// "importing" (impor paket offline) → label Indonesia lokal (enum model
  /// tidak diubah); tahap mentah lain tampil apa adanya (fallback existing).
  String _stageTitle() {
    if (_stage != RuntimeStage.idle) return stageLabel(_stage);
    if (_rawStage == 'importing') return 'Mengimpor paket';
    return _rawStage;
  }

  Future<void> _startServer() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Menjalankan…';
      _error = null;
      _stage = RuntimeStage.booting;
      _detail = 'Menjalankan proot + opencode serve…';
    });
    _logAdd('Mulai server opencode.');
    ServerStatus? finalStatus;
    try {
      // B4 auto-retry: native menandai balasan "retry" setelah auto-fix
      // lingkungan (repair pra-start gagal menemukan masalah baru) —
      // panggil startServer SEKALI lagi tanpa perlu sentuhan pengguna.
      const retryMarker = 'mulai ulang';
      var retried = false;
      ServerStatus s;
      while (true) {
        try {
          s = await _bridge.startServer();
          break;
        } on BridgeException catch (e) {
          final wantRetry = e.message.contains(retryMarker) && !retried;
          if (!wantRetry) rethrow;
          retried = true;
          _logAdd('Auto-fix selesai — mulai ulang server sekali lagi…');
        }
      }
      // Kontrak baru: balasan startServer membawa `ready` — bila native
      // sudah menyatakan siap (ready) tidak perlu polling. Bila belum,
      // POLL serverStatus sampai benar-benar running (maks 20 × 1 dtk)
      // SEBELUM mencetak log "Server berjalan" supaya pesan itu hanya
      // muncul saat server sungguhan hidup.
      var cur = s;
      if (!s.ready) {
        cur = await _pollUntilRunning(maxAttempts: 20);
      }
      if (cur.running) {
        _logAdd(
          'Server berjalan — Port ${cur.port} · PID ${cur.pid} · '
          'aktif ${cur.uptimeLabel}.',
        );
        setState(() {
          _server = cur;
          _stage = RuntimeStage.ready;
          _detail = 'Server siap menerima permintaan.';
        });
      } else {
        // Gagal mencapai running setelah polling: log galat + lastDetail
        // dari Kotlin (detail healthcheck terakhir) supaya jelas kenapa.
        final why =
            cur.lastDetail.isEmpty ? 'status: tidak running' : cur.lastDetail;
        _logAdd('Galat: server tidak mencapai berjalan — $why');
        setState(() {
          _server = cur;
          _error = 'Server tidak berjalan — $why';
          _stage = RuntimeStage.error;
        });
      }
      finalStatus = cur;
    } on BridgeException catch (e) {
      _logAdd('Galat: ${e.message}');
      setState(() {
        _error = e.message;
        _stage = RuntimeStage.error;
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
      // Status resmi dari refresh (bukan hasil polling) supaya kartu
      // akurat — kecuali polling sudah membuktikan running.
      await _refreshServer();
      if (mounted && finalStatus != null && finalStatus.running) {
        setState(() => _server = finalStatus);
      }
    }
  }

  /// Polling `serverStatus` sampai `running` — maks [maxAttempts] kali
  /// jeda 1 detik (native proot + opencode perlu waktu boot). Mengembalikan
  /// status terakhir yang dibaca; galat kanal di-degradasi jadi status
  /// kosong (running false) supaya tetap ada jawaban, bukan lemparan.
  Future<ServerStatus> _pollUntilRunning({int maxAttempts = 20}) async {
    for (var i = 0; i < maxAttempts; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!mounted) break;
      try {
        final s = await _bridge.serverStatus();
        if (s.running) return s;
      } on BridgeException catch (e) {
        debugPrint('poll serverStatus gagal: $e');
      }
    }
    // Satu pembacaan terakhir (atau status kosong bila kanal bermasalah).
    try {
      return await _bridge.serverStatus();
    } on BridgeException {
      return const ServerStatus(running: false, pid: 0, port: 0, upMs: 0);
    }
  }

  Future<void> _stopServer() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Menghentikan…';
      _error = null;
    });
    _logAdd('Hentikan server opencode.');
    try {
      final ok = await _bridge.stopServer();
      _logAdd(ok ? 'Server dihentikan.' : 'Server melaporkan gagal berhenti.');
      setState(
          () => _detail = ok ? 'Server dihentikan.' : 'Gagal menghentikan.');
    } on BridgeException catch (e) {
      _logAdd('Galat: ${e.message}');
      setState(() => _error = e.message);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
      await _refreshServer();
    }
  }

  /// `repairEnvironment` — tombol "Perbaiki Lingkungan": native memeriksa &
  /// memperbaiki lingkungan (bit eksekusi, symlink, integritas, restart
  /// server mati). Daftar aksi yang dilakukan ditampilkan di Log bootstrap;
  /// event tahap `repair` masuk lewat langganan progress permanen.
  Future<void> _repair() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Memperbaiki…';
      _error = null;
      _rawStage = 'repair';
      _detail = 'Memeriksa & memperbaiki lingkungan…';
    });
    _logAdd('Perbaiki lingkungan dimulai.');
    try {
      final res = await _bridge.repairEnvironment();
      if (res.actions.isEmpty) {
        // S2: "lingkungan sehat" menyesatkan bila boot tadi gagal —
        // repair memeriksa FILE/izin/proses, bukan blok kernel proot.
        // Sebut galat boot terakhir supaya pengguna tidak berputar asa.
        _logAdd(
          _error == null
              ? 'Perbaiki selesai — lingkungan sehat, tidak ada tindakan.'
              : 'Perbaiki selesai — tidak ada tindakan. Lingkungan berkas '
                  'sehat; galat tadi bukan masalah berkas. Bila galatnya '
                  '"proot diblokir kernel/ROM (SIGSYS)", itu batasan '
                  'perangkat — coba perangkat lain / image Google API.',
        );
      } else {
        for (final action in res.actions) {
          _logAdd('Perbaiki: $action');
        }
        _logAdd('Perbaiki selesai — ${res.actions.length} tindakan.');
      }
    } on BridgeException catch (e) {
      _logAdd('Galat: ${e.message}');
      setState(() => _error = e.message);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
          _rawStage = '';
          _detail = '';
        });
      }
      // Status lingkungan + server diperbarui setelah perbaikan (repair
      // bisa memulai ulang server yang mati).
      await _refreshAll();
    }
  }

  /// `serverLogTail` — tombol "Lihat Log Server": ambil 100 baris terakhir
  /// log server opencode dari native lalu tampilkan di dialog scrollable.
  /// Log kosong → pesan jelas (bukan dialog kosong); galat kanal → kartu
  /// galat idiom existing (tanpa popup SnackBar).
  Future<void> _showServerLog() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Membaca log…';
      _error = null;
    });
    try {
      final tail = await _bridge.serverLogTail();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => _ServerLogDialog(lines: tail.lines),
      );
      _logAdd(
        tail.lines.isEmpty
            ? 'Log server kosong — server belum menghasilkan keluaran.'
            : 'Log server dibaca (${tail.lines.length} baris terakhir).',
      );
    } on BridgeException catch (e) {
      _logAdd('Galat: ${e.message}');
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
    }
  }

  /// Impor paket offline "rootfs+opencode.tar.gz" dari storage: pilih berkas
  /// lewat file_picker → dialog konfirmasi → invoke `importBundle` di native
  /// (rootfs+opencode terpasang TANPA unduhan).
  ///
  /// Urutannya mengikuti pola installRootfs di bridge: stream progress
  /// DI-SUBSCRIBE SEBELUM invoke (Kotlin hanya membalas method setelah
  /// seluruh impor selesai — subscribe setelahnya membuat event terbuang).
  /// Kartu progress existing menangani event; kartu lingkungan/log ikut
  /// diperbarui, gagal → pesan galat idiom existing.
  Future<void> _importPackage() async {
    if (_busy) return;
    FilePickerResult? picked;
    try {
      picked = await FilePicker.platform.pickFiles(type: FileType.any);
    } catch (e) {
      // Picker gagal (plugin tidak tersedia dsb.) — diperlakukan seperti
      // batal, tanpa popup tambahan.
      picked = null;
    }
    if (!mounted) return;
    final files = picked?.files ?? const <PlatformFile>[];
    final file = files.isEmpty ? null : files.first;
    final path = file?.path;
    if (file == null || path == null) return; // batal senyap (null)
    final confirmed = await _confirmImport(file.name, path);
    if (!confirmed) return;
    if (_busy || !mounted) return;

    setState(() {
      _busy = true;
      _error = null;
      _stage = RuntimeStage.idle;
      _rawStage = 'importing';
      _pct = 0;
      _detail = 'Mengimpor paket ${file.name}…';
    });
    _logAdd('Impor paket dimulai: ${file.name}.');
    final sub = _bridge.progressEvents().listen((ev) {
      // J2: hanya tulis log saat angka/pct benar-benar berubah —
      // _logAdd juga men-dedup baris identik berurutan (jaring ganda).
      final numbers = _progressNumbers(ev);
      if (ev.pct != _pct || ev.detail != _detail) {
        _logAdd(
          '${ev.displayLabel} ${ev.pct}% — '
          '${numbers ?? (ev.detail.isEmpty ? 'berjalan' : ev.detail)}',
        );
      }
      setState(() {
        _stage = ev.stage;
        _rawStage = ev.rawStage;
        _pct = ev.pct;
        _detail = ev.detail;
        _ev = ev;
      });
    });
    try {
      final reply = await _bridge.importBundle(path);
      _logAdd('Impor paket selesai — ${reply['detail'] ?? 'ok'}.');
    } on BridgeException catch (e) {
      _logAdd('Galat: ${e.message}');
      setState(() {
        _error = e.message;
        _stage = RuntimeStage.error;
      });
    } finally {
      // Jendela drain singkat untuk event terakhir yang dikirim Kotlin
      // sesaat sebelum balasan method (pola installRootfs di bridge).
      await Future<void>.delayed(const Duration(milliseconds: 250));
      // cancel() TIDAK di-await: pada Stream.empty/_nullFuture future
      // selesai di root zone — await membuat lanjutan finally tertunda di
      // luar zona FakeAsync test (mounted jadi false saat teardown).
      unawaited(sub.cancel());
      if (mounted) {
        // Status sesungguhnya dari refresh — kartu progress hilang dan
        // kartu lingkungan kembali akurat (idiom finally _install).
        await _refreshAll();
        if (mounted) {
          setState(() {
            _busy = false;
            _stage =
                _rootfs?.ok == true ? RuntimeStage.ready : RuntimeStage.idle;
            _rawStage = '';
            _pct = 0;
            _detail = '';
            _ev = null;
          });
        }
      }
    }
  }

  /// C3: dialog konfirmasi pasang-ulang saat lingkungan SUDAH terpasang —
  /// pengguna memilih "Timpa" (unduh+ekstraksi ulang) atau "Batal".
  Future<bool> _confirmReinstall() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Timpa lingkungan?'),
        content: const Text(
          'Lingkungan sudah terpasang. Memasang ulang akan mengunduh dan '
          'menimpa rootfs lama (rootfs dibuat ulang dari awal) — sesi chat '
          'lokal tetap aman di /work, tetapi paket yang pernah dipasang di '
          'dalam sandbox akan hilang.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Timpa'),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  /// Dialog konfirmasi impor: nama berkas + ukuran + peringatan durasi
  /// ekstraksi. True hanya bila pengguna menekan "Impor".
  ///
  /// C3: bila lingkungan SUDAH terpasang, dialog memperingatkan bahwa
  /// impor akan MENIMPA lingkungan lama (rootfs lama dibuang) — pengguna
  /// memilih Timpa atau Batal secara sadar.
  Future<bool> _confirmImport(String name, String path) async {
    final installed = _rootfs?.installed == true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Impor paket offline?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(name, style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text('Ukuran: ${_fileSizeLabel(path)}'),
            const SizedBox(height: 12),
            if (installed) ...[
              const Text(
                'Lingkungan sudah terpasang — impor ini akan MENIMPA '
                'lingkungan lama (rootfs dibuat ulang).',
                style: TextStyle(color: Colors.orangeAccent),
              ),
              const SizedBox(height: 12),
            ],
            const Text(
              'Ekstraksi butuh beberapa menit — jangan tutup app selama '
              'proses berjalan.',
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(installed ? 'Timpa' : 'Impor'),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  /// Label ukuran berkas terpilih (formatBytes manusiawi). Berkas yang tidak
  /// bisa dibaca (mis. path palsu pada test) → "tidak diketahui".
  String _fileSizeLabel(String path) {
    try {
      final bytes = File(path).lengthSync();
      final label = formatBytes(bytes);
      if (label != null) return label;
    } catch (_) {
      // Berkas tidak ada / tidak terbaca — jatuh ke fallback di bawah.
    }
    return 'tidak diketahui';
  }

  // ------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final rootfs = _rootfs;
    final server = _server;
    final installing = _busy &&
        (_stage == RuntimeStage.downloading ||
            _stage == RuntimeStage.verifying ||
            _stage == RuntimeStage.extracting ||
            _stage == RuntimeStage.installing);
    // Tahap tak dikenal (idle fallback) saat sibuk → tampilkan nama mentahnya.
    final unknownBusy =
        _busy && _stage == RuntimeStage.idle && _rawStage.isNotEmpty;
    // Bar indeterminate saat tombol Mulai/Hentikan menunggu native —
    // supaya UI tidak terlihat mati (progress selalu terlihat).
    final busyLabel = _busyLabel;
    // Event progress aktif → baris angka jelas (MB/kecepatan) bila ada.
    final ev = _ev;
    final numbers = ev == null ? null : _progressNumbers(ev);

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Runtime',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: Colors.white,
          ),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 16),
        children: [
          // Kartu lingkungan (rootfs + opencode) — tanpa bar progres:
          // progres instalasi punya kartu sendiri di bawahnya supaya
          // tidak tampil dobel 100% setelah selesai.
          StatusCard(
            title: 'Lingkungan rootfs',
            info: rootfs == null ? null : _rootfsInfoLabel(rootfs),
            detail: rootfs == null
                ? 'Memeriksa status pemasangan…'
                : rootfs.installed
                    ? 'Lingkungan rootfs Debian + biner opencode siap '
                        'dipakai; server bisa dijalankan kapan saja.'
                    : 'Belum terpasang. Tekan "Pasang Lingkungan" untuk '
                        'mengunduh & memasang rootfs Debian + opencode, atau '
                        '"Impor paket…" untuk memasang dari berkas '
                        'rootfs+opencode.tar.gz tanpa unduhan.',
            icon: 'runtime',
          ),

          // Kartu progress instalasi aktif — label tahap besar, persen
          // headline (mis. 24%), baris angka (MB/kecepatan), baris detail,
          // dan bar determinate; semua inline di dalam kartu status.
          if (installing || unknownBusy)
            StatusCard(
              title: _stageTitle(),
              info: numbers,
              detail: _progressDetailLine(ev, numbers),
              icon: 'download',
              tone: StatusTone.run,
              progress: _pct,
              emphasized: true,
            ),

          // Bar indeterminate "Menjalankan…" saat tombol Mulai Server /
          // Hentikan ditekan — layar tidak pernah terlihat mati.
          if (busyLabel.isNotEmpty)
            StatusCard(
              title: busyLabel,
              detail: _stage == RuntimeStage.booting
                  ? 'Menunggu proot + opencode serve siap…'
                  : 'Menunggu server berhenti…',
              icon: 'run',
              tone: StatusTone.run,
              indeterminate: true,
            ),

          // Kartu server — port, PID, uptime sebagai baris angka jelas.
          StatusCard(
            title: 'Server opencode',
            info: server == null
                ? null
                : server.running
                    ? 'Port ${server.port > 0 ? server.port : '—'} · '
                        'PID ${server.pid > 0 ? server.pid : '—'} · '
                        'aktif ${server.uptimeLabel}'
                    : null,
            detail: server == null
                ? 'Memeriksa status server…'
                : server.running
                    ? 'Server opencode siap menerima permintaan dari app.'
                    : 'Tidak berjalan. Tekan "Mulai Server" untuk '
                        'menjalankan proot + opencode serve.',
            icon: 'server',
            tone: (server?.running ?? false) ? StatusTone.ok : StatusTone.warn,
          ),

          // Kartu galat bila ada.
          if (_error != null)
            StatusCard(
              title: 'Galat runtime',
              detail: _error,
              icon: 'error',
              tone: StatusTone.error,
            ),

          // Baris tombol aksi — gaya ZAgents: primer brand, tonal aksen
          // alpha, stop (danger) merah #E5484D outline.
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _busy ? null : _install,
                  icon: const Icon(Icons.download_outlined, size: 18),
                  label: const Text('Pasang Lingkungan'),
                ),
                // Impor paket offline — SELALU tampil, juga saat rootfs
                // sudah terpasang: importBundle native menghapus rootfs
                // lama (deleteRecursively) sebelum ekstraksi, jadi impor
                // ulang aman dan menjadi jalur pemulihan rootfs rusak
                // (mis. impor sebelumnya terputus di tengah).
                OutlinedButton.icon(
                  onPressed: _busy ? null : _importPackage,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: ZPalette.primary,
                    side: const BorderSide(color: ZPalette.primary),
                  ),
                  icon: const Icon(Icons.folder_open_outlined, size: 18),
                  label: const Text('Impor paket…'),
                ),
                FilledButton.tonalIcon(
                  // Busy-guard: null saat _busy — tombol tak bisa ditekan
                  // ganda saat startServer/polling berjalan; IKON berubah
                  // jadi spinner supaya loading jelas terlihat (label
                  // tetap "Mulai Server" — kartu busy atas memunculkan
                  // label "Menjalankan…" yang berjalan).
                  onPressed: _busy || !(rootfs?.installed ?? false)
                      ? null
                      : _startServer,
                  style: FilledButton.styleFrom(
                    foregroundColor: ZPalette.primary,
                    backgroundColor: ZPalette.primary.withOpacity(0.15),
                  ),
                  icon: _busy && _stage == RuntimeStage.booting
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.play_arrow, size: 18),
                  label: const Text('Mulai Server'),
                ),
                OutlinedButton.icon(
                  onPressed:
                      _busy || !(server?.running ?? false) ? null : _stopServer,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: ZPalette.danger,
                    side: const BorderSide(color: ZPalette.danger),
                  ),
                  icon: const Icon(Icons.stop, size: 18),
                  label: const Text('Hentikan'),
                ),
                // Perbaiki Lingkungan (Repair) — kontrak baru: native
                // memeriksa & memperbaiki bit eksekusi/symlink/restart;
                // aksi yang dilakukan tampil di Log bootstrap.
                OutlinedButton.icon(
                  onPressed: _busy ? null : _repair,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: ZPalette.warning,
                    side: const BorderSide(color: ZPalette.warning),
                  ),
                  icon: const Icon(Icons.build_outlined, size: 18),
                  label: const Text('Perbaiki Lingkungan'),
                ),
                // Lihat Log Server — 100 baris terakhir log opencode di
                // dialog scrollable; selalu tersedia (log tetap ada
                // meski server berhenti).
                OutlinedButton.icon(
                  onPressed: _busy ? null : _showServerLog,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: ZPalette.primary,
                    side: const BorderSide(color: ZPalette.primary),
                  ),
                  icon: const Icon(Icons.article_outlined, size: 18),
                  label: const Text('Lihat Log Server'),
                ),
              ],
            ),
          ),

          // Kartu log bootstrap.
          _LogCard(log: _log),
        ],
      ),
    );
  }
}

class _LogCard extends StatefulWidget {
  const _LogCard({required this.log});

  final List<String> log;

  @override
  State<_LogCard> createState() => _LogCardState();
}

class _LogCardState extends State<_LogCard> {
  final _scroll = ScrollController();

  @override
  void didUpdateWidget(_LogCard old) {
    super.didUpdateWidget(old);
    // Auto-scroll ke baris terbaru (ala konsol boot) bila sudah di dasar.
    if (_scroll.hasClients) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_scroll.hasClients) return;
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      });
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Warna baris log ala konsol: OK hijau, FAIL/Galat merah, FIX/RETRY
  /// oranye, sisanya abu redup (default).
  Color _lineColor(String line) {
    if (line.contains('… OK') ||
        line.contains('berjalan') ||
        line.contains('selesai')) {
      return const Color(0xFF69F0AE); // hijau A400
    }
    if (line.contains('FAIL') ||
        line.contains('Galat') ||
        line.contains('GAGAL') ||
        line.contains('gagal')) {
      return const Color(0xFFFF5252); // merah A200
    }
    if (line.contains('FIX') ||
        line.contains('RETRY') ||
        line.contains('auto-fix')) {
      return const Color(0xFFFFAB40); // oranye A200
    }
    return ZPalette.darkMuted;
  }

  /// C2: salin seluruh Log bootstrap ke clipboard — pengguna bisa
  /// menempelkannya ke laporan bug tanpa screenshot (diagnosis jadi
  /// lengkap: semua tahap boot + galat).
  Future<void> _copyLog() async {
    final text = widget.log.join('\n');
    // setData dibuang (fire-and-forget): platform clipboard di beberapa
    // lingkungan tidak membalas — jangan gantung snackbar konfirmasi di
    // jawaban platform.
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Log bootstrap disalin ke clipboard.'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final log = widget.log;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
      elevation: 0,
      color: ZPalette.darkSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ZPalette.cardRadius),
        side: const BorderSide(color: ZPalette.darkBorder, width: 1),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.terminal_outlined,
                  size: 18,
                  color: ZPalette.primary,
                ),
                const SizedBox(width: 8),
                const Text(
                  'Log bootstrap',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                    fontSize: 14,
                  ),
                ),
                const Spacer(),
                // C2: ikon salin log — selalu aktif (log kosong pun boleh
                // disalin sebagai bukti "tidak ada aktivitas").
                IconButton(
                  tooltip: 'Salin Log bootstrap',
                  icon: const Icon(
                    Icons.copy_outlined,
                    size: 18,
                    color: ZPalette.darkMuted,
                  ),
                  onPressed: _copyLog,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              height: 180,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: ZPalette.darkBg,
                borderRadius: BorderRadius.circular(ZPalette.smallRadius),
                border: Border.all(color: ZPalette.darkBorder, width: 1),
              ),
              child: log.isEmpty
                  ? const Center(
                      child: Text(
                        'Belum ada aktivitas runtime.',
                        style: TextStyle(
                          fontSize: 12,
                          color: ZPalette.darkMuted,
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      itemCount: log.length,
                      itemBuilder: (context, i) => Text(
                        log[i],
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                          color: _lineColor(log[i]),
                          height: 1.5,
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Dialog "Lihat Log Server": 100 baris terakhir log opencode monospace
/// dalam daftar scrollable (tinggi maks 70% layar) + tombol Tutup.
/// Baris kosong → pesan jelas, bukan dialog hampa.
class _ServerLogDialog extends StatelessWidget {
  const _ServerLogDialog({required this.lines});

  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Log server opencode'),
      content: SizedBox(
        width: double.maxFinite,
        height: MediaQuery.of(context).size.height * 0.7,
        child: lines.isEmpty
            ? const Center(
                child: Text(
                  'Belum ada baris log — server belum menghasilkan '
                  'keluaran (atau server belum pernah dijalankan).',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: ZPalette.darkMuted,
                  ),
                ),
              )
            : ListView.builder(
                itemCount: lines.length,
                itemBuilder: (context, i) => Text(
                  lines[i],
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color: ZPalette.darkMuted,
                    height: 1.5,
                  ),
                ),
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Tutup'),
        ),
      ],
    );
  }
}
