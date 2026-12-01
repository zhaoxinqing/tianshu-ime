pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
        providers.gradleProperty("migala.robolectric.mavenRepo").orNull?.let { localRepo ->
            exclusiveContent {
                forRepository { maven { url = uri(localRepo) } }
                filter { includeModule("org.robolectric", "nativeruntime-dist-compat") }
            }
        }
    }
}
rootProject.name = "migala-android"
include(":app", ":core-spi", ":core-asr", ":ui-keyboard")
