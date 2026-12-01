import com.android.build.api.artifact.SingleArtifact
import javax.xml.parsers.DocumentBuilderFactory
import org.gradle.api.DefaultTask
import org.gradle.api.file.RegularFileProperty
import org.gradle.api.tasks.InputFile
import org.gradle.api.tasks.OutputFile
import org.gradle.api.tasks.TaskAction

plugins {
    id("com.android.application")
    kotlin("android")
}

android {
    namespace = "org.zacard.migalaime.app"
    compileSdk = 35
    defaultConfig {
        applicationId = "org.zacard.migalaime"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"
    }
}

dependencies {
    implementation(project(":core-spi"))
    implementation(project(":core-asr"))
    implementation(project(":ui-keyboard"))
}

abstract class VerifyVariantNetworkPermissions : DefaultTask() {
    @get:InputFile
    abstract val manifest: RegularFileProperty

    @get:OutputFile
    abstract val verified: RegularFileProperty

    @TaskAction
    fun verify() {
        val file = manifest.get().asFile
        val factory = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = true
            setFeature("http://apache.org/xml/features/disallow-doctype-decl", true)
        }
        val document = factory.newDocumentBuilder().parse(file)
        val names = setOf("android.permission.INTERNET", "android.permission.ACCESS_NETWORK_STATE")
        for (tag in listOf("uses-permission", "uses-permission-sdk-23")) {
            val permissions = document.getElementsByTagName(tag)
            for (index in 0 until permissions.length) {
                val permission = permissions.item(index).attributes
                    .getNamedItemNS("http://schemas.android.com/apk/res/android", "name")?.nodeValue
                check(permission !in names) { "$permission in merged manifest $file" }
            }
        }
        val output = verified.get().asFile
        output.parentFile.mkdirs()
        file.copyTo(output, overwrite = true)
    }
}

val verifiedVariants = mutableListOf<String>()
val verifyZeroNetworkPermissions by tasks.registering {
    group = "verification"
    doLast { check(verifiedVariants.isNotEmpty()) { "No merged manifests to verify" } }
}

androidComponents.onVariants { variant ->
    val suffix = variant.name.replaceFirstChar { it.uppercaseChar() }
    val verify = tasks.register<VerifyVariantNetworkPermissions>("verify${suffix}ZeroNetworkPermissions")
    variant.artifacts.use(verify)
        .wiredWithFiles(VerifyVariantNetworkPermissions::manifest, VerifyVariantNetworkPermissions::verified)
        .toTransform(SingleArtifact.MERGED_MANIFEST)
    verifiedVariants.add(variant.name)
    verifyZeroNetworkPermissions.configure { dependsOn(verify) }
    tasks.matching { it.name == "assemble$suffix" }.configureEach { dependsOn(verify) }
}

tasks.named("check") { dependsOn(verifyZeroNetworkPermissions) }
