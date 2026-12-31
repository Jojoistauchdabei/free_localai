package com.write4me.llama_flutter_android

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.concurrent.atomic.AtomicBoolean

class LlamaFlutterAndroidPlugin : FlutterPlugin, LlamaHostApi, ActivityAware {
    private lateinit var context: Context
    private lateinit var flutterApi: LlamaFlutterApi
    private val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    private var generationJob: Job? = null
    private val isModelLoaded = AtomicBoolean(false)
    private val isStopping = AtomicBoolean(false)
    private var currentModelPath: String? = null
    private var nativeLoadError: Throwable? = null
    private var nativeReady = false
    private var clusterChannel: ClusterChannel? = null
    private var toolsChannel: MethodChannel? = null

    companion object {
        private const val TAG = "LlamaFlutterPlugin"
        /** llama.cpp mtmd's default media marker (mtmd_default_marker()). */
        private const val MEDIA_MARKER = "<__media__>"
        /** Error prefix: text model loaded, but its vision file did not. */
        const val VISION_LOAD_FAILED = "VISION_LOAD_FAILED:"

        /**
         * Held by whoever uses the native model: load, generate, speed test,
         * clear and free. The native side has one global context, so using it
         * from two threads, or freeing it mid-answer, crashes the app. Shared
         * by all plugin instances, because the native state is too.
         */
        private val nativeLock = Mutex()
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        Log.i(TAG, "Attaching llama Flutter plugin")
        context = binding.applicationContext
        flutterApi = LlamaFlutterApi(binding.binaryMessenger)
        LlamaHostApi.setUp(binding.binaryMessenger, this)
        clusterChannel = ClusterChannel(context, binding.binaryMessenger, scope)
        toolsChannel = MethodChannel(binding.binaryMessenger, "llama_flutter_android/engine").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "bench" -> bench(call.argument<Int>("threads") ?: 1, result)
                    "progress" -> result.success(
                        if (isModelLoaded.get()) nativeProgress() else LongArray(3))
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        clusterChannel?.dispose()
        clusterChannel = null
        toolsChannel?.setMethodCallHandler(null)
        toolsChannel = null
        LlamaHostApi.setUp(binding.binaryMessenger, null)
        if (nativeReady) nativeStop()
        scope.cancel()
        // The running call needs a moment to end; waiting here would freeze
        // the main thread.
        CoroutineScope(Dispatchers.Default).launch {
            nativeLock.withLock {
                if (isModelLoaded.getAndSet(false)) {
                    nativeFreeModel()
                    stopInferenceService()
                }
            }
        }
    }

