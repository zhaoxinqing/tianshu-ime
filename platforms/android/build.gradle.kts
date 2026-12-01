plugins { id("com.android.application") version "8.7.3" apply false; id("com.android.library") version "8.7.3" apply false; kotlin("android") version "2.0.21" apply false }

subprojects {
    tasks.withType<Test>().configureEach {
        providers.gradleProperty("migala.robolectric.sdkDir").orNull?.let {
            systemProperty("robolectric.offline", "true")
            systemProperty("robolectric.dependency.dir", rootProject.file(it).absolutePath)
        }
    }
}
