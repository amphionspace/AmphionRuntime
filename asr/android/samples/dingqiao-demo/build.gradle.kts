import groovy.json.JsonSlurper
import java.util.Properties

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
}

val localProps = Properties().apply {
    val f = rootProject.file("local.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}
val sdkVersion = rootProject.extra["amphionRuntimeVersionName"] as String
val sdkVersionCode = rootProject.extra["amphionRuntimeVersionCode"] as Int

// -PdingqiaoUseFatAar=true 时用方案 A fat AAR 构建 Demo（与 dingqiao-asr-*.aar 对齐）
val useFatAar = providers.gradleProperty("dingqiaoUseFatAar").orElse("false").get() == "true"
val fatAarPath = providers.gradleProperty("dingqiaoFatAarPath").orElse(
    "${rootProject.projectDir}/build/dingqiao-delivery/dingqiao-asr-v$sdkVersion.aar",
).get()
val evalAudioDir = providers.gradleProperty("dingqiaoEvalAudioDir").orNull
val demoAssetDir = providers.gradleProperty("dingqiaoDemoAssetDir").orNull

val validateDingqiaoDemoRuntimeAssets by tasks.registering {
    group = "verification"
    description = "Require the shared Dingqiao model identity in a project-based Demo APK."
    onlyIf { !useFatAar }
    doLast {
        val manifestFile = rootProject.file("sdk/src/main/assets/amphion-models/manifest.json")
        check(manifestFile.isFile) {
            "Dingqiao Demo models are not packed. Run " +
                "`bash asr/tools/08_pack_sdk_assets.sh --zh-en-only` before building the APK."
        }
        // 本地 assets 不入库；切换源码后仍可能残留旧模型，必须与鸿蒙共用的模型策略核对。
        // -PdingqiaoModelMd5Policy=<json> 在换模型（候选评测）时指向该模型的固定 MD5 策略；默认 1.4.0。
        val policyPath = providers.gradleProperty("dingqiaoModelMd5Policy").orNull
        val policyFile = if (policyPath.isNullOrBlank()) {
            rootProject.file("../../delivery/harmony-dingqiao/delivery/dingqiao_zh_en_model_md5.json")
        } else {
            File(policyPath)
        }
        val policy = JsonSlurper().parse(policyFile) as Map<*, *>
        val expected = policy["onnx_files_md5"] as Map<*, *>
        val manifest = JsonSlurper().parse(manifestFile) as Map<*, *>
        val bundles = manifest["bundles"] as Map<*, *>
        val models = (bundles["zh-en/v1"] as List<*>).map { it as Map<*, *> }
            .filter { (it["name"] as String).endsWith(".ort.mp3") }
        check(models.size == expected.size && models.all {
            expected.containsKey(it["source_name"]) && expected[it["source_name"]] == it["source_md5"]
        } && models.map { it["source_name"] }.toSet() == expected.keys) {
            "Dingqiao Demo ZH_EN models do not match ${policy["model_id"]}. " +
                "Run `bash asr/tools/08_pack_sdk_assets.sh --zh-en-only` before building the APK."
        }
    }
}

tasks.matching { it.name == "packageDebug" || it.name == "packageRelease" }.configureEach {
    dependsOn(validateDingqiaoDemoRuntimeAssets)
}

android {
    namespace = "com.amphion.dingqiao.demo"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.amphion.dingqiao.demo"
        minSdk = 24
        targetSdk = 34
        versionCode = sdkVersionCode
        versionName = sdkVersion

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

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
        release {
            isMinifyEnabled = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
            val storePath = localProps.getProperty("dingqiaoReleaseStoreFile")
            if (!storePath.isNullOrBlank()) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
        debug {
            isMinifyEnabled = false
            // license 的 certSha256 绑定 release 证书，而 androidTest 默认只对 debug 构建，
            // 所以用默认 debug 密钥签出来的包会被 license 判 INVALID（code=6005）。
            // 该开关让 debug 也用 release 签名，专给设备侧 instrumented 测试用；
            // 默认关闭，不改变常规 debug 构建行为。
            //   ./gradlew ... -PdingqiaoDebugUseReleaseSigning=true
            if (providers.gradleProperty("dingqiaoDebugUseReleaseSigning").orNull == "true") {
                val storePath = localProps.getProperty("dingqiaoReleaseStoreFile")
                if (!storePath.isNullOrBlank()) {
                    signingConfig = signingConfigs.getByName("release")
                }
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    sourceSets {
        getByName("androidTest").assets.srcDir(
            rootProject.file("../test-fixtures/voiceprint-fallback"),
        )
        demoAssetDir
            ?.takeIf { it.isNotBlank() }
            ?.let { getByName("main").assets.srcDir(it) }
        evalAudioDir
            ?.takeIf { it.isNotBlank() }
            ?.let { getByName("androidTest").assets.srcDir(it) }
    }
}

dependencies {
    if (useFatAar) {
        implementation(files(fatAarPath))
    } else {
        implementation(project(":sdk-dingqiao"))
        androidTestImplementation(project(":sdk"))
        androidTestImplementation(project(":sdk-police"))
    }

    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.appcompat)
    implementation(libs.androidx.activity)
    implementation(libs.androidx.constraintlayout)
    implementation(libs.androidx.recyclerview)
    implementation(libs.material)

    testImplementation(libs.junit)
    androidTestImplementation(libs.androidx.junit)
    androidTestImplementation(libs.androidx.test.runner)
}
