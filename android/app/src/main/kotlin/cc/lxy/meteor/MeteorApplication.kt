package cc.lxy.meteor

import android.app.Application

/**
 * Connects the Rust library to [PlatformTrust] before Meteor's code runs in
 * the process, including a Flutter engine started in the background for a
 * push, so its TLS trusts servers by Android's rules from the first request.
 * The native side looks the class up here, on a thread whose class loader
 * knows the app's classes.
 */
class MeteorApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        System.loadLibrary("hub")
        initPlatformTls()
    }

    private external fun initPlatformTls()
}
