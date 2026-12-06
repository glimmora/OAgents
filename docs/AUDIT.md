# Audit pengembangan OAgents

Tanggal audit: 2026-12-06 · Commit audit: 1ca5059 (main, ter-push) · Versi: 0.1.1+2 · Repo: github.com/glimmora/OAgents

Dokumen ini adalah audit pengembangan yang jujur: setiap klaim uji disertai bukti run
GitHub Actions (nomor run/commit), termasuk lapis kegagalan e2e yang ditemukan dan
dirunut sampai solusi finalnya. CI run terakhir (47616070007) sedang berjalan pada
saat audit: quality shard 1/2 dan 2/2 sukses, build sukses, e2e in_progress.

## 1. Ringkasan produk & prinsip desain

OAgents adalah aplikasi Android (Flutter) yang menjadi **klien lokal untuk opencode
CLI** — bukan aplikasi AI dengan provider tertanam. Tidak ada AI provider bundling,
tidak ada API key milik aplikasi: semua provider/model dikonfigurasi melalui
opencode itu sendiri, dan kredensial pengguna (bila dipakai) disimpan aman di
Android Keystore (`flutter_secure_storage`) lalu disuntik sebagai env per-proses —
tidak pernah ditulis ke disk rootfs.

Rantai runtime lengkap:

```
APK OAgents (Flutter, rilis arm64-v8a saja)
  └─ RuntimePlugin.kt (MethodChannel oagents/runtime — kontrak docs/BRIDGE_CONTRACT.md)
       └─ proot (libproot.so, jniLibs arm64-v8a, dibangun statis dari source)
            └─ rootfs Debian 13 arm64 (glibc, flatten, 73 MB — aset release, SHA256 terverifikasi on-device)
                 └─ opencode 2.4.1 linux-arm64 glibc (biner resmi rilis GitHub)
                      └─ HTTP 127.0.0.1:4096 (serve --hostname 127.0.0.1)
```

Prinsip desain yang dipegang sepanjang pengembangan:

- **opencode CLI murni** — OAgents hanya klien grafis (REST + SSE); logika agen
  sepenuhnya milik opencode. Ini menjaga aplikasi tetap tipis dan deterministik:
  perilaku tidak bergantung pada SDK AI pihak ketiga.
- **proot + rootfs, bukan Termux** — lingkungan Linux dieksekusi di dalam proot
  (`proot -R`, fake-root) dengan rootfs Debian 13 arm64 glibc yang dibundel sebagai
  aset release, supaya tidak bergantung pada lingkungan Android yang bervariasi
  (musl vs Bionic, path Termux, versi dependency). Hanya `workDir` yang di-bind
  sebagai `/work`; server bind 127.0.0.1 saja sehingga tidak terekspos jaringan.
  `PROOT_NO_SECCOMP=1` untuk kompatibilitas kernel Android.
- **Deterministik dan terkunci** — versi rootfs, opencode, dan ref proot terkunci
  di `env/env.lock` (ROOTFS_SHA256 diverifikasi on-device saat bootstrap; ref proot
  via PROOT_BUILD_REF). Perubahan versi wajib lewat pull request yang menjalankan
  e2e penuh. Bootstrap sekali (`installRootfs`) dengan resume aman (unduh ke
  `.part` lalu rename) dan progress inline per tahap.
- **Rantai build CI tanpa build lokal** — semua artefak (APK debug, APK rilis,
  AAB, proot statis) dibangun di GitHub Actions; signing rilis via secrets (lihat
  §4).
- **Tanpa dependensi native eksternal** — plugin Kotlin hanya memakai Kotlin
  stdlib + `org.json` bundel Android (kontrak `docs/BRIDGE_CONTRACT.md`); watcher
  me-restart proses yang mati tak disengaja maksimal 3x.

## 2. Delapan iterasi e2e di GitHub Actions (tabel dengan bukti)

Emulator GitHub-hosted tanpa KVM adalah lingkungan paling tidak ramah untuk e2e
Android. Delapan iterasi berikut mencoba membuat e2e berjalan; setiap kegagalan
dicatat dengan nomor run sebagai bukti, dan setiap iterasi berikutnya menghapus
hipotesis yang salah:

