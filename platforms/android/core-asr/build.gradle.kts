plugins {
    id("com.android.library")
    kotlin("android")
}

android {
    namespace = "org.zacard.migalaime.asr"
    compileSdk = 35
    buildToolsVersion = "35.0.0"
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    defaultConfig { minSdk = 26 }
}

kotlin { jvmToolchain(17) }

dependencies { implementation(project(":core-spi")) }
