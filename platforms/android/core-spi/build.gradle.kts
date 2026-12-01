plugins {
    id("com.android.library")
    kotlin("android")
}

android {
    namespace = "org.zacard.migalaime.spi"
    compileSdk = 35
    defaultConfig { minSdk = 26 }
}