| # | Strategi | Temuan kunci | Bukti run |
|---|---|---|---|
| 1 | x64 TCG + gate `cmd package help` | system_server sekarat pasca-boot; polling gate justru membebani sampai mati total — install SUCCESS 04:26:54 tapi gate polling 24x hingga emulator mati 04:29 | 2c911bc, 4f7ce31 |
| 2 | Runner arm64 "KVM" (`ubuntu-24.04-arm`) | flutter-action tak mendukung arm64: "Unable to determine Flutter version ... architecture: arm64" — Flutter SDK tak bisa dipasang di runner arm64 | fb3edd1 |
| 3 | arm64 + SDK manual via `runner.temp` | Workflow ditolak validasi: context `runner` tidak valid di `env:` level job ("Unrecognized named-value: runner") — job tak pernah jalan | 8c33f4e, 7bd7b0b |
| 4 | arm64 + SDK argumen inline | Google tidak merilis emulator Linux-arm64 — sdkmanager "Failed to find package 'emulator'" (repositori hanya punyak emulator_linux_x64) | ee2d1a1 |
| 5 | x64 "KVM" (tanpa TCG) | Semua runner Linux GitHub adalah VM tanpa `/dev/kvm` — hardware acceleration mustahil; emulator 37.x menolak `-accel off` kecuali flag `ANDROID_I_WANT_MY_TCG=yes` | bb12877 |
| 6 | Runner macOS (Hypervisor.framework) | "HVF error: HV_UNSUPPORTED" (hypervisor tidak tersedia di VM GitHub) + image emulator harus match arsitektur host ("Avd CPU x86_64 not supported on aarch64 host") | a782150, 90ceb1f |
| 7 | TCG + APK debug (Flutter JIT) | Boot 12,7 mnt OK, install SUCCESS 9 mnt, tapi `am start: Status: timeout` — cold-start JIT di TCG tak pernah selesai | 14eced0 |
| 8 | TCG + APK release-AOT | Install SUCCESS 8 mnt, `am start` OK, tapi dump `uiautomator` kosong 10x — dump butuh UI idle yang tak pernah tercapai di TCG | 5e6fe3a |

Kesimpulan lintas iterasi (semua dengan bukti run):

1. **Linux x64 + TCG adalah satu-satunya jalur yang bisa berjalan** di
   GitHub-hosted runner: Linux = VM tanpa nested-virt (bb12877), macOS = tanpa
   hypervisor (90ceb1f) dan image harus match host (a782150), emulator
   Linux-arm64 tidak dirilis Google (ee2d1a1), Flutter SDK tidak jalan di runner
   arm64 (fb3edd1).
2. **system_server TCG sangat rapuh pasca-boot** — polling berat (gate `cmd
   package`) justru membunuhnya (4f7ce31).
3. **JIT tidak realistis di TCG** (14eced0) — aplikasi harus AOT.
4. **Verifikasi berbasis UI (uiautomator dump) tidak realistis di TCG** (5e6fe3a)
   — verifikasi harus pindah ke kanal yang tidak mensyaratkan UI idle.

## 3. Arsitektur solusi final e2e (commit 1ca5059, ter-push)

Desain final menjawab tiga temuan di atas secara langsung:

### 3.1 APK self-test dibangun RELEASE-AOT x64

```
flutter build apk --release --no-shrink \
  --target-platform android-x64 \
  --dart-define=E2E_SELF_TEST=true
```

- **Release-AOT, bukan debug-JIT** — iterasi 7 (run 14eced0) membuktikan cold-start
  JIT di TCG menghasilkan `am start: Status: timeout` tanpa pulih. AOT
  dikompilasi penuh saat build, jadi start selesai dalam hitungan detik bahkan
  di TCG.
- **`--target-platform android-x64`** — emulator CI adalah x86_64 (satu-satunya
  image yang tersedia di runner x64), jadi APK uji harus berisi lib x64.
  Ini bukan pengganti pengujian perangkat arm64: APK rilis tetap arm64-v8a saja
  (splits gradle); jalur proot asli diuji unit di level Kotlin dan manual di
  perangkat arm64 (lihat §6).
- **`--no-shrink`** — menonaktifkan R8 shrink untuk build uji supaya perilaku
  build uji dan rilis tidak menyimpang oleh tree-shaking yang berbeda, dan waktu
  build lebih pendek.
- **`--dart-define=E2E_SELF_TEST=true`** — `main.dart` membaca flag ini dan
  menjalankan `SelfTestScreen` (alur fake-bridge penuh: rootfsStatus →
  startServer → SSE chat via httpProxy) alih-alih aplikasi normal. Mode ini
  tidak menyentuh jalur produksi: flag off = `OAgentsApp` normal.
- Konsekuensi arsitektural penting: job e2e **tidak membutuhkan Flutter SDK di
  runner e2e sama sekali** — APK sudah dikompilasi AOT di job build; e2e hanya
  adb (install, am start, logcat). Inilah yang membuat strategi ini lolos dari
  kegagalan flutter-action arm64 (iterasi 2).

