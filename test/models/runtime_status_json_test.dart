// Uji model runtime_status terhadap kontrak baru bridge: hasil channel bisa
// Map ATAU string-JSON. Model sendiri menerima Map — jadi jalur string-JSON
// diuji lewat decode manual (simulasi _ensureMap toleran) sebelum fromJson.
// Ditambah default aman untuk field hilang dan clamp pct pada ProgressEvent.
// File ini TIDAK menimpa runtime_status_test.dart lama (nama berbeda).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/runtime_status.dart';

void main() {
  group('RootfsStatus.fromJson — dari Map lengkap', () {
    test('semua field terbaca dari map lengkap', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'installed': true,
        'version': '2.4.1',
        'sizeMB': 78.5,
        'ok': true,
      });
      expect(s.installed, isTrue);
      expect(s.version, '2.4.1');
      expect(s.sizeMB, 78.5);
      expect(s.ok, isTrue);
    });

    test('field hilang sebagian → default aman tanpa lempar', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{'ok': true});
      expect(s.installed, isFalse);
      expect(s.version, '');
      expect(s.sizeMB, 0);
      expect(s.ok, isTrue);
    });

    test('map kosong → semua default (installed false, version kosong)', () {
      final s = RootfsStatus.fromJson(const <String, dynamic>{});
      expect(s.installed, isFalse);
      expect(s.version, '');
      expect(s.sizeMB, 0);
      expect(s.ok, isFalse);
    });

    test('nilai teks longgar tetap terparse (sizeMB "80" → 80)', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'installed': true,
        'version': 2,
        'sizeMB': '80',
        'ok': true,
      });
      expect(s.version, '2');
      expect(s.sizeMB, 80);
    });

    test('sizeBytes baru terbaca; sizeMB lama tetap terisi', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'installed': true,
        'version': '2.4.1',
        'sizeMB': 73.2,
        'sizeBytes': 73000000,
        'ok': true,
      });
      expect(s.sizeBytes, 73000000);
      expect(s.sizeMB, 73.2);
    });

    test('sizeBytes hilang (Kotlin lama) → null, bukan 0', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'installed': true,
        'version': '2.4.1',
        'sizeMB': 73.2,
        'ok': true,
      });
      expect(s.sizeBytes, isNull);
      expect(s.sizeMB, 73.2);
    });

    test('sizeBytes bertipe teks "73000000" tetap terparse', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'sizeBytes': '73000000',
      });
      expect(s.sizeBytes, 73000000);
    });

    test('bundled:true terbaca; installed tetap terpisah', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'installed': false,
        'ok': true,
        'bundled': true,
      });
      expect(s.bundled, isTrue);
      expect(s.installed, isFalse);
    });

    test('bundled false/hilang → default aman false', () {
      expect(
        RootfsStatus.fromJson(<String, dynamic>{
          'installed': false,
          'ok': true,
          'bundled': false,
        }).bundled,
        isFalse,
      );
      expect(
        RootfsStatus.fromJson(<String, dynamic>{'installed': false}).bundled,
        isFalse,
      );
      expect(
        RootfsStatus.fromJson(const <String, dynamic>{}).bundled,
        isFalse,
      );
    });

    test('bundled non-bool ("true" teks) → false, tidak melempar', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'installed': false,
        'ok': true,
        'bundled': 'true',
      });
      expect(s.bundled, isFalse);
    });
  });

  group('RootfsStatus — jalur string-JSON (kontrak toleran)', () {
    test('string JSON sukses didecode lalu fromJson → field terisi', () {
      // Simulasi kontrak _ensureMap: hasil channel string-JSON di-decode
      // dulu menjadi Map, baru masuk model.
      final raw = '{"installed":true,"version":"2.4.1","sizeMB":80,"ok":true}';
      final map = (jsonDecode(raw) as Map<String, dynamic>);
      final s = RootfsStatus.fromJson(map);
      expect(s.installed, isTrue);
      expect(s.version, '2.4.1');
      expect(s.sizeMB, 80);
      expect(s.ok, isTrue);
    });

    test('string JSON {ok:false,error:"x"} → model terisi ok=false aman', () {
      final raw = '{"ok":false,"error":"x"}';
      final map = (jsonDecode(raw) as Map<String, dynamic>);
      final s = RootfsStatus.fromJson(map);
      expect(s.ok, isFalse);
      expect(s.installed, isFalse);
      expect(s.version, '');
    });

    test('string JSON dengan bundled:true → bundled terbaca', () {
      final raw = '{"installed":false,"ok":true,"bundled":true}';
      final map = (jsonDecode(raw) as Map<String, dynamic>);
      final s = RootfsStatus.fromJson(map);
      expect(s.bundled, isTrue);
    });
  });

  group('ServerStatus.fromJson — dari Map lengkap', () {
    test('semua field terbaca: running, pid, port, upMs', () {
      final s = ServerStatus.fromJson(<String, dynamic>{
        'running': true,
        'pid': 4321,
        'port': 4096,
        'upMs': 3661000,
      });
      expect(s.running, isTrue);
      expect(s.pid, 4321);
      expect(s.port, 4096);
      expect(s.upMs, 3661000);
      expect(s.uptimeLabel, '01:01:01');
    });

    test('kunci {ok:true} juga dianggap running (kontrak startServer)', () {
      final s = ServerStatus.fromJson(<String, dynamic>{
        'ok': true,
        'pid': 11,
        'port': 4096,
        'upMs': 0,
      });
      expect(s.running, isTrue);
      expect(s.uptimeLabel, '—');
    });

    test('field hilang / map kosong → default aman (running false, pid 0)', () {
      final s = ServerStatus.fromJson(const <String, dynamic>{});
      expect(s.running, isFalse);
      expect(s.pid, 0);
      expect(s.port, 0);
      expect(s.upMs, 0);
      expect(s.uptimeLabel, '—');
    });

    test('angka bertipe teks tetap terparse (pid "1234" → 1234)', () {
      final s = ServerStatus.fromJson(<String, dynamic>{
        'running': true,
        'pid': '1234',
        'port': '4096',
        'upMs': '1000',
      });
      expect(s.pid, 1234);
      expect(s.port, 4096);
      expect(s.upMs, 1000);
      expect(s.uptimeLabel, '00:00:01');
    });
  });

  group('ServerStatus — jalur string-JSON (kontrak toleran)', () {
    test('string JSON didecode lalu fromJson → ServerStatus valid', () {
      final raw = '{"running":true,"pid":77,"port":4096,"upMs":5400000}';
      final map = (jsonDecode(raw) as Map<String, dynamic>);
      final s = ServerStatus.fromJson(map);
      expect(s.running, isTrue);
      expect(s.pid, 77);
      expect(s.uptimeLabel, '01:30:00');
    });

    test(
        'string JSON {ok:false,error:"x"} → running false (data, bukan '
        'pelempar di level model)', () {
      final raw = '{"ok":false,"error":"x"}';
      final map = (jsonDecode(raw) as Map<String, dynamic>);
      final s = ServerStatus.fromJson(map);
      expect(s.running, isFalse);
      expect(s.pid, 0);
    });
  });

  group('ProgressEvent.fromJson — Map & string-JSON', () {
    test('map lengkap {stage,pct,detail} terbaca utuh', () {
      final e = ProgressEvent.fromJson(<String, dynamic>{
        'stage': 'downloading',
        'pct': 45,
        'detail': 'rootfs 12/28 MB',
      });
      expect(e.stage, RuntimeStage.downloading);
      expect(e.pct, 45);
      expect(e.detail, 'rootfs 12/28 MB');
    });

    test('string JSON event didecode lalu fromJson → event valid', () {
      // Kotlin lama mengirim event progress sebagai string JSON.
      final raw = '{"stage":"downloading","pct":45,"detail":"via string"}';
      final map = (jsonDecode(raw) as Map<String, dynamic>);
      final e = ProgressEvent.fromJson(map);
      expect(e.stage, RuntimeStage.downloading);
      expect(e.pct, 45);
      expect(e.detail, 'via string');
    });

    test('field hilang → stage idle, pct 0, detail kosong', () {
      final e = ProgressEvent.fromJson(const <String, dynamic>{});
      expect(e.stage, RuntimeStage.idle);
      expect(e.pct, 0);
      expect(e.detail, '');
    });

    test('stage tak dikenal "foo" → idle (tidak lempar)', () {
      final e = ProgressEvent.fromJson(<String, dynamic>{'stage': 'foo'});
      expect(e.stage, RuntimeStage.idle);
    });

    test('pct di-clamp: 140 → 100, -5 → 0, 45.6 → 46 (dibulatkan)', () {
      expect(
        ProgressEvent.fromJson(<String, dynamic>{'pct': 140}).pct,
        100,
      );
      expect(
        ProgressEvent.fromJson(<String, dynamic>{'pct': -5}).pct,
        0,
      );
      expect(
        ProgressEvent.fromJson(<String, dynamic>{'pct': 45.6}).pct,
        46,
      );
    });

    test('pct NaN → 0 tanpa melempar', () {
      final e = ProgressEvent.fromJson(<String, dynamic>{
        'pct': double.nan,
      });
      expect(e.pct, 0);
    });

    test('pct bertipe teks "45" tetap terparse', () {
      final e = ProgressEvent.fromJson(<String, dynamic>{'pct': '45'});
      expect(e.pct, 45);
    });

    test('field byte baru terbaca: downloaded/total/bps', () {
      final e = ProgressEvent.fromJson(<String, dynamic>{
        'stage': 'downloading',
        'pct': 17,
        'detail': 'rootfs 12,4 MB / 73,2 MB (1,8 MB/s)',
        'downloaded': 13000000,
        'total': 73000000,
        'bps': 1800000,
      });
      expect(e.downloaded, 13000000);
      expect(e.total, 73000000);
      expect(e.bps, 1800000);
      expect(e.detail, 'rootfs 12,4 MB / 73,2 MB (1,8 MB/s)');
    });

    test('field byte hilang (event lama) → null aman, getter null', () {
      final e = ProgressEvent.fromJson(<String, dynamic>{
        'stage': 'extracting',
        'pct': 55,
        'detail': 'ekstraksi rootfs 55%',
      });
      expect(e.downloaded, isNull);
      expect(e.total, isNull);
      expect(e.bps, isNull);
      expect(e.downloadedText, isNull);
      expect(e.totalText, isNull);
      expect(e.speedText, isNull);
    });

    test('map kosong event → semua field byte null aman', () {
      final e = ProgressEvent.fromJson(const <String, dynamic>{});
      expect(e.downloaded, isNull);
      expect(e.total, isNull);
      expect(e.bps, isNull);
      expect(e.downloadedText, isNull);
      expect(e.totalText, isNull);
      expect(e.speedText, isNull);
    });

    test('nilai teks longgar byte terparse ("13000000" → 13000000)', () {
      final e = ProgressEvent.fromJson(<String, dynamic>{
        'downloaded': '13000000',
        'total': 73000000.0,
        'bps': '1800000',
      });
      expect(e.downloaded, 13000000);
      expect(e.total, 73000000);
      expect(e.bps, 1800000);
    });

    test('getter teks terformat Indonesia: 12,4 MB / total / 1,8 MB/s', () {
      final e = ProgressEvent.fromJson(<String, dynamic>{
        'stage': 'downloading',
        'pct': 17,
        'detail': 'rootfs 12,4 MB / 73,2 MB (1,8 MB/s)',
        'downloaded': 13000000,
        'total': 73000000,
        'bps': 1800000,
      });
      // downloaded/total: basis 1024 (ukuran berkas) → 12,4 MB / 69,6 MB;
      // bps: basis 1000 (kecepatan jaringan) → 1,8 MB/s.
      expect(e.downloadedText, '12,4 MB');
      expect(e.totalText, '69,6 MB');
      expect(e.speedText, '1,8 MB/s');
    });

    test('total 73000000 juga bisa tampil "73,0 MB" via formatBytes decimal',
        () {
      // Ingin UI bisa mereproduksi teks Kotlin '73,2 MB' dari bytes mentah
      // dengan konvensi desimal bila perlu — helper top-level mendukungnya.
      expect(formatBytes(73000000, decimal: true), '73,0 MB');
    });

    test('rawStage tetap dipertahankan bersama field byte baru', () {
      final e = ProgressEvent.fromJson(<String, dynamic>{
        'stage': 'patching',
        'pct': 30,
        'detail': 'menambal',
        'downloaded': 500,
        'total': 1000,
      });
      expect(e.rawStage, 'patching');
      expect(e.stage, RuntimeStage.idle);
      expect(e.displayLabel, 'patching');
      expect(e.downloadedText, '500 B');
    });
  });

  group('formatBytes — util top-level (dipakai UI juga)', () {
    test('13000000 → "12,4 MB" (1 kB = 1024 B, koma desimal)', () {
      expect(formatBytes(13000000), '12,4 MB');
    });

    test('73000000 → "69,6 MB" (basis 1024); 1800000 → "1,7 MB" (basis 1024)',
        () {
      // Ukuran berkas pakai basis 1024 sesuai kontrak formatBytes.
      expect(formatBytes(73000000), '69,6 MB');
      expect(formatBytes(1800000), '1,7 MB');
    });

    test('null dan negatif → null; 0 → "0 B"; kecil → "500 B"', () {
      expect(formatBytes(null), isNull);
      expect(formatBytes(-1), isNull);
      expect(formatBytes(0), '0 B');
      expect(formatBytes(500), '500 B');
    });

    test('ambang satuan kB/MB/GB benar (basis 1024)', () {
      expect(formatBytes(1023), '1023 B');
      expect(formatBytes(1024), '1,0 kB');
      expect(formatBytes(1024 * 1024), '1,0 MB');
      expect(formatBytes(3 * 1024 * 1024 * 1024), '3,0 GB');
    });

    test('nilai besar (≥100) tanpa desimal: 130 MB → "130 MB"', () {
      expect(formatBytes(130 * 1024 * 1024), '130 MB');
    });
  });

  group('stageFromString / stageLabel — kontrak tahap', () {
    test('semua nama tahap kontrak terpetakan', () {
      expect(stageFromString('downloading'), RuntimeStage.downloading);
      expect(stageFromString('verifying'), RuntimeStage.verifying);
      expect(stageFromString('extracting'), RuntimeStage.extracting);
      expect(stageFromString('installing'), RuntimeStage.installing);
      expect(stageFromString('booting'), RuntimeStage.booting);
      expect(stageFromString('ready'), RuntimeStage.ready);
      expect(stageFromString('error'), RuntimeStage.error);
      expect(stageFromString(null), RuntimeStage.idle);
    });

    test('stageLabel memberi label Indonesia tiap tahap', () {
      expect(stageLabel(RuntimeStage.idle), 'Menganggur');
      expect(stageLabel(RuntimeStage.downloading), 'Mengunduh rootfs');
      expect(stageLabel(RuntimeStage.ready), 'Siap');
      expect(stageLabel(RuntimeStage.error), 'Galat');
    });
  });

  group('RootfsStatus.fromJson — versi komponen opsional (kontrak baru)', () {
    test('kedua key ada → agentBrowserVersion & python3Version terbaca', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'installed': true,
        'version': '2.4.1',
        'sizeMB': 78.5,
        'ok': true,
        'agentBrowserVersion': '0.45.0',
        'python3Version': '3.12.16',
      });
      expect(s.agentBrowserVersion, '0.45.0');
      expect(s.python3Version, '3.12.16');
    });

    test('hanya satu key ada → field lain null, bukan string kosong', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'installed': true,
        'ok': true,
        'python3Version': '3.12.16',
      });
      expect(s.python3Version, '3.12.16');
      expect(s.agentBrowserVersion, isNull);
    });

    test(
        'kedua key absent (Kotlin lama / belum terpasang) → null, '
        'perilaku lama utuh', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'installed': true,
        'version': '2.4.1',
        'sizeMB': 73.2,
        'ok': true,
      });
      expect(s.agentBrowserVersion, isNull);
      expect(s.python3Version, isNull);
      expect(s.installed, isTrue);
      expect(s.version, '2.4.1');
    });

    test('nilai longgar (angka) → di-map ke string, bukan lempar', () {
      final s = RootfsStatus.fromJson(<String, dynamic>{
        'ok': true,
        'agentBrowserVersion': 45,
        'python3Version': 3.12,
      });
      expect(s.agentBrowserVersion, '45');
      expect(s.python3Version, '3.12');
    });

    test('string JSON (jalur _ensureMap) → kedua key ikut terparse', () {
      final map = jsonDecode('{"installed":true,"ok":true,'
              '"agentBrowserVersion":"0.45.0","python3Version":"3.12.16"}')
          as Map<String, dynamic>;
      final s = RootfsStatus.fromJson(map);
      expect(s.agentBrowserVersion, '0.45.0');
      expect(s.python3Version, '3.12.16');
    });
  });
}
