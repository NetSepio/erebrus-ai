# R8 keep rules for release builds.
#
# Release builds shrink and obfuscate the DEX (see buildTypes.release in
# build.gradle.kts). The Flutter Gradle plugin adds Flutter's own rules, and
# most plugins ship consumer rules or reach native code through FFI, so what is
# left here exists because something would break without it. Do not add blanket
# keeps for our own packages: the DEX obfuscation ratio is what Play measures.
#
# When a release build fails with "Missing class ...", R8 writes the exact rules
# it wants to:
#   build/app/outputs/mapping/<variant>/missing_rules.txt
# Copy from there rather than guessing, and say which dependency needed it.

# flutter_local_notifications stores scheduled notifications as JSON through
# Gson 2.8.x, which ships no rules. Classes and fields may be renamed (the
# JSON is written and read by the same build), but R8 must keep the fields
# Gson fills, the generic signatures TypeToken reads, and enum constant names,
# which Gson looks up with getField(name()).
-keepattributes Signature
-keepclassmembers,allowobfuscation class com.dexterous.flutterlocalnotifications.models.** {
  <fields>;
  <init>();
}
-keepclassmembers enum com.dexterous.flutterlocalnotifications.models.** {
  <fields>;
}
-keep,allowobfuscation,allowshrinking class com.google.gson.reflect.TypeToken
-keep,allowobfuscation,allowshrinking class * extends com.google.gson.reflect.TypeToken

# ---------------------------------------------------------------------------
# Flutter embedding
# ---------------------------------------------------------------------------
# The embedding references Play Core for deferred components, which this app
# does not use and does not depend on.
-dontwarn com.google.android.play.core.**
-dontwarn io.flutter.embedding.**

# ---------------------------------------------------------------------------
# Plugins
# ---------------------------------------------------------------------------
# solana_mobile_client talks to wallet apps over intents and a bound service;
# the adapter resolves its scenario classes reflectively.
-dontwarn com.solanamobile.**

# Keep annotated JNI entry points anywhere in the app.
-keepclasseswithmembernames,includedescriptorclasses class * {
    native <methods>;
}
