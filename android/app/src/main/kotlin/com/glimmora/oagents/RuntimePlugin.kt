package com.glimmora.oagents

import android.content.Context
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Callable
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Bridge native OAgents.
 *
 * MethodChannel : oagents/runtime  (rootfsStatus, isBundled, installRootfs,
 *                                   importBundle, startServer, stopServer,
 *                                   serverStatus, execInRootfs, httpProxy)
 * EventChannel  : oagents/progress ({stage, pct, detail} + kolom opsional
 *                                   downloaded/total/bps saat unduhan —
 *                                   Dart lama tetap baca stage/pct/detail)
 *
 * Kontrak: docs/BRIDGE_CONTRACT.md
 *  - Semua argumen & hasil JSON (org.json bundel Android).
 *  - Port hanya 127.0.0.1, tidak pernah 0.0.0.0.
 *  - Tidak ada UI / Toast / Snackbar; status inline ditangani Dart.
 *  - workDir aplikasi di-bind sebagai /work di dalam proot.
 */
class RuntimePlugin(private val context: Context) {

    companion object {
        const val METHOD_CHANNEL = "oagents/runtime"
        const val PROGRESS_CHANNEL = "oagents/progress"
        const val TAG = "OAgents"
        const val LOOPBACK = "127.0.0.1"
        const val ROOTFS_DIR_NAME = "rootfs"
        const val OPENCODE_RELATIVE_PATH = "bin/opencode"
        const val PROOT_LIBRARY = "libproot.so"
        const val MAX_AUTO_RESTARTS = 3
        const val HTTP_TIMEOUT_MS = 15_000
        const val DEFAULT_SERVER_PORT = 4096
        const val SERVER_LOG_DIR_NAME = "runtime"
        const val SERVER_LOG_NAME = "server.log"
        const val SERVER_LOG_TAIL_LINES = 100
        const val SERVER_START_POLL_ROUNDS = 30
        const val SERVER_START_POLL_DELAY_MS = 700L
        private const val READ_CHUNK = 16 * 1024
        private const val BUFFER_SIZE = 64 * 1024

        // Ambang panci progress unduhan: minimal ~64 KB maju sejak panci
        // terakhir (atau persen berubah) — jangan banjiri EventChannel
        // dengan event tiap chunk 16 KB (syarat user: info jelas, bukan
        // riuh). 64 KB = ukuran BUFFER_SIZE supaya "tiap buffer penuh".
        private const val PROGRESS_BYTE_STEP = 64L * 1024

        // env.lock terkunci — dipakai bila Dart tidak mengirim argumen.
        // Rootfs Debian 13 arm64 (glibc) v2 — APT LENGKAP (pengguna bisa
        // memasang paket apa pun di dalam sandbox, proot fake-root "-0").
        const val DEFAULT_ROOTFS_URL =
            "https://github.com/glimmora/OAgents/releases/download/v0.1.1/debian13-arm64-apt.tar.gz"
        const val DEFAULT_ROOTFS_SHA256 =
            "99375072a03ae3ffc5c63d734e641e81431cfafd8ef8e990c3d9797cfdf41cc4"
        const val DEFAULT_OPENCODE_URL =
            "https://github.com/anomalyco/opencode/releases/download/v2.4.1/opencode-linux-arm64.tar.gz"
        const val DEFAULT_OPENCODE_VERSION = "2.4.1"

        /**
         * PID dari [Process], portabel lintas level API: java.lang.Process.pid()
         * hanya backport runtime di Android 14+ dan tidak ada di android.jar
         * publik, jadi baca lewat reflection; -1 bila tidak tersedia.
         */
        fun pidOf(p: Process): Long {
            return try {
                val m = Process::class.java.getMethod("pid")
                (m.invoke(p) as Number).toLong()
            } catch (t: Throwable) {
                -1L
            }
        }
    }

    // --- State server ------------------------------------------------------
    @Volatile private var process: Process? = null
    @Volatile private var serverPort: Int = -1
    @Volatile private var startedAtMs: Long = 0L
    @Volatile private var pid: Int = -1
    // K1/K3: snapshot arg startServer terakhir — watcher restart memakai
    // env+workDir ASLI (bug D: restart tidak menyuntik ulang env → kredensial
    // hilang saat restart otomatis).
    @Volatile private var lastEnv: JSONObject = JSONObject()
    @Volatile private var lastWorkDir: File? = null
    // K1: password server (parse stdout "server password XXXX") — TIDAK
    // PERNAH dikirim ke Dart (balasan channel tidak membawa field ini);
    // hanya dipakai internal untuk Basic auth /api/info + httpProxy.
    @Volatile private var serverPassword: String? = null
    // K2: versi terakhir yang berhasil dibaca dari /api/info (sticky —
    // tetap terkirim saat healthcheck transien gagal).
    @Volatile private var lastVersion: String = ""
    // K2/K3: string detail terakhir dari watcher/restart/error — memberi
    // UI "sebab" langsung, bukan sekadar boolean running.
    @Volatile private var lastDetail: String = ""
    // K7: auth terakhir yang berhasil (dipakai httpProxy saat menyuntik
    // Authorization bila pemanggil tidak menyertakannya).
    @Volatile private var serverAuth: String? = null
    private val executor: ExecutorService = Executors.newCachedThreadPool { r ->
        Thread(r, "oagents-runtime").apply { isDaemon = true }
    }
    private val watcherStop = AtomicBoolean(false)
    @Volatile private var restartCount = 0
    private val generation = AtomicLong(0)
    // C4/K2: @Volatile — progressSink ditulis di main thread (onListen),
    // dibaca dari thread executor/watcher.
    @Volatile private var progressSink: EventChannel.EventSink? = null
    // C4/K2: pemancar event ke main thread (Handler main looper).
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
    // K1: regex password stdout server + lock tulis server.log.
    private val serverPasswordRegex = Regex("server password (\\S+)")
    private val serverLogLock = Any()
    // C4/K4: kunci global start/stop server (serialisasi startServer,
    // stopServer, stopInternal + restart watcher).
    private val startStopLock = Any()
    // C4/K9: pid proot yang di-spawn execInRootfs — dilindungi dari
    // killOrphanProot (apt-get install yang sedang jalan tidak dibunuh).
    private val execPids: MutableSet<Int> = java.util.concurrent.ConcurrentHashMap.newKeySet()

    // --- Registrasi --------------------------------------------------------
    /** C4/K3: jalan blok di executor runtime (dipakai HttpProxyPlugin). */
    fun executeOnExecutor(block: () -> Unit) {
        executor.execute {
            try {
                block()
            } catch (t: Throwable) {
                Log.e(TAG, "executor block gagal: ${t.message}", t)
            }
        }
    }

    fun register(engine: FlutterEngine) {        MethodChannel(engine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
            .setMethodCallHandler(::handleMethodCall)
        EventChannel(engine.dartExecutor.binaryMessenger, PROGRESS_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(args: Any?, events: EventChannel.EventSink?) {
                    progressSink = events
                }

                override fun onCancel(args: Any?) {
                    progressSink = null
                }
            })
        Log.i(TAG, "RuntimePlugin registered ($METHOD_CHANNEL, $PROGRESS_CHANNEL)")
    }

    // --- B1: boot log ala dmesg/systemd ------------------------------------
    // Tiap tahap boot memancarkan baris bernomor + durasi ms, format:
    //   [  0.12s] (1/9) periksa libproot … OK
    // Baris FAIL membawa sebab. Dart menampilkannya apa adanya di Log
    // bootstrap (monospace) — pengguna melihat proses boot selangkah demi
    // selangkah seperti booting PC Linux.
    private fun bootLine(step: Int, total: Int, label: String, t0: Long, status: String, cause: String? = null) {
        val secs = (System.currentTimeMillis() - t0) / 1000.0
        val line = "[%5.2fs] (%d/%d) %s … %s".format(secs, step, total, label, status) +
            (cause?.let { ": $it" } ?: "")
        Log.i(TAG, "BOOT $line")
        emitProgress("booting", (step * 100) / total, line)
    }

    /**
     * B2/B4: pra-start — jalankan repairEnvironment (auto-fix) BILA ada
     * tanda masalah (orphan proot, marker basi, biner non-exec, HOME
     * hilang). Return daftar aksi perbaikan (kosong = bersih).
     * Perbaikan identik repairEnvironment tapi TANPA result channel —
     * dipakai ulang oleh auto-fix startServer.
     */
    private fun autoFixIfNeeded(): List<String> {
        val actions = mutableListOf<String>()
        try {
            // (a) orphan proot selalu dibersihkan pra-start (murah + aman).
            actions.addAll(killOrphanProot())
            val rootfs = rootfsDir()
            if (!rootfs.isDirectory) return actions
            // (b) HOME rootfs.
            val homeRoot = File(rootfs, "root")
            if (!homeRoot.isDirectory && homeRoot.mkdirs()) {
                actions.add("buat ulang direktori root (HOME)")
            }
            // (c) biner krusial harus exec.
            // FIX ponsel-pengguna (v0.4.2): daftar dulu hanya bin/sh +
            // opencode — LOADER glibc tidak dicek padahal tanpa +x =
            // fallback mode-langsung mati diam-diam ("Perbaiki selesai,
            // tidak ada tindakan" padahal fatal). Kini semua kandidat
            // loader arsitektur dipulihkan.
            val execTargets = mutableListOf("bin/sh", OPENCODE_RELATIVE_PATH)
            execTargets.addAll(DIRECT_LOADER_CANDIDATES)
            for (rel in execTargets) {
                val f = File(rootfs, rel)
                if (f.isFile && !f.canExecute() && f.setExecutable(true, false)) {
                    actions.add("chmod +x $rel")
                }
            }
            // (d) symlink python3 rusak → buat ulang; target hilang → hapus marker.
            val py3Marker = File(rootfs, "python3.version")
            val py3 = File(rootfs, "usr/local/bin/python3")
            if (py3Marker.isFile && !(py3.exists() && py3.canExecute())) {
                val py312 = File(rootfs, "usr/local/bin/python3.12")
                if (py312.isFile && py312.canExecute()) {
                    try { py3.delete() } catch (_: Throwable) {}
                    try {
                        java.nio.file.Files.createSymbolicLink(py3.toPath(), java.nio.file.Paths.get("python3.12"))
                        actions.add("buat ulang symlink usr/local/bin/python3 → python3.12")
                    } catch (t: Throwable) {
                        actions.add("gagal relink python3: ${t.message}")
                    }
                } else if (py3Marker.delete()) {
                    actions.add("hapus marker python3.version (biner hilang)")
                }
            }
            // (e) marker agent-browser basi.
            val abMarker = File(rootfs, "agent-browser.version")
            val abBin = File(rootfs, "bin/agent-browser")
            if (abMarker.isFile && !abBin.isFile && abMarker.delete()) {
                actions.add("hapus marker agent-browser.version (biner hilang)")
            }
        } catch (t: Throwable) {
            Log.w(TAG, "autoFix pra-start melempar: ${t.message}")
        }
        return actions
    }

    /**
     * B2/C1: diag bisect + MATRIKS VARIAN PROOT.
     * Laporan pengguna: "proot gagal menjalankan /bin/sh exit=159
     * stderr='...'" — exit 159 = 128+31 (SIGSYS): seccomp filter proot
     * menolak syscall unknown di kernel/emulator perangkat itu. Solusi:
     * coba beberapa varian flag/env; varian pertama yang membuat
     * `proot /bin/sh -c 'echo proot-ok'` BERHASIL disimpan di
     * [prootVariant] dan dipakai startServer/watcher/execInRootfs.
     * Varian (urut): (1) default -0 + NO_SECCOMP; (2) tanpa -0;
     * (3) seccomp aktif + -0; (4) seccomp aktif tanpa -0.
     * Setiap kegagalan dicatat lengkap (exit+stderr) — semua baris
     * tampil di boot log pengguna.
     */
    private fun diagSteps(): List<String> {
        val out = mutableListOf<String>()
        val proot = prootBinary()
        if (proot == null) {
            out.add("libproot.so tidak ditemukan di nativeLibraryDir")
            return out
        }
        // J3: satu baris konteks perangkat — SIGSYS/159 sangat spesifik
        // kernel+ROM; tanpa ini laporan pengguna tidak bisa dibandingkan.
        out.add(
            "perangkat: ${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL} " +
                "· Android ${android.os.Build.VERSION.RELEASE} (API ${android.os.Build.VERSION.SDK_INT}) " +
                "· kernel ${System.getProperty("os.version") ?: "?"}"
        )
        // ---- matriks varian: cari varian yang menghidupkan /bin/sh ----
        val variants = listOf(
            ProotVariant(fakeRoot = true, noSeccomp = true),
            ProotVariant(fakeRoot = false, noSeccomp = true),
            ProotVariant(fakeRoot = true, noSeccomp = false),
            ProotVariant(fakeRoot = false, noSeccomp = false),
        )
        var won: ProotVariant? = null
        var sigsysCount = 0 // J3: hitung varian yang mati oleh SIGSYS(159)
        for ((i, v) in variants.withIndex()) {
            val r = runProotShell(proot, v)
            val label = "varian ${i + 1}/${variants.size} ${v.label()}"
            if (r.ok) {
                out.add("$label: /bin/sh OK (echo proot-ok) → DIPAKAI")
                won = v
                break
            }
            out.add("$label GAGAL exit=${r.exit} stderr='${r.err.take(160)}'")
            if (r.exit == 159) sigsysCount++
            // J3: SIGSYS = kernel membunuh proot (seccomp/ptrace filter ROM).
            // Dua varian 159 berurutan → dua sisanya hampir pasti sama
            // (filter kernel tidak peduli flag proot) — berhenti lebih awal
            // supaya boot tidak menunggu jeda varian 3+4 sia-sia.
            if (sigsysCount >= 2 && i == 1) {
                out.add("2 varian pertama mati oleh SIGSYS (exit 159) — varian sisa diskip: blok ada di kernel/ROM, bukan di flag proot")
                break
            }
        }
        if (won == null) {
            // ---- S3: fallback TANPA PROOT — exec loader rootfs langsung ----
            // proot mati (SIGSYS ATAU sebab lain: biner korup, arsitektur
            // beda) → coba loader. execve murni tanpa ptrace — tidak
            // tersentuh blok kernel. Mode ini: /work & HOME memakai jalur
            // ASLI (tanpa bind proot), proses tampak sebagai UID aplikasi
            // (bukan root) → apt/dpkg ber-privilege TIDAK bisa jalan;
            // opencode serve biasanya OK.
            // E2E: pemicu TIDAK hanya SIGSYS — proot bisa gagal karena
            // sebab apa pun sementara loader tetap hidup (mis. libproot
            // korup saat unduhan parsial).
            // FIX ponsel-pengguna (v0.4.2): fallback BERTINGKAT — dulu
            // hanya /bin/sh; bila dash rusak/beda-ABI, seluruh mode
            // langsung dibuang padahal loader+opencode sehat. Kini:
            // tahap 1 = loader+/bin/sh; tahap 2 = loader+opencode
            // --version; tahap 3 = loader --list (diagnosa). Stderr
            // selalu dicetak agar akar terlihat di Log bootstrap.
            val directSh = runDirectCommand(listOf(realPathOf("/bin/sh"), "-c", "echo direct-ok"), timeoutSec = 6)
            val direct = when {
                directSh.ok && directSh.out.contains("direct-ok") -> "echo direct-ok via /bin/sh"
                else -> {
                    // tahap 2: mungkin hanya dash yang bermasalah.
                    val rV = runDirectCommand(listOf(realPathOf("/bin/opencode"), "--version"), timeoutSec = 12)
                    if (rV.ok && rV.out.isNotBlank()) {
                        out.add("INFO: /bin/sh rootfs gagal (exit=${directSh.exit} stderr='${directSh.err.take(120)}') tapi opencode jalan — mode-langsung dipakai tanpa sh")
                        "opencode --version OK → ${rV.out.take(60)}"
                    } else {
                        // tahap 3: diagnosa exec loader murni + stderr.
                        val rL = runDirectCommand(listOf("--list"), timeoutSec = 6)
                        out.add("INFO: exec loader langsung: exit=${directSh.exit}/${rV.exit} shErr='${directSh.err.take(100)}' ocErr='${rV.err.take(100)}' loaderErr='${rL.err.take(100)}'")
                        null
                    }
                }
            }
            if (direct != null) {
                directMode = true
                out.add("fallback TANPA PROOT: loader rootfs langsung OK ($direct) → mode terbatas dipakai")
                out.add("mode terbatas: paket apt tidak bisa dipasang (butuh root-simulasi proot); opencode serve + tool lain dijalankan langsung")
                // opencode --version lewat jalur langsung (jalur ASLI
                // absolut — tanpa proot tidak ada translasi "/bin/…")
                val r2 = runDirectCommand(listOf(realPathOf("/bin/opencode"), "--version"), timeoutSec = 10)
                when {
                    r2.ok -> out.add("opencode --version OK → ${r2.out.take(120)}")
                    r2.exit == null -> out.add("opencode --version TIMEOUT (10 dtk)")
                    else -> out.add("opencode --version GAGAL exit=${r2.exit} stderr='${r2.err.take(160)}'")
                }
                return out
            }
            out.add("fallback TANPA PROOT juga gagal (loader rootfs tidak bisa jalan) — bila di emulator, coba image Google API")
            out.add(
                if (sigsysCount > 0) {
                    "KERNEL/ROM PERANGKAT INI MEMBLOKIR PROOT (SIGSYS/159) — bukan bug aplikasi dan bukan kesalahan instalasi. " +
                        "Opsi: (1) uji di perangkat/fisik lain; (2) coba ROM/kernel berbeda; (3) bila di emulator, gunakan image " +
                        "Google API (bukan AOSP tanpa Google API). Kirim Log bootstrap untuk kami catat perangkatnya."
                } else {
                    "SEMUA varian proot gagal menjalankan /bin/sh — perangkat/kernel ini tidak kompatibel dengan proot (kirim Log bootstrap)"
                }
            )
            return out
        }
        prootVariant = won
        // ---- opencode --version pakai varian pemenang ----
        val r2 = runProotCommand(proot, won, listOf("/bin/opencode", "--version"),
            extraEnv = mapOf("HOME" to "/root", "PATH" to "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"),
            timeoutSec = 10)
        when {
            r2.ok -> out.add("opencode --version OK → ${r2.out.take(120)}")
            r2.exit == null -> out.add("opencode --version TIMEOUT (10 dtk)")
            else -> out.add("opencode --version GAGAL exit=${r2.exit} stderr='${r2.err.take(160)}'")
        }
        return out
    }

    /** Satu varian proot: fake-root "-0" + PROOT_NO_SECCOMP. */
    private data class ProotVariant(val fakeRoot: Boolean, val noSeccomp: Boolean) {
        fun label(): String =
            (if (fakeRoot) "mode root-simulasi (-0)" else "mode pengguna biasa") +
                (if (noSeccomp) " + filter syscall dimatikan" else " + filter syscall aktif")
    }