### 3.2 Gate `cmd package help` dihapus — install sukses adalah gate-nya

Iterasi 1 (run 2c911bc, 4f7ce31) membuktikan polling gate `cmd package help`
24x justru **membebani system_server yang sekarat sampai mati total** (install
SUCCESS 04:26:54 → emulator mati 04:29). Keputusan: hapus gate. Argumennya
`adb install -r` yang sukses sendiri sudah bukti package service hidup —
install adalah operasi package manager penuh (parse, verify signature, dexopt).
Script e2e langsung `am start` setelah install sukses (dengan retry install 10x
sebelum menyerah).

### 3.3 Verifikasi hasil self-test via LOGCAT, bukan uiautomator

Iterasi 8 (run 5e6fe3a) membuktikan `uiautomator dump` kosong 10x karena dump
mensyaratkan UI idle — kondisi yang tak pernah tercapai di emulator TCG yang
lambat. Solusi: `SelfTestScreen._log()` memanggil `debugPrint('E2E: $line')`
yang muncul di logcat dengan tag `flutter:`, dibaca `adb logcat -d` **tanpa
syarat UI idle**. Teks tetap juga dirender di layar (dua kanal keluaran), tapi
logcat adalah kanal verifikasi yang diandalkan.

Script e2e (satu baris per langkah — android-emulator-runner menjalankan script
per-baris `sh -c`):

```sh
# install dengan retry 10x (system_server TCG butuh waktu pulih pasca-boot)
n=0; until adb install -r app-debug.apk; do ... sleep 30; done
adb shell am start -W -n com.glimmora.oagents/.MainActivity | grep -E "Status|TotalTime"
adb shell sleep 30
# loop 12x: tunggu baris penanda selesai muncul di logcat
n=0; until adb logcat -d 2>/dev/null | grep -q "E2E: selesai"; do ... sleep 30; done
# ekstrak baris hasil, lalu lolos/gagal
adb logcat -d | grep "flutter: " | sed 's/^.*flutter: //' | grep '^E2E: ' > e2e-lines.txt
grep -q 'E2E: selesai SEMUA-LOLOS' e2e-lines.txt || { screencap; exit 1; }
```

Kriteria lulus: baris `E2E: selesai SEMUA-LOLOS` muncul di logcat (fake-channels,
rootfsStatus, startServer, sse-chat semua OK). Bila gagal, screenshot di-upload
sebagai artefak `e2e-fail-screenshot`.

### 3.4 Status saat audit

Run 47616070007 sedang berjalan: quality (shard 1/2, 2/2) sukses, build sukses,
e2e in_progress. Job e2e bersifat `continue-on-error` — lihat §6.

## 4. Keamanan & signing

Ada **dua identitas signing yang berbeda peruntukannya**, dan perbedaan ini
disengaja:

### 4.1 APK rilis — kunci privat via GitHub Secrets (bukan debug key)

Workflow `.github/workflows/release.yml` menandatangani APK rilis dan AAB dengan
keystore **produksi yang tidak pernah masuk repo**:

- Keystore di-decode dari secret `KEYSTORE_BASE64` ke `android/app/keystore.jks`
  (file sementara di runner, tidak di-commit).
- `KEYSTORE_PASSWORD`, `KEY_ALIAS`, `KEY_PASSWORD` disuntik sebagai env yang
  dibaca langsung oleh `build.gradle.kts` (signingConfig `release`).
- Setelah build, tanda tangan diverifikasi `apksigner verify --print-certs`
  (fallback `jarsigner` + `keytool` bila apksigner tidak ditemukan).
- APK rilis **TIDAK memakai debug key**. Bila `KEYSTORE_BASE64` kosong, build
  rilis jatuh ke mode unsigned (ditandai `.ci-no-keystore`, apksigner
  dilewatkan, catatan "un-signed" di release notes) — bukan diam-diam memakai
  debug key, supaya tidak ada artefak rilis ber-identitas salah yang tidak
  disadari.

### 4.2 APK e2e self-test — debugPinned deterministik di-repo

Build uji release-AOT di ci.yml berjalan **tanpa** env `KEYSTORE_*`, sehingga
signingConfig rilis tidak aktif dan build jatuh ke signingConfig `debugPinned`:
keystore debug `android/app/debug/app-debug.keystore` yang **di-commit ke
repo** (password/alias tetap, lihat build.gradle.kts).

