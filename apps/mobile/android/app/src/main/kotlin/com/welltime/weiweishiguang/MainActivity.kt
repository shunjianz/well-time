package com.welltime.weiweishiguang

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * 主 Activity：注册隐私门通道，并在生命周期里直接盖 / 收遮罩。
 *
 * 遮罩必须在 `onPause` 里同步生效（早于系统截图），所以不依赖 Flutter 侧的通知。
 */
class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        PrivacyGate.attach(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    override fun onResume() {
        super.onResume()
        PrivacyGate.hideMask()
    }

    override fun onPause() {
        PrivacyGate.showMask()
        super.onPause()
    }
}
