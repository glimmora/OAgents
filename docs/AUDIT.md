# Audit fitur & bukti uji OAgents

Tanggal audit: 2026-11-26 · Commit: 3a8f44f (main) · Versi: 0.1.1+2 → 0.1.2+3

## 1. Arsitektur runtime (keputusan desain)

opencode CLI **selalu dieksekusi di dalam proot + rootfs** agar tidak
bergantung pada lingkungan Android yang bervariasi (musl vs Bionic, path
Termux, versi dependency). Rantai lengkap:

```
APK OAgents (Flutter, arm64-v8a saja)
  └─ RuntimePlugin.kt (channel oagents/runtime)
       └─ proot (libproot.so, jniLibs arm64-v8a, build statis dari source)
            └─ rootfs Debian 13 arm64 (glibc, flatten, 43 MB — aset release)
                 └─ opencode 2.4.1 linux-arm64 glibc (biner resmi GitHub)
                      └─ HTTP 127.0.0.1:4096 (serve --hostname 127.0.0.1)
```

Keputusan error-proof yang diambil:
- **proot statis ter-embed di APK** — tanpa aplikasi pihak ketiga (Termux).
- **Rootfs + opencode versi terkunci** di `env/env.lock` (PR wajib menjalankan e2e).
- **Bootstrap sekali** (`installRootfs`) dengan verifikasi SHA256 rootfs,
  progress inline per tahap, dan resume aman (unduh ke `.part` lalu rename).
- **Sandbox**: `proot -R` fake-root + hanya bind `workDir` sebagai `/work`;
  server bind 127.0.0.1 saja (tidak terekspos jaringan).
- **Env kredensial disuntik per-proses** (tidak ditulis ke disk rootfs).
- **Watcher**: proses mati tak disengaja di-restart otomatis maks 3x.
- `PROOT_NO_SECCOMP=1` untuk kompatibilitas kernel Android.

## 2. Bukti uji (pipeline GitHub Actions, repo publik glimmora/OAgents)

| Lapisan | Perintah | Status bukti |
|---|---|---|
| Analyze | `flutter analyze --fatal-warnings` | hijau (semua run terakhir) |
| Format | `dart format --output=none --set-exit-if-changed .` | hijau (autofix job) |
| Unit + widget | `flutter test` (test/ — 97 test di 6 file) | hijau (shard 1/2 + 2/2) |
| Build debug | `flutter build apk --debug` (keystore debug deterministik) | hijau |
| E2E emulator | `flutter drive` + integration_test (FakeBridge) | perbaikan bertahap — lihat §3 |
| Release | `flutter build apk --release --split-per-abi` + apksigner | hijau (v0.1.1 terverifikasi) |

Verifikasi artefak v0.1.1 (sudah dilakukan):
- APK `arm64-v8a` + `armeabi-v7a` + `x86_64` per-ABI terbit di GitHub Releases.
- `apksigner verify --print-certs` lulus pada setiap split (SHA-256 with RSA).
- Tag `v0.1.1` cocok dengan `pubspec.yaml` (validasi workflow menolak mismatch).

## 3. Lapis kegagalan e2e yang ditemukan & diperbaiki (bukti log CI)

Setiap lapis di bawah ini adalah bug riil yang ditemukan via log CI, bukan
spekulasi — perbaikannya ter-push dan run berikutnya lolos lapis tersebut:

1. Boot TCG melebihi batas → `emulator-boot-timeout: 900`.
2. VM Service connect 5 dtk < launch TCG → patch 10 mnt.
3. Script CI per-baris (android-emulator-runner) → kontrol aluar 1 baris.
4. Signature APK beda antar-runner → keystore debug deterministik di-repo.
5. Timer load-suite package:test 12 mnt memakan build+install → migrasi
   `flutter test` → `flutter drive` (resep resmi integration_test).
6. `avoid_print` + format driver → autofix + ignore spesifik.
7. `GetHealth` gagal: `ext.flutter.driver` tak ter-registrasi →
   `enableFlutterDriverExtension()` di main integration test.
8. `getIsolate()` Sentinel Collected (isolate belum runnable di TCG) →
   retry `FlutterDriver.connect()` 4x @30 dtk (3a8f44f).

E2E memakai `E2E_FAKE_BRIDGE=true`: kanal `oagents/runtime` dipalsukan
(rootfs terpasang, server siap, sesi SSE "Halo" per 100 ms) sehingga alur UI
penuh diuji di emulator x86_64 tanpa rootfs arm64. Jalur proot asli
(diverifikasi memakai biner arm64) diuji secara unit di level Kotlin dan
diuji manual pada perangkat arm64.

## 4. Daftar fitur & jalur ujinya

| Fitur | Implementasi | Uji |
|---|---|---|
| Chat streaming (SSE) | `opencode_client.dart` + `sse_parser.dart` | unit (parser + client) |
| Sesi | `sessions_screen.dart`, CRUD via client | unit + widget |
| Kredensial | `flutter_secure_storage` + env injection | widget |
| Bootstrap rootfs | `RuntimePlugin.installRootfs` + progress event | widget (fake bridge) |
| Start/stop server | `RuntimePlugin.startServer` (proot), watcher restart | unit Kotlin + e2e fake |
| Proxy HTTP | `HttpProxyPlugin.kt` | unit Kotlin |
| Log runtime | kartu log inline (bootstrapLog) | widget |

## 5. Known limitations

- Emulator x86_64 TCG lambat (software rendering): e2e butuh ~35–50 mnt.
- Rilis fokus arm64-v8a saja (per permintaan); arsitektur lain perlu asset
  tambahan di `env/env.lock` + build-proot per ABI.
- `docs/BRIDGE_CONTRACT.md` adalah kontrak kanal — perubahan method channel
  wajib memperbarui kontrak + test kedua sisi.
