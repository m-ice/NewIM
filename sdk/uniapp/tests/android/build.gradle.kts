plugins {
    id("com.android.application") version "8.11.1"
    id("org.jetbrains.kotlin.android") version "2.2.21"
}

android {
    namespace = "io.newim.uniapp.testhost"
    compileSdk = 35
    defaultConfig {
        applicationId = "io.newim.uniapp.testhost"
        minSdk = 23
        targetSdk = 35
        testInstrumentationRunner = "io.newim.uniapp.testhost.AdapterCheck"
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging.resources.merges += "META-INF/io.netty.versions.properties"
    packaging.resources.excludes += "META-INF/INDEX.LIST"
}

kotlin { jvmToolchain(17) }

dependencies {
    implementation(files("libs/newim-android.aar"))
    // The runner inserts the same Maven coordinates declared by the plugin.
}
