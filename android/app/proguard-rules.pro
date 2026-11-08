# Only the Rust library calls into this class, over JNI, which R8 can't see.
-keep class cc.lxy.meteor.PlatformTrust { public static int check(java.lang.String, byte[]); }
