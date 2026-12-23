import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}

android {
    namespace = "io.github.yuuge7.companion"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "io.github.yuuge7.companion"
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (keystorePropertiesFile.exists()) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                // A relative storeFile is resolved from the repository root,
                // so key.properties can name the keystore plainly and stay
                // correct wherever the checkout lives. Absolute paths are
                // taken as given, for keys kept outside the project.
                val storePath = keystoreProperties["storeFile"] as String
                val named = File(storePath)
                storeFile = if (named.isAbsolute) named else rootProject.file("../$storePath")
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    lint {
        disable += listOf(
            // Flutter writes the ignored local.properties file itself.
            "PropertyEscape",
            // Backup and widget state must be on disk before work continues.
            "ApplySharedPref",
            // Newer widget and Back attributes are safely ignored by older Android.
            "UnusedAttribute",
            // Plain Android APIs are clear enough here without another dependency.
            "UseKtx",
            // Widgets draw their own background and at most five fixed rows.
            "NestedWeights", "Overdraw",
            // The PNG launcher icons are only a fallback for the XML icon.
            "IconLauncherShape", "IconXmlAndPng",
        )
    }

    buildTypes {
        release {
            // Without key.properties a release build stops, unless debug
            // signing is asked for explicitly (e.g. a fresh clone trying it out).
            signingConfig = if (System.getenv("COMPANION_UNSIGNED_RELEASE") == "true") {
                // CI signs the finished APK in a separate, trusted publishing job.
                null
            } else if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                // Aggregate tasks such as `assemble` or `build` also produce
                // the release variant.
                val releaseTask = gradle.startParameter.taskNames.any {
                    val name = it.substringAfterLast(':')
                    name.contains("release", ignoreCase = true) ||
                        name in setOf("assemble", "build", "bundle")
                }
                if (releaseTask && System.getenv("COMPANION_ALLOW_DEBUG_RELEASE") != "true") {
                    throw GradleException(
                        "android/key.properties not found. Run `python scripts/signing.py configure` " +
                            "to restore release signing, or set COMPANION_ALLOW_DEBUG_RELEASE=true " +
                            "for a debug-signed release build that must not be published."
                    )
                }
                if (releaseTask) {
                    project.logger.warn(
                        "WARNING: this RELEASE build is signed with the DEBUG key and cannot " +
                            "update an installed release. Do not publish it."
                    )
                }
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

flutter {
    source = "../.."
}

dependencies {
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")
}
