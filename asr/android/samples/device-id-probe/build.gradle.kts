plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
}

import java.util.Properties

val localProps = Properties().apply {
    val f = rootProject.file("local.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}

android {
    namespace = "com.amphion.deviceidprobe"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.amphion.deviceidprobe"
        minSdk = 21
        targetSdk = 34
        versionCode = 1
        versionName = "1.0"
    }

    // 必须与 dingqiao-demo 用同一把签名密钥：ANDROID_ID 按签名密钥划分，换把 key 读出来就是
    // 另一个值，签出来的 license 在正式包里对不上。
    signingConfigs {
        create("release") {
            val storePath = localProps.getProperty("dingqiaoReleaseStoreFile")
            if (!storePath.isNullOrBlank()) {
                storeFile = rootProject.file(storePath)
                storePassword = localProps.getProperty("dingqiaoReleaseStorePassword")
                keyAlias = localProps.getProperty("dingqiaoReleaseKeyAlias")
                keyPassword = localProps.getProperty("dingqiaoReleaseKeyPassword")
            }
        }
    }

    buildTypes {
        all {
            val storePath = localProps.getProperty("dingqiaoReleaseStoreFile")
            if (!storePath.isNullOrBlank()) signingConfig = signingConfigs.getByName("release")
        }
        release { isMinifyEnabled = false }
        debug { isMinifyEnabled = false }
    }

    sourceSets {
        getByName("main") {
            kotlin.srcDirs("src/main/kotlin", "../../shared/device-identity/src/main/kotlin")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

dependencies {
    implementation(libs.androidx.core.ktx)
}