    /** Varian pemenang diag — dipakai startServer/watcher/execInRootfs. */
    @Volatile private var prootVariant: ProotVariant =
        ProotVariant(fakeRoot = true, noSeccomp = true)

    /**
     * S3: MODE TANPA PROOT — aktif bila diag menemukan proot diblokir
     * kernel (SIGSYS) TAPI loader glibc rootfs bisa di-exec langsung.
     * startServer/watcher/execInRootfs memakai [directCommandPrefix]
     * (execve murni, tanpa ptrace → tidak tersentuh blok kernel).
     */
    @Volatile private var directMode: Boolean = false

    /** Prefix argv mode langsung: loader rootfs + opsi --library-path.
     * Loader di-AUTO-DETECT (E2E uji nyata): hardcode aarch64 gagal bila
     * rootfs triplex lain (x86_64 di emulator, 32-bit di perangkat lama). */
    private fun directCommandPrefix(): List<String> {
        val rootfs = rootfsDir().absolutePath
        val loader = DIRECT_LOADER_CANDIDATES
            .map { File(rootfs, it) }
            .firstOrNull { it.isFile }
            ?: File(rootfs, DIRECT_LOADER_CANDIDATES[0]) // pesan galat jelas nanti bila tak ada
        val libPath = DIRECT_LIBDIRS
            .map { "$rootfs/$it" }
            .filter { File(it).isDirectory }
            .joinToString(":")
        return listOf(loader.absolutePath, "--library-path", libPath)
    }

    /**
     * E2E (v0.4.1): TANPA proot TIDAK ada translasi jalur — argv
     * "/bin/opencode" mengacu jalur HOST (gagal!). Biner rootfs harus
     * dipanggil dengan jalur ASLI absolut. Helper ini mengganti nama
     * in-rootfs ("/bin/x") → jalur asli rootfs.
     */
    private fun realPathOf(inRootfsPath: String): String =
        if (inRootfsPath.startsWith("/")) {
            File(rootfsDir(), inRootfsPath.trimStart('/')).absolutePath
        } else inRootfsPath

    /** Kandidat loader glibc (urutan prioritas; yang ada dipakai). */
    private val DIRECT_LOADER_CANDIDATES = listOf(
        "lib/ld-linux-aarch64.so.1",   // arm64 (rootfs rilis standar)
        "lib/ld-linux-x86-64.so.2",    // x86_64 (emulator / uji)
        "lib/ld-linux.so.2",          // armhf 32-bit / i386
        "lib/ld-linux-arm.so.1",       // armel lama
        "lib/ld-linux-riscv64-lp64d.so.1", // riscv eksperimen
    )

    /** Direktori lib umum distro untuk --library-path. */
    private val DIRECT_LIBDIRS = listOf(
        "lib/aarch64-linux-gnu", "usr/lib/aarch64-linux-gnu",
        "lib/x86_64-linux-gnu", "usr/lib/x86_64-linux-gnu",
        "lib/arm-linux-gnueabihf", "usr/lib/arm-linux-gnueabihf",
        "lib/arm-linux-gnueabi", "usr/lib/arm-linux-gnueabi",
        "lib", "usr/lib",
    )

    /** Env standar mode langsung — jalur ASLI Android (tanpa bind proot). */
    private fun directEnv(workDir: File?): Map<String, String> {
        val env = mutableMapOf(
            "HOME" to "${rootfsDir().absolutePath}/root",
            "PATH" to "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "TERM" to "xterm-256color",
        )
        if (workDir != null) env["PWD"] = workDir.absolutePath
        return env
    }

    /** Hasil satu eksekusi proot (exit null = timeout). */
    private class ProotRun(val ok: Boolean, val exit: Int?, val out: String, val err: String)

    /**
     * S3: coba exec /bin/sh rootfs TANPA proot (loader langsung).
     * Return pesan sukses ("echo direct-ok") bila glibc jalan di kernel
     * ini; null bila gagal → tidak ada mode fallback.
     * V0.4.2: logika tahap 1/2/3 dipindah ke call-site diagRunFallback
     * (stderr kini tercetak); fungsi ini tetap dipakai S10 harness.
     */
    private fun tryDirectRootfsExec(): String? {
        val sh = File(rootfsDir(), "bin/sh")
        if (!sh.isFile) return null
        val r = runDirectCommand(listOf(realPathOf("/bin/sh"), "-c", "echo direct-ok"), timeoutSec = 6)
        return if (r.ok && r.out.contains("direct-ok")) "echo direct-ok via /bin/sh" else null
    }

    /** S3: exec biner rootfs lewat loader-nya langsung (tanpa proot). */
    private fun runDirectCommand(command: List<String>, timeoutSec: Long = 6): ProotRun {
        return try {
            val argv = mutableListOf<String>()
            argv.addAll(directCommandPrefix())
            argv.addAll(command)
            val pb = ProcessBuilder(argv).apply {
                environment().apply {
                    for ((k, v) in directEnv(null)) put(k, v)
                }
            }
            val p = pb.start()
            val out = StringBuilder()
            val err = StringBuilder()
            // FIX ponsel-pengguna (v0.4.2): baca stream di thread drain
            // PARALEL sebelum waitFor — dulu waitFor-menutup-pipe menyebabkan
            // deadlock bila proses menulis banyak (stderr>64KB) → timeout
            // tanpa pesan → fallback kelihatan "gagal tanpa alasan".
            val tOut = kotlin.concurrent.thread(name = "direct-stdout") {
                p.inputStream.bufferedReader().useLines { it.forEach { out.appendLine(it) } }
            }
            val tErr = kotlin.concurrent.thread(name = "direct-stderr") {
                p.errorStream.bufferedReader().useLines { it.forEach { err.appendLine(it) } }
            }
            val done = p.waitFor(timeoutSec, java.util.concurrent.TimeUnit.SECONDS)
            if (!done) {
                p.destroyForcibly()
                tOut.join(500); tErr.join(500)
                ProotRun(false, null, "", "TIMEOUT ${timeoutSec} dtk (stderr='${err.toString().take(120)}')")
            } else {
                tOut.join(2000); tErr.join(2000)
                ProotRun(p.exitValue() == 0, p.exitValue(), out.toString(), err.toString())
            }
        } catch (e: Exception) {
            ProotRun(false, -1, "", (e.message ?: e.javaClass.simpleName).take(160))
        }
    }

    /** Jalankan `proot /bin/sh -c 'echo proot-ok'` dengan satu varian. */
    private fun runProotShell(proot: File, v: ProotVariant): ProotRun =
        runProotCommand(proot, v, listOf("/bin/sh", "-c", "echo proot-ok"))

