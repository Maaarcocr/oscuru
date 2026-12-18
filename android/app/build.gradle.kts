plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "com.oscuru.app"
    compileSdk {
        version = release(37) { minorApiLevel = 2 }
    }
    defaultConfig {
        applicationId = "com.oscuru.app"
        // Swift's SDK for Android builds for API 28 and later; 29 adds to the gallery without a permission.
        minSdk = 29
        targetSdk = 36
        versionCode = 1
        versionName = "0.1"
        // ../build-swift.sh puts liboscuru.so and Swift's runtime in src/main/jniLibs/<abi>.
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
    }
    buildTypes {
        release { isMinifyEnabled = false }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    buildFeatures { compose = true }
    packaging { jniLibs { useLegacyPackaging = false } }
    // The camera colour library and the kernels are read as files: kept whole, unpacked once.
    androidResources { noCompress += listOf("bin", "wgsl", "plist") }
}

dependencies {
    val bom = platform("androidx.compose:compose-bom:2026.12.00")
    implementation(bom)
    implementation("androidx.activity:activity-compose:1.13.0")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.core:core-ktx:1.19.0")
}
