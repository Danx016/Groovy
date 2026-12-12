# Flutter ProGuard Rules
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }

# Native StreamResolver (InnerTubeX + NewPipeExtractor + PoTokenWebView)
-keep class com.groovy.music.innertube.** { *; }
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}
-keep class com.metrolist.innertubex.** { *; }
-keep class org.schabi.newpipe.** { *; }
-keepattributes *Annotation*,InnerClasses
-dontwarn org.mozilla.javascript.**
-dontwarn org.jsoup.**
-dontwarn javax.naming.**
-dontwarn java.lang.management.**
-dontwarn io.ktor.**
-dontwarn kotlinx.serialization.**

# Audio Service and Just Audio
-keep class com.ryanheise.audioservice.** { *; }
-keep class com.ryanheise.just_audio.** { *; }

# AndroidX Media
-keep class androidx.media.** { *; }
-keep class androidx.media3.** { *; }
-keep class androidx.core.** { *; }

# SQLite
-keep class com.tekartik.sqflite.** { *; }

# OkHttp & Network
-dontwarn okhttp3.**
-dontwarn okio.**

# Google Play Core (deferred components not bundled)
-dontwarn com.google.android.play.core.**

# Resource identifiers for dynamic lookup by audio_service (getIdentifier)
-keepclassmembers class **.R$* {
    public static <fields>;
}
-keep class **.R$drawable { *; }
-keep class **.R$mipmap { *; }
-keep class **.R$raw { *; }