Alasan teknisnya spesifik CI: job **build** (pembuat APK) dan job **e2e**
(peng-install) berjalan di **runner berbeda**. Debug key bawaan Android
(`~/.android/debug.keystore`) dibuat acak per-runner — tanpa pin, signature APK
yang dibangun job build tidak akan cocok dengan signature yang pernah terpasang
di emulator runner lain, menghasilkan `INSTALL_FAILED_UPDATE_INCOMPATIBLE`
(bukti historis run-era commit b3e2f35). Dengan debugPinned, signature identik
di semua runner: install `-r` selalu kompatibel.

### 4.3 Mengapa dua mekanisme ini tidak boleh dipertukarkan

- Kunci **rilis** adalah identitas publik aplikasi (upgrade harus signature sama;
  pengguna memverifikasi pemiliknya dari sertifikat). Karena itu wajib rahasia
  (secrets) dan wajib diverifikasi apksigner — dan tidak boleh pernah di-commit.
- Kunci **debugPinned** adalah kunci uji. Commit ke repo justru fitur, bukan
  kebocoran: nilainya bukan kerahasiaan, tapi **determinisme lintas-runner**;
  namun karena itu pula ia hanya boleh dipakai artefak uji internal, tidak
  pernah untuk rilis. Identitasnya berbeda dari kunci rilis sehingga APK uji
  tidak akan pernah bisa "naik" ke instalasi pengguna rilis.
- Ringkasnya: rilis = rahasia + verifikasi; e2e = deterministik + in-repo.
  Keduanya dipisahkan lewat jalur env yang berbeda (`KEYSTORE_*` hadir vs
  tidak), dan gradle memilih signingConfig dari keberadaan env tersebut.

## 5. CI/CD

Tiga workflow, semua komentar bahasa Indonesia, build 100% di GitHub Actions:

### 5.1 `ci.yml` — push/PR ke main

Alur job: **quality (2 shard paralel)** → **build** → **e2e (non-blocking)** +
**autofix** (bila gagal di push main).

- **quality shard 1/2 dan 2/2** (gate murah, `ubuntu-latest`, timeout 10 mnt):
  `dart format --set-exit-if-changed`, `flutter analyze --fatal-warnings`,
  `flutter test --coverage --total-shards 2 --shard-index 0|1` (97 unit/widget
  test di 8 file), coverage di-upload per shard. Sharding memotong waktu gate
  dan memparalelkan dua runner.
- **build** (needs quality): turunkan artefak `proot-aarch64` dari workflow
  build-proot bila ada (dipasang sebagai `android/app/libs/arm64-v8a/
  libproot.so`; bila belum pernah dijalankan, placeholder kosong + warning),
  lalu dua APK: (a) `flutter build apk --debug` untuk artefak debug, dan
  (b) APK self-test release-AOT x64 (§3.1). Keduanya di-upload sebagai artefak.
- **e2e** (needs build, `continue-on-error: true`, timeout 75 mnt):
  reactivecircus/android-emulator-runner@v2, API 34 / x86_64 / google_apis /
  profile pixel, `emulator-boot-timeout: 900`, flag `ANDROID_I_WANT_MY_TCG=yes`
  di **env step** (bukan `with:` — action tidak punya input `env`; bukti run
  5d77ad9 "A mapping was not expected"). Script: install retry 10x → `am
  start` → loop logcat 12x → ekstraksi baris → verdict; screenshot di-upload
  bila gagal; ringkasan hasil ditulis ke `$GITHUB_STEP_SUMMARY`.
- **autofix** (needs build, hanya push ke main yang gagal): `dart format .` +
  `dart fix --apply`, lalu push commit bot `[autofix] ... [skip ci]` dengan
  `GITHUB_TOKEN` bila ada diff.

### 5.2 `build-proot.yml` — proot aarch64 statis

Pemicu manual (`workflow_dispatch`) + bulanan (cron `30 3 2 * *`), runner
`ubuntu-24.04-arm` (native arm64 — biner harus ELF aarch64 untuk jniLibs):

- Ref sumber proot **terkunci** di `env/env.lock` → `PROOT_BUILD_REF` (dibaca
  job, dipakai checkout proot-me/proot depth 1) — konsisten dengan prinsip
  deterministik §1.
- talloc dibangun **statis** dari sumber samba (lib/talloc + lib/replace);
  pkg-config talloc palsu (header dari sumber, Libs kosong). proot dibangun
  tanpa extension python (libpython tidak ada di Android) dan tanpa care.
- Guard kritis: `readelf -d proot | grep NEEDED` harus hanya `libc.so` —
  job gagal bila masih ada `libtalloc`/`libpython` (tidak akan tersedia di
  Android). Artefak `proot-aarch64` dikonsumsi job build ci.yml (§5.1).

### 5.3 `release.yml` — tag `v*`

Runner `ubuntu-latest`, timeout 30 mnt, `permissions: contents: write`:

