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
        // The App Store's bundle ID: on Google Play a package name can never change.
        applicationId = "com.rudilosso.oscuru"
        // Swift's SDK for Android builds for API 28 and later; 29 adds to the gallery without a permission.
        minSdk = 29
        targetSdk = 36
        versionCode = 1
        versionName = "0.1"
        // ../build-swift.sh puts liboscuru.so and Swift's runtime in src/main/jniLibs/<abi>.
        // -Poscuru.abis=arm64-v8a: a build for phones alone (half the size), without the emulator's.
        ndk { abiFilters += providers.gradleProperty("oscuru.abis").getOrElse("arm64-v8a,x86_64").split(",") }
        // The OAuth client ID (type Web application) Google's sign-in gives ID tokens for: the server's
        // GOOGLE_CLIENT_ID (server/README.md, Android). Empty until it exists: signing in then says it isn't set up.
        buildConfigField("String", "GOOGLE_CLIENT_ID", "\"${providers.gradleProperty("oscuru.googleClientId").getOrElse("")}\"")
        // -Poscuru.fixtures=true: the server, Google and the assistant are the journeys' fixtures, with a
        // played-back conversation (the emulator, screenshots). Otherwise the real server, Google and Play.
        buildConfigField("boolean", "FIXTURES", providers.gradleProperty("oscuru.fixtures").getOrElse("false"))
    }
    buildTypes {
        release { isMinifyEnabled = false }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    buildFeatures {
        compose = true
        buildConfig = true
    }
    packaging { jniLibs { useLegacyPackaging = false } }
    // SAM 3.1's files (masks/): in the app bundle Google Play installs; a local APK has none (Masks.kt).
    assetPacks += listOf(":masks")
    // The camera colour library and the kernels are read as files: kept whole, unpacked once.
    androidResources { noCompress += listOf("bin", "wgsl", "plist", "tflite") }
}

dependencies {
    val bom = platform("androidx.compose:compose-bom:2026.12.00")
    implementation(bom)
    implementation("androidx.activity:activity-compose:1.13.0")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.core:core-ktx:1.19.0")
    // Sign in with Google, through Credential Manager.
    implementation("androidx.credentials:credentials:1.6.0")
    implementation("androidx.credentials:credentials-play-services-auth:1.6.0")
    implementation("com.google.android.libraries.identity.googleid:googleid:1.2.1")
    // Credit packs on Google Play.
    implementation("com.android.billingclient:billing-ktx:9.2.1")
    // The camera: Google's CameraX (viewfinder, opening and closing, focus, rotation, RAW frames), with its
    // Camera2 bridge for what a photographer sets by hand and for each lens of a multi-lens camera.
    implementation("androidx.camera:camera-core:1.7.0")
    implementation("androidx.camera:camera-camera2:1.7.0")
    implementation("androidx.camera:camera-lifecycle:1.7.0")
    implementation("androidx.camera:camera-view:1.7.0")
    // SAM 3.1 for masks (Masks.kt), on the graphics chip through OpenCL or OpenGL where the phone has them.
    implementation("com.google.ai.edge.litert:litert:2.5.0")
    implementation("com.google.ai.edge.litert:litert-gpu:2.5.0")
}
