plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.luminaread.lumina_read"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.luminaread.lumina_read"
        val appIdSuffix = providers
            .gradleProperty("luminaAppIdSuffix")
            .orElse(providers.environmentVariable("LUMINA_APP_ID_SUFFIX"))
            .orNull
            ?.trim()
            .orEmpty()
        if (appIdSuffix.isNotEmpty()) {
            applicationIdSuffix = appIdSuffix
        }
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // 内置网页漫画书源执行引擎：Rhino JS + Jsoup DOM + OkHttp 网络层
    implementation("org.mozilla:rhino:1.7.15")
    implementation("org.jsoup:jsoup:1.18.3")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    // 移动端 CBR (RAR4) & CB7 (7z) 漫画压缩包原生解压引擎
    implementation("org.apache.commons:commons-compress:1.21")
    implementation("org.tukaani:xz:1.9")
    implementation("com.github.junrar:junrar:7.5.5")
    // 原生引擎离线 JVM 单元测试（锁定 N1/N2 等网络兼容契约）
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20231013")
}

// 每次构建 release APK 时自动按 pubspec.yaml 的 version 生成带版本号的产物，
// 既保留 Flutter CLI 所需的 app-release.apk，又避免传输/下载时同名冲突。
tasks.matching { it.name == "assembleRelease" }.configureEach {
    val versionName = android.defaultConfig.versionName ?: "1.0.0"
    val versionCode = android.defaultConfig.versionCode ?: 1
    val suffixTag = (android.defaultConfig.applicationIdSuffix ?: "").replace(".", "-")
    val flutterApkDir = layout.buildDirectory.dir("outputs/flutter-apk")
    val rawReleaseApk = layout.buildDirectory.file("outputs/apk/release/app-release.apk")
    doLast {
        val outDir = flutterApkDir.get().asFile
        outDir.mkdirs()
        val sourceApk = listOf(
            outDir.resolve("app-release.apk"),
            rawReleaseApk.get().asFile,
        ).firstOrNull { it.exists() }
        if (sourceApk != null) {
            val versionedApk = outDir.resolve("LuminaRead-v${versionName}+${versionCode}${suffixTag}.apk")
            sourceApk.copyTo(versionedApk, overwrite = true)
            println("Versioned release APK created: ${versionedApk.absolutePath}")
        }
    }
}
