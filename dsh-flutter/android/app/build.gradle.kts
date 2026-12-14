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
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
