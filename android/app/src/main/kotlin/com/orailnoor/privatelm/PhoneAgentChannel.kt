package com.orailnoor.privatelm

import android.app.Activity
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.ResolveInfo
import android.content.res.Configuration
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.CalendarContract
import android.provider.Settings
import android.speech.tts.TextToSpeech
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/** Connects lib/services/phone_agent/phone_device.dart to [PhoneAgentService]. */
class PhoneAgentChannel(private val activity: Activity, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "privatelm/phone_agent")
    private val mainHandler = Handler(Looper.getMainLooper())
    private var speech: TextToSpeech? = null
    private var speechReady = false
    private var waitingSpeech: String? = null

    private val onCommand = { command: String ->
        mainHandler.post { channel.invokeMethod("command", command) }
        Unit
    }

    init {
        channel.setMethodCallHandler(this)
        PhoneAgentService.onCommand = onCommand
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        // A newer activity may already have taken over the control.
        if (PhoneAgentService.onCommand === onCommand) {
            PhoneAgentService.onCommand = null
            // Nobody is left to answer its buttons.
            PhoneAgentService.instance?.show(null)
        }
        speech?.shutdown()
        speech = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "isEnabled" -> result.success(PhoneAgentService.instance != null)
                "openAccessibilitySettings" -> {
                    activity.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                    result.success(null)
                }
                "openAppInfo" -> {
                    activity.startActivity(
                        Intent(
                            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.fromParts("package", activity.packageName, null)
                        )
                    )
                    result.success(null)
                }
                "openCalendar" -> {
                    activity.startActivity(
                        Intent(Intent.ACTION_INSERT, CalendarContract.Events.CONTENT_URI)
                            .putExtra(CalendarContract.Events.TITLE, call.argument<String>("title"))
                            .putExtra(
                                CalendarContract.EXTRA_EVENT_BEGIN_TIME,
                                call.argument<Number>("begin")!!.toLong()
                            )
                    )
                    result.success(true)
                }
                "hideOwnApp" -> {
                    activity.moveTaskToBack(true)
                    result.success(null)
                }
                "speak" -> {
                    speak(call.argument<String>("text")!!)
                    result.success(null)
                }
                else -> onService(call, result)
            }
        } catch (e: Exception) {
            result.error("PHONE_AGENT", e.message ?: e.toString(), null)
        }
    }

    private fun onService(call: MethodCall, result: MethodChannel.Result) {
        val service = PhoneAgentService.instance
        if (service == null) {
            // Removing the control of a service that is already off is fine.
            if (call.method == "show") result.success(null)
            else result.error("OFF", "Screen control was turned off.", null)
            return
        }
        when (call.method) {
            "showsOwnApp" -> result.success(service.showsOwnApp())
            "screen" -> result.success(service.screen())
            "tap" -> service.tap(
                call.argument<Number>("x")!!.toFloat(),
                call.argument<Number>("y")!!.toFloat(), result::success
            )
            "type" -> result.success(service.type(call.argument<String>("text")!!))
            "scroll" -> result.success(service.scroll(call.argument<String>("direction")!!))
            "swipe" -> service.swipe(call.argument<String>("direction")!!, result::success)
            "key" -> result.success(service.key(call.argument<String>("name")!!))
            "openApp" -> result.success(openApp(service, call.argument<String>("name")!!))
            "screenshot" -> service.screenshot(result::success)
            "show" -> {
                service.show(call.arguments as Map<*, *>?)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** Best match by package, name, start of name, then part of the name. */
    private fun openApp(service: PhoneAgentService, wanted: String): String? {
        val packages = service.packageManager
        val query = wanted.trim().lowercase().removeSuffix(" app").trim()
        if (query.isEmpty()) return null
        val english = Configuration(service.resources.configuration).apply { setLocale(Locale.ENGLISH) }
        class App(found: ResolveInfo) {
            val activity: ActivityInfo = found.activityInfo
            val label = found.loadLabel(packages).toString()
            // The model says "Clock" also where the launcher shows "Uhr".
            private val original by lazy {
                val id = listOf(found.labelRes, activity.labelRes, activity.applicationInfo.labelRes)
                    .firstOrNull { it != 0 }
                if (id == null) null else runCatching {
                    service.createPackageContext(activity.packageName, 0)
                        .createConfigurationContext(english).getString(id)
                }.getOrNull()
            }
            val names by lazy { listOfNotNull(label, original).map { it.trim().lowercase() }.distinct() }
        }
        val apps = packages.queryIntentActivities(
            Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0
        ).map { App(it) }.sortedBy { it.label.length }
        val app = apps.firstOrNull { it.activity.packageName == wanted.trim() }
            ?: apps.firstOrNull { it.label.trim().lowercase() == query }
            ?: apps.firstOrNull { query in it.names }
            ?: apps.firstOrNull { it.names.any { name -> name.startsWith(query) } }
            ?: apps.firstOrNull { it.names.any { name -> query in name } }
            // "Google Maps" for an app that is only called "Maps".
            ?: apps.lastOrNull { it.names.any { name -> name.length > 2 && " $name " in " $query " } }
            ?: return null
        // The matched activity: one package can have several launcher icons.
        service.startActivity(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
            .setClassName(app.activity.packageName, app.activity.name)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK))
        return app.label
    }

    private fun speak(text: String) {
        waitingSpeech = text
        if (speech == null) {
            speech = TextToSpeech(activity.applicationContext) { status ->
                mainHandler.post {
                    speechReady = status == TextToSpeech.SUCCESS
                    if (speechReady) speech?.language = Locale.getDefault()
                    sayWaiting()
                }
            }
        } else {
            sayWaiting()
        }
    }

    private fun sayWaiting() {
        val text = waitingSpeech ?: return
        if (!speechReady) return
        waitingSpeech = null
        speech?.speak(text, TextToSpeech.QUEUE_FLUSH, null, "phone_agent")
    }
}
