# kotlinx.serialization keeps its generated serializers through its own consumer rules.
# Keep the stored models' names stable so saved JSON keeps decoding after minification.
-keep,includedescriptorclasses class app.drivecinema.**$$serializer { *; }
-keepclassmembers class app.drivecinema.** { *** Companion; }
-keepclasseswithmembers class app.drivecinema.** { kotlinx.serialization.KSerializer serializer(...); }
