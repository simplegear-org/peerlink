# Minimal background call-action engine registers only storage/path plugins.
-keep class com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin { public <init>(); }
-keep class com.github.dart_lang.jni.JniPlugin { public <init>(); }
-keep class com.github.dart_lang.jni_flutter.JniFlutterPlugin { public <init>(); }
