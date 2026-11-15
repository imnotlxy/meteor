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

// The app of the end-to-end scenarios, which tool/e2e/android/build.sh builds
// with `-P meteorE2eJniLibs=<directory>`: an app of its own next to Meteor on
// the same device, so that clearing its data between scenarios never touches
// Meteor's, carrying meteor-headless from that directory for the scenarios to
// start. Android only lets an app execute files from where it extracted its
// libraries, so they are extracted.
val e2eJniLibs = project.findProperty("meteorE2eJniLibs") as String?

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
        manifestPlaceholders["appLabel"] = "Meteor"
        // The scheme sign-ins come back to (meteor_files' manifest).
        manifestPlaceholders["meteorSignInScheme"] = "com.github.imnotlxy.meteor"
        if (e2eJniLibs != null) {
            applicationIdSuffix = ".e2e"
            manifestPlaceholders["appLabel"] = "Meteor E2E"
            manifestPlaceholders["meteorSignInScheme"] = "com.github.imnotlxy.meteor.e2e"
        }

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

    if (e2eJniLibs != null) {
        sourceSets["main"].jniLibs.directories.add(e2eJniLibs)
        packaging.jniLibs.useLegacyPackaging = true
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