    /**
     * Jalankan proot dengan varian + perintah; PATH/HOME standar di-set.
     * Timeout default 6 dtk: proot sehat <1 dtk; 4 varian + version →
     * diag maksimal ~30 dtk (C4/K7 — dulu 20 dtk/eksekusi = 100 dtk
     * menahan balasan startServer).
     */
    private fun runProotCommand(
        proot: File, v: ProotVariant, command: List<String>,
        extraEnv: Map<String, String> = emptyMap(),
        timeoutSec: Long = 6,
    ): ProotRun {
        return try {
            val cmd = mutableListOf(proot.absolutePath)
            if (v.fakeRoot) cmd.add("-0")
            cmd.add("-R")
            cmd.add(rootfsDir().absolutePath)
            cmd.addAll(command)
            val pb = ProcessBuilder(cmd).apply {
                environment().apply {
                    put("HOME", "/root")
                    put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
                    put("TERM", "xterm-256color")
                    if (v.noSeccomp) put("PROOT_NO_SECCOMP", "1")
                    for ((k, x) in extraEnv) put(k, x)
                }
            }
            val p = pb.start()
            // FIX ponsel-pengguna (v0.4.2): drain stream paralel — hindari
            // deadlock waitFor bila proot menulis stderr besar (dulu
            // stderr kosong di log ponsel karena ini + SIGSYS).
            val outSb = StringBuilder()
            val errSb = StringBuilder()
            val tOut = kotlin.concurrent.thread(name = "proot-stdout") {
                p.inputStream.bufferedReader().useLines { it.forEach { outSb.appendLine(it) } }
            }
            val tErr = kotlin.concurrent.thread(name = "proot-stderr") {
                p.errorStream.bufferedReader().useLines { it.forEach { errSb.appendLine(it) } }
            }
            val done = p.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!done) {
                p.destroyForcibly()
                tOut.join(500); tErr.join(500)
                return ProotRun(false, null, "", "TIMEOUT ${timeoutSec} dtk (stderr='${errSb.toString().take(120)}')")
            }
            tOut.join(2000); tErr.join(2000)
            val outText = outSb.toString().trim()
            val errText = errSb.toString().trim()
            val code = p.exitValue()
            ProotRun(code == 0, code, outText, errText)
        } catch (t: Throwable) {
            ProotRun(false, -1, "", "melempar: ${t.message ?: t.javaClass.simpleName}")
        }
    }

    /**
     * Handler publik: HttpProxyPlugin mendaftar di channel yang sama dan
     * melimpahkan metode non-httpProxy kembali ke sini (chain-of-responsibility),
     * sehingga hanya ada satu handler aktif per channel.
     */
    fun handleMethodCall(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            // Semua method berat (I/O file, proses, jaringan) dijalankan di
            // executor "oagents-runtime" — bukan main thread — supaya tidak
            // memicu ANR (skill android/skills: performance/anr-audit-and-fix;
            // rootfsStatus memindai ribuan file rootfs via dirSize()).
            // safe(): bila implementasi melempar SEBELUM result terkirim,
            // kirim result.error — tanpa ini Future Dart tidak pernah
            // resolve dan layar macet di status "Memeriksa…" (audit sesi
            // 2026-12-06 Temuan 3).
            "rootfsStatus" -> executor.execute(safe(call, result) { result.success(jsonToNative(rootfsStatus())) })
            // isBundled: {ok, bundled} — true bila KEDUA asset rootfs+opencode
            // tersedia di APK (flavour bundled; false di lite). Dart memakai ini
            // memilih jalur pemasangan offline tanpa mencoba unduhan.
            "isBundled" -> executor.execute(safe(call, result) { result.success(jsonToNative(isBundled())) })
            "installRootfs" -> executor.execute(safe(call, result) { installRootfs(call.arguments, result) })
            // importBundle: pasang paket OFFLINE "rootfs+opencode.tar.gz" yang
            // dipilih pengguna dari storage (absolut, biasanya cache
            // file_picker) — rootfs+opencode terpasang TANPA unduhan.
            "importBundle" -> executor.execute(safe(call, result) { importBundle(call.arguments, result) })
            "startServer" -> executor.execute(safe(call, result) { startServer(call.arguments, result) })
            "stopServer" -> executor.execute(safe(call, result) { stopServer(result) })
            "serverStatus" -> executor.execute(safe(call, result) { serverStatus(result) })
            // repairEnvironment (K5): bersihkan proot orphan di port 4096 +
            // pulihkan integritas komponen rootfs (chmod/symlink/marker) —
            // dipanggil Dart saat Runtime bermasalah sebelum mulai ulang.
            "repairEnvironment" -> executor.execute(safe(call, result) { repairEnvironment(result) })
            // serverLogTail (K6): {ok, lines:[100 baris terakhir server.log]} —
            // dipakai UI Log server (diagnosa tanpa adb logcat).
            "serverLogTail" -> executor.execute(safe(call, result) { serverLogTail(result) })
            "execInRootfs" -> executor.execute(safe(call, result) { execInRootfs(call.arguments, result) })
            "httpProxy" -> executor.execute(safe(call, result) { httpProxy(call.arguments, result) })
            else -> result.notImplemented()
        }
    }

    /** Bungkus eksekusi executor dengan try/catch → result.error. */
    private fun safe(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result,
        block: () -> Unit,
    ): Runnable = Runnable {
        try {
            block()
        } catch (t: Throwable) {
            Log.e(TAG, "channel ${call.method} gagal", t)
            try {
                result.error("RUNTIME_ERROR", t.message ?: t.javaClass.simpleName, null)
            } catch (_: IllegalStateException) {
                // Result sudah dikirim lebih dulu — abaikan.
            }
        }
    }

    // --- Helper JSON -------------------------------------------------------
    // Kontrak codec Flutter: Dart Map dikirim sebagai Java HashMap oleh
    // StandardMessageCodec, BUKAN string JSON — HashMap.toString() menghasilkan
    // "{key=value}" yang tidak bisa di-parse JSONObject (bug rantai
    // "Hasil native bukan JSON objek"). Helper ini menerima keduanya.
    fun toJsonObject(arg: Any?): JSONObject = when (arg) {
        null -> JSONObject()
        is JSONObject -> arg
        is Map<*, *> -> {
            val out = JSONObject()
            for ((k, v) in arg) out.put(k.toString(), toJsonValue(v))
            out
        }
        is String -> try {
            JSONObject(arg)
        } catch (t: Throwable) {
            // String bukan JSON objek valid — kembalikan kosong, bukan crash.
            JSONObject()
        }
        else -> JSONObject()
    }

    /** Nilai nested (Map/List) direkursi; skalar apa adanya. */
    private fun toJsonValue(v: Any?): Any? = when (v) {
        null -> JSONObject.NULL
        is Map<*, *> -> toJsonObject(v)
        is List<*> -> org.json.JSONArray().also { arr -> for (e in v) arr.put(toJsonValue(e)) }
        else -> v // angka/boolean/String: org.json menangani konversi
    }

    /** Ubah JSONObject ke Map murni — codec hanya menerima java.util.Map;
     *  org.json.JSONObject mentah membuat StandardMessageCodec.writeValue
     *  melempar IllegalArgumentException "Unsupported value" dan balasan
     *  channel tidak pernah sampai ke Dart (Future menggantung). Nested:
     *  objek → Map, array → List, NULL → null. */
    fun jsonToNative(j: JSONObject): Map<String, Any?> {
        val out = LinkedHashMap<String, Any?>()
        val keys = j.keys()
        while (keys.hasNext()) {
            val k = keys.next()
            out[k] = when (val v = j.opt(k)) {
                is JSONObject -> jsonToNative(v)
                is org.json.JSONArray -> jsonListNative(v)
                null, JSONObject.NULL -> null
                else -> v // angka/boolean/String: didukung codec apa adanya
            }
        }
        return out
    }

    private fun jsonListNative(a: org.json.JSONArray): List<Any?> {
        val out = ArrayList<Any?>(a.length())
        for (i in 0 until a.length()) {
            out.add(when (val v = a.opt(i)) {
                is JSONObject -> jsonToNative(v)
                is org.json.JSONArray -> jsonListNative(v)
                null, JSONObject.NULL -> null
                else -> v
            })
        }
        return out
    }

    /** Satu-satunya titik pengiriman hasil: JSONObject dikonversi Map dulu
     *  supaya Dart menerima Map (kontrak _ensureMap), bukan String JSON. */
    private fun MethodChannel.Result.successJson(json: JSONObject) = success(jsonToNative(json))

    private fun okError(t: Throwable): JSONObject =
        JSONObject().put("ok", false).put("error", t.message ?: t.javaClass.simpleName)

    private fun ok(): JSONObject = JSONObject().put("ok", true)

    /**
     * Pancarkan event kemajuan. Kontrak lama {stage, pct, detail} TETAP ada
     * (Dart lama hanya membaca tiga field itu); kolom baru opsional supaya
     * UI bisa menampilkan angka mentah bila mau.
     *
     * @param downloaded bytes sudah diterima; null bila tak relevan (bukan unduhan).
     * @param total      bytes total dari Content-Length; null/<=0 = tak diketahui.
     * @param bps        kecepatan unduh rolling (bytes/detik); null bila tak dihitung.
     */
    private fun emitProgress(
        stage: String,
        pct: Int,
        detail: String,
        downloaded: Long? = null,
        total: Long? = null,
        bps: Long? = null,
    ) {
        val event = JSONObject()
            .put("stage", stage)
            .put("pct", pct.coerceIn(0, 100))
            .put("detail", detail)
        if (downloaded != null) event.put("downloaded", downloaded)
        if (total != null && total > 0) event.put("total", total)
        if (bps != null) event.put("bps", bps)
        Log.d(TAG, "progress $stage $pct% — $detail")
        try {
            // Kirim sebagai Map (codec → Map di Dart), bukan string JSON;
            // JSONObject mentah tidak dikenal StandardMessageCodec.
            // C4/K2: EventSink wajib dipakai dari platform (main) thread —
            // emitProgress dipanggil dari thread executor/watcher; tanpa
            // posting ke main thread, event hilang/crash di perangkat
            // nyata (stub harness menyembunyikan ini).
            val payload = jsonToNative(event)
            val sink = progressSink
            if (sink != null) {
                mainHandler.post {
                    try {
                        sink.success(payload)
                    } catch (t: Throwable) {
                        Log.w(TAG, "gagal emit progress (main): ${t.message}")
                    }
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "gagal emit progress: ${t.message}")
        }
    }

    /**
     * Event kemajuan unduhan dengan detail STRING MANUSIAWI Bahasa Indonesia
     * (syarat user: ukuran harus jelas — MB/KB/bytes + kecepatan):
     * "rootfs 12,4 MB / 73,2 MB (1,8 MB/s)" — koma desimal Indonesia.
     * Bila total tak diketahui: "rootfs 12,4 MB (ukuran total tak diketahui)".
     * Catatan: bila downloadToFile memberi pct = -1 (indeterminate), pemanggil
     * HARUS memetakannya dulu ke persen tampilan (emitProgress menerima 0-100).
     */
    private fun emitDownloadProgress(
        stage: String,
        pct: Int,
        downloaded: Long,
        total: Long,
        bps: Long,
        label: String,
    ) {
        val parts = StringBuilder(label)
        parts.append(' ').append(formatBytes(downloaded))
        if (total > 0) {
            parts.append(" / ").append(formatBytes(total))
        } else {
            parts.append(" (ukuran total tak diketahui)")
        }
        if (bps > 0) {
            parts.append(" (").append(formatBytes(bps)).append("/s)")
        }
        emitProgress(stage, pct, parts.toString(), downloaded, total, bps)
    }

    /**
     * Format byte jadi teks ramah manusia, pilih satuan otomatis:
     * B → KB → MB → GB (pembulatan 1 desimal, KOMA bukan titik — konvensi
     * Indonesia). Manual tanpa Locale supaya tidak ada dependensi locale
     * tambahan (Locale Indonesia bisa tidak terpasang di perangkat tan
     * ekstra; hasil kita konsisten di semua perangkat).
     */
    private fun formatBytes(bytes: Long): String {
        if (bytes < 1024L) return "${bytes} B"
        val kb = bytes / 1024.0
        if (kb < 1024.0) return "${oneDecimal(kb)} KB"
        val mb = kb / 1024.0
        if (mb < 1024.0) return "${oneDecimal(mb)} MB"
        val gb = mb / 1024.0
        return "${oneDecimal(gb)} GB"
    }

    /** Angka desimal string dengan koma Indonesia: 12.42 → "12,4". */
    private fun oneDecimal(v: Double): String {
        // Pembulatan ke 1 desimal manual (hindari String.format/Locale —
        // hasil "1,5" di locale ID tapi "1.5" di US). Input selalu < 1024
        // sehingga toLong() aman dari overflow.
        val rounded = ((v * 10.0 + 0.5).toLong()).toDouble() / 10.0
        val s = rounded.toString() // selalu bentuk "x.y" (maks 1 desimal)
        val cut = s.indexOf('.')
        val intPart = s.substring(0, cut)
        val dec = s.substring(cut + 1, cut + 2) // 1 digit desimal
        return "$intPart,$dec"
    }

    // --- HTTP util ---------------------------------------------------------
    private fun newConnection(url: String): HttpURLConnection =
        URL(url).openConnection() as HttpURLConnection

    // K1 (audit 2026-12-07): buffer HARUS bertahan saat read-timeout —
    // stream SSE /log?follow=true & /wait diam >60 dtk lalu timeout; versi
    // lama membuang seluruh event yang sudah terbaca (teks balasan agent
    // hilang). Kembalikan parsial + putuskan koneksi.
    private fun readBody(connection: HttpURLConnection): String {
        val out = java.io.ByteArrayOutputStream()
        try {
            val stream = if (connection.responseCode >= 400) connection.errorStream else connection.inputStream
            stream?.use { input ->
                val buf = ByteArray(READ_CHUNK)
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    out.write(buf, 0, n)
                }
            }
        } catch (t: Throwable) {
            Log.d(TAG, "readBody berakhir parsial (${t.javaClass.simpleName}): ${t.message}")
        } finally {
            try { connection.disconnect() } catch (_: Throwable) {}
        }
        return out.toString("UTF-8")
    }


    // --- rootfsStatus ------------------------------------------------------
    // sizeMB (double) tetap dikirim demi Dart lama (runtime_status.dart
    // membaca sizeMB); sizeBytes baru = bytes mentah Long supaya UI bisa
    // memformat "73.234.567 B / 69,8 MB" presisi tanpa pembulatan MB.
    // opencodeSizeBytes = ukuran biner opencode bila ada (0 bila tidak).
    // bundled = KEDUA asset rootfs+opencode tersedia di APK (flavour
    // bundled; false di lite) — UI bisa menampilkan "offline-ready".
    // agentBrowserVersion / python3Version = key String OPSIONAL — dikirim
    // HANYA bila marker versinya ada di rootfs (kontrak Dart RootfsStatus:
    // agentBrowserVersion/python3Version bertipe String?, absent bila
    // komponen tidak terpasang atau Kotlin versi lama).
    private fun rootfsStatus(): JSONObject = try {
        val rootfs = File(context.filesDir, ROOTFS_DIR_NAME)
        val opencode = File(rootfs, OPENCODE_RELATIVE_PATH)
        val versionFile = File(rootfs, "opencode.version")
        val agentBrowserVersionFile = File(rootfs, "agent-browser.version")
        val python3VersionFile = File(rootfs, "python3.version")
        // Komponen-aware: marker versi menentukan apakah komponen WAJIB utuh.
        // python3.version ada → usr/local/bin/python3 harus ada & executable
        // (canExecute menyelesaikan symlink python3 → python3.12);
        // agent-browser.version ada → bin/agent-browser harus ada & executable.
        // Tanpa marker komponen diabaikan (rootfs lite / arsip 3-entri tetap
        // installed). installed=false membuat UI menawarkan impor ulang —
        // rootfs setengah jadi tidak lagi dianggap "terpasang".
        var installed = opencode.exists() && opencode.canExecute() && rootfs.isDirectory
        if (installed && python3VersionFile.isFile) {
            val python3 = File(rootfs, "usr/local/bin/python3")
            installed = python3.exists() && python3.canExecute()
        }
        if (installed && agentBrowserVersionFile.isFile) {
            val agentBrowser = File(rootfs, "bin/agent-browser")
            installed = agentBrowser.exists() && agentBrowser.canExecute()
        }
        val version = if (versionFile.isFile) versionFile.readText().trim() else ""
        val sizeBytes = if (rootfs.isDirectory) dirSize(rootfs) else 0L
        val status = JSONObject()
            .put("installed", installed)
            .put("bundled", isBundledAvailable())
            .put("version", version)
            .put("sizeMB", if (sizeBytes > 0) sizeBytes / (1024.0 * 1024.0) else 0.0)
            .put("sizeBytes", sizeBytes)
            .put("opencodeSizeBytes", if (opencode.isFile) opencode.length() else 0L)
            .put("ok", installed)
        // Versi komponen opsional: key tidak dikirim (absent) bila filenya
        // tidak ada atau isinya kosong — persis kontrak String? di Dart.
        if (agentBrowserVersionFile.isFile) {
            val agentBrowserVersion = agentBrowserVersionFile.readText().trim()
            if (agentBrowserVersion.isNotEmpty()) status.put("agentBrowserVersion", agentBrowserVersion)
        }
        if (python3VersionFile.isFile) {
            val python3Version = python3VersionFile.readText().trim()
            if (python3Version.isNotEmpty()) status.put("python3Version", python3Version)
        }
        status
    } catch (t: Throwable) {
        okError(t)
    }

    private fun dirSize(dir: File): Long {
        var total = 0L
        val children = dir.listFiles() ?: return 0
        for (child in children) total += if (child.isDirectory) dirSize(child) else child.length()
        return total
    }

    // --- installRootfs -----------------------------------------------------
    // arg: {rootfsUrl, opencodeUrl, version, rootfsSha256}
    // stage: downloading(0-100) -> verifying(100) -> extracting(0-100) -> installing(100)
    // hasil akhir sebagai balasan method: {ok, stage, detail} — sesuai kontrak,
    // event progress dipancarkan selama proses berjalan.
    private fun installRootfs(arg: Any?, result: MethodChannel.Result) {
        try {
            val args = toJsonObject(arg)
            // Default = env.lock terkunci (rootfs Debian 13 arm64 + opencode
            // glibc). Dart boleh mengirim URL pengganti (mis. mirror) — tanpa
            // argumen sama sekali pun tetap jalan (bug lama: arg kosong ditolak).
            val rootfsUrl = args.optString("rootfsUrl", DEFAULT_ROOTFS_URL)
            val opencodeUrl = args.optString("opencodeUrl", DEFAULT_OPENCODE_URL)
            val version = args.optString("version", DEFAULT_OPENCODE_VERSION)
            val expectedSha = args.optString("rootfsSha256", DEFAULT_ROOTFS_SHA256)

            val rootfs = File(context.filesDir, ROOTFS_DIR_NAME)
            if (rootfs.exists()) deleteRecursively(rootfs)
            if (!rootfs.mkdirs()) throw IOException("gagal membuat ${rootfs.path}")

            // 0) Varian BUNDLED: asset rootfs+opencode dibundel di APK —
            // pasang OFFLINE dari AssetManager, tanpa unduhan sama sekali.
            // Flavour "bundled" mengisi android/app/src/bundled/assets/bundled
            // (CI); flavour "lite" folder itu kosong → kode ini no-op.
            // FIX M2: salinan rootfs dipetakan 0-50, opencode 50-100 —
            // dulu dua salinan sama-sama 0-100 → bar mundur 100→0.
            // FIX kasus v0.2.0 "aset bundled tidak lengkap": nama asset
            // dicoba beberapa kandidat (tar.gz → tar; opencode → .gz/.bin)
            // lewat bundledAssetAny — CI bisa mengemas rootfs sebagai tar
            // plain; hash fallback rootfs.sha256 ditangani di
            // installFromDownloads.
            val assetRootfs = bundledAssetAny("rootfs.tar.gz", "rootfs.tar")
            val assetOpencode = bundledAssetAny("opencode", "opencode.gz", "opencode.bin")
            if (assetRootfs != null && assetOpencode != null) {
                // Nama file sementara mengikuti format aset ketemu: rootfs
                // tar plain → "rootfs-download.tar" supaya ekstraksi (dan
                // detail string) memakai nama yang benar, bukan selalu .gz.
                val rootfsSuffix = if (assetRootfs.third.endsWith(".gz")) ".tar.gz" else ".tar"
                val rootfsTar = File(rootfs.parentFile, "rootfs-download$rootfsSuffix")
                val opencodeTar = File(rootfs.parentFile, "opencode-download.tgz")
                emitProgress("downloading", 0, "memasang dari aset bundled (offline)")
                copyAssetWithProgress(assetRootfs.first, assetRootfs.second, rootfsTar, 0, 50, "rootfs")
                copyAssetWithProgress(assetOpencode.first, assetOpencode.second, opencodeTar, 50, 50, "opencode biner")
                result.successJson(installFromDownloads(rootfsTar, opencodeTar, expectedSha, version, rootfs))
                return
            }
            if (assetRootfs != null || assetOpencode != null) {
                assetRootfs?.first?.close(); assetOpencode?.first?.close()
                throw IOException("aset bundled tidak lengkap (rootfs=${assetRootfs != null}, opencode=${assetOpencode != null})")
            }

            // 1) Unduh rootfs Debian + biner opencode (progress dibagi dua:
            //    rootfs 0-45, opencode 50-100). Detail kini bawa ukuran nyata
            //    (MB/KB + kecepatan) — syarat user: "semua infonya jelas".
            emitProgress("downloading", 0, "mengunduh rootfs $rootfsUrl")
            val rootfsTar = File(rootfs.parentFile, "rootfs-download.tar.gz")
            downloadToFile(rootfsUrl, rootfsTar) { pct, downloaded, total, bps ->
                // 0-45 untuk rootfs, sisanya untuk opencode.
                // pct -1 (tanpa Content-Length) → map ke 44 supaya bar
                // Dart lama tetap maju pelan, bukan mundur ke 0.
                val shownPct = if (pct < 0) 44 else pct / 2
                emitDownloadProgress("downloading", shownPct, downloaded, total, bps, "rootfs")
            }

            emitProgress("downloading", 50, "mengunduh biner opencode $opencodeUrl")
            val opencodeTar = File(rootfs.parentFile, "opencode-download.tgz")
            downloadToFile(opencodeUrl, opencodeTar) { pct, downloaded, total, bps ->
                val shownPct = if (pct < 0) 99 else 50 + pct / 2
                emitDownloadProgress("downloading", shownPct, downloaded, total, bps, "opencode biner")
            }

            installFromDownloads(rootfsTar, opencodeTar, expectedSha, version, rootfs).also { reply ->
                result.successJson(reply)
            }
        } catch (t: Throwable) {
            Log.e(TAG, "installRootfs gagal", t)
            // Kontrak {ok:false,error} (BRIDGE_CONTRACT.md) — Dart membaca
            // field "error"; "detail" hanya untuk log/UI.
            emitProgress("error", 0, t.message ?: t.javaClass.simpleName)
            result.successJson(okError(t)
                .put("stage", "installing")
                .put("detail", t.message ?: t.javaClass.simpleName))
        }
    }

    /**
     * Tahap 2-4 yang dipakai BERSAMA jalur unduhan (lite) dan jalur
     * bundled (asset di-salin lokal dulu): verifikasi SHA256 → ekstraksi
     * tar/tar.gz (counter byte nyata) → pasang biner opencode → bersih-bersih.
     */
    private fun installFromDownloads(
        rootfsTar: File,
        opencodeTar: File,
        expectedSha: String,
        version: String,
        rootfs: File,
    ): JSONObject {
        // 2) Verifikasi ukuran + SHA256 rootfs (hash env.lock; integritas
        //    penuh sebelum ekstraksi — rootfs dari internet tidak dipercaya).
        emitProgress("verifying", 0, "memverifikasi unduhan (${formatBytes(rootfsTar.length())} rootfs + ${formatBytes(opencodeTar.length())} opencode)")
        if (rootfsTar.length() == 0L || opencodeTar.length() == 0L) {
            throw IOException("unduhan kosong (rootfs=${rootfsTar.length()}, opencode=${opencodeTar.length()})")
        }
        var shaSource = if (expectedSha.isNotEmpty()) "env.lock" else ""
        if (expectedSha.isNotEmpty()) {
            val actual = sha256Hex(rootfsTar)
            if (!actual.equals(expectedSha, ignoreCase = true)) {
                // FIX kasus v0.2.0 (asset bundled tar plain): hash env.lock
                // (dihitung CI atas tar.gz) PASTI tak cocok untuk tar plain.
                // Fallback: bandingkan dengan hash di asset bundled
                // rootfs.sha256 (ditaruh CI di bundled/rootfs.sha256, hex
                // string). Jalur unduhan normal tetap lolos lewat jalur 1
                // di atas (hash env.lock tar.gz cocok) — fallback ini hanya
                // untuk varian bundled berformat berbeda.
                val bundledSha = bundledAssetText("rootfs.sha256")
                if (bundledSha == null || !actual.equals(bundledSha, ignoreCase = true)) {
                    rootfsTar.delete(); opencodeTar.delete()
                    throw IOException(
                        "SHA256 rootfs tak cocok: $actual != $expectedSha (env.lock)" +
                            (if (bundledSha != null) " != $bundledSha (bundled rootfs.sha256)" else ""))
                }
                shaSource = "bundled rootfs.sha256"
            }
        }
        emitProgress("verifying", 100, "unduhan valid (${formatBytes(rootfsTar.length())} rootfs)${if (shaSource.isNotEmpty()) " (SHA256 cocok: $shaSource)" else ""}")

        // 3) Ekstrak rootfs tar/tar.gz ke filesDir/rootfs. Counter byte
        //    ter-ekstrak diambil NYATA dari stream tar (jumlah byte isi
        //    entri yang sudah ditulis ke disk) — detail seperti
        //    "ekstraksi rootfs: 45,2 MB terekstrak" (syarat user).
        //    Format dipilih lewat magic bytes (1f 8b = gzip) — tar plain
        //    (asset CI) dialirkan langsung tanpa GZIPInputStream.
        val rootfsIsGz = isGzipFile(rootfsTar)
        val formatLabel = if (rootfsIsGz) "tar.gz" else "tar plain"
        emitProgress("extracting", 0, "mengekstrak rootfs $formatLabel (${formatBytes(rootfsTar.length())}) — tunggu…")
        extractTarAuto(rootfsTar, rootfs) { pct, extractedBytes ->
            if (pct > 0) { // S1: buang baris noise "0 B terekstrak"
                emitProgress(
                    "extracting", pct,
                    "ekstraksi rootfs: ${formatBytes(extractedBytes)} terekstrak",
                    extractedBytes, null, null,
                )
            }
        }

        // 4) Pasang biner opencode ke rootfs/bin/opencode.
        emitProgress("installing", 0, "memasang biner opencode (${formatBytes(opencodeTar.length())})")
        val binDir = File(rootfs, "bin")
        if (!binDir.isDirectory && !binDir.mkdirs()) throw IOException("gagal membuat ${binDir.path}")
        val opencode = File(binDir, "opencode")
        // FIX F2: jalur unduhan memakai tarball gzip (ekstraksi tar satu
        // entri), TAPI asset bundled dari CI adalah BINER MENTAH hasil
        // ekstraksi. Deteksi magic bytes 1f 8b (gzip): bila bukan gzip,
        // salin langsung (biner sudah jadi) — jangan paksa ekstraksi tar.
        if (isGzipFile(opencodeTar)) {
            extractSingleFileTar(opencodeTar, opencode)
        } else {
            opencodeTar.copyTo(opencode, overwrite = true)
        }
        if (!opencode.setExecutable(true, false)) Log.w(TAG, "chmod +x gagal untuk ${opencode.path}")

        val versionFile = File(rootfs, "opencode.version")
        versionFile.writeText(version)

        rootfsTar.delete()
        opencodeTar.delete()

        val finalSizeBytes = dirSize(rootfs)
        emitProgress("installing", 100, "rootfs siap: ${formatBytes(finalSizeBytes)} (${finalSizeBytes} B)")
        return JSONObject()
            .put("ok", true)
            .put("stage", "installing")
            .put("detail", "rootfs ${version} terpasang (${formatBytes(finalSizeBytes)})")
    }

    // --- importBundle --------------------------------------------------------
    // arg: {path} — berkas absolut "rootfs+opencode.tar.gz" dari storage
    // (cache file_picker). Entri DI ROOT arsip luar (format kanonik release:
    // rootfs.tar.gz + opencode + opencode.version; varian tar plain memakai
    // rootfs.sha256 + rootfs.tar sebagai gantinya):
    //   rootfs.tar.gz    → rootfs gzip kanonik rilis; SHA256 file HARUS ==
    //                      DEFAULT_ROOTFS_SHA256 (env.lock) sebelum dipasang.
    //   rootfs.sha256    → (opsional) hash hex rootfs.tar PLAIN berikutnya;
    //                      harus muncul SEBELUM entri rootfs.tar.
    //   rootfs.tar       → rootfs tar PLAIN; WAJIB didahului rootfs.sha256,
    //                      sha stream harus cocok → ekstraksi.
    //   opencode         → biner (dipasang ke rootfs/bin/opencode + chmod,
    //                      idiom jalur bundled/download).
    //   opencode.version → versi opencode (marker versi di rootfs ikut).
    // Entri OPSIONAL baru (arsip tanpa semuanya tetap valid — backward-compat
    // format 3-entri; entri tak dikenal diabaikan seperti sekarang):
    //   agent-browser         → biner WAJIB ELF (magic 7f 45 4c 46, else
    //                           IOException) → rootfs/bin/agent-browser +
    //                           chmod (idiom opencode).
    //   agent-browser.version → teks versi → rootfs/agent-browser.version.
    //   python3.tar.gz        → tar gzip dengan entri di ROOT: bin/, lib/,
    //                           include/, share/ (repack PBS, prefix python/
    //                           dilepas CI) → disalin ke cacheDir temp lalu
    //                           extractTarAuto (reuse — magic gzip ditangani)
    //                           ke rootfs/usr/local; sanity WAJIB
    //                           usr/local/bin/python3 ada & executable.
    //   python3.version       → teks versi → rootfs/python3.version.
    // Parser arsip luar SATU-PASS memakai ulang primitif parser existing
    // (readFully/skipFully/trimString/…); isi rootfs diekstrak lewat
    // extractTarAuto TANPA mengubah perilakunya (magic bytes gzip).
    // Progress: stage "importing" (salinan entri 0-50) → "extracting"
    // (0-100, persis jalur install) → "installing" (0-100).
    // Balasan: {ok, stage, detail:"rootfs <versi> terpasang (impor[;
    // agent-browser <v>][; python3 <v>])"} — hanya komponen yang benar-benar
    // terpasang yang disebut — kegagalan {ok:false, error} seperti
    // installRootfs (kontrak bridge).
    private fun importBundle(arg: Any?, result: MethodChannel.Result) {
        try {
            val args = toJsonObject(arg)
            val path = args.optString("path")
            if (path.isEmpty()) throw IOException("path paket impor kosong")
            val bundle = File(path)
            if (!bundle.isFile) throw IOException("berkas paket impor tidak ada: $path")

            emitProgress(
                "importing", 0,
                "membaca paket impor ${bundle.name} (${formatBytes(bundle.length())})",
            )

            // Bersihkan rootfs lama dulu — persis pre-step installRootfs
            // (gagal di tengah arsip meninggalkan rootfs kosong, bukan
            // campuran lama-baru).
            val rootfs = File(context.filesDir, ROOTFS_DIR_NAME)
            if (rootfs.exists()) deleteRecursively(rootfs)
            if (!rootfs.mkdirs()) throw IOException("gagal membuat ${rootfs.path}")

            val cache = context.cacheDir
            if (!cache.isDirectory && !cache.mkdirs()) throw IOException("gagal membuat ${cache.path}")

            var tempRootfsTar: File? = null
            var tempOpencode: File? = null
            var tempAgentBrowser: File? = null
            var tempPython3: File? = null
            try {
                // Arsip luar: gzip (magic 1f 8b, reuse isGzipFile) atau tar plain.
                val input: java.io.InputStream =
                    if (isGzipFile(bundle)) {
                        java.util.zip.GZIPInputStream(bundle.inputStream(), BUFFER_SIZE)
                    } else {
                        bundle.inputStream()
                    }
                input.use { gz ->
                    val header = ByteArray(512)
                    var pendingRootfsSha: String? = null
                    var rootfsExtracted = false
                    var opencodeTemp: File? = null
                    var versionText = ""
                    var agentBrowserTemp: File? = null
                    var agentBrowserVersionText: String? = null
                    var python3Temp: File? = null
                    var python3VersionText: String? = null
                    while (true) {
                        val n = readFully(gz, header)
                        if (n < 512) break // EOF
                        if (isAllZero(header)) break // end-of-archive
                        var name = trimString(header, 0, 100)
                        var sizeStr = trimString(header, 124, 12)
                        var size = if (sizeStr.isEmpty()) 0L else parseOctalSafe(sizeStr)
                        var typeFlag = header[156].toInt() and 0xFF
                        val prefix = trimString(header, 345, 155)
                        if (typeFlag == 76) { // 'L' GNU longname
                            val nameBlock = ByteArray(size.toInt())
                            readFully(gz, nameBlock)
                            skipFully(gz, pad512(size) - size)
                            name = trimZero(nameBlock)
                            val n2 = readFully(gz, header)
                            if (n2 < 512) break
                            sizeStr = trimString(header, 124, 12)
                            size = if (sizeStr.isEmpty()) 0L else parseOctalSafe(sizeStr)
                            typeFlag = header[156].toInt() and 0xFF
                            val prefix2 = trimString(header, 345, 155)
                            name = if (prefix2.isNotEmpty()) "$prefix2/$name" else name
                        } else if (prefix.isNotEmpty()) {
                            name = "$prefix/$name"
                        }
                        // Normalisasi nama entri: buang prefix "./".
                        val entry = name.removePrefix("./")
                        if (entry.isEmpty() || !typeFlag.isRegularFileFlag()) {
                            // direktori / symlink / PAX dsb: skip data + padding.
                            skipFully(gz, pad512(size))
                            continue
                        }
                        var handled = false
                        when (entry) {
                            "rootfs.tar.gz", "rootfs.tar" -> {
                                if (rootfsExtracted) {
                                    // Entri rootfs dobel — yang pertama menang.
                                    skipFully(gz, pad512(size))
                                } else {
                                    val isGzForm = entry == "rootfs.tar.gz"
                                    // Format gzip kanonik: hash env.lock; varian
                                    // tar plain: hash dari entri rootfs.sha256
                                    // yang datang sebelumnya (release kanonik
                                    // tidak membawa entri ini).
                                    val expectedSha = if (isGzForm) {
                                        DEFAULT_ROOTFS_SHA256
                                    } else {
                                        pendingRootfsSha
                                            ?: throw IOException(
                                                "entri rootfs.tar tanpa rootfs.sha256 — " +
                                                    "paket impor tidak sesuai format kanonik",
                                            )
                                    }
                                    val temp =
                                        File(cache, "rootfs-import${if (isGzForm) ".tar.gz" else ".tar"}")
                                    tempRootfsTar = temp
                                    val md = java.security.MessageDigest.getInstance("SHA-256")
                                    copyEntryWithProgress(gz, size, temp, "rootfs paket impor", 0, 40, md)
                                    val actual = hexOf(md)
                                    if (!actual.equals(expectedSha, ignoreCase = true)) {
                                        throw IOException(
                                            "SHA256 rootfs paket impor tak cocok: $actual != $expectedSha",
                                        )
                                    }
                                    // Gunzip (bila gzip) + ekstrak ke
                                    // filesDir/rootfs — extractTarAuto memilih
                                    // format lewat magic bytes, tidak diubah.
                                    val formatLabel = if (isGzForm) "tar.gz" else "tar plain"
                                    emitProgress(
                                        "extracting", 0,
                                        "mengekstrak rootfs $formatLabel (${formatBytes(temp.length())}) — tunggu…",
                                    )
                                    extractTarAuto(temp, rootfs) { pct, extractedBytes ->
                                        if (pct > 0) { // S1: buang noise "0 B"
                                            emitProgress(
                                                "extracting", pct,
                                                "ekstraksi rootfs: ${formatBytes(extractedBytes)} terekstrak",
                                                extractedBytes, null, null,
                                            )
                                        }
                                    }
                                    rootfsExtracted = true
                                    handled = true
                                }
                            }
                            "rootfs.sha256" -> {
                                pendingRootfsSha = readEntryText(gz, size, entry)
                                handled = true
                            }
                            "opencode" -> {
                                val temp = File(cache, "opencode-import.bin")
                                tempOpencode = temp
                                copyEntryWithProgress(gz, size, temp, "opencode", 40, 10, null)
                                opencodeTemp = temp
                                handled = true
                            }
                            "opencode.version" -> {
                                versionText = readEntryText(gz, size, entry)
                                handled = true
                            }
                            "agent-browser" -> {
                                val temp = File(cache, "agentbrowser-import.bin")
                                tempAgentBrowser = temp
                                copyEntryWithProgress(gz, size, temp, "agent-browser", 50, 20, null)
                                // Guard magic bytes ELF (7f 45 4c 46) — gagal
                                // CEPAT setelah salinan, sebelum menyentuh
                                // rootfs (idiom guard SHA rootfs yang dicek
                                // tepat setelah copyEntryWithProgress).
                                if (!isElfFile(temp)) {
                                    throw IOException("agent-browser dalam paket impor bukan ELF")
                                }
                                agentBrowserTemp = temp
                                handled = true
                            }
                            "agent-browser.version" -> {
                                agentBrowserVersionText = readEntryText(gz, size, entry)
                                handled = true
                            }
                            "python3.tar.gz" -> {
                                val temp = File(cache, "python3-import.tar.gz")
                                tempPython3 = temp
                                // S1: label entri = "python3" (bukan
                                // "python3.tar.gz") supaya baris log singkat.
                                copyEntryWithProgress(gz, size, temp, "python3", 70, 20, null)
                                python3Temp = temp
                                handled = true
                            }
                            "python3.version" -> {
                                python3VersionText = readEntryText(gz, size, entry)
                                handled = true
                            }
                            else -> skipFully(gz, pad512(size)) // entri tak dikenal
                        }
                        if (handled) skipFully(gz, pad512(size) - size)
                    }

                    // --- validasi isi minimal ---
                    if (!rootfsExtracted) {
                        throw IOException(
                            "paket impor tidak berisi rootfs.tar.gz / rootfs.tar yang valid",
                        )
                    }
                    val ocTemp = opencodeTemp
                        ?: throw IOException("paket impor tidak berisi opencode")
                    val version = versionText.trim()
                    if (version.isEmpty()) {
                        throw IOException("paket impor tidak berisi opencode.version")
                    }
                    // Versi komponen opsional (kosong/absen → marker tidak
                    // ditulis, komponen tidak disebut di detail balasan).
                    val agentBrowserVersion = agentBrowserVersionText?.trim().orEmpty()
                    val python3Version = python3VersionText?.trim().orEmpty()

                    // --- pasang biner opencode: idiom jalur bundled/download ---
                    emitProgress(
                        "installing", 0,
                        "memasang biner opencode (${formatBytes(ocTemp.length())})",
                    )
                    val binDir = File(rootfs, "bin")
                    if (!binDir.isDirectory && !binDir.mkdirs()) {
                        throw IOException("gagal membuat ${binDir.path}")
                    }
                    val opencode = File(binDir, "opencode")
                    // FIX F2 idiom: magic bytes 1f 8b → tarball gzip satu entri;
                    // selain itu biner mentah disalin langsung.
                    if (isGzipFile(ocTemp)) {
                        extractSingleFileTar(ocTemp, opencode)
                    } else {
                        ocTemp.copyTo(opencode, overwrite = true)
                    }
                    if (!opencode.setExecutable(true, false)) {
                        Log.w(TAG, "chmod +x gagal untuk ${opencode.path}")
                    }

                    // Marker versi di rootfs — persis post-install jalur
                    // bundled/download (dibaca rootfsStatus untuk detail).
                    File(rootfs, "opencode.version").writeText(version)

                    // --- komponen OPSIONAL agent-browser: biner ELF →
                    // rootfs/bin/agent-browser + chmod (idiom opencode).
                    val abTemp = agentBrowserTemp
                    if (abTemp != null) {
                        emitProgress(
                            "installing", 0,
                            "memasang biner agent-browser (${formatBytes(abTemp.length())})",
                        )
                        val agentBrowser = File(binDir, "agent-browser")
                        abTemp.copyTo(agentBrowser, overwrite = true)
                        if (!agentBrowser.setExecutable(true, false)) {
                            Log.w(TAG, "chmod +x gagal untuk ${agentBrowser.path}")
                        }
                    }

                    // --- komponen OPSIONAL python3: tar.gz berisi entri ROOT
                    // (bin/, lib/, include/, share/) → extractTarAuto (reuse;
                    // magic gzip ditangani otomatis) ke rootfs/usr/local —
                    // prefix python/ sudah dilepas di CI → usr/local/bin/python3.
                    val pyTemp = python3Temp
                    if (pyTemp != null) {
                        // S1: satu baris pembuka tanpa emit 0% — dulu
                        // "ekstraksi python3: 0 B terekstrak" tercetak
                        // sebagai baris noise tersendiri di log bootstrap.
                        emitProgress(
                            "extracting", 0,
                            "mengekstrak python3 (${formatBytes(pyTemp.length())}) — tunggu…",
                        )
                        val usrLocal = File(rootfs, "usr/local")
                        extractTarAuto(pyTemp, usrLocal) { pct, extractedBytes ->
                            if (pct > 0) { // S1: baris 0 B tidak ada gunanya
                                emitProgress(
                                    "extracting", pct,
                                    "ekstraksi python3: ${formatBytes(extractedBytes)} terekstrak",
                                    extractedBytes, null, null,
                                )
                            }
                        }
                        val python3 = File(usrLocal, "bin/python3")
                        if (!python3.setExecutable(true, false)) {
                            Log.w(TAG, "chmod +x gagal untuk ${python3.path}")
                        }
                        // Sanity WAJIB: python3 harus ada & executable setelah
                        // ekstrak (tar lama tidak membawa mode file).
                        if (!python3.isFile || !python3.canExecute()) {
                            throw IOException(
                                "python3 tidak ditemukan setelah ekstrak (usr/local/bin/python3)",
                            )
                        }
                    }

                    // Marker versi komponen opsional — ditulis HANYA bila
                    // entrinya ada di paket; rootfsStatus mengirim key-nya
                    // hanya bila file ini ada & tidak kosong.
                    if (agentBrowserVersion.isNotEmpty()) {
                        File(rootfs, "agent-browser.version").writeText(agentBrowserVersion)
                    }
                    if (python3Version.isNotEmpty()) {
                        File(rootfs, "python3.version").writeText(python3Version)
                    }

                    val finalSizeBytes = dirSize(rootfs)
                    emitProgress(
                        "installing", 100,
                        "rootfs siap: ${formatBytes(finalSizeBytes)} (${finalSizeBytes} B)",
                    )
                    // Detail gabungan versi komponen yang benar-benar
                    // terpasang — komponen yang tidak ada tidak disebut
                    // (arsip 3-entri tetap persis format detail lama).
                    val detailParts = mutableListOf<String>()
                    if (agentBrowserTemp != null && agentBrowserVersion.isNotEmpty()) {
                        detailParts.add("agent-browser $agentBrowserVersion")
                    }
                    if (python3Temp != null && python3Version.isNotEmpty()) {
                        detailParts.add("python3 $python3Version")
                    }
                    val detail = if (detailParts.isEmpty()) {
                        "rootfs ${version} terpasang (impor)"
                    } else {
                        "rootfs ${version} terpasang (impor; ${detailParts.joinToString("; ")})"
                    }
                    result.successJson(
                        JSONObject()
                            .put("ok", true)
                            .put("stage", "installing")
                            .put("detail", detail),
                    )
                }
            } finally {
                // Berkas sementara di cache dibersihkan apa pun hasilnya.
                tempRootfsTar?.delete()
                tempOpencode?.delete()
                tempAgentBrowser?.delete()
                tempPython3?.delete()
            }
        } catch (t: Throwable) {
            Log.e(TAG, "importBundle gagal", t)
            // Kontrak {ok:false,error} — Dart membaca field "error".
            emitProgress("error", 0, t.message ?: t.javaClass.simpleName)
            result.successJson(
                okError(t)
                    .put("stage", "installing")
                    .put("detail", t.message ?: t.javaClass.simpleName),
            )
        }
    }

    /** Hex digest — pasangan sha256Hex untuk hash yang dihitung saat salin. */
    private fun hexOf(md: java.security.MessageDigest): String =
        md.digest().joinToString("") { "%02x".format(it) }

    /**
     * Salin `size` byte entri tar → [target] dengan kemajuan "importing"
     * (throttle 64KB, pola copyAssetWithProgress) + SHA256 opsional yang
     * dihitung dari stream saat salin (satu-pass, tanpa baca ulang).
     */
    private fun copyEntryWithProgress(
        input: java.io.InputStream,
        size: Long,
        target: File,
        label: String,
        pctBase: Int,
        pctSpan: Int,
        digest: java.security.MessageDigest?,
    ) {
        FileOutputStream(target).use { out ->
            val buf = ByteArray(BUFFER_SIZE)
            var done = 0L
            var lastPct = -1 // S1: pct terakhir yang dipancarkan
            while (done < size) {
                val toRead = minOf(buf.size.toLong(), size - done).toInt()
                val n = input.read(buf, 0, toRead)
                if (n < 0) {
                    throw IOException("paket impor terpotong di entri $label (${done}/${size} B)")
                }
                out.write(buf, 0, n)
                if (digest != null) digest.update(buf, 0, n)
                done += n
                // S1: panci hanya saat pct berubah — dulu tiap 64 KB sehingga
                // entri 50 MB memancarkan ~800 event dan baris log
                // "importing 89% — 49,1/50,2 MB" tercetak beruntun (byte
                // maju, pct diam). Log kini per perubahan persen saja.
                val pct = if (size > 0) (pctBase + (done * pctSpan / size)).toInt() else pctBase
                if (pct != lastPct) {
                    lastPct = pct
                    emitEntryProgress(label, done, size, pctBase, pctSpan)
                }
            }
            // Panci akhir: pastikan UI mencapai total lengkap entri ini.
            emitEntryProgress(label, done, size, pctBase, pctSpan)
        }
    }

    private fun emitEntryProgress(label: String, done: Long, size: Long, pctBase: Int, pctSpan: Int) {
        val pct = if (size > 0) pctBase + (done * pctSpan / size).toInt() else pctBase
        emitProgress(
            "importing", pct.coerceIn(0, 100),
            "$label: ${formatBytes(done)} / ${formatBytes(size)}",
            done, size, null,
        )
    }

    /** Baca entri teks kecil (rootfs.sha256 / opencode.version) dari stream tar. */
    private fun readEntryText(input: java.io.InputStream, size: Long, entry: String): String {
        if (size <= 0L || size > 64L * 1024L) {
            throw IOException("entri $entry tidak valid (ukuran ${size} B)")
        }
        val buf = ByteArray(size.toInt())
        if (readFully(input, buf) < size) {
            throw IOException("paket impor terpotong di entri $entry")
        }
        return String(buf, Charsets.UTF_8).trim()
    }

    /**
     * Buka asset varian bundled sebagai stream (null bila tidak ada —
     * flavour lite). Menggunakan assets.open() — BUKAN openFd — supaya
     * tetap jalan walau aapt2 mengkompresi asset (openFd melempar
     * FileNotFoundException untuk asset terkompresi; open() stream selalu
     * bisa). Ukuran tidak diketahui lewat stream → progress pakai byte
     * absolut ("terunduh 12,4 MB…") bila length tak tersedia.
     */
    private fun bundledAsset(name: String): Pair<java.io.InputStream, Long>? = try {
        val fd = context.assets.openFd("bundled/$name")
        try {
            val len = fd.length
            val input = fd.createInputStream()
            // Jangan close fd dua kali — stream memegang fd.
            input to len
        } catch (_: Throwable) {
            fd.close()
            null
        }
    } catch (_: Throwable) {
        // Asset terkompresi (openFd gagal) → fallback stream biasa;
        // panjang tak diketahui (-1) → progress indeterminate.
        try {
            context.assets.open("bundled/$name") to -1L
        } catch (_: Throwable) {
            null
        }
    }

    /**
     * Coba beberapa NAMA asset berurutan — FIX kasus v0.2.0 "aset bundled
     * tidak lengkap (rootfs=false, opencode=true)": CI bisa mengemas
     * rootfs sebagai tar plain (rootfs.tar) bukan tar.gz, dan opencode
     * sebagai biner mentah/opencode.gz. Kandidat pertama yang ketemu
     * dipakai; Triple berisi (stream, panjang, nama-yang-ketemu) supaya
     * pemanggil tahu format apa yang sedang dibaca (pilihan nama file
     * sementara + deteksi format ekstraksi).
     */
    private fun bundledAssetAny(vararg candidates: String): Triple<java.io.InputStream, Long, String>? {
        for (name in candidates) {
            val hit = bundledAsset(name)
            if (hit != null) {
                Log.i(TAG, "aset bundled ditemukan: bundled/$name (${hit.second} B)")
                return Triple(hit.first, hit.second, name)
            }
        }
        return null
    }

    /**
     * Baca asset teks kecil (mis. rootfs.sha256, opencode.version) jadi
     * string trim; null bila asset tidak ada. Asset teks biasanya
     * terkompresi aapt2 → lewat assets.open() stream (openFd gagal).
     */
    private fun bundledAssetText(name: String): String? = try {
        context.assets.open("bundled/$name").use { input ->
            input.readBytes().toString(Charsets.UTF_8).trim()
        }
    } catch (_: Throwable) {
        null
    }

    /**
     * Balasan method channel "isBundled": {ok, bundled} — bundled=true
     * bila KEDUA asset rootfs (salah satu nama kandidat) DAN opencode
     * tersedia di APK. Menutup stream uji supaya tidak bocor.
     */
    private fun isBundled(): JSONObject {
        val bundled = isBundledAvailable()
        return JSONObject().put("ok", true).put("bundled", bundled)
    }

    /** True bila asset rootfs+opencode bundled KEDUANYA tersedia (lite: false). */
    private fun isBundledAvailable(): Boolean {
        val rootfsAsset = bundledAssetAny("rootfs.tar.gz", "rootfs.tar")
        val opencodeAsset = bundledAssetAny("opencode", "opencode.gz", "opencode.bin")
        val available = rootfsAsset != null && opencodeAsset != null
        rootfsAsset?.first?.close()
        opencodeAsset?.first?.close()
        return available
    }

    /**
     * Salin stream asset bundled → file sementara, dengan progress byte
     * nyata (meniru emitDownloadProgress tanpa jaringan). Throttle ~64KB.
     * pctBase/pctSpan memetakan salinan rootfs ke 0-50 dan opencode ke
     * 50-100 (FIX M2: dulu bar mundur 100→0 saat salinan kedua dimulai).
     * total < 0 (stream tanpa panjang, asset terkompresi) → pct indeterminate
     * tapi byte absolut tetap ditampilkan.
     */
    private fun copyAssetWithProgress(
        input: java.io.InputStream,
        total: Long,
        target: File,
        pctBase: Int,
        pctSpan: Int,
        label: String,
    ) {
        FileOutputStream(target).use { out ->
            val buf = ByteArray(READ_CHUNK)
            var downloaded = 0L
            var lastEmitted = -1L
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                out.write(buf, 0, n)
                downloaded += n
                if (downloaded - lastEmitted >= PROGRESS_BYTE_STEP) {
                    val pct = if (total > 0) pctBase + (downloaded * pctSpan / total).toInt() else pctBase
                    val detail = if (total > 0) {
                        "$label: ${formatBytes(downloaded)} / ${formatBytes(total)}"
                    } else {
                        "$label: ${formatBytes(downloaded)} (ukuran total tak diketahui)"
                    }
                    emitProgress("downloading", pct.coerceIn(0, 100), detail, downloaded, if (total > 0) total else null, null)
                    lastEmitted = downloaded
                }
            }
            input.close()
        }
    }

    /**
     * Unduh file lewat HttpURLConnection dengan kemajuan granular.
     *
     * Callback sekarang membawa angka mentah — syarat user: "semua infonya
     * jelas, ukuran berapa MB/KB": UI bisa menampilkan bytes, total
     * (Content-Length), dan kecepatan, bukan persen buta.
     *
     * @param onProgress dipanggil dengan:
     *   - pct        : 0-100 bila total diketahui; -1 (indeterminate) bila
     *                 server tidak mengirim Content-Length.
     *   - downloaded : bytes yang sudah diterima (selalu dilaporkan).
     *   - total      : bytes total dari Content-Length, atau -1.
     *   - bps        : kecepatan rolling bytes/detik (window 1 dtk, EMA
     *                 untuk menghaluskan lonjakan chunk).
     *
     * Emit dibatasi tiap ~1% ATAU ~64 KB (mana lebih dulu) supaya channel
     * tidak kebanjiran event kecil (progress sink Flutter berulir tiap event).
     */
    private fun downloadToFile(
        url: String,
        target: File,
        onProgress: (pct: Int, downloadedBytes: Long, totalBytes: Long, bps: Long) -> Unit,
    ) {
        val connection = newConnection(url)
        connection.connectTimeout = HTTP_TIMEOUT_MS
        connection.readTimeout = 60_000
        connection.instanceFollowRedirects = true
        val status = connection.responseCode
        if (status !in 200..299) {
            connection.disconnect()
            throw IOException("HTTP $status saat mengunduh $url")
        }
        val total = connection.contentLengthLong // bisa -1 jika server tidak kirim length
        try {
            connection.inputStream.use { input ->
                FileOutputStream(target).use { out ->
                    val buf = ByteArray(BUFFER_SIZE)
                    var downloaded = 0L
                    var lastPct = -1        // persen terakhir yang dipancarkan
                    var lastByteMark = 0L   // byte counter pada panci terakhir
                    var winStart = System.nanoTime()
                    var winBytes = 0L      // bytes dalam jendela kecepatan 1 dtk
                    var bps = 0L            // EMA kecepatan halus
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        out.write(buf, 0, n)
                        downloaded += n
                        winBytes += n
                        // Jendela kecepatan 1 detik: hitung bps, lalu reset.
                        val now = System.nanoTime()
                        val elapsedSec = (now - winStart) / 1_000_000_000.0
                        if (elapsedSec >= 1.0) {
                            val instBps = (winBytes / elapsedSec).toLong()
                            // EMA alfa 0.4: responsif tapi tidak loncat-liat.
                            bps = if (bps == 0L) instBps else (0.6 * bps + 0.4 * instBps).toLong()
                            winBytes = 0L
                            winStart = now
                        }
                        val pct = if (total > 0) {
                            (downloaded * 100 / total).toInt().coerceIn(0, 100)
                        } else {
                            -1 // indeterminate: tanpa Content-Length
                        }
                        // Throttle: panci hanya bila persen berubah (≈1%) ATAU
                        // sudah maju ≥64 KB sejak panci terakhir (unduhan
                        // besar dengan persen tetap tetap terlihat hidup).
                        val pctChanged = pct != lastPct
                        val byteMarkReached = downloaded - lastByteMark >= PROGRESS_BYTE_STEP
                        if (pctChanged || byteMarkReached) {
                            lastPct = pct
                            lastByteMark = downloaded
                            onProgress(pct, downloaded, total, bps)
                        }
                    }
                    // Laporan akhir: selalu kirim supaya UI mendapat total final.
                    onProgress(if (total > 0) 100 else -1, downloaded, total, bps)
                }
            }
        } finally {
            connection.disconnect()
        }
    }

    /**
     * Ekstraksi tar.gz / tar-plain dengan deteksi otomatis: GZIPInputStream
     * dibungkus HANYA bila magic bytes 1f 8b terbaca (gzip); tar plain
     * (asset CI rootfs.tar) dialirkan langsung ke parser tar — FIX kasus
     * v0.2.0 di mana extractTarGz lama membungkus GZIPInputStream secara
     * unconditional dan ZipException pada tar plain.
     *
     * Callback kemajuan membawa byte NYATA yang sudah ditulis ke disk
     * (akumulasi ukuran isi entri tar), bukan persen buta — dipakai detail
     * "ekstraksi rootfs: 45,2 MB terekstrak".
     */
    private fun extractTarAuto(
        tarFile: File,
        destDir: File,
        onProgress: (pct: Int, extractedBytes: Long) -> Unit,
    ) {
        val total = tarFile.length().toDouble()
        val input = tarFile.inputStream()
        val stream: java.io.InputStream =
            if (isGzipFile(tarFile)) java.util.zip.GZIPInputStream(input, BUFFER_SIZE) else input
        stream.use { s ->
            extractTar(s, destDir, total, onProgress)
        }
    }

    /**
     * Parser tar stream (ustar/GNU): header 512 byte + data + padding 512.
     *
     * FIX parser (bug lama terkonfirmasi lewat tarball rilis asli
     * debian13-arm64-apt.tar.gz: 4210 entri file bertypeflag ASCII '0'
     * == 48, 468 direktori '5' == 53):
     * 1. File biasa kini mencakup typeflag '0' (48), NUL (0), DAN '7'
     *    (kontinu, dipakai beberapa tar). Kondisi lama hanya 50 ('2'!) dan
     *    0 — '50' malah symlink; file '0' ter-skip → rootfs nyaris
     *    kosong (hanya direktori) TANPA error (kegagalan senyap).
     * 2. Padding 512-byte setelah data dipindai eksplisit — dulu header
     *    berikut terbaca dari tengah padding bila size bukan kelipatan
     *    512 → entri berikutnya hilang berantai.
     * 3. Direktori ('5') tidak punya payload — skip data 0 byte aman.
     * extractedBytes counter byte isi entri yang benar-benar ditulis ke disk.
     */
    private fun extractTar(
        gz: java.io.InputStream,
        destDir: File,
        total: Double,
        onProgress: (pct: Int, extractedBytes: Long) -> Unit,
    ) {
        val header = ByteArray(512)
        var bytesRead: Long = 0
        var extractedBytes: Long = 0 // byte isi entri terekstrak (tanpa header/padding)
        var lastPct = -1 // J2: throttle — pct terakhir yang dipancarkan
        var lastBytes = 0L // J2: byte terakhir yang dipancarkan
        while (true) {
            val n = readFully(gz, header)
            if (n < 512) break // EOF
            bytesRead += 512
            if (isAllZero(header)) break // end-of-archive
            var name = trimString(header, 0, 100)
            val sizeStr = trimString(header, 124, 12)
            val size = if (sizeStr.isEmpty()) 0L else parseOctalSafe(sizeStr)
            val typeFlag = header[156].toInt() and 0xFF
            val prefix = trimString(header, 345, 155)

            if (typeFlag == 76) {
                // 'L' GNU longname: blok berikut berisi nama panjang
                val nameBlock = ByteArray(size.toInt())
                readFully(gz, nameBlock)
                skipFully(gz, pad512(size) - size) // padding blok nama
                bytesRead += pad512(size)
                name = trimZero(nameBlock)
                // baca header berikutnya (entri asli)
                val n2 = readFully(gz, header)
                if (n2 < 512) break
                bytesRead += 512
                val size2 = trimString(header, 124, 12)
                val type2 = header[156].toInt() and 0xFF
                val prefix2 = trimString(header, 345, 155)
                val fsize = if (size2.isEmpty()) 0L else parseOctalSafe(size2)
                // Mode (offset 100-107, oktal) + linkname (offset 157-256)
                // dibaca dari header entri asli — dipakai extractEntry untuk
                // pemulihan izin POSIX / target symlink & hardlink.
                val mode2 = parseTarMode(trimString(header, 100, 8))
                val link2 = trimString(header, 157, 100)
                val finalName = if (prefix2.isNotEmpty()) "$prefix2/$name" else name
                if (finalName.isNotEmpty()) {
                    extractEntry(gz, destDir, File(destDir, sanitize(finalName)), fsize, type2, mode2, link2)
                    // padding hanya untuk file biasa — tipe lain sudah di-skip
                    // penuh (data+padding) di dalam extractEntry.
                    if (type2.isRegularFileFlag()) skipFully(gz, pad512(fsize) - fsize)
                }
                bytesRead += pad512(fsize)
                if (type2.isRegularFileFlag()) extractedBytes += fsize
            } else {
                // Mode (offset 100-107, oktal) + linkname (offset 157-256):
                // masukan pemulihan izin / symlink / hardlink di extractEntry.
                val mode = parseTarMode(trimString(header, 100, 8))
                val linkname = trimString(header, 157, 100)
                val finalName = if (prefix.isNotEmpty()) "$prefix/$name" else name
                if (finalName.isNotEmpty()) {
                    extractEntry(gz, destDir, File(destDir, sanitize(finalName)), size, typeFlag, mode, linkname)
                    // FIX: padding data dipindai eksplisit — dulu header berikut
                    // terbaca dari tengah padding bila size % 512 != 0.
                    // Tipe non-file sudah di-skip penuh di dalam extractEntry.
                    if (typeFlag.isRegularFileFlag()) skipFully(gz, pad512(size) - size)
                } else {
                    skipFully(gz, pad512(size))
                }
                bytesRead += pad512(size)
                if (typeFlag.isRegularFileFlag()) extractedBytes += size
            }
            // J2: throttle emit — callback dipanggil per entri tar (4210+
            // entri rootfs) dulu memancarkan event identik berulang
            // ("99% ekstraksi python3 153,9 MB" ×16). Emit hanya bila pct
            // naik (>=1) atau byte terekstrak bertambah >= 8 MB.
            val pctNow = if (total > 0) ((bytesRead * 100 / total).toInt()).coerceIn(0, 99) else 0
            val mbStep = 8L * 1024 * 1024
            if (total > 0 && (pctNow > lastPct || extractedBytes - lastBytes >= mbStep)) {
                onProgress(pctNow, extractedBytes)
                lastPct = pctNow
                lastBytes = extractedBytes
            } else if (total <= 0) {
                onProgress(0, extractedBytes)
            }
        }
        onProgress(100, extractedBytes)
    }

    /** File biasa di tar modern: '0' (48) / NUL (0) / '7' kontinu. */
    private fun Int.isRegularFileFlag(): Boolean = this == 48 || this == 0 || this == 7

    /** Mode tar header (oktal, offset 100) → Int. Kosong → 0644 (rw-r--r--). */
    private fun parseTarMode(modeStr: String): Int =
        if (modeStr.isEmpty()) 0b110100100 else parseOctalSafe(modeStr).toInt()

    /**
     * Ekstraksi satu entri tar ke outFile. Typeflag ditangani:
     *  '5' direktori (mkdirs), '0'/NUL/'7' file biasa (tulis + pulihkan izin),
     *  '2' symlink (createSymbolicLink — target ditulis APA ADANYA sehingga
     *      "python3.12" relatif tetap relatif di dalam tree; ext4 app data
     *      mendukung symlink), '1' hardlink (createLink ke linkname yang
     *      di-resolve relatif destDir; gagal → salin isi file sumber),
     *  '3'/'4'/'6' char/block/fifo → Log.w + skip (tidak dibuat di app data).
     * Kegagalan symlink/hardlink/izin TIDAK melempar — impor dilanjutkan
     * (entri gagal dicatat Log.w, guard importBundle yang memutuskan).
     */
    private fun extractEntry(
        gz: java.io.InputStream,
        destDir: File,
        outFile: File,
        size: Long,
        typeFlag: Int,
        mode: Int,
        linkname: String,
    ) {
        if (typeFlag == 53) { // '5' directory
            outFile.mkdirs()
            return
        }
        if (typeFlag.isRegularFileFlag()) { // '0'/NUL/'7' file biasa
            outFile.parentFile?.mkdirs()
            FileOutputStream(outFile).use { out ->
                var remaining = size
                val buf = ByteArray(BUFFER_SIZE)
                while (remaining > 0) {
                    val toRead = minOf(buf.size.toLong(), remaining).toInt()
                    val n = gz.read(buf, 0, toRead)
                    if (n < 0) break
                    out.write(buf, 0, n)
                    remaining -= n
                }
            }
            // Pulihkan izin dari mode header — dulu semua file diekstrak 644
            // sehingga 803 executable rootfs (sh/apt/dpkg) jadi non-exec.
            applyTarPermissions(outFile, mode)
            return
        }
        if (typeFlag == 50) { // '2' symlink — python3 → python3.12 dll
            outFile.parentFile?.mkdirs()
            var target = linkname
            if (target.isEmpty() && size > 0) {
                // Varian GNU lama: target ada di payload entri, bukan header.
                val buf = ByteArray(size.toInt())
                val n = readFully(gz, buf)
                if (n > 0) target = trimZero(buf.copyOf(n))
                skipFully(gz, pad512(size) - size)
            } else {
                skipFully(gz, pad512(size))
            }
            if (target.isEmpty()) {
                Log.w(TAG, "symlink tanpa target: ${outFile.path}")
                return
            }
            try {
                java.nio.file.Files.createSymbolicLink(
                    outFile.toPath(),
                    File(target).toPath(),
                )
            } catch (t: Throwable) {
                Log.w(TAG, "symlink gagal ${outFile.path} -> $target: ${t.message}")
            }
            return
        }
        if (typeFlag == 49) { // '1' hardlink — linkname relatif terhadap destDir
            outFile.parentFile?.mkdirs()
            if (linkname.isNotEmpty()) {
                val src = File(destDir, sanitize(linkname))
                if (src.isFile) {
                    try {
                        java.nio.file.Files.createLink(outFile.toPath(), src.toPath())
                    } catch (t: Throwable) {
                        Log.w(TAG, "hardlink gagal ${outFile.path} -> ${src.path}: ${t.message}")
                        try {
                            // Fallback: salin isi file sumber bila ada —
                            // hasil ekstraksi tetap benar walau bukan link.
                            java.nio.file.Files.copy(
                                src.toPath(),
                                outFile.toPath(),
                                java.nio.file.StandardCopyOption.REPLACE_EXISTING,
                            )
                        } catch (t2: Throwable) {
                            Log.w(TAG, "salin isi hardlink gagal ${outFile.path}: ${t2.message}")
                        }
                    }
                } else {
                    Log.w(TAG, "hardlink tanpa sumber: ${outFile.path} -> ${src.path}")
                }
            } else {
                Log.w(TAG, "hardlink tanpa linkname: ${outFile.path}")
            }
            // fall-through ke skip di bawah — hardlink umumnya size 0; bila
            // ada payload (tar aneh) tetap dilewati agar parser sinkron.
        } else if (typeFlag == 51 || typeFlag == 52 || typeFlag == 54) {
            // '3' char device, '4' block device, '6' fifo — tidak dibuat di
            // app data Android.
            Log.w(TAG, "entri tar tipe $typeFlag dilewati: ${outFile.path}")
        }
        skipFully(gz, pad512(size))
    }

    /** Pulihkan izin POSIX file biasa dari mode tar: readable SEMUA + writable
     *  OWNER; executable SEMUA bila mode punya bit exec (mode & 0111 != 0).
     *  Primer Files.setPosixFilePermissions — gagal (FS tanpa POSIX dll) →
     *  fallback File API setReadable/setWritable/setExecutable. */
    private fun applyTarPermissions(outFile: File, mode: Int) {
        val exec = (mode and 0b001001001) != 0 // 0111 oktal
        val perms = java.util.EnumSet.of(
            java.nio.file.attribute.PosixFilePermission.OWNER_READ,
            java.nio.file.attribute.PosixFilePermission.OWNER_WRITE,
            java.nio.file.attribute.PosixFilePermission.GROUP_READ,
            java.nio.file.attribute.PosixFilePermission.OTHERS_READ,
        )
        if (exec) perms.addAll(
            listOf(
                java.nio.file.attribute.PosixFilePermission.OWNER_EXECUTE,
                java.nio.file.attribute.PosixFilePermission.GROUP_EXECUTE,
                java.nio.file.attribute.PosixFilePermission.OTHERS_EXECUTE,
            ),
        )
        try {
            java.nio.file.Files.setPosixFilePermissions(outFile.toPath(), perms)
        } catch (t: Throwable) {
            outFile.setReadable(true, false)
            outFile.setWritable(true, true)
            if (exec && !outFile.setExecutable(true, false)) {
                Log.w(TAG, "chmod +x gagal untuk ${outFile.path}")
            }
        }
    }

    private fun pad512(size: Long): Long = if (size == 0L) 0L else ((size + 511) / 512) * 512

    /** Deteksi magic bytes gzip (1f 8b) — membedakan tarball gzip vs biner mentah.
     *  FIX signed-byte: Byte 0x8b di Java/Kotlin = -117 (signed) — perbandingan
     *  lama `magic[1].toInt() == 0x8b` (139) SELALU false sehingga tar.gz
     *  terdeteksi "bukan gzip" dan stream mentah dialirkan ke parser tar
     *  (header sampah, "File name too long"). Mask 0xFF dulu sebandingkan. */
    private fun isGzipFile(file: File): Boolean = file.inputStream().use { input ->
        val magic = ByteArray(2)
        input.read(magic) == 2 &&
            (magic[0].toInt() and 0xFF) == 0x1f &&
            (magic[1].toInt() and 0xFF) == 0x8b
    }

    /** Deteksi magic bytes ELF (7f 45 4c 46) — biner agent-browser dalam
     *  paket impor wajib ELF; mask 0xFF dulu sebandingkan (idiom isGzipFile,
     *  byte Java/Kotlin signed). */
    private fun isElfFile(file: File): Boolean = file.inputStream().use { input ->
        val magic = ByteArray(4)
        input.read(magic) == 4 &&
            (magic[0].toInt() and 0xFF) == 0x7f &&
            (magic[1].toInt() and 0xFF) == 0x45 && // 'E'
            (magic[2].toInt() and 0xFF) == 0x4c && // 'L'
            (magic[3].toInt() and 0xFF) == 0x46 // 'F'
    }

    /** SHA256 file sebagai hex — dipakai verifikasi rootfs unduhan. */
    private fun sha256Hex(file: File): String {
        val md = java.security.MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buf = ByteArray(READ_CHUNK)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    private fun readFully(input: java.io.InputStream, buf: ByteArray): Int {
        var off = 0
        while (off < buf.size) {
            val n = input.read(buf, off, buf.size - off)
            if (n < 0) return off
            off += n
        }
        return off
    }

    private fun skipFully(input: java.io.InputStream, count: Long) {
        var remaining = count
        while (remaining > 0) {
            val n = input.skip(remaining)
            if (n <= 0) {
                if (input.read() < 0) return
                remaining -= 1
            } else remaining -= n
        }
    }

    private fun isAllZero(buf: ByteArray): Boolean = buf.all { it == 0.toByte() }

    private fun trimString(buf: ByteArray, off: Int, len: Int): String {
        var end = off
        val hi = minOf(off + len, buf.size)
        while (end < hi && buf[end] != 0.toByte()) end++
        return String(buf, off, end - off, Charsets.UTF_8).trim()
    }

    private fun trimZero(buf: ByteArray): String {
        val end = buf.indexOf(0)
        return String(buf, 0, if (end < 0) buf.size else end, Charsets.UTF_8).trim()
    }

    private fun parseOctalSafe(s: String): Long = try {
        java.lang.Long.parseLong(s.trim().replace(" ", ""), 8)
    } catch (t: Throwable) {
        s.filter { it.isDigit() }.toLongOrNull()?.let {
            // fallback desimal jika header aneh
            it
        } ?: 0L
    }

    /** Hindari path traversal ("../") keluar rootfs. */
    private fun sanitize(name: String): String {
        var out = name.replace('\\', '/')
        while (out.startsWith("/")) out = out.removePrefix("/").removePrefix("/")
        // buang komponen ".." dan "." 
        val parts = out.split('/').filter { it.isNotEmpty() && it != "." && it != ".." }
        return parts.joinToString("/")
    }

    private fun extractSingleFileTar(tarFile: File, target: File) {
        // opencode-linux-arm64-musl.tgz: satu berkas executable di dalam tar.
        java.util.zip.GZIPInputStream(tarFile.inputStream(), BUFFER_SIZE).use { gz ->
            val header = ByteArray(512)
            while (true) {
                val n = readFully(gz, header)
                if (n < 512) return
                if (isAllZero(header)) return
                var name = trimString(header, 0, 100)
                val sizeStr = trimString(header, 124, 12)
                var size = if (sizeStr.isEmpty()) 0L else parseOctalSafe(sizeStr)
                val typeFlag = header[156].toInt() and 0xFF
                if (typeFlag == 76) { // GNU longname: blok berikutnya berisi nama panjang
                    val nameBlock = ByteArray(size.toInt())
                    readFully(gz, nameBlock)
                    skipFully(gz, pad512(size) - size)
                    name = trimZero(nameBlock)
                    // baca header entri asli setelah blok longname
                    val n2 = readFully(gz, header)
                    if (n2 < 512) return
                    val size2 = trimString(header, 124, 12)
                    size = if (size2.isEmpty()) 0L else parseOctalSafe(size2)
                    val type2 = header[156].toInt() and 0xFF
                    if (type2 == 50 || type2 == 0) {
                        writeFileFromStream(gz, target, size)
                        return
                    }
                    skipFully(gz, pad512(size))
                    continue
                }
                if (typeFlag == 50 || typeFlag == 0) {
                    // ambil entri reguler pertama (executable opencode)
                    writeFileFromStream(gz, target, size)
                    return
                }
                skipFully(gz, pad512(size))
            }
        }
    }

    private fun writeFileFromStream(input: java.io.InputStream, target: File, size: Long) {
        target.parentFile?.mkdirs()
        FileOutputStream(target).use { out ->
            var remaining = size
            val buf = ByteArray(BUFFER_SIZE)
            while (remaining > 0) {
                val toRead = minOf(buf.size.toLong(), remaining).toInt()
                val n = input.read(buf, 0, toRead)
                if (n < 0) break
                out.write(buf, 0, n)
                remaining -= n
            }
        }
    }

    private fun deleteRecursively(file: File) {
        val children = file.listFiles() ?: arrayOf()
        for (child in children) deleteRecursively(child)
        file.delete()
    }

    // --- proot helpers ------------------------------------------------------
    private fun prootBinary(): File? {
        val nativeDir = context.applicationInfo.nativeLibraryDir
        val proot = File(nativeDir, PROOT_LIBRARY)
        if (!proot.exists()) {
            Log.w(TAG, "$proot tidak ditemukan — jniLibs arm64-v8a belum dibundel")
            return null
        }
        return proot
    }

    private fun rootfsDir(): File = File(context.filesDir, ROOTFS_DIR_NAME)

    private fun opencodeBinary(): File = File(rootfsDir(), OPENCODE_RELATIVE_PATH)

    // --- startServer -------------------------------------------------------
    // arg: {port, env:{K1:V1,...}, workDir}
    // Menjalankan: proot -0 -R <rootfs> -b <workDir>:/work /bin/opencode serve
    //              --port <port> --hostname 127.0.0.1
    //
    // Audit 2026-12-08 (akar server mati di device, K1+K8):
    //  A. HOME=/root harus WRITABLE DI DALAM ROOTFS — proot -0 memetakan
    //     /root → rootfs/root; bila tidak ada, opencode exit-1 seketika
    //     (PlatformError mkdir $HOME/.local/share/opencode/log) → mkdirs()
    //     sebelum start + env HOME=/root.
    //  C. balasan menunggu READY: poll /api/info (30×700ms, timeout ~21 dtk)
    //     dengan Basic auth; sukses = 200. Bila password belum terparse dan
    //     /api/info balas 401, server dianggap hidup — lanjut menunggu
    //     password; timeout → ok=false + tail server.log.
    //  E. stderr ikut disalurkan ke server.log (diagnosis exit PlatformError).
    private fun startServer(arg: Any?, result: MethodChannel.Result) {
        val t0 = System.currentTimeMillis()
        try {
            val args = toJsonObject(arg)
            val port = args.optInt("port", DEFAULT_SERVER_PORT)
            if (port <= 0 || port > 65535) throw IllegalArgumentException("port tidak valid: $port")
            val workDirPath = args.optString("workDir")
            val envJson = args.optJSONObject("env") ?: JSONObject()

            val total = 9 // jumlah tahap boot (B1)

            // S3: mode langsung di-reset tiap boot — diag (tahap 6) yang
            // memutus ulang (proot bisa jalan lagi setelah ROM/kernel
            // berubah; jangan kunci perangkat di mode terbatas lama).
            directMode = false

            // C4/K4: kunci start/stop — tanpa ini startServer yang sedang
            // berjalan bisa menyalakan server BARU setelah pengguna menekan
            // Hentikan (stop paralel), atau dua start bersamaan melahirkan
            // dua proot berebut port. Diag (tahap 6, bisa ~20 dtk) tetap
            // di dalam kunci supaya pemenang varian konsisten.
            synchronized(startStopLock) {

            // ---- (1/9) pra-kondisi: libproot + rootfs + opencode --------
            // S3: libproot hanya WAJIB untuk jalur proot; mode langsung
            // (fallback SIGSYS) tidak memakainya — boot diizinkan tanpa.
            bootLine(1, total, "periksa libproot.so", t0,
                if (prootBinary() != null) "OK" else "INFO",
                if (prootBinary() == null)
                    "tidak ada di nativeLibraryDir — hanya dipakai jalur proot"
                else null)
            val rootfs = rootfsDir()
            val opencode = opencodeBinary()
            val ocOk = opencode.exists() && opencode.canExecute()
            bootLine(1, total, "periksa rootfs+opencode", t0,
                if (ocOk) "OK" else "FAIL",
                if (ocOk) null else if (!opencode.exists())
                    "rootfs/opencode belum terpasang — panggil installRootfs dulu"
                else "bin/opencode tidak exec")
            if (!ocOk) {
                throw IllegalStateException("rootfs/opencode belum terpasang — panggil installRootfs dulu")
            }
            val workDir = if (workDirPath.isEmpty()) context.filesDir else File(workDirPath)
            if (!workDir.isDirectory) throw IllegalArgumentException("workDir tidak ada: $workDir")

            // K1(b): snapshot arg untuk watcher restart (bug D).
            lastEnv = JSONObject(envJson.toString())
            lastWorkDir = workDir

            // ---- (2/9) auto-fix pra-start (B4) -------------------------
            val fixes = autoFixIfNeeded()
            bootLine(2, total, "auto-fix lingkungan", t0,
                if (fixes.isEmpty()) "OK (bersih)" else "FIX",
                if (fixes.isEmpty()) null else fixes.joinToString("; "))
            for (f in fixes) {
                Log.i(TAG, "BOOT autofix: $f")
                emitProgress("booting", (2 * 100) / total, "auto-fix: $f")
            }

            // ---- (3/9) bersih-bersih proses lama + port ----------------
            stopInternal(killForcibly = true)
            val free = waitUntilPortFree(port)
            bootLine(3, total, "hentikan proses lama / bebaskan port $port", t0,
                if (free) "OK" else "WARN",
                if (!free) "port masih sibuk — lanjut memulai (bind mungkin gagal)" else null)
            if (!free) lastDetail = "port $port masih sibuk pra-start"

            // ---- (4/9) guard port penyusup (K8) -------------------------
            // S2: dulu langkah ini tanpa bootLine → nomor lompat 3→5.
            // Guard melempar bila ada penyusup (baris FAIL tampil lewat
            // tangkapan galat boot); bila bersih tampilkan OK.
            bootLine(4, total, "periksa pemakai port $port", t0,
                if (isPortOpen(port)) "FAIL" else "OK",
                if (isPortOpen(port)) "port dipakai proses lain — lihat galat di bawah" else null)
            guardPortOccupied(port)

            // ---- (5/9) siapkan HOME writable (K1a) ----------------------
            val homeInRootfs = File(rootfs, "root")
            val homeOk = homeInRootfs.isDirectory || homeInRootfs.mkdirs()
            bootLine(5, total, "siapkan HOME /root di rootfs", t0,
                if (homeOk) "OK" else "FAIL",
                if (!homeOk) "tidak bisa membuat ${homeInRootfs.path} — opencode akan exit-1 di mkdir" else null)

            // ---- (6/9) diag bisect + matriks varian (B2/C1) ------------
            val diag = diagSteps()
            val prootShOk = diag.any { it.contains("/bin/sh OK") }
            for (d in diag) bootLine(6, total, "diagnostik", t0, "INFO", d)
            if (!prootShOk) {
                // S3: diag bisa saja memutus mode langsung (fallback tanpa
                // proot) — baris "fallback TANPA PROOT … → mode terbatas
                // dipakai" di atas; boot LANJUT di mode itu.
                if (!directMode) {
                    // SEMUA varian proot gagal dan fallback juga gagal —
                    // akar masalah pasti; tampilkan baris galat varian
                    // pertama (exit+stderr) ke pengguna.
                    // J3: bila ada SIGSYS(159), pesan utamanya adalah blok
                    // kernel/ROM — supaya pengguna tahu ini bukan bug instalasi.
                    val firstFail = diag.firstOrNull { it.contains("GAGAL") || it.contains("TIMEOUT") }
                        ?: "tidak diketahui"
                    val sigsys = diag.any { it.contains("exit=159") }
                    throw IllegalStateException(
                        if (sigsys) "proot diblokir kernel/ROM perangkat (SIGSYS/159): $firstFail" +
                            " — coba perangkat lain / image Google API; kirim Log bootstrap"
                        else "proot gagal menjalankan /bin/sh: $firstFail"
                    )
                }
                // directMode aktif → lanjut ke tahap 7 dengan jalur langsung.
            }
            // sh gagal pada varian pemenang tapi opencode jalan → lanjut
            // (non-fatal, catat saja).

            // ---- (7/9) mulai proses serve (varian pemenang) -----------
            // Buka server.log BARU per sesi (append dipisah tahun).
            val logFile = serverLogFile()
            val logStream = openServerLogForStart(logFile)

            // S3: dua jalur spawn — (a) proot varian pemenang (normal),
            // (b) mode langsung tanpa proot (kernel memblokir proot).
            // Varian pemenang diag menentukan "-0" fake-root + seccomp.
            // Default "-0": di dalam rootfs proses tampak sebagai root —
            // diperlukan agar `apt-get install` (syarat user: sandbox bisa
            // memasang paket apa pun untuk opencode) berjalan tanpa EPERM
            // di dpkg. Terbukti lokal: apt install gcc/git/python3/rust OK.
            val variant = prootVariant
            val cmd = if (directMode) {
                mutableListOf<String>().apply {
                    addAll(directCommandPrefix())
                    // E2E: jalur ASLI (tanpa proot tak ada translasi jalur).
                    addAll(listOf(realPathOf("/bin/opencode"), "serve",
                        "--port", port.toString(), "--hostname", LOOPBACK))
                }
            } else mutableListOf(
                prootBinary()?.absolutePath
                    ?: throw IllegalStateException("libproot.so belum ada (jalur proot)"),
            )
            if (!directMode) {
                // Flag proot HANYA untuk jalur proot — E2E: di mode langsung
                // flag -R/-b bocor ke opencode → "Unrecognized flag" fatal.
                if (variant.fakeRoot) cmd.add("-0")
                cmd.addAll(listOf(
                    "-R", rootfs.absolutePath,
                    "-b", "${workDir.absolutePath}:/work",
                    "/bin/opencode",
                    "serve",
                    "--port", port.toString(),
                    "--hostname", LOOPBACK
                ))
            }
            Log.i(TAG, "startServer: ${cmd.joinToString(" ")}")

            val pb = ProcessBuilder(cmd).apply {
                redirectErrorStream(false)
                environment().apply {
                    if (directMode) {
                        // S3: mode langsung — env jalur ASLI; /work tak
                        // ter-bind → beri jalur aslinya supaya opencode
                        // menemukan berkas kerja.
                        for ((k, v) in directEnv(workDir)) put(k, v)
                    } else {
                        put("HOME", "/root")
                        put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
                        put("TERM", "xterm-256color")
                        if (variant.noSeccomp) put("PROOT_NO_SECCOMP", "1")
                    }
                }
                // Suntik env dari arg (kredensial dsb) ke dalam proses.
                val keys = envJson.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    environment()[k] = envJson.optString(k)
                }
            }

            val p = pb.start()
            process = p
            serverPort = port
            startedAtMs = System.currentTimeMillis()
            pid = pidOf(p).toInt()
            restartCount = 0
            serverPassword = null
            serverAuth = null
            lastVersion = ""
            lastDetail = "menunggu server siap (pid $pid, port $port)"
            watcherStop.set(false)
            bootLine(7, total,
                if (directMode) "spawn opencode serve LANGSUNG tanpa proot (pid $pid)" else "spawn proot+opencode serve (pid $pid)",
                t0, "OK")

            // K1(c)/(e): salurkan stdout ke server.log + logcat — password
            // "server password XXXX" di-parse ke field (thread pembaca),
            // stderr ikut dicatat (baris PlatformError terlihat di log).
            pipeServerLog(p, logFile, logStream)

            startWatcher()

            // ---- (8/9) poll /api/info sampai siap ----------------------
            val probeStart = System.currentTimeMillis()
            val probed = pollServerReady(port, p)
            val ready = probed.second
            var version = ""
            if (ready) {
                version = queryApiInfoVersion(port)
                lastVersion = version
                lastDetail = "server siap (pid $pid, port $port)"
                // B3: server hidup → foreground service + wake lock supaya
                // tetap berjalan saat layar mati / Doze.
                // C4/K8: galat start (Android 12+ app background) tidak
                // ditelan — tampil di boot log + lastDetail supaya pengguna
                // tahu server bisa membeku saat layar mati.
                val svcErr = ServerForegroundService.start(context, "opencode v${version.ifEmpty { "siap" }} port $port")
                if (svcErr != null) {
                    bootLine(8, total, "foreground service", t0, "WARN",
                        "$svcErr — server tetap hidup tapi bisa membeku saat layar mati")
                    lastDetail = "server siap; $svcErr"
                }
            }
            bootLine(8, total, "tunggu /api/info siap", t0,
                if (ready) "OK" else "FAIL",
                if (ready) "${(System.currentTimeMillis() - probeStart) / 1000.0}s" else
                    if (!p.isAlive) "proses mati saat menunggu" else "tidak siap dalam ${(SERVER_START_POLL_ROUNDS * SERVER_START_POLL_DELAY_MS) / 1000} dtk")

            // ---- (9/9) selesai / auto-fix ulang (B4) --------------------
            if (!ready) {
                // Sebab asli dari server.log — tampilkan barisnya langsung
                // ke boot log supaya pengguna tidak perlu adb logcat.
                val tail = serverLogTailLines(8)
                for (l in tail) bootLine(9, total, "baris server.log", t0, "INFO", l)
                val alreadyFixed = fixes.isNotEmpty()
                if (!alreadyFixed) {
                    // Auto-fix percobaan kedua: jalankan perbaikan penuh lalu
                    // start ulang SATU kali (jangan melingkar).
                    bootLine(9, total, "auto-fix ulang (repairEnvironment) + start ulang", t0, "FIX")
                    val repairActions = autoFixIfNeeded()
                    for (a in repairActions) bootLine(9, total, "perbaikan", t0, "FIX", a)
                    if (repairActions.isNotEmpty()) {
                        bootLine(9, total, "mulai ulang sekali", t0, "RETRY")
                        result.successJson(JSONObject()
                            .put("ok", false)
                            .put("retry", true)
                            .put("error", "coba mulai ulang sekali lagi setelah perbaikan")
                            .put("actions", org.json.JSONArray(repairActions)))
                        return
                    }
                }
            }
            if (ready) bootLine(9, total, "BOOT selesai — server opencode siap", t0, "OK")
            result.successJson(JSONObject()
                .put("ok", ready)
                .put("pid", pid)
                .put("port", port)
                .put("ready", ready)
                .put("version", version)
                .put("upMs", System.currentTimeMillis() - probeStart)
                .apply {
                    if (!ready) {
                        put("error", "server belum siap setelah 21 dtk / tidak siap dalam 20 dtk (cek server.log)")
                        put("tail", serverLogTailLines(SERVER_LOG_TAIL_LINES).joinToString("\n"))
                    }
                })
            } // synchronized(startStopLock)
        } catch (t: Throwable) {
            Log.e(TAG, "startServer gagal", t)
            bootLine(9, 9, "BOOT GAGAL", t0, "FAIL", t.message ?: t.javaClass.simpleName)
            lastDetail = "start gagal: ${t.message ?: t.javaClass.simpleName}"
            result.successJson(okError(t))
        }
    }

    /**
     * K1: thread pembaca stdout+stderr server — tiap baris ditulis ke
     * server.log (filesDir/runtime/server.log) DAN logcat; baris yang
     * memuat "server password <PWD>" di-parse ke field [serverPassword]
     * (tidak pernah dikirim ke Dart) + hitung Basic auth "opencode:<pwd>".
     * Stderr dipisah thread sendiri (log opencode-err: prefix).
     */
    private fun pipeServerLog(p: Process, logFile: File, logStream: FileOutputStream?) {
        // C4/K10: jalur stdout TIDAK lagi memakai stream shared logStream —
        // trimServerLog menulis ulang setengah file sementara stream shared
        // menulis di offset LAMA (sparse NUL hole, log rusak justru saat
        // dibutuhkan diagnosa). Kedua jalur kini append-per-baris di bawah
        // serverLogLock (idem jalur stderr); logStream ditutup saja.
        try { logStream?.close() } catch (_: Throwable) {}
        executor.execute {
            try {
                p.inputStream.bufferedReader().forEachLine { line ->
                    appendServerLogLine(logFile, null, line)
                    Log.i(TAG, "opencode: $line")
                    parseServerPassword(line)
                }
            } catch (ignored: Throwable) {
            }
        }
        executor.execute {
            try {
                p.errorStream.bufferedReader().forEachLine { line ->
                    appendServerLogLine(logFile, null, line)
                    Log.w(TAG, "opencode-err: $line")
                }
            } catch (ignored: Throwable) {
            }
        }
    }

    /** Buka server.log baru untuk sesi (truncate; sesi lama diganti). */
    private fun openServerLogForStart(logFile: File): FileOutputStream? = try {
        val dir = logFile.parentFile
        if ((dir == null || !dir.isDirectory) && (dir?.mkdirs() != true)) null
        else FileOutputStream(logFile, false).apply { write("--- sesi baru ---\n".toByteArray()) }
    } catch (t: Throwable) {
        Log.w(TAG, "gagal membuka server.log: ${t.message}")
        null
    }

    /** Tulis satu baris ke server.log (sinkap kapasitas — 128 KB terakhir). */
    private fun appendServerLogLine(logFile: File, shared: FileOutputStream?, line: String) {
        try {
            synchronized(serverLogLock) {
                if (shared != null) {
                    shared.write((line + "\n").toByteArray())
                    shared.flush()
                } else {
                    logFile.parentFile?.mkdirs()
                    java.io.FileOutputStream(logFile, true).use {
                        it.write((line + "\n").toByteArray())
                    }
                }
                trimServerLog(logFile)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "gagal tulis server.log: ${t.message}")
        }
    }

    /** Jaga server.log < 256 KB (buang separuh awal) — log panjang tak berguna. */
    private fun trimServerLog(logFile: File) {
        try {
            if (logFile.length() > 256 * 1024L) {
                val text = logFile.readText()
                val keep = text.substring(text.length / 2)
                java.io.FileOutputStream(logFile, false).use { it.write(keep.toByteArray()) }
            }
        } catch (_: Throwable) {
        }
    }

    /**
     * K1(e): parse "server password XXXX" dari stdout — setiap baris
     * diperiksa (password bisa datang kapan pun). Password TIDAK pernah
     * dikirim ke Dart; hanya jadi Basic auth internal.
     */
    private fun parseServerPassword(line: String) {
        if (serverPassword != null) return
        val m = serverPasswordRegex.find(line) ?: return
        serverPassword = m.groupValues[1]
        serverAuth = "Basic " + java.util.Base64.getEncoder()
            .encodeToString("opencode:${serverPassword}".toByteArray())
        Log.i(TAG, "server password terbaca dari stdout (disimpan internal)")
    }

    /**
     * K1(c): poll /api/info 30×700ms (~21 dtk) dengan Basic auth.
     * - 200 + version → READY (sukses).
     * - 401 dengan password di tangan: tak mungkin (kita punya password);
     *   berarti server lain / restart password baru → tetap menunggu.
     * - password belum terparse (null) → koneksi ditolak/401 → menunggu
     *   (stdout password datang di baris pertama, biasanya seketika).
     * - proses mati lebih dulu → langsung gagal.
     * @return Pair(waktuMs, ready) — 200 OK → true.
     */
    private fun pollServerReady(port: Int, p: Process): Pair<Long, Boolean> {
        val start = System.currentTimeMillis()
        // C4/K8: batas waktu nyata — 30 ronde bisa jadi ~80 dtk bila tiap
        // fetch menyentuh connect/read timeout (2+2 dtk) padahal pesan
        // klaim 21 dtk. Hentikan pada 21 dtk dinding.
        val deadline = start + SERVER_START_POLL_ROUNDS * SERVER_START_POLL_DELAY_MS
        var lastCode = -1
        var round = 0
        while (System.currentTimeMillis() < deadline) {
            round++
            if (p.isAlive.not()) {
                // Jangan timpa kesimpulan watcher ("mati permanen" /
                // "restart #N") — poll kalah cepat dari watcher crash-loop.
                if (!lastDetail.contains("mati permanen") && !lastDetail.contains("restart #")) {
                    lastDetail = "proses server mati saat menunggu siap (round $round) — cek server.log"
                }
                return Pair(System.currentTimeMillis() - start, false)
            }
            val code = try { fetchApiInfo(port) } catch (t: Throwable) { -1 }
            lastCode = code
            if (code == 200) {
                return Pair(System.currentTimeMillis() - start, true)
            }
            if (code == 401 && serverPassword == null) {
                // Server HIDUP tapi password belum terparse (stdout lambat) —
                // tunggu pembaca stdout; jangan hitung sebagai mati.
                Log.d(TAG, "poll round $round: 401 password belum terparse — lanjut tunggu")
            }
            Thread.sleep(SERVER_START_POLL_DELAY_MS)
        }
        // C4/K8: sebab spesifik bila masih 401 sampai batas — password
        // server tidak pernah terbaca dari stdout (baris format berubah?).
        if (lastCode == 401 && serverPassword == null) {
            lastDetail = "server hidup tapi password tidak terbaca dari stdout (401) — cek server.log"
        }
        return Pair(System.currentTimeMillis() - start, false)
    }

    /** GET /api/info dengan Basic auth (bila password sudah ada). */
    private fun fetchApiInfo(port: Int): Int {
        val c = newConnection("http://$LOOPBACK:$port/api/info")
        return try {
            c.connectTimeout = 2_000
            c.readTimeout = 2_000
            c.requestMethod = "GET"
            serverAuth?.let { c.setRequestProperty("Authorization", it) }
            val code = c.responseCode
            c.disconnect()
            code
        } catch (t: Throwable) {
            -1
        }
    }

    /** GET /api/info dengan Basic auth → parse "version" ("" bila gagal). */
    private fun queryApiInfoVersion(port: Int): String {
        val c = newConnection("http://$LOOPBACK:$port/api/info")
        return try {
            c.connectTimeout = 2_000
            c.readTimeout = 2_000
            c.requestMethod = "GET"
            serverAuth?.let { c.setRequestProperty("Authorization", it) }
            if (c.responseCode != 200) {
                c.disconnect()
                return ""
            }
            val body = readBody(c)
            try { JSONObject(body).optString("version", "") } catch (_: Throwable) { "" }
        } catch (t: Throwable) {
            ""
        }
    }

    /**
     * K8: port dipakai proses lain (server opencode lain / proot orphan) →
     * Tolak start dengan pesan jelas. Connect sukses = ada listener; bila
     * /api/info balas 200/TLS-anomali → server opencode lain memegangnya.
     * Proses milik KITA sendiri tidak dihitung (stopInternal membunuhnya).
     */
    private fun guardPortOccupied(port: Int) {
        if (isPortOpen(port)) {
            throw IllegalStateException(
                "port $port dipakai proses lain (server lain / proot orphan) — " +
                    "panggil repairEnvironment atau stopServer dulu",
            )
        }
    }

    /** TCP connect kecil: true bila ada listener aktif di port. */
    private fun isPortOpen(port: Int): Boolean = try {
        java.net.Socket().use { s ->
            s.connect(java.net.InetSocketAddress(LOOPBACK, port), 400)
            true
        }
    } catch (t: Throwable) {
        false
    }

    /**
     * K4: tunggu port bebas (500ms×10) — SIGKILL ke process group butuh
     * waktu sebelum kernel melepas bind. Gagal → false (pemanggil memutuskan).
     */
    private fun waitUntilPortFree(port: Int): Boolean {
        for (i in 0 until 10) {
            if (!isPortOpen(port)) return true
            Thread.sleep(500)
        }
        return !isPortOpen(port)
    }

    /** server.log path — filesDir/runtime/server.log (K6/K1). */
    private fun serverLogFile(): File =
        File(File(context.filesDir, SERVER_LOG_DIR_NAME), SERVER_LOG_NAME)

    /** Baca N baris terakhir server.log (K6 + balasan timeout start). */
    private fun serverLogTailLines(n: Int): List<String> {
        return try {
            val f = serverLogFile()
            if (!f.isFile) emptyList()
            else f.readLines().filter { it.isNotBlank() && it != "--- sesi baru ---" }.takeLast(n)
        } catch (_: Throwable) {
            emptyList()
        }
    }

    /**
     * Awasi proses; jika mati tak disengaja, restart otomatis maks 3x.
     *
     * K3 (bug D + E): restart kini MENYUNTIK ULANG env+workDir ASLI
     * ([lastEnv]/[lastWorkDir] — kredensial dipertahankan), pesan restart
     * ditulis ke [lastDetail] + emitProgress (event terlihat UI), dan saat
     * restart maksimum tercapai status jujur "mati permanen — lihat Log
     * server" (bukan diam saja).
     */
    private fun startWatcher() {
        val myGeneration = generation.incrementAndGet()
        Thread({
            while (!watcherStop.get()) {
                val p = process ?: return@Thread
                try {
                    p.waitFor()
                } catch (ignored: Throwable) {
                }
                if (watcherStop.get()) return@Thread
                if (generation.get() != myGeneration) return@Thread
                // mati tak disengaja (bukan dari stopServer)
                if (restartCount < MAX_AUTO_RESTARTS) {
                    restartCount++
                    val msg = "server mati tak disengaja — restart #$restartCount/$MAX_AUTO_RESTARTS"
                    Log.w(TAG, msg)
                    lastDetail = msg
                    emitProgress("booting", 0, msg)
                    try {
                        // K3: re-inject env + workDir ASLI — versi lama hanya
                        // PROOT_NO_SECCOMP + PATH sehingga kredensial hilang
                        // setelah restart otomatis.
                        val workDir = lastWorkDir ?: context.filesDir
                        // C1: pakai varian pemenang diag (fake-root/seccomp)
                        // — sama dengan startServer supaya restart tidak
                        // jatuh ke varian yang gagal di perangkat.
                        // S3: directMode → jalur langsung (loader, tanpa
                        // proot) — konsisten dengan startServer.
                        val variant = prootVariant
                        val cmd = if (directMode) {
                            mutableListOf<String>().apply {
                                addAll(directCommandPrefix())
                                // E2E: jalur ASLI (tanpa proot tak ada translasi).
                                addAll(listOf(realPathOf("/bin/opencode"), "serve",
                                    "--port", serverPort.toString(),
                                    "--hostname", LOOPBACK))
                            }
                        } else mutableListOf(
                            prootBinary()?.absolutePath ?: return@Thread,
                        )
                        if (!directMode) {
                            // E2E: flag proot hanya jalur proot (bocor
                            // otherwise → "Unrecognized flag" fatal).
                            if (variant.fakeRoot) cmd.add("-0")
                            cmd.addAll(listOf(
                                "-R", rootfsDir().absolutePath,
                                "-b", "${workDir.absolutePath}:/work",
                                "/bin/opencode", "serve",
                                "--port", serverPort.toString(),
                                "--hostname", LOOPBACK
                            ))
                        }
                        val pb = ProcessBuilder(cmd)
                        pb.environment().apply {
                            if (directMode) {
                                for ((k, v) in directEnv(workDir)) put(k, v)
                            } else {
                                put("HOME", "/root")
                                put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
                                put("TERM", "xterm-256color")
                                if (variant.noSeccomp) put("PROOT_NO_SECCOMP", "1")
                            }
                            val keys = lastEnv.keys()
                            while (keys.hasNext()) {
                                val k = keys.next()
                                put(k, lastEnv.optString(k))
                            }
                        }
                        // K1(a): pastikan /root di rootfs masih ada (bisa
                        // terhapus saat apt upgrade membersihkan home).
                        val homeInRootfs = File(rootfsDir(), "root")
                        if (!homeInRootfs.isDirectory) homeInRootfs.mkdirs()
                        val logFile = serverLogFile()
                        val logStream = openServerLogAppend(logFile)
                        // C4/K5: re-cek generation/watcherStop tepat sebelum
                        // spawn — stopInternal yang berjalan sesaat setelah cek
                        // awal bisa lolos; tanpa ini watcher lama men-spawn
                        // proot BARU setelah stop → dua server bersamaan.
                        if (watcherStop.get() || generation.get() != myGeneration) {
                            logStream?.close()
                            return@Thread
                        }
                        val p2 = pb.start()
                        process = p2
                        pid = pidOf(p2).toInt()
                        startedAtMs = System.currentTimeMillis()
                        // Password sesi baru bisa berbeda — reset supaya pembaca
                        // stdout mem-parse ulang (bukan pakai password basi).
                        serverPassword = null
                        serverAuth = null
                        lastVersion = ""
                        lastDetail = "server dinyalakan ulang (pid $pid) — restart #$restartCount"
                        emitProgress("booting", 50, lastDetail)
                        pipeServerLog(p2, logFile, logStream)
                    } catch (t: Throwable) {
                        Log.e(TAG, "restart gagal", t)
                        lastDetail = "restart gagal: ${t.message ?: t.javaClass.simpleName}"
                        emitProgress("booting", 0, "restart gagal: ${t.message}")
                        return@Thread
                    }
                } else {
                    Log.e(TAG, "restart maksimum tercapai ($MAX_AUTO_RESTARTS) — berhenti")
                    lastDetail = "server mati permanen — lihat Log server (restart maksimum tercapai)"
                    emitProgress("booting", 0, "server mati permanen — lihat Log server")
                    return@Thread
                }
            }
        }, "oagents-watcher").apply {
            isDaemon = true
            start()
        }
    }

    /** Buka server.log mode APPEND (restart dalam sesi yang sama). */
    private fun openServerLogAppend(logFile: File): FileOutputStream? = try {
        val dir = logFile.parentFile
        if ((dir == null || !dir.isDirectory) && (dir?.mkdirs() != true)) null
        else FileOutputStream(logFile, true).apply { write("--- restart ---\n".toByteArray()) }
    } catch (t: Throwable) {
        Log.w(TAG, "gagal membuka server.log (append): ${t.message}")
        null
    }
    // --- stopServer ---------------------------------------------------------
    private fun stopInternal(killForcibly: Boolean) {
        // C4/K4: dipanggil dari startServer (pra-start bersih-bersih) dan
        // stopServer — kunci sama supaya tidak balapan dengan watcher
        // restart yang sedang men-spawn proses baru.
        synchronized(startStopLock) {
            watcherStop.set(true)
            generation.incrementAndGet() // membatalkan watcher lama
            val p = process
            process = null
            if (p != null) {
                try {
                    // Destroy process tree: proot + anak-anaknya.
                    // Android tidak punya Process.destroyForcibly untuk tree, jadi
                    // SIGKILL group via kill -9 -PID bila tersedia, lalu destroy().
                    // K4 (audit 2026-12-07): pidOf = -1 di Android <14 —
                    // "kill -TERM --1" memberi sinyal ke SEMUA proses UID
                    // aplikasi termasuk app sendiri (exit mendadak saat
                    // Hentikan/Mulai). Shell-kill hanya bila pid valid; fallback
                    // destroy() ke child selalu berjalan.
                    val pidToKill = pidOf(p)
                    if (pidToKill > 0) {
                        try {
                            val killer = ProcessBuilder("sh", "-c", "kill -TERM -${pidToKill} 2>/dev/null || kill -TERM ${pidToKill}")
                                .start()
                            killer.waitFor(5, TimeUnit.SECONDS)
                        } catch (ignored: Throwable) {
                        }
                        Thread.sleep(300)
                    }
                    if (p.isAlive) {
                        if (killForcibly && pidToKill > 0) {
                            try {
                                ProcessBuilder("sh", "-c", "kill -9 -${pidToKill} 2>/dev/null || kill -9 ${pidToKill}").start()
                            } catch (ignored: Throwable) {
                            }
                        }
                        p.destroy()
                    }
                    p.waitFor(3, TimeUnit.SECONDS)
                    if (p.isAlive) {
                        p.destroyForcibly()
                        p.waitFor(2, TimeUnit.SECONDS)
                    }
                } catch (t: Throwable) {
                    Log.w(TAG, "stopServer cleanup: ${t.message}")
                }
            }
        }
    }

    private fun stopServer(result: MethodChannel.Result) {
        try {
            stopInternal(killForcibly = true)
            serverPort = -1
            pid = -1
            startedAtMs = 0L
            lastDetail = "server dihentikan oleh pengguna"
            // B3: server berhenti → lepaskan foreground service + wake lock.
            ServerForegroundService.stop(context)
            result.successJson(ok())
        } catch (t: Throwable) {
            result.successJson(okError(t))
        }
    }

    // --- serverStatus -------------------------------------------------------
    // K2 (bug B + uptime '-' + kartu vs log kontradiksi):
    //  - healthcheck /api/info kini MENYERTAKAN Basic auth → 200 = healthy
    //    (versi lama selalu 401 → "Tidak berjalan" padahal server hidup).
    //  - alive dipisah dari healthy: alive = proses hidup; running = alive
    //    (kartu jujur); version sticky dari /api/info terakhir.
    //  - 401 berarti server HIDUP tapi password belum terparse/auth salah —
    //    perlakukan alive=true healthy=false (bukan mati).
    private fun serverStatus(result: MethodChannel.Result) {
        try {
            val p = process
            val alive = p != null && p.isAlive
            var healthy = false
            var version = ""
            if (alive && serverPort > 0) {
                val code = try { fetchApiInfo(serverPort) } catch (t: Throwable) { -1 }
                if (code == 200) {
                    healthy = true
                    version = queryApiInfoVersion(serverPort)
                    if (version.isNotEmpty()) lastVersion = version
                } else if (code == 401 && serverPassword == null) {
                    // Server hidup, password belum terparse (stdout lambat) —
                    // bukan mati; tetap alive, belum healthy.
                    Log.d(TAG, "healthcheck 401 — password belum terparse")
                }
            }
            if (version.isEmpty()) version = lastVersion
            result.successJson(JSONObject()
                .put("running", alive)
                .put("alive", alive)
                .put("healthy", healthy)
                .put("pid", if (alive) pid else -1)
                .put("port", if (serverPort > 0) serverPort else -1)
                .put("upMs", if (alive && startedAtMs > 0) System.currentTimeMillis() - startedAtMs else 0)
                .put("version", version)
                .put("lastDetail", lastDetail)
                .put("restarts", restartCount))
        } catch (t: Throwable) {
            result.successJson(okError(t))
        }
    }

    // --- repairEnvironment (K5) ---------------------------------------------
    // (a) proot orphan (app-kill OS meninggalkan proses memegang port 4096):
    //     scan /proc/*/cmdline mencari "libproot.so" + PID != proses kita →
    //     kill -9. Kita tidak bisa membaca nativeLibraryDir dari luar, jadi
    //     cocokkan path biner yang memuat nama libproot.so saja.
    // (b) integritas komponen rootfs: bin/sh & bin/opencode executable;
    //     usr/local/bin/python3 symlink utuh (target python3.12) — buat ulang
    //     bila rusak; marker versi (agent-browser.version / python3.version)
    //     yang menunjuk biner hilang → HAPUS marker (status jujur), bukan
    //     biarkan rootfsStatus berbohong "terpasang".
    // Balas {ok, actions:[...daftar string...]}; tiap aksi memancarkan
    // EventChannel progress "repair".
    private fun repairEnvironment(result: MethodChannel.Result) {
        try {
            val rootfs = rootfsDir()
            if (!rootfs.isDirectory) {
                throw IllegalStateException("rootfs belum ada — gunakan Impor/Pasang")
            }
            val actions = mutableListOf<String>()
            emitProgress("repair", 0, "memeriksa lingkungan runtime")

            // (a) bunuh proot orphan yang memegang port server default.
            actions.addAll(killOrphanProot())

            // (b) integritas komponen.
            val sh = File(rootfs, "bin/sh")
            if (sh.isFile && !sh.canExecute()) {
                if (sh.setExecutable(true, false)) {
                    actions.add("chmod +x bin/sh")
                    emitProgress("repair", 25, "chmod +x bin/sh")
                }
            }
            val opencode = File(rootfs, OPENCODE_RELATIVE_PATH)
            if (opencode.isFile && !opencode.canExecute()) {
                if (opencode.setExecutable(true, false)) {
                    actions.add("chmod +x bin/opencode")
                    emitProgress("repair", 50, "chmod +x bin/opencode")
                }
            }

            // python3: marker ada → symlink+target harus utuh.
            val py3Marker = File(rootfs, "python3.version")
            val py3 = File(rootfs, "usr/local/bin/python3")
            if (py3Marker.isFile) {
                val targetOk = py3.exists() && py3.canExecute()
                if (!targetOk) {
                    // Symlink rusak/hilang — cek target python3.12 utuh.
                    val py312 = File(rootfs, "usr/local/bin/python3.12")
                    if (py312.isFile && py312.canExecute()) {
                        // Buat ulang symlink python3 → python3.12.
                        try { py3.delete() } catch (_: Throwable) {}
                        try {
                            java.nio.file.Files.createSymbolicLink(
                                py3.toPath(),
                                java.nio.file.Paths.get("python3.12"),
                            )
                            actions.add("buat ulang symlink usr/local/bin/python3 → python3.12")
                            emitProgress("repair", 65, "buat ulang symlink python3")
                        } catch (t: Throwable) {
                            actions.add("gagal buat ulang symlink usr/local/bin/python3: ${t.message}")
                        }
                    } else {
                        // Target hilang total — marker bohong; hapus.
                        if (py3Marker.delete()) {
                            actions.add("hapus marker python3.version (biner hilang)")
                            emitProgress("repair", 65, "hapus marker python3.version (biner hilang)")
                        }
                    }
                }
            }

            // agent-browser: marker ada → biner harus utuh.
            val abMarker = File(rootfs, "agent-browser.version")
            val abBin = File(rootfs, "bin/agent-browser")
            if (abMarker.isFile && !abBin.isFile) {
                if (abMarker.delete()) {
                    actions.add("hapus marker agent-browser.version (biner hilang)")
                    emitProgress("repair", 80, "hapus marker agent-browser.version (biner hilang)")
                }
            }
            if (abBin.isFile && !abBin.canExecute() && abMarker.isFile) {
                if (abBin.setExecutable(true, false)) {
                    actions.add("chmod +x bin/agent-browser")
                    emitProgress("repair", 85, "chmod +x bin/agent-browser")
                }
            }

            // /root home (K1a) — pastikan masih ada (mkdirs idempotent).
            val homeRoot = File(rootfs, "root")
            if (!homeRoot.isDirectory && homeRoot.mkdirs()) {
                actions.add("buat ulang direktori root (HOME)")
                emitProgress("repair", 90, "buat ulang direktori root (HOME)")
            }

            emitProgress("repair", 100, "selesai: ${actions.size} perbaikan")
            // rootfsStatus pasca-perbaikan — Dart mendapat status JUJUR
            // (marker stale sudah dihapus) dalam satu balasan.
            result.successJson(JSONObject()
                .put("ok", true)
                .put("actions", org.json.JSONArray(actions))
                .put("installed", rootfsStatus()))
        } catch (t: Throwable) {
            Log.e(TAG, "repairEnvironment gagal", t)
            result.successJson(okError(t))
        }
    }

    /**
     * K5(a): scan direktori /proc (file "cmdline" tiap PID), kumpulkan PID
     * yang cmdline-nya memuat "libproot.so" (proot berjalan dari
     * nativeLibraryDir app kita; app sendiri tidak memuat string itu di
     * cmdline-nya). Skip proses milik handle ini (pid field) supaya repair
     * saat server hidup tidak bunuh diri sendiri. Return daftar string aksi
     * "orphan pid=X dibunuh".
     */
    private fun killOrphanProot(): List<String> {
        val actions = mutableListOf<String>()
        val procDir = File("/proc")
        val dirs = procDir.listFiles() ?: return actions
        val ownPid = pid
        // C4/K9: proot milik execInRootfs yang sedang berjalan (mis. apt-get
        // install panjang) TIDAK boleh dibunuh — rootfs bisa korup
        // setengah-install. Simpan pid mereka saat spawn (execInRootfs).
        for (d in dirs) {
            val pidStr = d.name
            if (!pidStr.all { it.isDigit() } || pidStr.isEmpty()) continue
            val pidInt = try { pidStr.toInt() } catch (_: Throwable) { continue }
            if (pidInt <= 0 || pidInt == ownPid) continue
            if (execPids.contains(pidInt)) continue
            val cmdline = try {
                String(java.nio.file.Files.readAllBytes(File(d, "cmdline").toPath()), Charsets.UTF_8)
            } catch (_: Throwable) {
                continue
            }
            if (cmdline.contains("libproot.so")) {
                var killed = false
                // Coba kill biner (ada di PATH) → fallback android.os.Process.
                try {
                    ProcessBuilder("sh", "-c", "kill -9 $pidInt 2>/dev/null").start().waitFor(2, TimeUnit.SECONDS)
                    killed = true
                } catch (_: Throwable) {
                }
                if (!killed) {
                    try {
                        android.os.Process.sendSignal(pidInt, 9)
                        killed = true
                    } catch (_: Throwable) {
                    }
                }
                if (killed) {
                    actions.add("orphan pid=$pidInt dibunuh (libproot.so)")
                    emitProgress("repair", 10, "orphan proot pid=$pidInt dibunuh")
                }
            }
        }
        return actions
    }

    // --- serverLogTail (K6) -------------------------------------------------
    // Baca 100 baris terakhir server.log → {ok, lines:[...]} — dipakai UI
    // Log server (diagnosa kegagalan start tanpa adb logcat).
    private fun serverLogTail(result: MethodChannel.Result) {
        try {
            val lines = serverLogTailLines(SERVER_LOG_TAIL_LINES)
            result.successJson(JSONObject()
                .put("ok", true)
                .put("lines", org.json.JSONArray(lines)))
        } catch (t: Throwable) {
            result.successJson(okError(t))
        }
    }

    // --- execInRootfs -------------------------------------------------------
    // arg: {cmd, timeoutMs}
    private fun execInRootfs(arg: Any?, result: MethodChannel.Result) {
        try {
            val args = toJsonObject(arg)
            val cmd = args.optString("cmd")
            if (cmd.isEmpty()) throw IllegalArgumentException("cmd kosong")
            val timeoutMs = args.optLong("timeoutMs", 60_000L)

            // S3: directMode → jalur langsung (loader rootfs, tanpa proot).
            // Catatan: tanpa fake-root, perintah ber-privilege (apt-get
            // install) TIDAK akan jalan — batas mode terbatas.
            val variant = prootVariant
            val argv: MutableList<String>
            val pb: ProcessBuilder = if (directMode) {
                argv = mutableListOf<String>().apply {
                    addAll(directCommandPrefix())
                    // E2E: jalur ASLI (tanpa proot tak ada translasi jalur).
                    addAll(listOf(realPathOf("/bin/sh"), "-c", cmd))
                }
                ProcessBuilder(argv).apply {
                    environment().apply {
                        for ((k, v) in directEnv(null)) put(k, v)
                    }
                }
            } else {
                val proot = prootBinary()
                    ?: throw IllegalStateException("libproot.so belum ada (build CI build-proot)")
                // C1: varian pemenang diag — "-0" fake-root hanya bila varian
                // itu yang hidup di perangkat (agar perintah ber-privilege
                // seperti apt-get install tetap bisa jalan bila memungkinkan).
                argv = mutableListOf(proot.absolutePath)
                if (variant.fakeRoot) argv.add("-0")
                argv.addAll(listOf(
                    "-R", rootfsDir().absolutePath,
                    "-b", "${context.filesDir.absolutePath}:/work",
                    "/bin/sh", "-c", cmd
                ))
                ProcessBuilder(argv).apply {
                    environment().apply {
                        put("HOME", "/root")
                        put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
                        if (variant.noSeccomp) put("PROOT_NO_SECCOMP", "1")
                    }
                }
            }

            val p = pb.start()
            // C4/K9: catat pid exec supaya killOrphanProot tidak membunuh
            // perintah panjang (apt-get) yang sedang berjalan.
            val execPid = pidOf(p).toInt()
            if (execPid > 0) execPids.add(execPid)
            val stdout = StringBuilder()
            val stderr = StringBuilder()
            val tOut = executor.submit {
                p.inputStream.bufferedReader().forEachLine { stdout.appendLine(it) }
            }
            val tErr = executor.submit {
                p.errorStream.bufferedReader().forEachLine { stderr.appendLine(it) }
            }
            try {
                var finished = false
                val watcherF = executor.submit(Callable<Boolean> {
                    try {
                        p.waitFor()
                        true
                    } catch (t: Throwable) {
                        false
                    }
                })
                finished = try {
                    watcherF.get(timeoutMs, TimeUnit.MILLISECONDS)
                } catch (t: TimeoutException) {
                    false
                }
                if (!finished) {
                    p.destroyForcibly()
                    // C4/K6: SIGKILL butuh beberapa ms sampai EOF — tunggu
                    // pembaca selesai dulu (maks 5 dtk) supaya StringBuilder
                    // tidak ditulis bersamaan oleh thread pembaca saat string
                    // dibangun (race → output terpotong/AIOOBE).
                    try {
                        tOut.get(5, TimeUnit.SECONDS)
                    } catch (_: Throwable) {
                    }
                    try {
                        tErr.get(5, TimeUnit.SECONDS)
                    } catch (_: Throwable) {
                    }
                    result.successJson(JSONObject()
                        .put("ok", false)
                        .put("exitCode", -1)
                        .put("stdout", stdout.toString())
                        .put("stderr", stderr.toString() + "\n[timeout setelah ${timeoutMs}ms]"))
                    return
                }
                // C4/K6: proses sudah mati → EOF dekat; drain tanpa timeout
                // ketat 2 dtk yang membuang output besar (TimeoutException dulu
                // membuat balasan ok:false padahal perintah selesai exit 0).
                try {
                    tOut.get(30, TimeUnit.SECONDS)
                } catch (_: Throwable) {
                }
                try {
                    tErr.get(30, TimeUnit.SECONDS)
                } catch (_: Throwable) {
                }
                val exitCode = try { p.exitValue() } catch (ignored: Throwable) { -1 }
                result.successJson(JSONObject()
                    .put("ok", exitCode == 0)
                    .put("exitCode", exitCode)
                    .put("stdout", stdout.toString())
                    .put("stderr", stderr.toString()))
            } finally {
                // C4/K9: lepas pid exec — selesai (apa pun hasilnya).
                if (execPid > 0) execPids.remove(execPid)
            }
        } catch (t: Throwable) {
            Log.e(TAG, "execInRootfs gagal", t)
            result.successJson(JSONObject()
                .put("ok", false)
                .put("exitCode", -1)
                .put("stdout", "")
                .put("stderr", t.message ?: t.javaClass.simpleName))
        }
    }

    // --- httpProxy ----------------------------------------------------------
    // arg: {method, path, body, headers}
    // Dipakai juga oleh HttpProxyPlugin (channel sama).
    // K7 (bug G): guard `!isServerRunning` kini balas status 503 + body JSON
    // rapi (hint tab Runtime), bukan status 0 + "server belum berjalan" mentah;
    // request ke server selalu menyuntik Authorization Basic otomatis (dari
    // password yang diparse startServer) bila pemanggil belum menyertakannya.
    fun httpProxy(arg: Any?, result: MethodChannel.Result) {
        try {
            // Map Dart (codec) kini terbaca langsung; String JSON pun masih
            // didukung — field method/path/body/headers diambil dari sini.
            val args = toJsonObject(arg)
            val method = args.optString("method", "GET").uppercase()
            val path = args.optString("path", "/")
            val body = if (args.isNull("body")) null else args.opt("body")
            val headersJson = args.optJSONObject("headers") ?: JSONObject()

            if (serverPort <= 0 || process == null || process?.isAlive != true) {
                // body = STRING JSON (kontrak ProxyResponse.body Dart) — bukan
                // Map nested, supaya Dart bisa jsonDecode langsung.
                result.successJson(JSONObject()
                    .put("status", 503)
                    .put("body", JSONObject()
                        .put("ok", false)
                        .put("error", "Server opencode tidak berjalan — tekan Mulai Server di tab Runtime.")
                        .toString()))
                return
            }

            val url = "http://$LOOPBACK:$serverPort${if (path.startsWith("/")) path else "/$path"}"
            val c = newConnection(url)
            c.connectTimeout = HTTP_TIMEOUT_MS
            // C4/D4: POST /wait adalah long-poll — read timeout 60 dtk
            // memotong sesi agent yang berjalan lama lalu Dart melaporkan
            // "Server tidak merespons" padahal server hidup dan agent masih
            // bekerja. Beri jalur khusus read timeout panjang untuk /wait.
            val isWaitPath = path.contains("/wait")
            c.readTimeout = if (isWaitPath) 10 * 60_000 else 60_000
            c.requestMethod = method
            val keys = headersJson.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                c.setRequestProperty(k, headersJson.optString(k))
            }
            // K7: suntik Authorization Basic bila pemanggil tidak menyertakan
            // (Dart lama tidak tahu password — tidak pernah dikirim ke sana).
            if (serverAuth != null) {
                val hasAuth = headersJson.keys().asSequence()
                    .any { it.equals("Authorization", ignoreCase = true) }
                if (!hasAuth) c.setRequestProperty("Authorization", serverAuth!!)
            }
            val bodyStr = when (body) {
                null -> null
                is String -> body
                else -> body.toString() // JSONObject/JSONArray dari Dart
            }
            if (bodyStr != null && method != "GET" && method != "HEAD") {
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/json")
                c.outputStream.use { it.write(bodyStr.toByteArray(Charsets.UTF_8)) }
            }
            val status = try { c.responseCode } catch (t: Throwable) { throw t }
            // Content-Length respons (untuk UI chat menampilkan ukuran
            // respons; -1 bila header tidak ada — mis. chunked/streaming).
            // Dibaca SETELAH responseCode supaya header sudah terisi.
            val contentLength = try { c.contentLengthLong } catch (_: Throwable) { -1L }
            val responseBody = readBody(c)
            c.disconnect()
            result.successJson(JSONObject()
                .put("status", status)
                .put("contentLength", contentLength)
                .put("body", responseBody))
        } catch (t: Throwable) {
            Log.e(TAG, "httpProxy gagal", t)
            // body = STRING JSON — kontrak ProxyResponse.body di Dart.
            result.successJson(JSONObject()
                .put("status", 0)
                .put("body", JSONObject()
                    .put("ok", false)
                    .put("error", t.message ?: "httpProxy gagal")
                    .toString()))
        }
    }

    // dipakai HttpProxyPlugin untuk arahkan ke handler yang sama
    fun httpProxyJson(arg: Any?): JSONObject {
        var json: JSONObject = JSONObject()
        val latch = java.util.concurrent.CountDownLatch(1)
        httpProxy(arg, object : MethodChannel.Result {
            override fun success(res: Any?) {
                // res kini JSONObject (Map di sisi Dart); String JSON lama
                // tetap ditoleransi untuk pemanggil internal lawas.
                json = toJsonObject(res)
                latch.countDown()
            }

            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                json = JSONObject().put("status", 0).put("body", errorMessage ?: errorCode)
                latch.countDown()
            }

            override fun notImplemented() {
                json = JSONObject().put("status", 0).put("body", "notImplemented")
                latch.countDown()
            }
        })
        latch.await(90, TimeUnit.SECONDS)
        return json
    }

    /** State server untuk dipakai plugin lain (mis. HttpProxyPlugin). */
    fun isServerRunning(): Boolean = process?.isAlive == true && serverPort > 0

    fun currentPort(): Int = serverPort
}
