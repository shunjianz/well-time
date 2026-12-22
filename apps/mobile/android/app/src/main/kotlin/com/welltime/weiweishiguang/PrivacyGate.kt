package com.welltime.weiweishiguang

import android.app.Activity
import android.content.Context
import android.content.SharedPreferences
import android.graphics.Color
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.util.Base64
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * 隐私门的 Android 原生侧（§8.13.5、§8.16.2 P1-4）。
 *
 * 三件事：
 *  1. 硬件密钥：Android Keystore，优先 StrongBox（独立安全芯片），不可用时退到 TEE；
 *     `LDK` 的 PIN 封装由这把不可导出的 AES-GCM 密钥再包一层，句柄是密文本身；
 *  2. 本地封装：按账号分槽存在 SharedPreferences（内容本身已是密文）；
 *  3. 后台遮罩：Activity 的 decorView 上盖一层与 App 同色的 View，`onPause` 立即生效，
 *     任务切换器的截图里不会露出照片。
 *
 * 通道名与参数见 `lib/platform/privacy_gate.dart`（两端逐字一致）。
 */
object PrivacyGate : MethodChannel.MethodCallHandler {
    private const val CHANNEL = "well_time/privacy_gate"
    private const val KEY_ALIAS = "wt.applock.hw.v1"
    private const val PREFS = "wt_privacy_gate"
    private const val ENVELOPE_PREFIX = "envelope:"
    private const val HANDLE_PREFIX = "aes:"

    private var appContext: Context? = null
    private var activity: Activity? = null
    private var maskView: View? = null

    fun attach(activity: Activity, messenger: BinaryMessenger) {
        this.activity = activity
        this.appContext = activity.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "hardwareKeyAvailable" -> result.success(hardwareKeyAvailable())
                "hardwareSeal" -> result.success(seal(call.arguments as String))
                "hardwareUnseal" -> result.success(unseal(call.arguments as String))
                "hardwareRemove" -> {
                    deleteHardwareKey()
                    result.success(null)
                }
                "appLockRead" -> result.success(readEnvelope(call.arguments as String))
                "appLockWrite" -> {
                    val args = call.arguments as Map<*, *>
                    writeEnvelope(args["userId"] as String, args["value"] as String)
                    result.success(null)
                }
                "appLockClear" -> {
                    clearEnvelope(call.arguments as String)
                    result.success(null)
                }
                "showMask" -> {
                    showMask()
                    result.success(null)
                }
                "hideMask" -> {
                    hideMask()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("PRIVACY_GATE", e.message ?: e.javaClass.simpleName, null)
        }
    }

    // ---- 硬件密钥（Keystore / StrongBox）----

    fun hardwareKeyAvailable(): Boolean = try {
        loadOrCreateKey()
        true
    } catch (_: Exception) {
        false
    }

    private fun loadOrCreateKey(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = store.getEntry(KEY_ALIAS, null) as? KeyStore.SecretKeyEntry
        if (existing != null) return existing.secretKey
        return generateKey()
    }

    private fun generateKey(): SecretKey {
        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            "AndroidKeyStore",
        )
        // StrongBox 优先：独立芯片，密钥不出安全域；机型没有就退回 TEE。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                generator.init(keySpec(strongBox = true))
                return generator.generateKey()
            } catch (_: StrongBoxUnavailableException) {
                // 预期降级：该机型没有 StrongBox。
            } catch (_: Exception) {
                // 个别厂商实现会抛别的异常，同样降级。
            }
        }
        generator.init(keySpec(strongBox = false))
        return generator.generateKey()
    }

    private fun keySpec(strongBox: Boolean): KeyGenParameterSpec {
        val builder = KeyGenParameterSpec
            .Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
        if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            builder.setIsStrongBoxBacked(true)
        }
        return builder.build()
    }

    private fun seal(plainBase64: String): String {
        val plain = Base64.decode(plainBase64, Base64.NO_WRAP)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, loadOrCreateKey())
        val body = cipher.doFinal(plain)
        // 句柄 = iv ‖ 密文：解开时必须回到同一台设备的 Keystore。
        val blob = cipher.iv + body
        return HANDLE_PREFIX + Base64.encodeToString(blob, Base64.NO_WRAP)
    }

    private fun unseal(handle: String): String? {
        if (!handle.startsWith(HANDLE_PREFIX)) return null
        return try {
            val blob = Base64.decode(handle.removePrefix(HANDLE_PREFIX), Base64.NO_WRAP)
            if (blob.size <= 12) return null
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(
                Cipher.DECRYPT_MODE,
                loadOrCreateKey(),
                GCMParameterSpec(128, blob, 0, 12),
            )
            val plain = cipher.doFinal(blob, 12, blob.size - 12)
            Base64.encodeToString(plain, Base64.NO_WRAP)
        } catch (_: Exception) {
            null
        }
    }

    private fun deleteHardwareKey() {
        try {
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            if (store.containsAlias(KEY_ALIAS)) store.deleteEntry(KEY_ALIAS)
        } catch (_: Exception) {
            // 删除失败不影响主流程：换机后句柄本来也解不开。
        }
    }

    // ---- 本地封装（按账号分槽）----

    private fun prefs(): SharedPreferences =
        appContext!!.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun readEnvelope(userId: String): String? =
        prefs().getString(ENVELOPE_PREFIX + userId, null)

    private fun writeEnvelope(userId: String, value: String) {
        prefs().edit().putString(ENVELOPE_PREFIX + userId, value).apply()
    }

    private fun clearEnvelope(userId: String) {
        prefs().edit().remove(ENVELOPE_PREFIX + userId).apply()
    }

    // ---- 后台遮罩（Activity 层）----

    fun showMask() {
        val host = activity ?: return
        host.runOnUiThread {
            val current = maskView
            if (current != null) {
                current.visibility = View.VISIBLE
                return@runOnUiThread
            }
            val root = host.findViewById<View>(android.R.id.content) as? FrameLayout ?: return@runOnUiThread
            val cover = FrameLayout(host).apply {
                setBackgroundColor(Color.parseColor("#F6F3EE"))
            }
            val box = LinearLayout(host).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER
            }
            box.addView(
                TextView(host).apply {
                    text = "娓娓时光已锁定"
                    setTextColor(Color.parseColor("#6B655C"))
                    textSize = 15f
                },
            )
            cover.addView(
                box,
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    Gravity.CENTER,
                ),
            )
            root.addView(
                cover,
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                ),
            )
            maskView = cover
        }
    }

    fun hideMask() {
        val host = activity ?: return
        host.runOnUiThread {
            val cover = maskView ?: return@runOnUiThread
            (cover.parent as? FrameLayout)?.removeView(cover)
            maskView = null
        }
    }
}
