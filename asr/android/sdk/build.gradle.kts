import org.jetbrains.dokka.gradle.DokkaTask

plugins {
    alias(libs.plugins.android.library)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.dokka)
    `maven-publish`
}

val sdkGroupId: String = providers.gradleProperty("AMPHION_RUNTIME_GROUP_ID").get()
val sdkArtifactId: String = providers.gradleProperty("AMPHION_RUNTIME_ARTIFACT_ID").get()
val sdkVersion: String = providers.gradleProperty("AMPHION_RUNTIME_VERSION").get()
val sdkMajor: String = providers.gradleProperty("AMPHION_SDK_MAJOR").orElse("1").get()
val sdkReleaseDate: String = providers.gradleProperty("AMPHION_SDK_RELEASE_DATE").orElse("2026-06-23").get()
val zhEnOnly: Boolean =
    !file("src/main/assets/amphion-models/yue-en/v1/encoder.int8.onnx.mp3").isFile

// 离线 license 公钥信任集（base64 of X.509 SubjectPublicKeyInfo DER，多个以逗号分隔，单行）。
// 空 = 不武装 license（开发 / 内部构建）；正式交付构建必须注入真实公钥（见 gradle.properties）。
val licensePublicKeyB64: String =
    providers.gradleProperty("AMPHION_LICENSE_PUBLIC_KEY").orElse("").get()

// 测试专用信任公钥（AF-480）：-PAMPHION_LICENSE_TEST_TRUST=cn-test-formal-v1[,...] 时，把
// tools/license/test_trust_keys.json 里登记的测试公钥追加到正式信任集之后，用于在设备上验证测试环境签出的授权。
// 不加该属性时产物与正式构建完全一致；正式信任集本身含测试公钥则直接失败。测试构建产物版本带 -testtrust，不得外发。
val licenseTestTrustIds: List<String> =
    providers.gradleProperty("AMPHION_LICENSE_TEST_TRUST").orElse("").get()
        .split(",").map { it.trim() }.filter { it.isNotEmpty() }.distinct()
@Suppress("UNCHECKED_CAST")
val licenseTestTrustRegistry: Map<String, String> =
    ((groovy.json.JsonSlurper().parse(file("../../../tools/license/test_trust_keys.json")) as Map<String, Any>)["keys"]
        as List<Map<String, String>>).associate { it.getValue("id") to it.getValue("spkiB64").trim() }
val licenseTrustSet: String = run {
    val base = licensePublicKeyB64.split(",").map { it.trim() }.filter { it.isNotEmpty() }
    val leaked = licenseTestTrustRegistry.filterValues { it in base }.keys
    if (leaked.isNotEmpty()) {
        throw GradleException("AMPHION_LICENSE_PUBLIC_KEY 含测试公钥 $leaked：正式信任集不得加入测试公钥，请改用 -PAMPHION_LICENSE_TEST_TRUST。")
    }
    if (licenseTestTrustIds.isEmpty()) return@run base.joinToString(",")
    val unknown = licenseTestTrustIds.filter { it !in licenseTestTrustRegistry }
    if (unknown.isNotEmpty()) throw GradleException("AMPHION_LICENSE_TEST_TRUST 含未登记的测试公钥：$unknown")
    if (base.isEmpty()) throw GradleException("测试专用构建也必须带正式信任集（AMPHION_LICENSE_PUBLIC_KEY 为空）")
    logger.warn("[test-trust] 测试专用构建：信任集追加 $licenseTestTrustIds，产物不得外发")
    (base + licenseTestTrustIds.map { licenseTestTrustRegistry.getValue(it) }).distinct().joinToString(",")
}
val testTrustVersionSuffix: String = if (licenseTestTrustIds.isEmpty()) "" else "-testtrust"

// Release 护栏：公钥为空会让 SDK 退化为「不校验 license」。禁止其进入 release 产物，
// 避免正式交付构建因公钥漏注入而静默关闭验签。
gradle.taskGraph.whenReady {
    val buildingRelease = allTasks.any {
        (it.name.startsWith("assemble") || it.name.startsWith("bundle")) && it.name.contains("Release")
    }
    if (buildingRelease && licensePublicKeyB64.isBlank()) {
        throw GradleException(
            "AMPHION_LICENSE_PUBLIC_KEY 为空：release 构建将关闭 license 验签（SDK 未武装）。" +
                "打包前请在 gradle.properties 注入正式公钥。",
        )
    }
}

