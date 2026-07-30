import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    // Push notifications (Feature A): registered but not applied here —
    // applied below only if google-services.json exists, so a checkout
    // without Firebase configured still builds. See README's Feature A
    // setup section for where that file comes from.
    id("com.google.gms.google-services") apply false
}

// Release signing — see android/key.properties (gitignored, see
// android/.gitignore's key.properties/**/*.jks entries) and README's
// "Signed release APK" section for how amaan-release.jks was generated.
// Absent entirely on a machine that hasn't set it up (e.g. CI without the
// secret provisioned) — falls back to debug signing below rather than
// failing the build, matching this project's existing "just works"
// local-dev convention.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
val hasReleaseKeystore = keystorePropertiesFile.exists()
if (hasReleaseKeystore) {
    keystoreProperties.load(keystorePropertiesFile.inputStream())
}

// Push notifications (Feature A) — see this file's plugins{} block above
// for why this is applied imperatively instead of in that block: the
// google-services plugin fails the build outright if applied without
// google-services.json present, so skip applying it entirely rather than
// applying-and-hoping when the file (gitignored, see android/.gitignore)
// hasn't been added yet.
val hasGoogleServicesConfig = file("google-services.json").exists()
if (hasGoogleServicesConfig) {
    apply(plugin = "com.google.gms.google-services")
}

android {
    namespace = "com.amaan.messenger"
    // Feature D pulled in flutter_plugin_android_lifecycle (transitively,
    // via record/file_picker) at a version requiring compileSdk 36+ —
    // higher than this Flutter SDK's own bundled default
    // (flutter.compileSdkVersion), so pinned explicitly rather than
    // relying on that default.
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // Required by flutter_local_notifications (Feature A) — it uses
        // java.time APIs that need desugaring on minSdk < 26.
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        applicationId = "com.amaan.messenger"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
            }
        }
    }

    buildTypes {
        release {
            // Real signing when android/key.properties + the keystore it
            // points at are present; falls back to debug signing (so
            // `flutter run --release` still works without either) when not.
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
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
    // Pairs with isCoreLibraryDesugaringEnabled above.
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}

flutter {
    source = "../.."
}
