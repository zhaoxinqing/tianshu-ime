plugins { id("com.android.application"); kotlin("android") }

android { namespace = "org.zacard.migalaime.app"; compileSdk = 35
 defaultConfig { minSdk = 26 }
}

val verifyZeroNetworkPermissions by tasks.registering { doLast { val manifests = fileTree(layout.buildDirectory.dir("intermediates/merged_manifests")) { include("**/AndroidManifest.xml") }; val bad = manifests.filter { it.readText().contains("android.permission.INTERNET") || it.readText().contains("android.permission.ACCESS_NETWORK_STATE") }; check(bad.isEmpty()) { "network permission found: $bad" } } }
tasks.named("check") { dependsOn(verifyZeroNetworkPermissions) }
