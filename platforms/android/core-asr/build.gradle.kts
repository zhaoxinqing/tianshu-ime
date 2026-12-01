plugins {
    id("com.android.library")
    kotlin("android")
}

android {
    namespace = "org.zacard.migalaime.asr"
    compileSdk = 35
    defaultConfig { minSdk = 26 }
}

dependencies { implementation(project(":core-spi")) }
