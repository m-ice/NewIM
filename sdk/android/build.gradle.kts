plugins {
    id("com.android.library") version "8.11.1"
    id("org.jetbrains.kotlin.android") version "2.2.21"
}

val nativeDirectory = layout.buildDirectory.dir("newim-jni")
val sdkVersion = providers.gradleProperty("newimSdkVersion").get()
version = sdkVersion
val sdkMetadataDirectory = layout.buildDirectory.dir("generated/newim-sdk-resources")
val sdkMetadata = sdkMetadataDirectory.map { it.file("META-INF/newim-android-sdk.properties") }
val writeSdkMetadata by tasks.registering {
    inputs.property("sdkVersion", sdkVersion)
    outputs.file(sdkMetadata)
    doLast {
        val file = sdkMetadata.get().asFile
        file.parentFile.mkdirs()
        file.writeText("sdk_version=$sdkVersion\n", Charsets.UTF_8)
    }
}

android {
    namespace = "io.newim.android"
    compileSdk = 35
    ndkVersion = "29.0.14206865"

    defaultConfig {
        minSdk = 23
        consumerProguardFiles("consumer-rules.pro")
        testInstrumentationRunner = "io.newim.android.LifecycleInstrumentation"
    }

    testOptions {
        targetSdk = 35
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    packaging.resources.merges += "META-INF/io.netty.versions.properties"
    packaging.resources.excludes += "META-INF/INDEX.LIST"

    providers.gradleProperty("newimTestResources").orNull?.let { directory ->
        sourceSets.named("androidTest") { res.setSrcDirs(listOf(directory)) }
    }

    sourceSets.named("main") {
        jniLibs.srcDir(nativeDirectory)
        resources.srcDir(sdkMetadataDirectory)
    }
}

kotlin {
    jvmToolchain(17)
}

dependencies {
    implementation("androidx.lifecycle:lifecycle-process:2.9.4")
    implementation("com.squareup.okhttp3:okhttp:4.12.1")
    implementation("io.netty:netty-codec-http:4.1.141.Final")
}

val buildNative = tasks.register<Exec>("buildNative") {
    workingDir(projectDir.parentFile.parentFile)
    commandLine("python3", "-B", "sdk/android/build_native.py", nativeDirectory.get().asFile.absolutePath)
}

tasks.named("preBuild") {
    dependsOn(buildNative, writeSdkMetadata)
}