1. **Verifikasi versi**: nama tag harus sama dengan `version` pubspec.yaml —
   workflow gagal bila mismatch (mencegah rilis salah nomor).
2. **Keystore**: decode `KEYSTORE_BASE64` dari secrets (§4.1); kosong → mode
   unsigned + catatan.
3. **Build**: `flutter build apk --release --split-per-abi` (gradle splits
   hanya arm64-v8a, universal dimatikan — APK rilis tidak membawa ABI lain) +
   `flutter build appbundle` (AAB).
4. **Verifikasi signing**: `apksigner verify --print-certs` per APK (fallback
   keytool+jarsigner).
5. **Changelog + sha256sum**: git log sejak tag sebelumnya + sha256 semua APK/AAB
   ditulis ke release notes — integritas artefak bisa dicek pengguna.
6. **GitHub Release** via softprops/action-gh-release: APK arm64 + AAB +
   notes; `prerelease` otomatis bila nama tag mengandung `-`.

## 6. Keterbukaan & kejujuran hasil uji

Bagian ini eksplisit supaya status kualitas tidak terbaca lebih baik dari
kenyataan:

- **e2e TCG lambat dan mahal**: boot emulator ~12,7–13 mnt; total job e2e
  20–30+ mnt; timeout job 75 mnt dan boot-timeout 900 dtk. Ini konsekuensi
  TCG (software emulation) di runner tanpa nested-virt — bukan bug aplikasi.
- **e2e bersifat non-blocking** (`continue-on-error: true`): kegagalan e2e
  tidak menggagalkan pipeline; hasilnya tercatat per-run di step summary dan
  screenshot kegagalan di-upload sebagai artefak. Keputusan ini diambil karena
  e2e TCG flaky pada level infrastruktur; kualitas di-gate job quality
  (format/analyze/97 test) yang deterministik. Status e2e tetap terpantau
  per-run — tidak disembunyikan.
- **Yang diuji e2e vs yang tidak**: e2e memverifikasi alur UI penuh via
  **fake bridge** (kanal `oagents/runtime` dipalsukan: rootfs terpasang, server
  siap, SSE "Halo") di APK x64 — bukan jalur proot/rootfs/opencode asli di
  perangkat arm64. Jalur asli diuji: unit di level Kotlin (proxy HTTP, runtime
  plugin) dan manual pada perangkat arm64. Emulator arm64 tidak tersedia
  sebagai opsi (§2, iterasi 2–4).
- **Keterbukaan materi audit**: semua bukti run di §2 dapat dibuka publik di
  halaman Actions repo (repo publik), termasuk run yang gagal — tidak ada
  kegagalan yang disembunyikan.
- **Catatan tindak lanjut (temuan audit)**: pada `ci.yml` saat audit, step
  "Upload APK self-test" masih memakai `path: .../flutter-apk/app-debug.apk`
  (baris ~205) padahal build self-test adalah `--release` yang menghasilkan
  `app-release.apk` — indikasi artefak self-test berisi APK debug (JIT), tidak
  sesuai desain release-AOT §3.1, dan berpotensi mengulang kegagalan
  `Status: timeout` iterasi 7. Verifikasi hasil run 47616070007 diperlukan;
  bila `am start` timeout, path upload harus diganti ke `app-release.apk`.

## Lampiran: daftar fitur & jalur ujinya

| Fitur | Implementasi | Uji |
|---|---|---|
| Chat streaming (SSE) | `opencode_client.dart` + `sse_parser.dart` | unit (parser + client) |
| Sesi | `sessions_screen.dart`, CRUD via client | unit + widget |
| Kredensial | `flutter_secure_storage` + env injection per-proses | widget |
| Bootstrap rootfs | `RuntimePlugin.installRootfs` + progress event | widget (fake bridge) |
| Start/stop server | `RuntimePlugin.startServer` (proot), watcher restart 3x | unit Kotlin + e2e fake |
| Proxy HTTP | `HttpProxyPlugin.kt` | unit Kotlin |
| Log runtime | kartu log inline (bootstrapLog) | widget |
| Self-test e2e | `self_test_screen.dart` (E2E_SELF_TEST) | e2e emulator TCG (§3) |

Batasan yang diketahui (known limitations):

- e2e TCG lambat (boot ~13 mnt; lihat §6) dan non-blocking.
- Rilis arm64-v8a saja — arsitektur lain perlu aset tambahan di `env/env.lock`
  + build-proot per ABI.
- `docs/BRIDGE_CONTRACT.md` adalah kontrak kanal — perubahan method channel
  wajib memperbarui kontrak + test kedua sisi.