android {
    namespace = "com.amphion.asr"
    compileSdk = 34

    defaultConfig {
        minSdk = 24
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        consumerProguardFiles("consumer-rules.pro")

        // 仅打包目标 ABI：默认 arm64-v8a；如需双 ABI，把 armeabi-v7a 取消注释
        ndk {
            abiFilters += listOf("arm64-v8a")
            // abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }

        // SDK 版本号通过 BuildConfig 暴露给 Kotlin 代码
        buildConfigField("String", "SDK_VERSION", "\"$sdkVersion$testTrustVersionSuffix\"")
        buildConfigField("int", "SDK_MAJOR", sdkMajor)
        buildConfigField("String", "SDK_RELEASE_DATE", "\"$sdkReleaseDate\"")
        // 通用 SDK-only 交付可只携带中英模型；默认 false，普通构建能力不变。
        buildConfigField("boolean", "ZH_EN_ONLY", zhEnOnly.toString())
        // 离线 license 公钥（空字符串 = SDK 未武装 license，init 不做校验）
        buildConfigField("String", "LICENSE_PUBLIC_KEY_B64", "\"$licenseTrustSet\"")
        // 测试专用构建追加的测试公钥 ID（逗号分隔）；正式构建为空字符串。
        buildConfigField("String", "LICENSE_TEST_TRUST", "\"${licenseTestTrustIds.joinToString(",")}\"")
    }

    buildFeatures {
        buildConfig = true
    }

    buildTypes {
        release {
            // 开启 R8：让 internal 的 license 验签逻辑在交付 AAR 中被混淆，抬高逆向门槛。
            // 公开 API 由 proguard-rules.pro（include consumer-rules.pro）整体保留。
            // 注意：改这里后必须用 :samples:public-demo:assembleRelease + 真机跑一遍回归（见 docs/DELIVERY.md）。
            isMinifyEnabled = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            consumerProguardFiles("consumer-rules.pro")
        }
        debug {
            // 不混淆
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
        // 我们的公开 API 使用 @JvmStatic / @JvmOverloads / @Throws 保证 Java 互操作性
        // 注意：不开 -Xexplicit-api=strict，因为 com.k2fsa.sherpa.onnx.* 是上游复制过来的，
        // 不带显式 public/internal 标注；我们自己 com.amphion.asr.* 的可见性靠 KDoc + 代码审查保证。
        freeCompilerArgs += listOf(
            "-Xjvm-default=all",
        )
    }

    // 把 native .so 打到 AAR 里：jniLibs 目录是 SDK 工程内的 sdk/src/main/jniLibs/<abi>/
    sourceSets["main"].jniLibs.srcDirs("src/main/jniLibs")

    // 本模块自身构建时禁止模型压缩；大模型另外使用 .mp3 传输后缀，确保该属性不会传播到
    // 宿主 App 时仍保持 STORE，从而允许 SDK 直接通过 AssetManager 快速加载。
    androidResources {
        noCompress += listOf("ort", "onnx", "fst")
    }

    publishing {
        singleVariant("release") {
            withSourcesJar()
        }
    }

    testOptions {
        unitTests.isIncludeAndroidResources = true
    }
}

dependencies {
    implementation(libs.androidx.core.ktx)

    testImplementation(libs.junit)
    testImplementation(libs.mockito.kotlin)

    androidTestImplementation(libs.androidx.junit)
    androidTestImplementation(libs.androidx.espresso.core)
}

// -------- Dokka 配置：生成 HTML API 文档 --------
tasks.withType<DokkaTask>().configureEach {
    moduleName.set("AmphionRuntime")
    dokkaSourceSets.named("main") {
        // 只把公开 API 编进文档；internal 包不出现在外部文档里
        perPackageOption {
            matchingRegex.set(".*\\.internal($|\\..*)")
            suppress.set(true)
        }
        // sherpa-onnx 内部 Kotlin 类不在文档里
        perPackageOption {
            matchingRegex.set("com\\.k2fsa\\.sherpa\\.onnx($|\\..*)")
            suppress.set(true)
        }
        documentedVisibilities.set(setOf(org.jetbrains.dokka.DokkaConfiguration.Visibility.PUBLIC))
        skipEmptyPackages.set(true)
        jdkVersion.set(17)
        suppressInheritedMembers.set(true)
    }
}

// -------- maven-publish 配置：发布到本地 maven 仓库 --------
afterEvaluate {
    publishing {
        publications {
            create<MavenPublication>("release") {
                from(components["release"])
                groupId = sdkGroupId
                artifactId = sdkArtifactId
                version = sdkVersion + testTrustVersionSuffix

                pom {
                    name.set("$sdkGroupId:$sdkArtifactId")
                    description.set("AmphionRuntime based on sherpa-onnx (streaming Zipformer Transducer)")
                    licenses {
                        license {
                            name.set("Apache-2.0")
                            url.set("https://www.apache.org/licenses/LICENSE-2.0.txt")
                        }
                    }
                }
            }
        }

        repositories {
            maven {
                name = "localFileRepo"
                url = uri("${rootProject.layout.buildDirectory.get()}/maven-repo")
            }
        }
    }
}
