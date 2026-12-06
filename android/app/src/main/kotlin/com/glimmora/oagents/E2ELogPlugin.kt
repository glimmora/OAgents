package com.glimmora.oagents

import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Channel logcat native untuk mode self-test (E2E_SELF_TEST=true).
 *
 * Mengapa native Log.i, bukan debugPrint Dart? Bukti run d0035ac (CI
 * 47617637372): logcat berisi NOL baris 'flutter:' — engine Flutter hanya
 * mem-forward stdout Dart ke logcat pada mode debug/profile; build RELEASE
 * (AOT) tidak mem-forward. debugPrint praktis no-op di logcat release.
 * android.util.Log.i SELALU tertulis ke logcat pada mode build apa pun.
 *
 * Dipakai SelfTestScreen untuk menulis baris hasil 'E2E: ...' sehingga CI
 * bisa membaca via `adb logcat -d -s OAgentsE2E` tanpa syarat UI idle.
 * Channel hanya untuk build self-test — tidak dipanggil di jalur produksi.
 */
class E2ELogPlugin : MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null

    fun register(flutterEngine: FlutterEngine) {
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "oagents/e2elog")
        channel?.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "log") {
            val line = call.arguments?.toString() ?: ""
            // Potong per batas Logcat (~4000 char) untuk keamanan.
            if (line.length > 3900) {
                Log.i(TAG, line.substring(0, 3900))
            } else {
                Log.i(TAG, line)
            }
            result.success(null)
        } else {
            result.notImplemented()
        }
    }

    companion object {
        const val TAG = "OAgentsE2E"
    }
}
