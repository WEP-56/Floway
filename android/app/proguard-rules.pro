# Rust JNI resolves these names and calls protect directly from IO threads.
-keep class io.flvpcore.app.CoreNative { *; }
-keepclassmembers class io.flvpcore.app.ProxyService {
    public boolean protectSocket(int);
}
