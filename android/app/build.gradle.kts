plugins {
    id("com.android.application")
    id("kotlin-android")
    // Plugin Flutter Gradle diterapkan dari settings pluginManagement
    // (includeBuild flutter_tools/gradle) — pola template Flutter 2024+.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.glimmora.oagents"
    compileSdk = 35

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    // KGP modern: compilerOptions DSL — kotlinOptions(String) kini error
    // pada Gradle 8.9 + KGP 1.9.24 (kotl.in/u1r8ln).
    kotlin {
        compilerOptions {
            jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_11)
        }
    }

    defaultConfig {
        applicationId = "com.glimmora.oagents"
        minSdk = 26
        targetSdk = 35
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // ABI ditata oleh splits di bawah + --split-per-abi Flutter;
        // ndk abiFilters TIDAK bo dipakai bersamaan (konflik AGP).
    }

    // proot hasil CI disalin ke android/app/libs/arm64-v8a/libproot.so
    // dan dibaca RuntimePlugin dari applicationInfo.nativeLibraryDir.
    sourceSets {
        getByName("main") {
            jniLibs.srcDirs("libs")
        }
    }

    // ---- Signing rilis ---------------------------------------------------
    // Keystore didecode workflow release.yml dari secret KEYSTORE_BASE64 ke
    // android/app/keystore.jks; password/alias lewat env vars yang dibaca
    // gradle langsung. Lokal tanpa env → fallback debug key (tetap buildable).
    val keystoreFile = rootProject.file("app/keystore.jks")
    val storePass = System.getenv("KEYSTORE_PASSWORD") ?: ""
    val alias = System.getenv("KEY_ALIAS") ?: ""
    val keyPass = System.getenv("KEY_PASSWORD") ?: ""
    val hasReleaseKeystore = keystoreFile.exists() && storePass.isNotEmpty()

    if (hasReleaseKeystore) {
        signingConfigs {
            create("release") {
                storeFile = keystoreFile
                storePassword = storePass
                keyAlias = alias
                keyPassword = keyPass
            }
        }
    }

    // ---- Signing debug deterministik -------------------------------------
    // Keystore debug di-repo (bukan ~/.android/debug.keystore per-runner):
    // job build (pembuat artefak APK debug) dan job e2e berada di runner
    // BERBEDA — tanpa pin, signature tidak pernah cocok antar-runner.
    val debugKeystore = rootProject.file("app/debug/app-debug.keystore")
    if (debugKeystore.exists()) {
        signingConfigs {
            create("debugPinned") {
                storeFile = debugKeystore
                storePassword = "oagents-debug-2026"
                keyAlias = "oagents-debug"
                keyPassword = "oagents-debug-2026"
            }
        }
    }

    buildTypes {
        debug {
            if (debugKeystore.exists()) {
                signingConfig = signingConfigs.getByName("debugPinned")
            }
        }
        release {
            // R8 aktif untuk ukuran kecil; keep rules plugin ada di proguard-rules.pro.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                // Tanpa keystore (build lokal tanpa env) → debug key supaya
                // tetap bisa dibangun; CI rilis selalu menyediakan keystore.
                signingConfigs.getByName("debugPinned")
            }
        }
    }

    // ---- Product flavors: lite vs bundled ---------------------------------
    // Dua varian distribusi OAgents (dimension "bundle"):
    //  - lite    : perilaku lama — APK kecil, rootfs (~73MB) + opencode
    //              (~100-150MB) diunduh saat pertama kali ke filesDir.
    //  - bundled : rootfs tarball + biner opencode dibundel sebagai ASSET
    //              di dalam APK (install offline penuh, APK ~150-200MB).
    //
    // Asset flavor bundled TIDAK perlu srcDirs manual: AGP otomatis
    // memasukkan direktori source set flavor `src/<flavor>/assets` —
    // CI menaruh file di android/app/src/bundled/assets/bundled/:
    //    rootfs.tar.gz (tarball Debian 13 arm64),
    //    opencode       (biner hasil ekstrak tarball),
    //    opencode.version, rootfs.sha256.
    // File besar itu HIDUP DI FILESYSTEM CI SAAT BUILD (lihat release.yml
    // "Siapkan aset varian bundled") — tidak pernah di-commit (.gitignore
    // sudah menutup *.tar.gz; folder src/bundled kosong di repo).
    //
    // applicationId SAMA untuk kedua flavor (tidak di-suffix) — keduanya
    // tidak terpasang berdampingan; label launcher dibedakan lewat
    // resValue app_name (aktif saat manifest memakai @string/app_name).
    //
    // Setelah flavor ada, task gradle tanpa flavor (assembleRelease)
    // TIDAK ADA lagi — semua perintah build HARUS menyebut
    // --flavor lite|bundled (flutter build apk --flavor lite ...).
    // Lint per-variant (lintVitalLiteRelease) dibuat otomatis oleh AGP.
    flavorDimensions += "bundle"
    productFlavors {
        create("lite") {
            dimension = "bundle"
            // Label sama dengan manifest saat ini ("OAgents").
            resValue("string", "app_name", "OAgents")
        }
        create("bundled") {
            dimension = "bundle"
            // Label varian bundling (dipakai bila manifest mereferensikan
            // @string/app_name; manifest literal "OAgents" tidak diubah
            // dalam task ini).
            resValue("string", "app_name", "OAgents (Bundled)")
            // src/bundled/assets otomatis termasuk source set flavor ini.
        }
    }
    // ---- Split per ABI ----------------------------------------------------
    // flutter build apk --split-per-abi mengirim -Psplit-per-abi=true;
    // OAgents hanya arm64-v8a (proot/opencode/rootfs arm64) — armeabi-v7a
    // dan x86_64 tidak didukung lagi, universal dimatikan supaya APK
    // tidak membawa native lib ABI lain. Splits berlaku untuk SEMUA
    // flavor (lite & bundled) — tidak ada konflik dengan productFlavors.
    // FIX F1: asset bundled (rootfs.tar.gz, opencode) HARUS noCompress —
    // aapt2 default mengkompresi file non-media; openFd pada asset
    // terkompresi melempar FileNotFoundException. Kotlin sudah punya
    // fallback assets.open(), tapi noCompress membuat openFd (panjang
    // diketahui → progress akurat) tetap jalan.
    androidResources {
        noCompress += listOf("gz", "tgz", "tar", "bin")
    }
    // Biner "opencode" tanpa ekstensi: tambahkan genc rules ekstensi.
    packaging {
        jniLibs {
            keepDebugSymbols += listOf("**/opencode")
        }
    }
    splits {
        abi {
            isEnable = gradle.startParameter.projectProperties["split-per-abi"] == "true"
            reset()
            include("arm64-v8a")
            isUniversalApk = false
        }
    }

    // libproot.so dibundel manual dari libs/arm64-v8a — pastikan tidak
    // di-strip/di-repack oleh AGP.
    //
    // useLegacyPackaging WAJIB true: proot dieksekusi sebagai PROSES
    // (ProcessBuilder.exec dari nativeLibraryDir, RuntimePlugin.prootBinary),
    // bukan di-dlopen. Dengan useLegacyPackaging=false, extractNativeLibs
    // =false → .so tidak pernah diekstrak ke disk → nativeLibraryDir kosong
    // → startServer selalu gagal "libproot.so belum ada" di SEMUA perangkat
    // fisik (bukti audit sesi 2026-12-06; v0.1.2 kena bug ini).
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Kotlin stdlib + org.json (bundel Android) — tanpa library eksternal
    // (kontrak BRIDGE_CONTRACT.md). io.flutter.embedding datang dari
    // subproject plugin via flutter-plugin-loader di settings.gradle.kts.
}
