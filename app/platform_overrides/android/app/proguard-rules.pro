# Preserve media_kit JNI & libmpv native bridge classes under R8/ProGuard
-keep class com.alexmercerind.media_kit.** { *; }
-keepclassmembers class com.alexmercerind.media_kit.** { *; }
-keep class com.alexmercerind.mediakitandroidhelper.** { *; }
-keepclassmembers class com.alexmercerind.mediakitandroidhelper.** { *; }

-keepclasseswithmembernames class * {
    native <methods>;
}
