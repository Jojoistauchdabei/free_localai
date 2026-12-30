import java.util.Base64
import java.util.Properties
import java.io.FileInputStream
import com.android.build.api.dsl.ApplicationExtension
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val hasReleaseKeystore = keystorePropertiesFile.exists()
if (hasReleaseKeystore) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}
val allowDebugReleaseSigning =
    System.getenv("PRIVATELM_ALLOW_DEBUG_RELEASE_SIGNING") == "true"
val isTestPackage = System.getenv("PRIVATELM_TEST_PACKAGE") == "true"
val isReleaseBuild = gradle.startParameter.taskNames.any {
    it.contains("release", ignoreCase = true)
}
if (isReleaseBuild && !hasReleaseKeystore && !allowDebugReleaseSigning) {
    throw GradleException(
        "Release signing is not configured. Add android/key.properties using " +
            "android/key.properties.example. Do not publish an APK signed with a debug key."
    )
}

if (file("google-services.json").exists() && !isTestPackage) {
    apply(plugin = "com.google.gms.google-services")
    apply(plugin = "com.google.firebase.crashlytics")
}

extensions.configure<ApplicationExtension> {
    namespace = "com.orailnoor.privatelm"
    // Same switch as lib/core/distribution.dart. Flutter passes Dart defines base64-encoded.
    val storeBuild = providers.gradleProperty("dart-defines").orNull
        ?.split(",")?.any {
            String(Base64.getDecoder().decode(it), Charsets.UTF_8) == "PRIVATELM_STORE=true"
        } == true
    if (storeBuild) {
        sourceSets.getByName("release").manifest.srcFile("src/play/AndroidManifest.xml")
    }
    buildFeatures { buildConfig = true }
    val appSdk = providers.gradleProperty("privatelmSdk").orNull?.toInt() ?: 37
    compileSdk = appSdk
    ndkVersion = flutter.ndkVersion

        packaging {
            jniLibs {
                // llama.cpp armv9 (SVE2/SME) CPU variants abort on some phones
                // (Pixel 8); the loader never picks them, so don't ship them.
                excludes += setOf("**/libggml-cpu-android_armv9*.so")
                // Keep native libs uncompressed on disk (legacy behavior);
                // AGP 9 requires this flag instead of extractNativeLibs.
                useLegacyPackaging = true
            }
        }

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Test prereleases install next to the stable app, so they need their own ID.
        applicationId = if (isTestPackage) {
            "com.orailnoor.freelocalai.beta"
        } else {
            "com.orailnoor.privatelm" +
                (providers.gradleProperty("privatelmApplicationIdSuffix").orNull ?: "")
        }
        manifestPlaceholders["appLabel"] = if (isTestPackage) "Free Local AI Beta" else "PrivateLM"
        minSdk = 28
        targetSdk = appSdk
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        multiDexEnabled = true
        buildConfigField("boolean", "DIRECT_APK", "true")
    }


    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
            }
        }

        kotlin {
            compilerOptions {
                jvmTarget.set(JvmTarget.JVM_17)
            }
        }
    }

    buildTypes {
        release {
            buildConfigField("boolean", "DIRECT_APK", (!storeBuild).toString())
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    // Gemini Nano (AICore) access for the System AI inference mode.
    implementation("com.google.mlkit:genai-prompt:1.0.0-beta5")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    // Shizuku: shell privileges via ADB/root for background work and
    // permission automation. api brings the client, provider registers the
    // binder ContentProvider declared in the manifest.
    implementation("dev.rikka.shizuku:api:13.1.5")
    implementation("dev.rikka.shizuku:provider:13.1.5")
}

flutter {
    source = "../.."
}
