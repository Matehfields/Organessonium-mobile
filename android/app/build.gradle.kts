import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.util.Base64
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val flutterTarget = providers.gradleProperty("target").orNull.orEmpty().replace('\\', '/')
val flutterTestBootstrap = providers.gradleProperty("dart-defines").orNull.orEmpty()
    .split(',').any { encoded ->
        encoded.isNotEmpty() && String(Base64.getDecoder().decode(encoded), Charsets.UTF_8) ==
            "INTEGRATION_TEST_SHOULD_REPORT_RESULTS_TO_NATIVE=false"
    }
if (flutterTestBootstrap) {
    throw GradleException("Use tool/stage00_device.ps1 to verify and install the isolated test APK.")
}
val stage00Fixture = flutterTarget.endsWith("/tool/stage00_main.dart") ||
    flutterTarget == "tool/stage00_main.dart" ||
    flutterTarget.endsWith("/integration_test/stage00_smoke_test.dart") ||
    flutterTarget == "integration_test/stage00_smoke_test.dart"
val discordCiFixture = flutterTarget.endsWith("/tool/ci/discord_main.dart") ||
    flutterTarget == "tool/ci/discord_main.dart"
if (keystorePropertiesFile.exists()) {
    keystorePropertiesFile.inputStream().use(keystoreProperties::load)
}

// Allocate once for an APK/AAB invocation, including builds started with Flutter.
val packagesAndroidApp = gradle.startParameter.taskNames.any { task ->
    val name = task.substringAfterLast(':')
    name.startsWith("assemble") || name.startsWith("bundle") || name.startsWith("install")
}
val androidBuildCode = if (packagesAndroidApp) {
    val run = providers.environmentVariable("GITHUB_RUN_NUMBER").orNull?.toLongOrNull()
    val attempt = providers.environmentVariable("GITHUB_RUN_ATTEMPT").orNull?.toLongOrNull()
    val minimum = if (run != null && attempt != null) {
        // Each run attempt gets room for more than one packaging command.
        maxOf(flutter.versionCode.toLong(), run * 1_000 + attempt * 10)
    } else {
        flutter.versionCode.toLong()
    }
    val directory = gradle.gradleUserHomeDir.resolve("organessonium").toPath()
    Files.createDirectories(directory)
    val counter = directory.resolve("android-build-code")
    val lockFile = directory.resolve("android-build-code.lock")
    FileChannel.open(lockFile, StandardOpenOption.CREATE, StandardOpenOption.WRITE).use { channel ->
        channel.lock().use {
            val previous = if (Files.exists(counter)) Files.readString(counter).trim().toLong() else 1L
            val number = maxOf(previous + 1, minimum)
            check(number in 2..2_100_000_000) { "Android build number is outside the accepted range." }
            val temporary = Files.createTempFile(directory, "android-build-code-", ".tmp")
            try {
                Files.writeString(temporary, number.toString())
                Files.move(temporary, counter, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            } finally {
                Files.deleteIfExists(temporary)
            }
            logger.lifecycle("Organessonium Android build $number")
            number.toInt()
        }
    }
} else {
    flutter.versionCode
}

android {
    namespace = "com.matehfields.organessonium"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.matehfields.organessonium"
        if (stage00Fixture) applicationIdSuffix = ".stage00"
        if (discordCiFixture) applicationIdSuffix = ".discordci"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = androidBuildCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            keyAlias = keystoreProperties.getProperty("keyAlias")
            keyPassword = keystoreProperties.getProperty("keyPassword")
            storeFile = keystoreProperties.getProperty("storeFile")?.let(::file)
            storePassword = keystoreProperties.getProperty("storePassword")
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    implementation("androidx.work:work-runtime:2.10.2")
    implementation("androidx.exifinterface:exifinterface:1.4.2")
    implementation("androidx.media3:media3-transformer:1.9.2")
    implementation("androidx.media3:media3-effect:1.9.2")
    implementation("androidx.media3:media3-exoplayer:1.9.2")
    testImplementation("junit:junit:4.13.2")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
