package com.orailnoor.privatelm

import android.util.Log
import com.google.mlkit.genai.common.DownloadStatus
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.prompt.Generation
import com.google.mlkit.genai.prompt.GenerativeModel
import com.google.mlkit.genai.prompt.TextPart
import com.google.mlkit.genai.prompt.generateContentRequest
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/**
 * Exposes Android's built-in Gemini Nano (AICore via the ML Kit GenAI
 * Prompt API) to Flutter.
 *
 * Channel: com.orailnoor.privatelm/system_ai
 *   availability -> {available, downloadable, engineName, status, reason}
 *   download     -> downloads Gemini Nano when the device reports it as
 *                   downloadable, progress is pushed as onDownloadProgress
 *   generate     -> streams deltas as onToken, returns the full text
 *   cancel       -> stops the running generation
 *   dispose      -> stops everything and releases the model
 */
class SystemAiChannel(messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "com.orailnoor.privatelm/system_ai"
        private const val TAG = "SystemAi"
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var model: GenerativeModel? = null
    private var generationJob: Job? = null
    private var downloadJob: Job? = null

    init {
        channel.setMethodCallHandler(this)
    }

    private fun model(): GenerativeModel =
        model ?: Generation.getClient().also { model = it }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "availability" -> availability(result)
            "download" -> download(result)
            "generate" -> generate(call, result)
            "cancel" -> {
                generationJob?.cancel()
                generationJob = null
                result.success(null)
            }
            "dispose" -> {
                dispose()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun availability(result: MethodChannel.Result) {
        scope.launch {
            var payload: Map<String, Any?>
            try {
                val status = model().checkStatus()
                payload = mapOf(
                    "available" to (status == FeatureStatus.AVAILABLE),
                    "downloadable" to (status == FeatureStatus.DOWNLOADABLE),
                    "engineName" to "Gemini Nano",
                    "status" to statusName(status),
                    "reason" to statusReason(status),
                )
            } catch (e: Exception) {
                Log.w(TAG, "Gemini Nano availability check failed", e)
                payload = mapOf(
                    "available" to false,
                    "downloadable" to false,
                    "engineName" to "Gemini Nano",
                    "status" to "error",
                    "reason" to (e.message ?: e.toString()),
                )
            }
            result.success(payload)
        }
    }

    private fun statusName(status: Int): String = when (status) {
        FeatureStatus.AVAILABLE -> "available"
        FeatureStatus.DOWNLOADABLE -> "downloadable"
        FeatureStatus.DOWNLOADING -> "downloading"
        FeatureStatus.UNAVAILABLE -> "unavailable"
        else -> "unknown"
    }

    private fun statusReason(status: Int): String? = when (status) {
        FeatureStatus.AVAILABLE -> null
        FeatureStatus.DOWNLOADABLE -> "Gemini Nano can be downloaded"
        FeatureStatus.DOWNLOADING -> "Gemini Nano is downloading"
        FeatureStatus.UNAVAILABLE ->
            "Gemini Nano is not supported on this device (AICore missing or outdated)"
        else -> "Unknown Gemini Nano status: $status"
    }

    private fun download(result: MethodChannel.Result) {
        if (downloadJob?.isActive == true) {
            result.error("DOWNLOAD_RUNNING", "Gemini Nano is already downloading.", null)
            return
        }
        downloadJob = scope.launch {
            var failure: String? = null
            try {
                model().download().collect { status ->
                    when (status) {
                        is DownloadStatus.DownloadProgress -> {
                            channel.invokeMethod(
                                "onDownloadProgress",
                                mapOf(
                                    "downloaded" to status.totalBytesDownloaded,
                                    "total" to 0,
                                ),
                            )
                        }
                        is DownloadStatus.DownloadFailed -> {
                            failure = status.e.message ?: status.e.toString()
                        }
                        else -> Unit // Started / Completed
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failure = e.message ?: e.toString()
            }
            if (failure != null) {
                result.error("DOWNLOAD_FAILED", failure, null)
            } else {
                result.success(true)
            }
        }
    }

    private fun generate(call: MethodCall, result: MethodChannel.Result) {
        if (generationJob?.isActive == true) {
            result.error("BUSY", "A system AI request is already running.", null)
            return
        }
        val prompt = call.argument<String>("prompt")
        if (prompt.isNullOrBlank()) {
            result.error("INVALID_ARGUMENT", "prompt is required", null)
            return
        }
        val systemPrompt = call.argument<String>("systemPrompt")
        val history = call.argument<List<Map<String, String>>>("history") ?: emptyList()
        val requestedMaxTokens = call.argument<Int>("maxTokens")
        val requestedTemperature = (call.argument<Number>("temperature"))?.toFloat()

        generationJob = scope.launch {
            val fullResponse = StringBuilder()
            try {
                // The ML Kit prompt API takes plain text; keep the roles in
                // the transcript so Gemini Nano still sees the turn structure.
                val effectivePrompt = buildString {
                    if (!systemPrompt.isNullOrBlank()) {
                        append("System: ").append(systemPrompt).append("\n\n")
                    }
                    for (message in history) {
                        val text = message["content"].orEmpty()
                        if (text.isBlank()) continue
                        append(
                            if (message["role"] == "assistant") "Assistant: " else "User: "
                        ).append(text).append("\n")
                    }
                    append("User: ").append(prompt)
                }

                val request = generateContentRequest(TextPart(effectivePrompt)) {
                    if (requestedMaxTokens != null && requestedMaxTokens > 0) {
                        maxOutputTokens = requestedMaxTokens
                    }
                    if (requestedTemperature != null) {
                        temperature = requestedTemperature
                    }
                }

                model().generateContentStream(request).collect { chunk ->
                    val text = chunk.candidates.firstOrNull()?.text.orEmpty()
                    if (text.isNotEmpty()) {
                        fullResponse.append(text)
                        channel.invokeMethod("onToken", text)
                    }
                }
                result.success(fullResponse.toString())
            } catch (e: CancellationException) {
                // The user stopped the generation: hand back what was produced.
                result.success(fullResponse.toString())
            } catch (e: Exception) {
                Log.e(TAG, "Gemini Nano generation failed", e)
                result.error("GENERATION_FAILED", e.message ?: e.toString(), null)
            } finally {
                generationJob = null
            }
        }
    }

    fun dispose() {
        generationJob?.cancel()
        downloadJob?.cancel()
        generationJob = null
        downloadJob = null
        scope.cancel()
        channel.setMethodCallHandler(null)
        try {
            model?.close()
        } catch (e: Exception) {
            Log.w(TAG, "Failed to close Gemini Nano client", e)
        }
        model = null
    }
}
