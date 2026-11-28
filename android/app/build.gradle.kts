import java.io.IOException
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.MessageDigest
import java.util.Properties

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

// Release builds are signed with the upload key of Play App Signing, which
// never enters the checkout: the Gradle property meteorUploadProperties or the
// environment variable METEOR_UPLOAD_PROPERTIES names a properties file with
// storeFile, storePassword, keyAlias and keyPassword (docs/android-release.md).
// A release build without it fails instead of falling back to the debug key,
// which Play would refuse or, worse, accept on a new app. Release APKs for a
// device of one's own may opt into the debug key, but only when no key is
// named: a named key that cannot be used fails whatever the opt-in says, so a
// leftover opt-in never turns a broken signing setup into a debug-signed APK.
// App bundles, which only go to Play, never take the debug key.
fun buildSetting(property: String, variable: String): String? =
    (project.findProperty(property) as String?) ?: providers.environmentVariable(variable).orNull

val uploadPropertiesPath = buildSetting("meteorUploadProperties", "METEOR_UPLOAD_PROPERTIES")
val debugSignedReleaseApk =
    uploadPropertiesPath.isNullOrBlank() &&
        buildSetting("meteorDebugSignedRelease", "METEOR_DEBUG_SIGNED_RELEASE") == "true"

// The SHA-256 of the upload certificate Play knows. Play refuses uploads
// signed by any other key, so a properties file naming another keystore, such
// as the debug one, fails here rather than at the upload.
val uploadCertificateSha256 =
    "CA:BA:E0:6A:53:5E:1A:04:FE:0E:14:1C:90:47:9B:67:CB:D0:69:65:A6:29:B5:42:4C:54:4D:7B:D4:9B:5F:66"

class UploadKey(val storeFile: File, val storePassword: String, val keyAlias: String, val keyPassword: String)

fun readUploadKey(path: String?): UploadKey {
    if (path.isNullOrBlank()) {
        throw GradleException(
            "no upload key: set the Gradle property meteorUploadProperties or the environment " +
                "variable METEOR_UPLOAD_PROPERTIES to its properties file",
        )
    }
    val propertiesFile = file(path)
    if (!propertiesFile.isFile) {
        throw GradleException("the upload key properties file $propertiesFile does not exist")
    }
    val properties = Properties()
    propertiesFile.inputStream().use { properties.load(it) }
    val missing =
        listOf("storeFile", "storePassword", "keyAlias", "keyPassword")
            .filter { properties.getProperty(it).isNullOrEmpty() }
    if (missing.isNotEmpty()) {
        throw GradleException("$propertiesFile lacks ${missing.joinToString()}")
    }
    // A relative store is next to the properties, wherever the build runs from.
    val storeFile =
        File(properties.getProperty("storeFile")).let {
            if (it.isAbsolute) it else File(propertiesFile.parentFile, it.path)
        }
    if (!storeFile.isFile) {
        throw GradleException("the keystore $storeFile that $propertiesFile names does not exist")
    }
    val key =
        UploadKey(
            storeFile,
            properties.getProperty("storePassword"),
            properties.getProperty("keyAlias"),
            properties.getProperty("keyPassword"),
        )
    checkUploadCertificate(key)
    return key
}

// The messages name files, the alias and certificate fingerprints, which are
// public, but never a password or the store's own error, which could carry one.
fun checkUploadCertificate(key: UploadKey) {
    val store =
        try {
            KeyStore.getInstance(key.storeFile, key.storePassword.toCharArray())
        } catch (_: IOException) {
            throw GradleException("the keystore ${key.storeFile} does not open with its storePassword")
        } catch (_: GeneralSecurityException) {
            throw GradleException("the keystore ${key.storeFile} is not a keystore Java can read")
        }
    val certificate =
        store.getCertificate(key.keyAlias)
            ?: throw GradleException("the keystore ${key.storeFile} has no key ${key.keyAlias}")
    val sha256 =
        MessageDigest.getInstance("SHA-256").digest(certificate.encoded).joinToString(":") { "%02X".format(it) }
    if (sha256 != uploadCertificateSha256) {
        throw GradleException(
            "the key ${key.keyAlias} in ${key.storeFile} is not the upload key: its certificate has the " +
                "SHA-256 $sha256, the upload certificate $uploadCertificateSha256",
        )
    }
}

val uploadKey: Result<UploadKey> = runCatching { readUploadKey(uploadPropertiesPath) }

// Checked once the requested tasks are known, so that debug builds, which
// configure the release build type too, need no key, and a release build
// fails before compiling anything. Every release build of any flavor runs
// pre<Flavor>ReleaseBuild, and every task that makes an app bundle, such as
// bundleRelease or signReleaseBundle, needs package<Flavor>ReleaseBundle.
val releaseBuildTask = Regex("pre\\w*ReleaseBuild")
val releaseBundleTask = Regex("package\\w*ReleaseBundle")

gradle.taskGraph.whenReady {
    val appTasks = allTasks.filter { it.project == project }.map { it.name }
    val problem = uploadKey.exceptionOrNull()
    if (problem != null && appTasks.any { releaseBuildTask.matches(it) }) {
        if (appTasks.any { releaseBundleTask.matches(it) }) {
            throw GradleException("Release app bundles are signed with the upload key, but ${problem.message}")
        }
        if (!debugSignedReleaseApk) {
            val optIn =
                if (uploadPropertiesPath.isNullOrBlank()) {
                    ". For an APK of your own, -P meteorDebugSignedRelease=true signs it with the debug key."
                } else {
                    ""
                }
            throw GradleException("Release builds are signed with the upload key, but ${problem.message}$optIn")
        }
    }
}

android {
    namespace = "cc.lxy.meteor"
    // flutter_local_notifications and androidx.core 1.19 need API 37 to compile against; Flutter 3.47's default is 36.
    compileSdk = maxOf(flutter.compileSdkVersion, 37)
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

    signingConfigs {
        uploadKey.getOrNull()?.let { key ->
            create("upload") {
                storeFile = key.storeFile
                storePassword = key.storePassword
                keyAlias = key.keyAlias
                keyPassword = key.keyPassword
            }
        }
    }

    buildTypes {
        release {
            signingConfig =
                if (uploadKey.isSuccess) {
                    signingConfigs.getByName("upload")
                } else if (debugSignedReleaseApk) {
                    signingConfigs.getByName("debug")
                } else {
                    null
                }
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
