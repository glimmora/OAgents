# OAgents

Aplikasi Android agent AI dengan **opencode CLI** sebagai engine — bukan provider AI tertanam.

Aplikasi memasang lingkungan Linux (rootfs Debian 13 arm64 + proot) di penyimpanan internal, menjalankan `opencode serve` sebagai proses latar, dan menjadi klien grafisnya (REST API + SSE). Semua provider/model dikonfigurasi lewat opencode; API key disimpan aman di Android Keystore dan disuntik sebagai env.

> Status: pengembangan awal (v0.1.0). Pipeline CI/CD di GitHub Actions — tanpa build lokal.

## Arsitektur (singkat)
```
UI Flutter (chat, sesi, kartu izin inline — tanpa snackbar/popup teks)
  └─ MethodChannel oagents/runtime (kontrak: docs/BRIDGE_CONTRACT.md)
      └─ Kotlin: proot -R rootfs + opencode serve (127.0.0.1:4096)
          └─ REST/SSE → docs/OPENCODE_CLIENT_CONTRACT.md
```
Lingkungan: rootfs **Debian 13** (glibc — biner opencode `linux-arm64`) via **proot**; rilis **arm64-v8a saja**; detail versi terkunci di `env/env.lock` (SHA256 rootfs diverifikasi on-device).

## Pengembangan
- `flutter run` — aplikasi; bootstrap runtime otomatis saat pertama kali.
- `flutter test` — unit & widget.
- `flutter test integration_test` — e2e di emulator/API 35.
- CI: push/PR → lint+unit (gate murah) → build APK → e2e emulator → auto-fix.
- Rilis: tag `v*` → APK signed + AAB + GitHub Release (keystore via secrets).

## Arsip Impor Offline
Untuk perangkat tanpa internet, halaman Release menyediakan tiga arsip paket offline yang dipasang langsung dari storage (semua biner **arm64/AArch64**):

| Arsip | Ukuran kasar | Isi entri |
| --- | --- | --- |
| `rootfs+opencode.tar.gz` | ±340 MB | 3 entri: rootfs **Debian 13 arm64** (penanda kompatibel opencode 2.4.1) + **opencode 2.4.1** |
| `rootfs+opencode+agent-browser.tar.gz` | ±360 MB | 5 entri: paket di atas + **agent-browser 0.45.0** (vercel-labs, ELF arm64) |
| `rootfs+opencode+agent-browser+python3.tar.gz` | ±410 MB | 7 entri: paket di atas + **CPython 3.12.16 standalone** (astral-sh, dipasang ke `/usr/local` rootfs) |

Cara pakai: unduh arsip dari halaman Release → buka app → tab **Runtime** → tombol **"Impor paket…"** → pilih berkas → verifikasi SHA otomatis → terpasang. Integritas diverifikasi otomatis di app: **sha256** (rootfs) dan pemeriksaan **ELF** (agent-browser/python3) — impor gagal jika tak cocok.

## Lisensi
MIT.
