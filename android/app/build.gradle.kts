import java.io.ByteArrayInputStream
import java.io.File
import java.util.Base64
import java.awt.image.BufferedImage
import javax.imageio.ImageIO


plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.google.gms.google-services")
}

val releaseKeystorePath = System.getenv("KEYSTORE_PATH")
val releaseStorePassword = System.getenv("STORE_PASSWORD")
val releaseKeyAlias = System.getenv("KEY_ALIAS")
val releaseKeyPassword = System.getenv("KEY_PASSWORD")
val hasReleaseSigning = !releaseKeystorePath.isNullOrBlank() &&
    !releaseStorePassword.isNullOrBlank() &&
    !releaseKeyAlias.isNullOrBlank() &&
    !releaseKeyPassword.isNullOrBlank()

val generateLauncherIcons by tasks.registering {
    val iconSource = rootProject.file("../assets/images/app_launcher_icon.jpg.b64")
    inputs.file(iconSource)
    doLast {
        val encoded = iconSource.readText().trim()
        val bytes = Base64.getDecoder().decode(encoded)
        val source = ImageIO.read(ByteArrayInputStream(bytes))
            ?: error("Could not decode the supplied launcher icon")
        val densities = mapOf(
            "mipmap-ldpi" to 36,
            "mipmap-mdpi" to 48,
            "mipmap-hdpi" to 72,
            "mipmap-xhdpi" to 96,
            "mipmap-xxhdpi" to 144,
            "mipmap-xxxhdpi" to 192
        )
        val foregroundSizes = mapOf(
            "mipmap-ldpi" to 81,
            "mipmap-mdpi" to 108,
            "mipmap-hdpi" to 162,
            "mipmap-xhdpi" to 216,
            "mipmap-xxhdpi" to 324,
            "mipmap-xxxhdpi" to 432
        )
        fun writeIcon(size: Int, output: File) {
            output.parentFile.mkdirs()
            val scaled = BufferedImage(size, size, BufferedImage.TYPE_INT_ARGB)
            val graphics = scaled.createGraphics()
            graphics.drawImage(source, 0, 0, size, size, null)
            graphics.dispose()
            check(ImageIO.write(scaled, "png", output)) { "Could not write ${output.path}" }
        }
        densities.forEach { (folder, size) ->
            writeIcon(size, file("src/main/res/$folder/ic_launcher.png"))
        }
        foregroundSizes.forEach { (folder, size) ->
            writeIcon(size, file("src/main/res/$folder/ic_launcher_foreground.png"))
        }
    }
}

tasks.named("preBuild").configure {
    dependsOn(generateLauncherIcons)
}

tasks.configureEach {
    if (name.startsWith("process") && name.endsWith("Resources")) {
        dependsOn(generateLauncherIcons)
    }
}


android {
    namespace = "com.saqia.saqia_station"
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.saqia.saqia_station"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        manifestPlaceholders["appLabel"] = "منظومة"
    }

    // Separate Android application IDs give each installation its own sandbox,
    // SQLite database, secure storage and WorkManager database.
    flavorDimensions += "installation"
    productFlavors {
        create("primary") {
            dimension = "installation"
            // Preserve the already-published package ID for safe in-place updates.
        }
        create("clone") {
            dimension = "installation"
            applicationIdSuffix = ".clone"
            manifestPlaceholders["appLabel"] = "منظومة - النسخة الثانية"
        }
    }

    signingConfigs {
        create("release") {
            if (hasReleaseSigning) {
                storeFile = file(releaseKeystorePath!!)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }
    buildTypes {
        release {
            signingConfig = if (hasReleaseSigning) signingConfigs.getByName("release")
                else signingConfigs.getByName("debug")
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
