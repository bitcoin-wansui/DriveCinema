// AGP 9 compiles Kotlin itself (built-in Kotlin); the Kotlin plugins below only pin the compiler
// version of that support and add Compose and serialization.
plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.kotlin.compose) apply false
    alias(libs.plugins.kotlin.serialization) apply false
}
