# Rhino 1.7.x references java.beans classes that are absent on Android.
-dontwarn java.beans.**
-dontwarn org.mozilla.javascript.**

# The JS engine resolves rule scripts and Java host classes dynamically at runtime.
-keep class org.mozilla.javascript.** { *; }
-keep class org.jsoup.** { *; }

# Preserve generic/annotation metadata used by Rhino reflection and jsoup selectors.
-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod,Exceptions

# Commons Compress / XZ / Junrar optional desktop/slf4j refs on Android
-dontwarn org.slf4j.**
-dontwarn javax.naming.**
-dontwarn java.lang.management.**
-dontwarn org.apache.commons.compress.**
-dontwarn com.github.junrar.**
