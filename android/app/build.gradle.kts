plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android Gradle plugin.
    id("dev.flutter.flutter-gradle-plugin")
}

// Firebase is only part of builds that ran `tool/fcm.sh enable`. Keying the
// google-services plugin on the resolved Flutter plugins keeps it in step with
// the Dart dependencies, with no separate switch to forget.
val usesFirebase: Boolean = run {
    val pluginList = rootProject.file("../.flutter-plugins-dependencies")
    if (!pluginList.exists()) {
        return@run false
    }
    val dependencies = groovy.json.JsonSlurper().parse(pluginList) as Map<*, *>
    val plugins = dependencies["plugins"] as Map<*, *>
    (plugins["android"] as List<*>).any { (it as Map<*, *>)["name"] == "firebase_core" }
}
if (usesFirebase) {
    apply(plugin = "com.google.gms.google-services")
}

android {
    namespace = "cc.lxy.meteor"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "cc.lxy.meteor"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 29
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // `--target-platform` only limits Flutter's own libraries, so plugin
        // AARs would still bring every ABI they ship. Narrowing the filters
        // the Flutter plugin set, rather than setting our own, leaves them
        // empty where it chose none (split-per-abi, disable-abi-filtering).
        val targetPlatform = project.findProperty("target-platform") as String?
        if (targetPlatform != null) {
            val abiOfPlatform = mapOf(
                "android-arm" to "armeabi-v7a",
                "android-arm64" to "arm64-v8a",
                "android-x64" to "x86_64",
            )
            val targetAbis = targetPlatform.split(",").mapNotNull { abiOfPlatform[it] }
            ndk.abiFilters.retainAll(targetAbis)
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
    testImplementation("junit:junit:4.13.2")
}

flutter {
    source = "../.."
}
