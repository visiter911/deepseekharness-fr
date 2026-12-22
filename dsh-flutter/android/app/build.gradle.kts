plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.deepseek.dsh_flutter"
    compileSdk = flutter.compileSdkVersion
    // Flutter 3.50 默认要求 NDK 28.2.13676358，本机只装了 27.2.12479018。
    ndkVersion = "27.2.12479018"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.deepseek.dsh_flutter"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // 内置 C++ 内核（dsh-core-cpp）。产物 libdsh_core.so 由 Dart 侧 FFI 加载。
        externalNativeBuild {
            cmake {
                arguments += listOf(
                    "-DDSH_BUILD_TESTS=OFF",
                    "-DCMAKE_BUILD_TYPE=Release"
                )
                // 与 Flutter 的 ABI 集合保持一致：真机 arm64、模拟器 x86_64。
                abiFilters += listOf("arm64-v8a", "x86_64")
            }
        }
    }

    externalNativeBuild {
        cmake {
            // 从 android/ 向上两层到仓库根，再进 dsh-core-cpp。
            // 用 rootProject 而不是相对 app/，避免层级数错（已经错过一次：
            // app/ 上四层会跑到盘符根 G:\ 上）。
            path = file("${rootProject.projectDir}/../../dsh-core-cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
            // 保留 R8（体积/混淆照旧），但必须 keep 住本包：真机实测发现 R8 把
            // MainActivity 的私有辅助方法（prepareSslAssets / prepareCaBundle 等）整段删掉，
            // 于是 dsh/ssl 永远不会生成、logcat 里也一条 ssl 日志都没有。
            // 规则在 proguard-rules.pro：keep com.deepseek.dsh_flutter.**。
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
}

dependencies {
    // 纯 Kotlin 单测（android/app/src/test）：PEM 拼装/自检，不需要设备。
    testImplementation("junit:junit:4.13.2")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
