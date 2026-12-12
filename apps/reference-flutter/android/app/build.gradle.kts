plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

val sdkAbis = mapOf("android-arm64" to "arm64-v8a", "android-x64" to "x86_64")
val targetPlatforms = providers.gradleProperty("target-platform").orNull?.split(",")
val targetAbis = targetPlatforms?.mapNotNull(sdkAbis::get) ?: sdkAbis.values.toList()
val splitPerAbi = providers.gradleProperty("split-per-abi").orNull.toBoolean()

require(targetAbis.isNotEmpty()) { "NewIM Android requires android-arm64 or android-x64." }
require(!splitPerAbi || targetPlatforms?.all(sdkAbis::containsKey) == true) {
    "Build split APKs with --target-platform android-arm64,android-x64."
}

android {
    namespace = "io.newim.reference_flutter"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "io.newim.reference_flutter"
        minSdk = maxOf(23, flutter.minSdkVersion)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        if (!splitPerAbi) {
            ndk.abiFilters.clear()
            ndk.abiFilters.addAll(targetAbis)
        }
    }

    providers.gradleProperty("newimGatewayResources").orNull?.let { directory ->
        sourceSets.named("debug") {
            manifest.srcFile(file("$directory/AndroidManifest.xml"))
            res.srcDir(file("$directory/res"))
        }
    }
    providers.gradleProperty("newimFcmResources").orNull?.let { directory ->
        sourceSets.named("debug") { res.srcDir(file(directory)) }
    }

    packaging.resources.merges += "META-INF/io.netty.versions.properties"
    packaging.resources.excludes += "META-INF/INDEX.LIST"
}

dependencies {
    implementation("com.google.firebase:firebase-messaging:26.0.2")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
