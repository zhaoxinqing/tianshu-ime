import com.android.build.api.artifact.SingleArtifact
import java.io.File
import java.util.Properties
import javax.xml.parsers.DocumentBuilderFactory
import javax.inject.Inject
import org.gradle.api.DefaultTask
import org.gradle.api.GradleException
import org.gradle.api.file.ConfigurableFileCollection
import org.gradle.api.file.DirectoryProperty
import org.gradle.api.file.RegularFileProperty
import org.gradle.api.tasks.InputFile
import org.gradle.api.tasks.InputFiles
import org.gradle.api.tasks.LocalState
import org.gradle.api.tasks.OutputDirectory
import org.gradle.api.tasks.OutputFile
import org.gradle.api.tasks.PathSensitive
import org.gradle.api.tasks.PathSensitivity
import org.gradle.api.tasks.TaskAction
import org.gradle.process.ExecOperations

plugins {
    id("com.android.application")
    kotlin("android")
}

val releaseSigningFile = providers.environmentVariable("MIGALA_RELEASE_SIGNING_PROPERTIES")

android {
    namespace = "org.zacard.migalaime.app"
    compileSdk = 35
    buildToolsVersion = "35.0.0"
    ndkVersion = "27.2.12479018"
    androidResources { noCompress += "bin" }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    defaultConfig {
        applicationId = "org.zacard.migalaime"
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
        minSdk = 26
        targetSdk = 35
        versionCode = 26
        versionName = "1.2.15"
    }
    buildFeatures { buildConfig = true }
    if (releaseSigningFile.isPresent) {
        val signingFile = File(releaseSigningFile.get())
        require(signingFile.isAbsolute && signingFile.isFile) { "Set MIGALA_RELEASE_SIGNING_PROPERTIES to an absolute external file path" }
        val credentials = Properties().apply { signingFile.inputStream().use(::load) }
        fun required(name: String) = requireNotNull(credentials.getProperty(name)?.takeIf { it.isNotEmpty() }) {
            "Missing release signing property: $name"
        }
        val releaseKey = signingConfigs.create("externalRelease") {
            storeFile = signingFile.parentFile.resolve(required("storeFile"))
            storePassword = required("storePassword")
            keyAlias = required("keyAlias")
            keyPassword = required("keyPassword")
        }
        buildTypes.getByName("release").signingConfig = releaseKey
    }
    testOptions { unitTests.isIncludeAndroidResources = true }
}

kotlin { jvmToolchain(17) }

dependencies {
    implementation(project(":core-spi"))
    implementation(project(":core-asr"))
    implementation(files(rootProject.file("third-party/sherpa-onnx-2.0.3.aar")))
    implementation(project(":ui-keyboard"))
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.14.1")
}

abstract class BundleImeAssets : DefaultTask() {
    @get:InputFiles
    @get:PathSensitive(PathSensitivity.NAME_ONLY)
    abstract val assets: ConfigurableFileCollection

    @get:OutputDirectory
    abstract val destination: DirectoryProperty

    @TaskAction
    fun bundle() {
        val directory = destination.get().asFile.apply { mkdirs() }
        assets.forEach { it.copyTo(directory.resolve(it.name), overwrite = true) }
    }
}

abstract class BuildRustJni @Inject constructor(private val exec: ExecOperations) : DefaultTask() {
    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val sources: ConfigurableFileCollection

    @get:InputFile
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val ndkVersionFile: RegularFileProperty

    @get:LocalState
    abstract val cargoTarget: DirectoryProperty

    @get:OutputDirectory
    abstract val jniLibs: DirectoryProperty

