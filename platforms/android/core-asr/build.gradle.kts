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

val sherpaAar = rootProject.layout.projectDirectory.file("third-party/sherpa-onnx-2.0.3.aar")
val sherpaApi = tasks.register<Copy>("extractSherpaApi") {
    from(provider {
        check(sherpaAar.asFile.isFile) { "Run scripts/fetch_sherpa_android.sh from the repository first" }
        zipTree(sherpaAar)
    }) { include("classes.jar") }
    into(layout.buildDirectory.dir("sherpa-api"))
}

dependencies {
    compileOnly(files(sherpaApi.map { it.destinationDir.resolve("classes.jar") }).builtBy(sherpaApi))
}

dependencies { testImplementation("junit:junit:4.13.2") }
