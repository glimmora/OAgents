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
}