    // The cluster channel needs the window (keep the screen on while sharing).
    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        clusterChannel?.activity = binding.activity
    }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        clusterChannel?.activity = binding.activity
    }
    override fun onDetachedFromActivityForConfigChanges() {
        clusterChannel?.activity = null
    }
    override fun onDetachedFromActivity() {
        clusterChannel?.activity = null
    }

    override fun loadModel(config: ModelConfig, callback: (Result<Unit>) -> Unit) {
        ensureNativeLoaded()?.let {
            callback(Result.failure(it))
            return
        }

        scope.launch {
            var serviceStarted = false
            try {
                nativeLock.withLock {
                    // Start foreground service for long-running task. Android
                    // refuses that while the app is in the background; the
                    // model still works then.
                    try {
                        ContextCompat.startForegroundService(
                            context, Intent(context, InferenceService::class.java))
                        serviceStarted = true
                    } catch (e: IllegalStateException) {
                        Log.w(TAG, "Loading without a foreground service", e)
                    }

                    nativeLoadModel(
                        config.modelPath,
                        config.nThreads,
                        config.nThreadsBatch ?: 0L,
                        config.contextSize,
                        config.nGpuLayers ?: 0L,
                        config.nBatch ?: 0L,
                        config.nUbatch ?: 0L,
                        config.flashAttn ?: -1L,
                        config.kvTypeK ?: "",
                        config.kvTypeV ?: ""
                    ) { progress -> onMain { flutterApi.onLoadProgress(progress) {} } }

                    currentModelPath = config.modelPath
                    isModelLoaded.set(true)
                }

                // Vision projector for multimodal models. If it fails the text
                // model stays loaded; Dart sees VISION_LOAD_FAILED and carries
                // on text-only instead of reloading.
                val mmproj = config.mmprojPath
                val visionError = if (!mmproj.isNullOrBlank()) {
                    nativeLock.withLock { nativeLoadMmproj(mmproj, config.nThreads) }
                } else null

                onMain {
                    if (visionError != null) {
                        callback(Result.failure(
                            RuntimeException("$VISION_LOAD_FAILED $visionError")))
                    } else {
                        callback(Result.success(Unit))
                    }
                }
            } catch (e: Exception) {
                // Otherwise its notification stays although nothing runs.
                if (serviceStarted && !isModelLoaded.get()) stopInferenceService()
                onMain {
                    flutterApi.onError(e.message ?: "Failed to load model") {}
                    callback(Result.failure(e))
                }
            }
        }
    }

    /** Posts to the main thread, in the order of the calls. */
    private fun onMain(block: () -> Unit) {
        scope.launch(Dispatchers.Main) { block() }
    }

    /**
     * Asks the service to stop itself. Calling stopService before it reached
     * startForeground (a load that fails at once) would crash the app.
     */
    private fun stopInferenceService() {
        try {
            context.startService(Intent(context, InferenceService::class.java)
                .setAction(InferenceService.ACTION_STOP))
        } catch (e: IllegalStateException) {
            Log.w(TAG, "Inference service is not running", e)
        }
    }

    /**
     * Runs [native] as the only user of the model and reports its end. A
     * client that hangs up mid-stream (API server) or a quick stop and resend
     * leaves the previous answer still stopping; this one waits for it.
     */
    private fun runGeneration(
        callback: (Result<Unit>) -> Unit,
        native: (onToken: (String) -> Unit) -> Unit,
    ) {
        generationJob?.let {
            it.cancel()
            nativeStop()
        }
        generationJob = scope.launch {
            try {
                nativeLock.withLock {
                    // In this order: a stop from here on either cancelled this
                    // job already or its native flag survives.
                    nativeResetStop()
                    isStopping.set(false)
                    ensureActive()
                    check(isModelLoaded.get()) { "Model not loaded" }
                    val job = coroutineContext.job
                    native { token ->
                        if (job.isActive && !isStopping.get()) {
                            onMain { flutterApi.onToken(token) {} }
                        }
                    }
                    ensureActive()
                    if (!isStopping.get()) onMain { flutterApi.onDone {} }
                }
                onMain { callback(Result.success(Unit)) }
            } catch (e: CancellationException) {
                // Stopped or replaced by a newer answer.
                onMain { callback(Result.success(Unit)) }
            } catch (e: Exception) {
                val stopped = isStopping.get()
                onMain {
                    if (stopped) {
                        callback(Result.success(Unit))
                    } else {
                        flutterApi.onError(e.message ?: "Generation failed") {}
                        callback(Result.failure(e))
                    }
                }
            }
        }
    }

    private fun bench(threads: Int, result: MethodChannel.Result) {
        scope.launch {
            try {
                val speeds = nativeLock.withLock {
                    check(isModelLoaded.get()) { "Model not loaded" }
                    nativeBench(threads)
                }
                onMain { result.success(speeds) }
            } catch (e: Exception) {
                onMain { result.error("BENCH_FAILED", e.message, null) }
            }
        }
    }

    override fun generate(request: GenerateRequest, callback: (Result<Unit>) -> Unit) {
        ensureNativeLoaded()?.let {
            callback(Result.failure(it))
            return
        }

        if (!isModelLoaded.get()) {
            callback(Result.failure(IllegalStateException("Model not loaded")))
            return
        }

        runGeneration(callback) { onToken ->
            nativeGenerate(
                request.prompt,
                null,
                request.maxTokens,
                request.temperature,
                request.topP,
                request.topK,
                request.minP,
                request.typicalP,
                request.repeatPenalty,
                request.frequencyPenalty,
                request.presencePenalty,
                request.repeatLastN,
                request.mirostat,
                request.mirostatTau,
                request.mirostatEta,
                request.seed ?: -1L,  // Use -1 for random seed
                request.penalizeNewline,
                onToken
            )
        }
    }

    override fun stop(callback: (Result<Unit>) -> Unit) {
        isStopping.set(true)
        generationJob?.cancel()
        if (nativeReady) {
            nativeStop()
        }
        callback(Result.success(Unit))
    }

    override fun dispose(callback: (Result<Unit>) -> Unit) {
        stop { }
        scope.launch {
            try {
                nativeLock.withLock {
                    if (isModelLoaded.getAndSet(false)) {
                        nativeFreeModel()
                        stopInferenceService()
                    }
                }
                onMain { callback(Result.success(Unit)) }
            } catch (e: Exception) {
                onMain { callback(Result.failure(e)) }
            }
        }
    }

    override fun generateChat(request: ChatRequest, callback: (Result<Unit>) -> Unit) {
        ensureNativeLoaded()?.let {
            callback(Result.failure(it))
            return
        }

        if (!isModelLoaded.get()) {
            callback(Result.failure(IllegalStateException("Model not loaded")))
            return
        }

        runGeneration(callback) { onToken ->
            // Only the newest image is sent (earlier ones stay as text).
            // Its message gets llama.cpp's media marker, which the native
            // side replaces with the encoded image.
            val imageIndex = request.messages.indexOfLast { !it.imagePath.isNullOrBlank() }
            val imagePath = if (imageIndex >= 0) request.messages[imageIndex].imagePath else null

            // Format the chat messages using the template manager
            val formattedPrompt = ChatTemplateManager.formatMessages(
                request.messages.mapIndexed { i, msg ->
                    val content = if (i == imageIndex) "$MEDIA_MARKER\n${msg.content}" else msg.content
                    TemplateChatMessage(msg.role, content)
                },
                request.template,
                currentModelPath
            )

            if (imagePath != null) {
                Log.i(TAG, "Image turn: message $imageIndex of ${request.messages.size}, " +
                    "marker in prompt=${formattedPrompt.contains(MEDIA_MARKER)}")
            }
            nativeGenerate(
                formattedPrompt,
                imagePath,
                request.maxTokens.toLong(),
                request.temperature.toDouble(),
                request.topP.toDouble(),
                request.topK.toLong(),
                request.minP.toDouble(),
                request.typicalP.toDouble(),
                request.repeatPenalty.toDouble(),
                request.frequencyPenalty.toDouble(),
                request.presencePenalty.toDouble(),
                request.repeatLastN.toLong(),
                request.mirostat.toLong(),
                request.mirostatTau.toDouble(),
                request.mirostatEta.toDouble(),
                request.seed ?: -1L,  // Use -1 for random seed
                request.penalizeNewline,
                onToken
            )
        }
    }

    override fun getSupportedTemplates(): List<String> {
        return ChatTemplateManager.getSupportedTemplates()
    }

    override fun isModelLoaded(): Boolean {
        return isModelLoaded.get()
    }

    override fun getContextInfo(): ContextInfo {
        ensureNativeLoaded()?.let { throw it }

        val tokensUsed = nativeGetTokensUsed().toLong()
        val contextSize = nativeGetContextSize().toLong()
        val usagePercentage = if (contextSize > 0) {
            (tokensUsed.toDouble() / contextSize.toDouble() * 100.0)
        } else {
            0.0
        }
        
        return ContextInfo(
            tokensUsed = tokensUsed,
            contextSize = contextSize,
            usagePercentage = usagePercentage
        )
    }

    override fun clearContext(callback: (Result<Unit>) -> Unit) {
        ensureNativeLoaded()?.let {
            callback(Result.failure(it))
            return
        }

        scope.launch {
            try {
                nativeLock.withLock { nativeClearContext() }
                withContext(Dispatchers.Main) {
                    callback(Result.success(Unit))
                }
            } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    callback(Result.failure(e))
                }
            }
        }
    }

    override fun setSystemPromptLength(length: Long) {
        ensureNativeLoaded()?.let { throw it }
        nativeSetSystemPromptLength(length.toInt())
    }

    /**
     * Register a custom chat template
     * Allows users to provide their own template format at runtime
     */
    override fun registerCustomTemplate(name: String, content: String) {
        ChatTemplateManager.registerCustomTemplate(name, content)
    }

    /**
     * Unregister a custom chat template
     * Removes a previously registered custom template
     */
    override fun unregisterCustomTemplate(name: String) {
        ChatTemplateManager.unregisterCustomTemplate(name)
    }

    override fun detectGpu(callback: (Result<GpuInfo>) -> Unit) {
        ensureNativeLoaded()?.let {
            callback(Result.failure(it))
            return
        }

        scope.launch {
            try {
                // Loading the Vulkan backend initialises the driver, so skip it
                // entirely on devices where that step itself is risky.
                if (isGpuEligibleSoc()) {
                    nativeInitBackends(context.applicationInfo.nativeLibraryDir, true)
                } else {
                    Log.i(TAG, "GPU offload not enabled for SoC ${socDescription()}")
                }
                val outStats = LongArray(2) { -1L }
                val gpuName: String? = nativeDetectGpu(outStats)
                val vulkanSupported = gpuName != null
                val apiVersion = outStats[0]
                val deviceLocalMemory = outStats[1]

                val activityManager = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
                val memInfo = ActivityManager.MemoryInfo()
                activityManager.getMemoryInfo(memInfo)
                val freeRamBytes = memInfo.availMem

                val recommendedGpuLayers = computeRecommendedLayers(
                    vulkanSupported = vulkanSupported,
                    gpuName = gpuName ?: "",
                    freeRamBytes = freeRamBytes,
                    deviceLocalMemoryBytes = deviceLocalMemory
                )

                withContext(Dispatchers.Main) {
                    callback(Result.success(GpuInfo(
                        vulkanSupported = vulkanSupported,
                        gpuName = gpuName ?: "None",
                        vulkanApiVersion = apiVersion,
                        deviceLocalMemoryBytes = deviceLocalMemory,
                        freeRamBytes = freeRamBytes,
                        recommendedGpuLayers = recommendedGpuLayers.toLong()
                    )))
                }
            } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    callback(Result.success(GpuInfo(
                        vulkanSupported = false,
                        gpuName = "None",
                        vulkanApiVersion = -1L,
                        deviceLocalMemoryBytes = -1L,
                        freeRamBytes = -1L,
                        recommendedGpuLayers = 0L
                    )))
                }
            }
        }
    }

    private fun ensureNativeLoaded(): Throwable? {
        nativeLoadError?.let { return it }

        return try {
            System.loadLibrary("llama_jni")
            // Load the CPU backend now; the GPU backend is only loaded on
            // request by detectGpu() for eligible devices.
            nativeInitBackends(context.applicationInfo.nativeLibraryDir, false)
            nativeReady = true
            null
        } catch (t: Throwable) {
            nativeLoadError = t
            Log.e(TAG, "Failed to load llama native library", t)
            IllegalStateException("Failed to load llama native library: ${t.message}", t)
        }
    }

    /**
     * Coarse pre-Vulkan check, using only SoC info (no GPU driver touched):
     * Android 12+ (older Vulkan drivers are the ones that crash on init) and
     * not a Unisoc budget SoC (PowerVR / old Mali). Individual GPUs are then
     * filtered by name in [computeRecommendedLayers].
     */
    private fun isGpuEligibleSoc(): Boolean {
        // Tester override: create this file in the app's private files dir
        // (needs adb run-as/root) to try the GPU on any device.
        if (isGpuForced()) {
            Log.w(TAG, "GPU eligibility overridden by force_gguf_gpu")
            return true
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
        val maker = Build.SOC_MANUFACTURER.lowercase()
        return !(maker.contains("unisoc") || maker.contains("spreadtrum"))
    }

    /** GPUs whose Vulkan drivers are known to break llama.cpp. */
    private fun isBlockedGpu(gpuName: String): Boolean {
        val name = gpuName.lowercase()
        if (name.contains("powervr") || name.contains("img ")) return true
        if (name.contains("mali-t")) return true  // Midgard (pre-2016)
        val adreno = Regex("adreno.*?(\\d{3})").find(name)
        if (adreno != null) return adreno.groupValues[1].toInt() < 640
        return false
    }

    private fun isGpuForced(): Boolean =
        java.io.File(context.filesDir, "force_gguf_gpu").exists()

    private fun socDescription(): String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            "${Build.SOC_MANUFACTURER} ${Build.SOC_MODEL}"
        } else {
            "unknown (API ${Build.VERSION.SDK_INT})"
        }

    private fun computeRecommendedLayers(
        vulkanSupported: Boolean,
        gpuName: String,
        freeRamBytes: Long,
        deviceLocalMemoryBytes: Long
    ): Int {
        val GB = 1_073_741_824L
        val safeRam = (freeRamBytes * 0.7).toLong()
        // Phone GPUs share system RAM (UMA), so offloading needs no extra
        // memory and partial offload only adds CPU<->GPU traffic: all or none.
        return when {
            !vulkanSupported -> 0
            isBlockedGpu(gpuName) && !isGpuForced() -> 0
            safeRam < GB -> 0 // too little free RAM for GPU buffers + driver
            else -> 99
        }
    }

    // Native methods
    private external fun nativeLoadModel(
        path: String,
        nThreads: Long,
        nThreadsBatch: Long,
        contextSize: Long,
        nGpuLayers: Long,
        nBatch: Long,
        nUbatch: Long,
        flashAttn: Long,
        kvTypeK: String,
        kvTypeV: String,
        progressCallback: (Double) -> Unit
    )

    private external fun nativeGenerate(
        prompt: String,
        imagePath: String?,
        maxTokens: Long,
        temperature: Double,
        topP: Double,
        topK: Long,
        minP: Double,
        typicalP: Double,
        repeatPenalty: Double,
        frequencyPenalty: Double,
        presencePenalty: Double,
        repeatLastN: Long,
        mirostat: Long,
        mirostatTau: Double,
        mirostatEta: Double,
        seed: Long,
        penalizeNewline: Boolean,
        tokenCallback: (String) -> Unit
    )

    /** Returns null on success, otherwise why the vision file didn't load. */
    private external fun nativeLoadMmproj(path: String, nThreads: Long): String?
    private external fun nativeStop()
    private external fun nativeResetStop()
    /** {prompt tokens/s, generated tokens/s} with this many CPU threads. */
    private external fun nativeBench(nThreads: Int): DoubleArray
    /** {finished work counter, prompt tokens read, prompt tokens in total} */
    private external fun nativeProgress(): LongArray
    private external fun nativeFreeModel()
    private external fun nativeGetTokensUsed(): Int
    private external fun nativeGetContextSize(): Int
    private external fun nativeClearContext()
    private external fun nativeSetSystemPromptLength(length: Int)
    private external fun nativeDetectGpu(outStats: LongArray): String?
    private external fun nativeInitBackends(libDir: String, allowGpu: Boolean): Boolean
    // outStats[0] = vulkanApiVersion, outStats[1] = deviceLocalMemoryBytes
}