    @TaskAction
    fun build() {
        val workspace = sources.single { it.name == "Cargo.lock" }.parentFile
        val ndk = ndkVersionFile.get().asFile.parentFile
        val prebuilt = ndk.resolve("toolchains/llvm/prebuilt").listFiles().orEmpty()
        val bin = checkNotNull(prebuilt.firstOrNull { it.resolve("bin/llvm-ar").isFile }) {
            "Could not find Android NDK LLVM toolchain"
        }.resolve("bin")
        val targetDirectory = cargoTarget.get().asFile
        val cargo = File(System.getProperty("user.home"), ".cargo/bin/cargo")
        mapOf("arm64-v8a" to "aarch64-linux-android", "x86_64" to "x86_64-linux-android")
            .forEach { (abi, target) ->
                val targetEnv = target.replace('-', '_')
                val clang = bin.resolve("${target}26-clang")
                exec.exec {
                    workingDir(workspace)
                    executable = if (cargo.isFile) cargo.absolutePath else "cargo"
                    args("build", "--locked", "--release", "-p", "migala-ffi", "--target", target)
                    environment("CARGO_TARGET_DIR", targetDirectory)
                    environment("CARGO_TARGET_${targetEnv.uppercase()}_LINKER", clang.absolutePath)
                    environment("CC_$targetEnv", clang.absolutePath)
                    environment("AR_$targetEnv", bin.resolve("llvm-ar").absolutePath)
                    environment("CARGO_TARGET_${targetEnv.uppercase()}_RUSTFLAGS", "-C link-arg=-Wl,-z,max-page-size=16384")
                }
                targetDirectory.resolve("$target/release/libmigala_ffi.so")
                    .copyTo(jniLibs.get().file("$abi/libmigala_ffi.so").asFile, overwrite = true)
            }
    }
}

abstract class VerifyVariantNetworkPermissions : DefaultTask() {
    @get:InputFile
    abstract val manifest: RegularFileProperty

    @get:OutputFile
    abstract val verified: RegularFileProperty

    @TaskAction
    fun verify() {
        val file = manifest.get().asFile
        verifyManifest(file)
        val output = verified.get().asFile
        output.parentFile.mkdirs()
        file.copyTo(output, overwrite = true)
    }

    companion object {
        fun verifyManifest(file: File) {
            val factory = DocumentBuilderFactory.newInstance().apply {
                isNamespaceAware = true
                setFeature("http://apache.org/xml/features/disallow-doctype-decl", true)
            }
            val document = factory.newDocumentBuilder().parse(file)
            val names = setOf("android.permission.INTERNET", "android.permission.ACCESS_NETWORK_STATE")
            for (tag in listOf("uses-permission", "uses-permission-sdk-23", "uses-permission-sdk-m")) {
                val permissions = document.getElementsByTagName(tag)
                for (index in 0 until permissions.length) {
                    val permission = permissions.item(index).attributes
                        .getNamedItemNS("http://schemas.android.com/apk/res/android", "name")?.nodeValue
                    if (permission in names) throw GradleException("$permission in <$tag> in merged manifest $file")
                }
            }
        }
    }
}

val verifiedVariants = mutableListOf<String>()
val verifyZeroNetworkPermissions by tasks.registering {
    group = "verification"
    doLast { check(verifiedVariants.isNotEmpty()) { "No merged manifests to verify" } }
}

val testNetworkPermissionGuard by tasks.registering {
    group = "verification"
    doLast {
        val fixture = temporaryDir.resolve("AndroidManifest.xml")
        val networkNames = listOf("INTERNET", "ACCESS_NETWORK_STATE")
        for (tag in listOf("uses-permission", "uses-permission-sdk-23", "uses-permission-sdk-m")) {
            for (name in networkNames + "RECORD_AUDIO") {
                fixture.writeText("""<manifest xmlns:a="http://schemas.android.com/apk/res/android">
                    <$tag a:name="android.permission.$name" />
                    </manifest>""".trimIndent())
                var rejected = false
                try {
                    VerifyVariantNetworkPermissions.verifyManifest(fixture)
                } catch (error: GradleException) {
                    check(error.message.orEmpty().contains("android.permission.$name in <$tag>"))
                    rejected = true
                }
                check(rejected == (name in networkNames)) { "Unexpected guard result for <$tag> and $name" }
            }
        }
        logger.lifecycle("Manifest guard passed 9 permission/tag fixtures")
    }
}

