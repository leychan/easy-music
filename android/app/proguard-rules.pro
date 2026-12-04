# ONNX Runtime 查找 Java 类和方法时使用 JNI。
-keep class ai.onnxruntime.** { *; }
# 分轨原生解码器通过 JNI 绑定。
-keep class dev.easymusic.easy_music.StemNativeDecoder { *; }