val workspace = rootProject.layout.projectDirectory.dir("../..")
val bundleImeAssets by tasks.registering(BundleImeAssets::class) {
    assets.from(workspace.file("shared-assets/dicts/sys_dict.bin"), workspace.file("shared-assets/schemes/migala3.json"))
    assets.from(workspace.file("shared-assets/dict_src/LICENSE-rime-stroke"),
        workspace.file("shared-assets/dict_src/LICENSE-unicode"),
        workspace.file("shared-assets/dict_src/LICENSE-pinyin-data"),
        workspace.file("shared-assets/dict_src/LICENSE-lccc"),
        workspace.file("shared-assets/dict_src/AUTHORS-rime-stroke"), workspace.file("LICENSE"))
    destination.set(layout.buildDirectory.dir("generated/imeAssets"))
}

val buildRustJni by tasks.registering(BuildRustJni::class) {
    sources.from(workspace.file("Cargo.lock"), workspace.file("Cargo.toml"), workspace.dir("crates"),
        workspace.file("shared-assets/dict_src/modern_daily.tsv"),
        workspace.file("shared-assets/dict_src/standard_readings.tsv"),
        workspace.file("shared-assets/dict_src/typing.bin"),
        workspace.file("shared-assets/schemes/qwerty-shuangpin.json"),
        workspace.file("shared-assets/schemes/migala3.json"), workspace.file("shared-assets/schemes/mandarin-syllables.txt"),
        workspace.file("shared-assets/dicts/en_dict.bin"))
    val version = android.ndkVersion
    ndkVersionFile.set(androidComponents.sdkComponents.sdkDirectory.map { it.file("ndk/$version/source.properties") })
    cargoTarget.set(layout.buildDirectory.dir("rust-target"))
    jniLibs.set(layout.buildDirectory.dir("generated/rustJniLibs"))
}

androidComponents.onVariants { variant ->
    variant.sources.assets?.addGeneratedSourceDirectory(bundleImeAssets, BundleImeAssets::destination)
    variant.sources.jniLibs?.addGeneratedSourceDirectory(buildRustJni, BuildRustJni::jniLibs)
    val suffix = variant.name.replaceFirstChar { it.uppercaseChar() }
    val verify = tasks.register<VerifyVariantNetworkPermissions>("verify${suffix}ZeroNetworkPermissions")
    variant.artifacts.use(verify)
        .wiredWithFiles(VerifyVariantNetworkPermissions::manifest, VerifyVariantNetworkPermissions::verified)
        .toTransform(SingleArtifact.MERGED_MANIFEST)
    verifiedVariants.add(variant.name)
    verifyZeroNetworkPermissions.configure { dependsOn(verify) }
    tasks.matching { it.name == "assemble$suffix" }.configureEach { dependsOn(verify) }
}

tasks.named("check") { dependsOn(verifyZeroNetworkPermissions, testNetworkPermissionGuard) }

val hostJni = layout.buildDirectory.dir("host-jni")
val buildHostJni by tasks.registering(Exec::class) {
    inputs.files(workspace.file("Cargo.lock"), workspace.file("Cargo.toml"), workspace.dir("crates"),
        workspace.file("shared-assets/dict_src/modern_daily.tsv"),
        workspace.file("shared-assets/dict_src/standard_readings.tsv"),
        workspace.file("shared-assets/dict_src/typing.bin"),
        workspace.file("shared-assets/schemes/qwerty-shuangpin.json"),
        workspace.file("shared-assets/schemes/migala3.json"), workspace.file("shared-assets/schemes/mandarin-syllables.txt"),
        workspace.file("shared-assets/dicts/en_dict.bin"))
    outputs.dir(hostJni)
    workingDir(workspace.asFile)
    val cargo = File(System.getProperty("user.home"), ".cargo/bin/cargo")
    commandLine(if (cargo.isFile) cargo.absolutePath else "cargo", "build", "--locked", "--release", "-p", "migala-ffi")
    environment("CARGO_TARGET_DIR", hostJni.get().asFile)
}

tasks.withType<Test>().configureEach {
    dependsOn(buildHostJni)
    // The JVM binds the host JNI library to one class loader. Robolectric uses a
    // different sandbox for each Android API, so isolate the test classes by process.
    forkEvery = 1
    val nativeDir = hostJni.get().dir("release")
    inputs.file(nativeDir.file(System.mapLibraryName("migala_ffi")))
    systemProperty("java.library.path", nativeDir.asFile.absolutePath)
}
