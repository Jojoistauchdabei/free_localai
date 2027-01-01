// PrivateLM Linux bridge — a small C-ABI layer between the Flutter app and
// the vendored llama.cpp (see local_plugins/llama_flutter_android/android/
// src/main/cpp/llama.cpp). Exposes exactly what lib/services/
// inference_android.dart needs from the plugin's LlamaController:
//   load (background thread + progress), generateChat (streamed tokens via
//   callback), stop, context usage, free.
//
// Chat templating uses llama.cpp's `common` library, so every model with a
// Jinja chat template works — the same templates the Android/iOS builds use.
//
// Threading: both load and generation run on background threads; Dart polls
// state via plm_load_state()/plm_generate_state() and receives tokens /
// progress through function-pointer callbacks (NativeCallable.listener).
//
// Parallel chats: up to plm_set_parallel() generations share one context, each
// in its own KV sequence ("slot"). A single scheduler thread batches the next
// token of every running generation into one llama_decode call.
//
// Build (manual, llama.cpp libs in <build>/bin):
//   g++ -std=c++17 -shared -fPIC -O2 plm_bridge.cpp \
//       -I<llama.cpp>/include -I<llama.cpp>/common -I<llama.cpp>/ggml/include \
//       -I<build> -L<build>/bin -lllama -llama-common -lggml \
//       -o libplm_bridge.so

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <map>
#include <memory>
#include <mutex>
#include <random>
#include <stdexcept>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>

#include "llama.h"
#include "chat.h"
#include "common.h"
#include "fit.h"
#include "sampling.h"
#include "ggml-backend.h"
#include "ggml-rpc.h"
#include "gguf.h"
#include "mtmd.h"
#include "mtmd-helper.h"

#define PLM_BRIDGE_VERSION 3

// ── Global engine state (one model at a time, like the Android plugin) ──────

static llama_model *g_model = nullptr;
static llama_context *g_ctx = nullptr;
static common_chat_templates_ptr g_tmpls;

// Image projector (mmproj) of the loaded model, or null.
static mtmd_context *g_mtmd = nullptr;
static std::string g_media_marker;
static std::atomic<bool> g_vision_loaded{false};
static std::string g_vision_error; // guarded by g_load_error_mutex
static std::string g_next_mmproj;  // guarded by g_load_error_mutex
static std::string g_template_source;

// Copies for the polling getters: plm_free() may run on another thread, so
// they must not touch g_ctx.
static std::atomic<int> g_loaded_ctx{0}; // context size, 0 = no model
static std::atomic<int> g_loaded_slots{0};
static std::atomic<bool> g_loaded_on_gpu{false};
static std::atomic<int> g_perf_prompt_tokens{0};
static std::atomic<int> g_perf_decode_tokens{0};
static std::atomic<double> g_perf_prompt_ms{0.0};
static std::atomic<double> g_perf_decode_ms{0.0};

// The graphics driver failed (device lost). The loaded model is unusable and
// even freeing it would throw, so its memory is given up.
static std::atomic<bool> g_ctx_lost{false};
static std::atomic<bool> g_device_lost{false}; // until the app restarts

static std::atomic<bool> g_stop{false};
static std::mutex g_engine_mutex; // serializes load / start / free

static std::string g_last_error;
static std::mutex g_cluster_mutex;
static std::vector<std::string> g_cluster_endpoints;
static std::vector<float> g_cluster_weights;
static float g_cluster_local_weight = 1.0f;
static std::atomic<bool> g_worker_running{false};
static std::atomic<bool> g_worker_starting{false};
static std::thread g_worker_thread;
static std::mutex g_gpu_info_mutex;
static std::vector<std::string> g_gpu_names;
static std::vector<size_t> g_gpu_total;
static std::vector<double> g_gpu_speed;
static std::vector<double> g_gpu_check_speed;
// true when the device is an integrated GPU (its memory is system RAM).
static std::vector<bool> g_gpu_is_igpu;
static std::vector<int> g_gpu_errors;
static std::vector<bool> g_gpu_benchmarked;
static std::mutex g_gpu_selection_mutex;
static std::unordered_set<int> g_gpu_selection;
// false: no selection was ever made, every GPU may be used. true with an empty
// set: the user deselected every GPU (CPU only).
static bool g_gpu_selection_set = false;

// Background load state, polled from Dart.
static std::atomic<int> g_load_state{0}; // 0 idle, 1 running, 2 done, 3 failed
static std::atomic<float> g_load_progress{0.0f};
static std::mutex g_load_error_mutex;
static std::string g_load_error;

// Progress callback from Dart during load (NativeCallable.listener).
static void (*g_progress_cb)(float) = nullptr;

// ── Parallel generations ────────────────────────────────────────────────────

enum GenState { GEN_IDLE = 0, GEN_RUNNING = 1, GEN_DONE = 2, GEN_FAILED = 3 };

// One image inside GenJob::tokens. It takes n_tokens cells of the context but
// only n_pos positions.
struct GenMedia {
    size_t start = 0;
    size_t n_tokens = 0;
    llama_pos n_pos = 0;
    mtmd::input_chunk_ptr chunk;
    std::vector<float> embd; // encoded, until it is in the context
};

struct GenJob {
    int id = 0;

    // Request, consumed by the scheduler when the job is first admitted.
    std::vector<common_chat_msg> messages;
    std::string tools_json;  // OpenAI tools array; empty = no tools offered
    std::string tool_choice; // "auto" | "none" | "required"; empty = auto
    std::string json_schema; // the answer must match it; empty = free text
    std::vector<std::string> images; // image files, one per media marker
    bool thinking = true;
    int seed = -1;           // -1 = llama.cpp default
    double temperature = 0.7, top_p = 0.9, min_p = 0.05, repeat_penalty = 1.1;
    int top_k = 40, repeat_last_n = 64, max_tokens = 512;

    // Scheduler thread only.
    // Prompt + generated so far. Images are runs of negative values derived
    // from their content, so prefix reuse compares them like text.
    std::vector<llama_token> tokens;
    std::vector<GenMedia> media;
    size_t n_past = 0;               // tokens already in the KV cache
    size_t n_added = 0;              // tokens in the current batch
    int logits_at = -1;              // batch index to sample from, or -1
    int produced = 0;
    int slot = -1;
    llama_sampler *smpl = nullptr;
    // Used instead of smpl when tools are offered: keeps calls well-formed.
    common_sampler *tool_smpl = nullptr;
    bool prepared = false;
    bool opens_thought = false; // the prompt already ends with "<think>"
    // Set when tools are offered: separates tool-call syntax from the text,
    // so only parsed message content is streamed.
    std::unique_ptr<common_chat_session> session;
    std::string sent_content;
    std::string raw_output;

    std::atomic<bool> stop{false};
    std::atomic<bool> waiting{true};
    std::atomic<int> state{GEN_RUNNING};
    std::atomic<int> n_tokens{0};
    std::atomic<int> n_prompt{-1}; // -1 until the prompt is tokenized
    std::atomic<int> progress{0}; // decoded tokens, so callers can see life

    std::mutex out_mutex;
    std::deque<std::string> out;
    std::string error;
    std::string tool_calls = "[]"; // complete once state left GEN_RUNNING

    ~GenJob() {
        if (smpl) llama_sampler_free(smpl);
        if (tool_smpl) common_sampler_free(tool_smpl);
    }
};
using GenJobPtr = std::shared_ptr<GenJob>;

// One KV sequence. After a generation its tokens stay cached, so the next
// request that shares a prefix with it only prefills the suffix.
struct GenSlot {
    std::vector<llama_token> cached;
    GenJobPtr job;
    uint64_t last_used = 0;
};

static std::atomic<int> g_parallel{4}; // slots requested for the next load

static std::mutex g_jobs_mutex; // guards the values below
static std::condition_variable g_jobs_cv;
static std::map<int, GenJobPtr> g_jobs;
static std::deque<GenJobPtr> g_job_queue;
static std::atomic<bool> g_scheduler_exit{false}; // also read while decoding

static std::atomic<int> g_next_job_id{1};
static std::thread g_scheduler;            // guarded by g_engine_mutex
static std::vector<GenSlot> g_slots;       // scheduler thread only
static std::atomic<int> g_tokens_used{0};
static std::atomic<bool> g_clear_idle{false};
static std::atomic<int> g_prefix_reuse{1};

// Job behind the older single-generation API.
static std::mutex g_single_mutex;
static GenJobPtr g_single_job;
static std::string g_single_error;

// Load-time tuning overrides (0 / negative = llama.cpp default). The Dart
// side passes measured values; every field is optional.
struct PlmLoadConfig {
    int n_batch = 0;
    int n_ubatch = 0;
    int n_threads_batch = 0;
    int flash_attn = -1; // -1 auto, 0 off, 1 on
    int type_k = 0;      // ggml_type, 0 = F16
    int type_v = 0;
    int use_mmap = -1;   // -1 auto, 0 no, 1 yes
    int use_mlock = 0;
    std::string mmproj;
};

// When set, llama.cpp logs below warnings are dropped.
static std::atomic<bool> g_quiet{true};

static void bridge_log(ggml_log_level level, const char *text, void * /*user*/) {
    if (g_quiet && level < GGML_LOG_LEVEL_WARN) return;
    fputs(text, stderr);
}

static void set_error(std::string message) {
    g_last_error = std::move(message);
}

static void set_load_error(std::string message) {
    std::lock_guard<std::mutex> lock(g_load_error_mutex);
    g_load_error = std::move(message);
}

static bool gpu_selected(int index) {
    std::lock_guard<std::mutex> lock(g_gpu_selection_mutex);
    return !g_gpu_selection_set || g_gpu_selection.count(index) != 0;
}

static std::vector<ggml_backend_dev_t> gpu_devices(bool respect_selection = false) {
    std::vector<ggml_backend_dev_t> devices;
    int gpu_index = 0;
    for (size_t i = 0; i < ggml_backend_dev_count(); ++i) {
        auto device = ggml_backend_dev_get(i);
        // Cluster workers stay registered after a load and call themselves GPUs.
        if (ggml_backend_dev_backend_reg(device) == ggml_backend_rpc_reg()) continue;
        const auto type = ggml_backend_dev_type(device);
        if (type == GGML_BACKEND_DEVICE_TYPE_GPU ||
            type == GGML_BACKEND_DEVICE_TYPE_IGPU) {
            if (!respect_selection || gpu_selected(gpu_index)) {
                devices.push_back(device);
            }
            ++gpu_index;
        }
    }
    return devices;
}

// Result of a GPU memory stress test. write_bps is the host -> device write
// throughput in GB/s, check_bps the device -> host readback ("check") in GB/s.
// ok is false when the device failed the stress test (allocation failure or a
// readback verification mismatch) — a broken memory reports no usable speed.
struct GpuMemoryBenchmark {
    double write_bps = 0.0;
    double check_bps = 0.0;
    bool ok = false;
};

static GpuMemoryBenchmark benchmark_gpu(ggml_backend_dev_t device) {
    GpuMemoryBenchmark result{0.0, 0.0, false};
    auto backend = ggml_backend_dev_init(device, nullptr);
    auto buft = ggml_backend_dev_buffer_type(device);
    if (!backend || !buft) {
        if (backend) ggml_backend_free(backend);
        return result;
    }
    // Small on purpose: the caller waits for this test and the card may be in
    // use. Falls back to a smaller buffer on a full card.
    const size_t candidates[] = {
        256ull * 1024 * 1024,      // 256 MiB
        64ull * 1024 * 1024,       // 64 MiB
    };
    ggml_backend_buffer_t buffer = nullptr;
    size_t bytes = 0;
    for (const size_t size : candidates) {
        buffer = ggml_backend_buft_alloc_buffer(buft, size);
        if (buffer) {
            bytes = size;
            break;
        }
    }
    if (!buffer) {
        ggml_backend_free(backend);
        return result;
    }
    ggml_init_params init = {
        .mem_size = 1024 * 1024,
        .mem_buffer = nullptr,
        .no_alloc = true,
    };
    auto ctx = ggml_init(init);
    if (!ctx) {
        ggml_backend_buffer_free(buffer);
        ggml_backend_free(backend);
        return result;
    }
    auto tensor = ggml_new_tensor_1d(ctx, GGML_TYPE_F32, bytes / sizeof(float));
    auto base = ggml_backend_buffer_get_base(buffer);
    if (!base ||
        ggml_backend_tensor_alloc(buffer, tensor, base) != GGML_STATUS_SUCCESS) {
        ggml_free(ctx);
        ggml_backend_buffer_free(buffer);
        ggml_backend_free(backend);
        return result;
    }
    // Deterministic pseudo-random pattern: all-zero buffers would prove nothing
    // about stuck bits or aliasing, and a flat fill would not catch them either.
    // Moved in chunks: the backend keeps a host buffer as large as the largest
    // transfer until the app ends.
    constexpr size_t chunk = 8ull * 1024 * 1024;
    std::vector<uint8_t> pattern(chunk);
    std::vector<uint8_t> readback(chunk);
    uint32_t state = 0x12345678u;
    for (auto &byte : pattern) {
        state = state * 1664525u + 1013904223u;
        byte = (uint8_t)(state >> 24);
    }
    constexpr int rounds = 3;
    double write_seconds = 0.0;
    double check_seconds = 0.0;
    int mismatches = 0;
    auto seconds_since = [](std::chrono::steady_clock::time_point start) {
        return std::chrono::duration<double>(
                   std::chrono::steady_clock::now() - start).count();
    };
    // A stamp per chunk and round makes every chunk differ, so aliased or
    // stale memory is noticed.
    auto stamp = [&](int round, size_t offset) {
        const uint64_t value = ((uint64_t)round << 32) | (offset / chunk + 1);
        std::memcpy(pattern.data(), &value, sizeof(value));
    };
    try {
        for (int i = 0; i < rounds; ++i) {
            for (size_t at = 0; at < bytes; at += chunk) {
                stamp(i, at);
                const auto start = std::chrono::steady_clock::now();
                ggml_backend_tensor_set(tensor, pattern.data(), at, chunk);
                ggml_backend_synchronize(backend);
                write_seconds += seconds_since(start);
            }
            for (size_t at = 0; at < bytes; at += chunk) {
                stamp(i, at);
                const auto start = std::chrono::steady_clock::now();
                ggml_backend_tensor_get(tensor, readback.data(), at, chunk);
                ggml_backend_synchronize(backend);
                check_seconds += seconds_since(start);
                if (std::memcmp(pattern.data(), readback.data(), chunk) != 0) {
                    mismatches++;
                }
            }
        }
    } catch (const std::exception &e) {
        fprintf(stderr, "[plm_bridge] GPU test failed: %s\n", e.what());
        mismatches++;
    }
    ggml_free(ctx);
    ggml_backend_buffer_free(buffer);
    ggml_backend_free(backend);
    if (mismatches > 0) {
        // Readback verification failed — the memory under test is broken.
        return GpuMemoryBenchmark{0.0, 0.0, false};
    }
    result.write_bps = write_seconds > 0.0 ? (double)bytes * rounds / write_seconds / 1e9
                                         : 0.0;
    result.check_bps = check_seconds > 0.0 ? (double)bytes * rounds / check_seconds / 1e9
                                          : 0.0;
    result.ok = true;
    return result;
}

static void refresh_gpu_info(bool benchmark) {
    // The test takes seconds, so other callers must not wait for it.
    static std::mutex benchmark_mutex;
    std::unique_lock<std::mutex> benchmark_lock(benchmark_mutex, std::defer_lock);
    if (benchmark) benchmark_lock.lock();
    std::unique_lock<std::mutex> lock(g_gpu_info_mutex);
    const auto devices = gpu_devices();
    if (g_gpu_names.empty()) {
        for (auto device : devices) {
            size_t free = 0;
            size_t total = 0;
            ggml_backend_dev_memory(device, &free, &total);
            // dev_name() is just "Vulkan0" etc.; dev_description() carries the
            // real card name ("AMD Radeon RX 5700 XT …").
            const char *desc = ggml_backend_dev_description(device);
            g_gpu_names.emplace_back(
                desc && *desc ? desc : ggml_backend_dev_name(device));
            g_gpu_total.push_back(total);
            g_gpu_speed.push_back(0.0);
            g_gpu_check_speed.push_back(0.0);
            g_gpu_errors.push_back(0);
            g_gpu_benchmarked.push_back(false);
            g_gpu_is_igpu.push_back(ggml_backend_dev_type(device) ==
                                    GGML_BACKEND_DEVICE_TYPE_IGPU);
        }
    }
    if (!benchmark) return;
    // Never stress a GPU the user deselected: it is reserved for other work.
    // It is measured on the next benchmark after it is selected again.
    for (size_t i = 0; i < devices.size() && i < g_gpu_names.size(); ++i) {
        if (g_gpu_benchmarked[i] || !gpu_selected((int)i)) continue;
        lock.unlock();
        const auto bench = benchmark_gpu(devices[i]);
        lock.lock();
        g_gpu_speed[i] = bench.ok ? bench.write_bps : 0.0;
        g_gpu_check_speed[i] = bench.ok ? bench.check_bps : 0.0;
        g_gpu_errors[i] = bench.ok ? 0 : 1;
        g_gpu_benchmarked[i] = true;
    }
}

static bool load_progress_cb(float progress, void * /*user*/) {
    float normalized = progress;
    if (normalized < 0) normalized = 0;
    if (normalized > 1) normalized /= 100; // some paths report 0..100
    g_load_progress = normalized;
    if (g_progress_cb) g_progress_cb(normalized);
    return !g_stop; // returning true continues the load
}

static size_t free_memory(ggml_backend_dev_t device) {
    size_t free = 0, total = 0;
    ggml_backend_dev_memory(device, &free, &total);
    return free;
}

// No speed is known here; own memory, then its size, is the best guess.
static ggml_backend_dev_t best_gpu(const std::vector<ggml_backend_dev_t> &gpus) {
    if (gpus.empty()) return nullptr;
    auto rank = [](ggml_backend_dev_t device) {
        size_t free = 0, total = 0;
        ggml_backend_dev_memory(device, &free, &total);
        return std::make_pair(
            ggml_backend_dev_type(device) == GGML_BACKEND_DEVICE_TYPE_GPU, total);
    };
    return *std::max_element(gpus.begin(), gpus.end(), [&](auto a, auto b) {
        return rank(a) < rank(b);
    });
}

// Room for the desktop, which shares the card.
static constexpr size_t kGpuMargin = 512ULL * 1024 * 1024;

// With several cards selected: true when [best] holds the whole model alone.
// Cards work on their layers one after the other, so a split over a slower
// card only pays off when the model does not fit the best one.
static bool fits_alone(const std::string &model_path,
                       const llama_model_params &base,
                       const llama_context_params &cparams,
                       ggml_backend_dev_t best, size_t reserve) {
    ggml_backend_dev_t only[] = {best, nullptr};
    auto params = base;
    auto context = cparams;
    params.devices = only;
    params.tensor_split = nullptr;
    params.split_mode = LLAMA_SPLIT_MODE_NONE;
    const int all_layers = llama_model_default_params().n_gpu_layers;
    params.n_gpu_layers = all_layers;
    std::vector<llama_model_tensor_buft_override> overrides(
        llama_max_tensor_buft_overrides(), {nullptr, nullptr});
    std::vector<float> split(llama_max_devices(), 0.0f);
    std::vector<size_t> margins(llama_max_devices(), kGpuMargin + reserve);
    const auto status = common_fit_params(
        {model_path}, &params, &context, split.data(), overrides.data(),
        margins.data(), context.n_ctx, nullptr, GGML_LOG_LEVEL_ERROR);
    // Untouched parameters mean that everything fits.
    return status == COMMON_PARAMS_FIT_STATUS_SUCCESS &&
                   params.n_gpu_layers == all_layers &&
                   !params.tensor_buft_overrides;
}

// Lets a stop interrupt the current prompt piece on the CPU. Only when nobody
// waits for the batch any more: an aborted batch is lost for every chat in it.
static std::vector<GenJob *> g_batch_jobs; // empty = not interruptible

static bool abort_decode(void * /*user*/) {
    if (g_batch_jobs.empty()) return false;
    if (g_scheduler_exit) return true;
    return std::all_of(g_batch_jobs.begin(), g_batch_jobs.end(),
                       [](GenJob *job) { return job->stop.load(); });
}

static void set_vision_error(std::string message) {
    std::lock_guard<std::mutex> lock(g_load_error_mutex);
    g_vision_error = std::move(message);
}

// Without a working projector the model still answers text.
static void load_vision(const PlmLoadConfig &cfg, const llama_model *model,
                        const llama_context_params &cparams,
                        ggml_backend_dev_t gpu, size_t gpu_bytes) {
    // Random, so that no message text can pretend to be an image.
    std::random_device random;
    g_media_marker = "<__media_" + std::to_string(random()) +
                     std::to_string(random()) + "__>";
    auto params = mtmd_context_params_default();
    params.media_marker = g_media_marker.c_str();
    params.print_timings = false;
    params.n_threads = cparams.n_threads;
    params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO;
    params.progress_callback = [](float, void *) { return !g_stop.load(); };
    try {
        if (gpu && gpu_bytes > 0 && free_memory(gpu) >= gpu_bytes) {
            params.use_gpu = true;
            params.device = gpu;
            g_mtmd = mtmd_init_from_file(cfg.mmproj.c_str(), model, params);
        }
        if (!g_mtmd && !g_stop) {
            params.use_gpu = false;
            params.device = nullptr;
            g_mtmd = mtmd_init_from_file(cfg.mmproj.c_str(), model, params);
        }
    } catch (const std::exception &e) {
        fprintf(stderr, "[plm_bridge] projector: %s\n", e.what());
    }
    if (!g_mtmd) {
        set_vision_error("The image file (mmproj) could not be loaded or does "
                         "not belong to this model.");
    } else if (!mtmd_support_vision(g_mtmd)) {
        mtmd_free(g_mtmd);
        g_mtmd = nullptr;
        set_vision_error("The mmproj file does not support images.");
    }
    g_vision_loaded = g_mtmd != nullptr;
}

// The model's transformer block count from its GGUF header, or -1.
static int block_count(const std::string &model_path) {
    gguf_context *gguf = gguf_init_from_file(
        model_path.c_str(), {/* .no_alloc = */ true, /* .ctx = */ nullptr});
    if (!gguf) return -1;
    int count = -1;
    const int64_t arch = gguf_find_key(gguf, "general.architecture");
    if (arch >= 0 && gguf_get_kv_type(gguf, arch) == GGUF_TYPE_STRING) {
        const std::string key =
            std::string(gguf_get_val_str(gguf, arch)) + ".block_count";
        const int64_t id = gguf_find_key(gguf, key.c_str());
        if (id >= 0 && gguf_get_kv_type(gguf, id) == GGUF_TYPE_UINT32) {
            count = (int)gguf_get_val_u32(gguf, id);
        }
    }
    gguf_free(gguf);
    return count;
}

struct ClusterSplit {
    std::vector<float> devices; // local GPUs, then remote devices
    int cpu_layers = 0;         // first layers, kept in this computer's RAM
};

// Shares a model between this computer and its workers. The local weight and
// the remote ones use the same unit. The local share goes to the graphics
// cards as far as their free memory reaches, the rest stays on the CPU.
static ClusterSplit split_cluster(const std::vector<size_t> &gpu_free,
                                  float local_weight,
                                  const std::vector<float> &remote_weights,
                                  double model_bytes, int n_layer) {
    double total = std::max(local_weight, 0.0f);
    const double local = total;
    for (float weight : remote_weights) total += weight;
    double room = 0;
    for (size_t free : gpu_free) room += (double)free;
    const double local_share = local / total;
    // 10 % on top of the file for the KV cache and working buffers.
    const double on_gpu =
        std::min(local_share, room / std::max(model_bytes * 1.1, 1.0));
    ClusterSplit split;
    for (size_t free : gpu_free) {
        split.devices.push_back(
            room > 0 ? (float)(on_gpu * (double)free / room) : 0.0f);
    }
    for (float weight : remote_weights) {
        split.devices.push_back((float)(weight / total));
    }
    split.cpu_layers = (int)std::lround(n_layer * (local_share - on_gpu));
    return split;
}

static void background_load(std::string model_path,
                            std::string extra_shard_path, int n_ctx,
                            int n_threads, int n_gpu_layers,
                            PlmLoadConfig cfg) {
    g_load_state = 1;
    g_load_progress = 0.0f;

    auto params = llama_model_default_params();
    params.n_gpu_layers = n_gpu_layers;
    params.progress_callback = load_progress_cb;
    params.progress_callback_user_data = nullptr;
    if (cfg.use_mmap == 0) {
        params.load_mode = cfg.use_mlock ? LLAMA_LOAD_MODE_MLOCK
                                        : LLAMA_LOAD_MODE_NONE;
    } else if (cfg.use_mlock) {
        params.load_mode = LLAMA_LOAD_MODE_MMAP_MLOCK;
    }

    std::vector<ggml_backend_dev_t> cluster_devices;
    std::vector<float> tensor_split;
    // A mesh instance must expose only its selected local device; otherwise
    // every instance on one host adds all GPUs to the model split.
    // 0 layers means "all on the selected GPUs", except for models with an
    // extra shard, which stay on the CPU unless layers are requested.
    const auto local_gpus = n_gpu_layers == 0 && !extra_shard_path.empty()
        ? std::vector<ggml_backend_dev_t>{}
        : gpu_devices(/* respect_selection */ true);
    {
        std::lock_guard<std::mutex> lock(g_cluster_mutex);
        if (!g_cluster_endpoints.empty()) {
            auto rpc = ggml_backend_reg_by_name("RPC");
            auto add_server = rpc
                ? reinterpret_cast<ggml_backend_reg_t (*)(const char *)>(
                      ggml_backend_reg_get_proc_address(
                          rpc, "ggml_backend_rpc_add_server"))
                : nullptr;
            if (!add_server) {
                set_load_error("Phone cluster is unavailable: RPC backend was not built");
                g_load_state = 3;
                return;
            }
            std::vector<float> remote_weights;
            for (size_t w = 0; w < g_cluster_endpoints.size(); ++w) {
                const auto &endpoint = g_cluster_endpoints[w];
                auto reg = add_server(endpoint.c_str());
                if (!reg) {
                    set_load_error("Phone cluster worker is unreachable: " + endpoint);
                    g_load_state = 3;
                    return;
                }
                ggml_backend_register(reg);
                // A worker can lend several devices (GPU and CPU).
                const size_t count = ggml_backend_reg_dev_count(reg);
                for (size_t i = 0; i < count; ++i) {
                    cluster_devices.push_back(ggml_backend_reg_dev_get(reg, i));
                    remote_weights.push_back(
                        std::max(g_cluster_weights[w], 0.01f) / count);
                }
            }
            cluster_devices.insert(cluster_devices.begin(), local_gpus.begin(),
                                   local_gpus.end());
            cluster_devices.push_back(nullptr);
            if (cluster_devices.size() > llama_max_devices() + 1) {
                set_load_error("Phone cluster has too many devices");
                g_load_state = 3;
                return;
            }
            std::vector<size_t> gpu_free;
            for (auto device : local_gpus) {
                const size_t free = free_memory(device);
                gpu_free.push_back(free > kGpuMargin ? free - kGpuMargin : 0);
            }
            const int n_layer = block_count(model_path);
            if (n_layer <= 0) {
                set_load_error("Could not read the model's layer count");
                g_load_state = 3;
                return;
            }
            std::error_code ignored;
            const auto bytes = std::filesystem::file_size(
                std::filesystem::u8path(model_path), ignored);
            const auto plan = split_cluster(gpu_free, g_cluster_local_weight,
                                            remote_weights,
                                            ignored ? 0.0 : (double)bytes, n_layer);
            tensor_split.assign(llama_max_devices(), 0.0f);
            std::copy(plan.devices.begin(), plan.devices.end(),
                      tensor_split.begin());
            // llama.cpp offloads the last layers (and the output layer), and
            // none at all when asked for 0.
            if (n_gpu_layers == 0 && extra_shard_path.empty()) {
                params.n_gpu_layers = n_layer + 1 - plan.cpu_layers;
            }
            params.devices = cluster_devices.data();
            params.split_mode = LLAMA_SPLIT_MODE_LAYER;
            params.tensor_split = tensor_split.data();
        } else if (!local_gpus.empty()) {
            cluster_devices = local_gpus;
            cluster_devices.push_back(nullptr);
            params.devices = cluster_devices.data();
            params.n_gpu_layers = n_gpu_layers > 0 ? n_gpu_layers : -1;
            if (local_gpus.size() > 1) {
                // Multi-GPU local load (e.g. integrated GPU + discrete GPU):
                // split layers and the KV cache across the selected devices by
                // free memory — the same strategy the cluster split uses, so a
                // model that fits neither device alone can still be loaded.
                params.split_mode = LLAMA_SPLIT_MODE_LAYER;
                tensor_split.assign(llama_max_devices(), 0.0f);
                size_t splitIndex = 0;
                for (auto device : local_gpus) {
                    size_t free = 0;
                    size_t total = 0;
                    ggml_backend_dev_memory(device, &free, &total);
                    tensor_split[splitIndex++] = total > 0 ? (float)total : 1.0f;
                }
                while (splitIndex < llama_max_devices()) {
                    tensor_split[splitIndex++] = 0.0f;
                }
                params.tensor_split = tensor_split.data();
            }
        } else {
            // CPU only. An empty, null-terminated list is required: leaving
            // params.devices unset makes llama.cpp pick every GPU itself.
            cluster_devices.push_back(nullptr);
            params.devices = cluster_devices.data();
            params.n_gpu_layers = 0;
        }
    }

    // A null device pointer lets llama.cpp schedule individual operations
    // on Vulkan even with zero GPU layers. Keep the CPU shard path on CPU.
    ggml_backend_dev_t cpu_only[] = {nullptr};
    if (!extra_shard_path.empty() && n_gpu_layers == 0 && !params.devices) {
        params.devices = cpu_only;
    }
    // Keep routed experts mapped on the host. A bounded GPU cache can
    // service the active subset without uploading entire expert layers.
    const char * cache_setting = std::getenv("PLM_DEEPSEEK_MOE_CACHE");
    const bool cache_experts = cache_setting && std::strcmp(cache_setting, "1") == 0 &&
        !extra_shard_path.empty() && n_gpu_layers > 0;
    if (cache_experts && (local_gpus.size() != 1 || cluster_devices.size() != 2)) {
        set_load_error("DeepSeek expert cache requires one selected local GPU");
        g_load_state = 3;
        return;
    }
    static const llama_model_tensor_buft_override expert_overrides[] = {
        llm_ffn_exps_cpu_override(), {nullptr, nullptr}
    };
    if (cache_experts) {
        params.tensor_buft_overrides = expert_overrides;
    }
    auto cparams = llama_context_default_params();
    if (cache_experts) {
        cparams.moe_cache_size = 512ULL * 1024 * 1024;
        const char * share = std::getenv("PLM_DEEPSEEK_CPU_PERCENT");
        if (share && *share && std::strspn(share, "0123456789") == std::strlen(share)) {
            const long percent = std::strtol(share, nullptr, 10);
            if (percent <= 100) {
                cparams.moe_cache_cpu_share = static_cast<float>(percent) / 100.0f;
            }
        }
    }
    cparams.n_ctx = n_ctx > 0 ? (uint32_t)n_ctx : 4096;
    cparams.n_batch = cfg.n_batch > 0
        ? (uint32_t)cfg.n_batch
        : (cparams.n_ctx < 2048 ? cparams.n_ctx : 2048);
    cparams.n_ubatch = cfg.n_ubatch > 0 ? (uint32_t)cfg.n_ubatch : 512;
    // Minimum first, then the n_batch clamp: the other order could leave
    // n_ubatch > n_batch when a user sets a tiny tps_n_batch.
    if (cparams.n_ubatch < 32) cparams.n_ubatch = 32;
    if (cparams.n_ubatch > cparams.n_batch) cparams.n_ubatch = cparams.n_batch;
    cparams.n_threads =
        n_threads > 0 ? n_threads : (int)std::thread::hardware_concurrency() / 2;
    cparams.n_threads_batch =
        cfg.n_threads_batch > 0 ? cfg.n_threads_batch : cparams.n_threads;
    cparams.flash_attn_type = cfg.flash_attn < 0
        ? LLAMA_FLASH_ATTN_TYPE_AUTO
        : (cfg.flash_attn ? LLAMA_FLASH_ATTN_TYPE_ENABLED
                          : LLAMA_FLASH_ATTN_TYPE_DISABLED);
    cparams.type_k = cfg.type_k > 0 ? (ggml_type)cfg.type_k : GGML_TYPE_F16;
    cparams.type_v = cfg.type_v > 0 ? (ggml_type)cfg.type_v : GGML_TYPE_F16;
    if (cparams.type_k != GGML_TYPE_F16 || cparams.type_v != GGML_TYPE_F16) {
        // llama.cpp only supports a quantized KV cache with flash attention.
        cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
    }
    cparams.no_perf = false;
    cparams.abort_callback = abort_decode;
    // Chats share one KV buffer instead of splitting it: a single chat can
    // still use the whole context, and no extra memory is needed.
    const int wanted = std::min(std::max(g_parallel.load(), 1), 16);
    cparams.n_seq_max = (uint32_t)wanted;
    cparams.kv_unified = true;

    // The image projector is slow on the CPU, so the model leaves room for it
    // unless that would take too much of the card.
    const auto best = best_gpu(local_gpus);
    size_t vision_bytes = 0;
    if (!cfg.mmproj.empty() && best) {
        std::error_code ignored;
        const auto size = std::filesystem::file_size(
            std::filesystem::u8path(cfg.mmproj), ignored);
        // Weights plus working memory for a large screenshot.
        if (!ignored) vision_bytes = (size_t)size + 512ULL * 1024 * 1024;
        if (vision_bytes > free_memory(best) / 3) vision_bytes = 0;
    }

    // A model that does not fit the free graphics memory would spill into
    // shared memory, which is slow, or fail to load. Measure first and keep
    // whole layers, or only the experts of MoE models, on the CPU instead.
    std::vector<llama_model_tensor_buft_override> fit_overrides;
    std::vector<float> fit_split;
    if (n_gpu_layers == 0 && extra_shard_path.empty() && !local_gpus.empty() &&
        cluster_devices.size() == local_gpus.size() + 1) {
        if (local_gpus.size() > 1 &&
            fits_alone(model_path, params, cparams, best, vision_bytes)) {
            cluster_devices = {best, nullptr};
            params.devices = cluster_devices.data();
            params.split_mode = LLAMA_SPLIT_MODE_NONE;
            params.tensor_split = nullptr;
        }
        const auto unfitted = params;
        fit_overrides.resize(llama_max_tensor_buft_overrides(), {nullptr, nullptr});
        fit_split.assign(llama_max_devices(), 0.0f);
        std::vector<size_t> margins(llama_max_devices(), kGpuMargin);
        for (size_t i = 0; i + 1 < cluster_devices.size(); i++) {
            if (cluster_devices[i] == best) margins[i] += vision_bytes;
        }
        params.n_gpu_layers = llama_model_default_params().n_gpu_layers;
        params.tensor_split = nullptr;
        auto status = COMMON_PARAMS_FIT_STATUS_ERROR;
        try {
            status = common_fit_params({model_path}, &params, &cparams,
                                       fit_split.data(), fit_overrides.data(),
                                       margins.data(), cparams.n_ctx, nullptr,
                                       GGML_LOG_LEVEL_ERROR);
        } catch (const std::exception &e) {
            fprintf(stderr, "[plm_bridge] fit failed: %s\n", e.what());
        }
        if (status != COMMON_PARAMS_FIT_STATUS_SUCCESS) params = unfitted;
    }
    const char *cancelled = "Model load cancelled";
    if (g_stop) {
        set_load_error(cancelled);
        g_load_state = 3;
        return;
    }
    llama_model *model = nullptr;
    if (extra_shard_path.empty()) {
        model = llama_model_load_from_file(model_path.c_str(), params);
    } else {
        params.load_mode = LLAMA_LOAD_MODE_MMAP;
        params.lazy_mode = LLAMA_LAZY_MODE_ON;
        const char *paths[] = {model_path.c_str(), extra_shard_path.c_str()};
        model = llama_model_load_from_splits(paths, 2, params);
    }
    if (!model) {
        set_load_error(g_stop ? cancelled
                       : g_device_lost
                           ? "The graphics driver failed. Restart the app."
                           : "Model load failed: could not read GGUF file");
        g_load_state = 3;
        return;
    }

    llama_context *ctx =
        g_stop ? nullptr : llama_init_from_model(model, cparams);
    if (!ctx && wanted > 1 && !g_stop) {
        cparams.n_seq_max = 1;
        ctx = llama_init_from_model(model, cparams);
    }
    if (!ctx) {
        llama_model_free(model);
        set_load_error(g_stop ? cancelled
                              : "Context init failed: context too small or out of memory");
        g_load_state = 3;
        return;
    }

    try {
        g_tmpls = common_chat_templates_init(model, "");
    } catch (const std::exception &) {
        llama_free(ctx);
        llama_model_free(model);
        set_load_error("Model load failed: its chat template is not supported");
        g_load_state = 3;
        return;
    }
    g_template_source = common_chat_templates_source(g_tmpls.get());

    if (!cfg.mmproj.empty()) load_vision(cfg, model, cparams, best, vision_bytes);

    g_slots.clear();
    g_slots.resize(llama_n_seq_max(ctx));
    g_tokens_used = 0;
    g_clear_idle = false;
    g_ctx = ctx;
    g_model = model;
    g_loaded_on_gpu = !local_gpus.empty();
    g_loaded_slots = (int)llama_n_seq_max(ctx);
    g_loaded_ctx = (int)llama_n_ctx(ctx);
    g_load_progress = 1.0f;
    g_load_state = 2;
}

static void load_launch(std::string model_path, std::string extra_shard_path,
                        int n_ctx, int n_threads, int n_gpu_layers,
                        PlmLoadConfig cfg) {
    // An exception that leaves a thread ends the whole app.
    try {
        background_load(std::move(model_path), std::move(extra_shard_path),
                        n_ctx, n_threads, n_gpu_layers, cfg);
    } catch (const std::exception &e) {
        set_load_error(std::string("Model load failed: ") + e.what());
        g_load_state = 3;
    }
}

// ── Generation scheduler ────────────────────────────────────────────────────

// While other chats are streaming, a new prompt is read in small pieces so
// their tokens keep flowing.
static constexpr int kSharedPrefillChunk = 64;

// Final parse: complete tool calls land here even when the generation was cut
// short by a stop, cancellation or the token budget.
static bool complete_calls(const common_chat_msg &msg) {
    if (msg.tool_calls.empty()) return false;
    try {
        for (const auto &call : msg.tool_calls) {
            if (call.name.empty() ||
                !common_json::parse(call.arguments).is_object()) {
                return false;
            }
        }
    } catch (const std::exception &) {
        return false;
    }
    return true;
}

static void collect_tool_calls(const GenJobPtr &job) {
    if (!job->session) return;
    common_chat_msg msg;
    try {
        msg = job->session->finish();
    } catch (const std::exception &) {
        // Stray text after a call: keep the calls that were already complete.
        msg = job->session->msg();
        if (!complete_calls(msg)) {
            // Without tools the text is already streamed; a schema answer that
            // was cut off is no parser failure.
            if (!job->tools_json.empty()) throw;
            msg.tool_calls.clear();
        }
    }
    job->session.reset();
    if (msg.tool_calls.empty()) return;
    std::vector<std::string> ids_cache;
    static std::atomic<uint64_t> s_call_seq{0};
    msg.set_tool_call_ids(ids_cache, []() {
        return "call_" + std::to_string(++s_call_seq) + "_" +
               std::to_string((uint64_t)std::chrono::steady_clock::now()
                                  .time_since_epoch()
                                  .count());
    });
    common_json calls = common_json::array();
    for (const auto &tc : msg.tool_calls) {
        common_json fn = common_json::object();
        fn["name"] = tc.name;
        fn["arguments"] = tc.arguments;
        common_json call = common_json::object();
        call["id"] = tc.id;
        call["type"] = "function";
        call["function"] = fn;
        calls.push_back(call);
    }
    std::lock_guard<std::mutex> lock(job->out_mutex);
    job->tool_calls = calls.dump();
}

static void finish_job(const GenJobPtr &job, GenState state,
                       std::string error = "") {
    try {
        collect_tool_calls(job);
    } catch (const std::exception &e) {
        job->session.reset();
        if (state == GEN_DONE) {
            state = GEN_FAILED;
            error = std::string("Tool call parsing failed: ") + e.what();
        }
    }
    if (!error.empty()) {
        std::lock_guard<std::mutex> lock(job->out_mutex);
        job->error = error;
    }
    if (job->slot >= 0) {
        GenSlot &slot = g_slots[job->slot];
        slot.cached.assign(job->tokens.begin(),
                           job->tokens.begin() + job->n_past);
        slot.job.reset();
        job->slot = -1;
    }
    job->waiting = false;
    job->state = state;
}

static void clear_slot(int index) {
    llama_memory_seq_rm(llama_get_memory(g_ctx), index, -1, -1);
    g_slots[index].cached.clear();
}

// Context position of tokens[index]; images take fewer positions than tokens.
static llama_pos position_of(const GenJob &job, size_t index) {
    auto position = (llama_pos)index;
    for (const auto &media : job.media) {
        if (media.start + media.n_tokens > index) break;
        position -= (llama_pos)media.n_tokens - media.n_pos;
    }
    return position;
}

// The image that comes next in the prompt, or null when text does.
static GenMedia *next_media(GenJob &job) {
    for (auto &media : job.media) {
        if (media.start == job.n_past) return &media;
    }
    return nullptr;
}

// Splits a prompt with image markers into text tokens and images.
static bool tokenize_images(const GenJobPtr &job, const std::string &prompt,
                            std::string &error) {
    if (!g_mtmd) {
        error = "This model cannot read images";
        return false;
    }
    std::vector<mtmd::bitmap_ptr> bitmaps;
    std::vector<const mtmd_bitmap *> pointers;
    for (const auto &image : job->images) {
        bitmaps.emplace_back(mtmd_helper_bitmap_init_from_buf(
            g_mtmd, (const unsigned char *)image.data(), image.size(), false,
            mtmd_helper_init_opt_default()).bitmap);
        if (!bitmaps.back() || mtmd_bitmap_is_audio(bitmaps.back().get())) {
            error = "The image could not be read (use PNG or JPEG)";
            return false;
        }
        pointers.push_back(bitmaps.back().get());
    }
    job->images.clear();
    mtmd::input_chunks_ptr chunks(mtmd_input_chunks_init());
    const mtmd_input_text text = {prompt.c_str(), prompt.size(), false, true};
    if (mtmd_tokenize(g_mtmd, chunks.get(), &text, pointers.data(),
                      pointers.size()) != 0) {
        error = "The images could not be prepared for this model";
        return false;
    }
    const size_t count = mtmd_input_chunks_size(chunks.get());
    bool ends_with_text = false;
    for (size_t i = 0; i < count; i++) {
        const auto *chunk = mtmd_input_chunks_get(chunks.get(), i);
        size_t n = 0;
        if (mtmd_input_chunk_get_type(chunk) == MTMD_INPUT_CHUNK_TYPE_TEXT) {
            const auto *tokens = mtmd_input_chunk_get_tokens_text(chunk, &n);
            job->tokens.insert(job->tokens.end(), tokens, tokens + n);
            if (n > 0) ends_with_text = true;
            continue;
        }
        n = mtmd_input_chunk_get_n_tokens(chunk);
        if (mtmd_decode_use_non_causal(g_mtmd, chunk) &&
            n > llama_n_ubatch(g_ctx)) {
            // llama.cpp aborts the process on this.
            error = "The image needs a larger micro batch (at least " +
                    std::to_string(n) + ")";
            return false;
        }
        const char *id = mtmd_input_chunk_get_id(chunk);
        const size_t hash = std::hash<std::string>{}(id ? id : "") + i * 7919;
        GenMedia media;
        media.start = job->tokens.size();
        media.n_tokens = n;
        media.n_pos = mtmd_input_chunk_get_n_pos(chunk);
        media.chunk.reset(mtmd_input_chunk_copy(chunk));
        for (size_t k = 0; k < n; k++) {
            job->tokens.push_back(-2 - (llama_token)((hash + k) & 0x3fffffff));
        }
        job->media.push_back(std::move(media));
        ends_with_text = false;
    }
    if (!ends_with_text) {
        error = "The prompt must not end with an image";
        return false;
    }
    return true;
}

// Encodes the image if needed and puts it into the context. Same results as
// llama_decode(), below -1 for a failed image.
static int decode_media(GenJob &job, GenMedia &media) {
    if (media.embd.empty()) {
        if (mtmd_encode_chunk(g_mtmd, media.chunk.get()) != 0) return -10;
        const float *embd = mtmd_get_output_embd(g_mtmd);
        media.embd.assign(
            embd, embd + media.n_tokens * (size_t)llama_model_n_embd_inp(g_model));
    }
    if (job.stop) return 2;
    llama_pos ignored = 0;
    g_batch_jobs = {&job};
    const int rc = mtmd_helper_decode_image_chunk(
        g_mtmd, g_ctx, media.chunk.get(), media.embd.data(),
        position_of(job, media.start), job.slot, (int)llama_n_ubatch(g_ctx),
        &ignored, nullptr, nullptr);
    g_batch_jobs.clear();
    if (rc == 0) {
        llama_synchronize(g_ctx);
        std::vector<float>().swap(media.embd);
    }
    return rc;
}

// Applies the chat template, tokenizes and builds the sampler.
static bool prepare_job(const GenJobPtr &job, std::string &error) {
    common_chat_templates_inputs inputs;
    inputs.add_generation_prompt = true;
    inputs.use_jinja = true;
    inputs.messages = std::move(job->messages);
    job->messages.clear();
    inputs.enable_thinking = job->thinking;
    inputs.json_schema = job->json_schema;
    if (!job->json_schema.empty()) {
        // Reasoning is split off, so the text is only the JSON.
        inputs.reasoning_format = COMMON_REASONING_FORMAT_DEEPSEEK;
    }
    // Let the model's own template select direct replies for plain chat.
    const char *direct = std::getenv("PLM_DEEPSEEK_DIRECT");
    if (job->tools_json.empty() && direct && std::strcmp(direct, "1") == 0) {
        char arch[64] = {};
        if (llama_model_meta_val_str(g_model, "general.architecture", arch,
                                     sizeof(arch)) > 0 &&
            std::strcmp(arch, "deepseek41") == 0) {
            inputs.enable_thinking = false;
        }
    }
    // Offered tools go through llama.cpp's OpenAI-compatible parser so the
    // schema reaches the Jinja template exactly like llama-server does.
    if (!job->tools_json.empty()) {
        try {
            inputs.tools = common_chat_tools_parse_oaicompat(
                common_json::parse(job->tools_json));
            inputs.tool_choice = common_chat_tool_choice_parse_oaicompat(
                job->tool_choice.empty() ? "auto" : job->tool_choice);
        } catch (const std::exception &e) {
            error = std::string("Invalid tools: ") + e.what();
            return false;
        }
    }
    std::string prompt;
    try {
        if (inputs.tools.empty() && inputs.json_schema.empty()) {
            prompt =
                common_chat_templates_apply(g_tmpls.get(), inputs).prompt.str();
            // Such a model answers "...</think>" without the opening tag.
            const size_t end = prompt.find_last_not_of(" \r\n");
            static const std::string tag = "<think>";
            job->opens_thought = end != std::string::npos &&
                end + 1 >= tag.size() &&
                prompt.compare(end + 1 - tag.size(), tag.size(), tag) == 0;
        } else {
            // The session renders the prompt and parses the generated text.
            job->session = std::make_unique<common_chat_session>(
                g_tmpls.get(), llama_model_get_vocab(g_model), inputs);
            prompt = job->session->prompt().str();
            // A template that silently drops the schema would leave the
            // model guessing. Refuse instead of faking tool support.
            const bool rendered = inputs.tools.empty() || std::any_of(
                inputs.tools.begin(), inputs.tools.end(), [&](const auto &tool) {
                    return prompt.find(tool.name) != std::string::npos;
                });
            if (!rendered) {
                job->session.reset();
                error = "TOOLS_UNSUPPORTED: chat template did not render the "
                        "tool schema";
                return false;
            }
        }
    } catch (const std::exception &e) {
        error = std::string("Chat template failed: ") + e.what();
        return false;
    }
    try {
        if (job->images.empty()) {
            job->tokens = common_tokenize(g_ctx, prompt, false, true);
        } else if (!tokenize_images(job, prompt, error)) {
            return false;
        }
    } catch (const std::exception &e) {
        error = std::string("Tokenize failed: ") + e.what();
        return false;
    }
    if (job->tokens.empty()) {
        error = "Prompt produced no tokens";
        return false;
    }

    job->n_prompt = (int)job->tokens.size();
    job->prepared = true;

    if (job->session) {
        common_params_sampling params;
        params.seed = job->seed < 0 ? LLAMA_DEFAULT_SEED : (uint32_t)job->seed;
        params.min_keep = 1;
        params.min_p = (float)job->min_p;
        params.temp = (float)job->temperature;
        params.top_p = (float)job->top_p;
        params.top_k = job->top_k;
        params.penalty_last_n = job->repeat_last_n;
        params.penalty_repeat = (float)job->repeat_penalty;
        // Same order as the chain below.
        params.samplers = {
            COMMON_SAMPLER_TYPE_MIN_P, COMMON_SAMPLER_TYPE_TEMPERATURE,
            COMMON_SAMPLER_TYPE_TOP_P, COMMON_SAMPLER_TYPE_TOP_K,
            COMMON_SAMPLER_TYPE_PENALTIES};
        job->session->apply_sampling(params);
        try {
            job->tool_smpl = common_sampler_init(g_model, params);
            return true;
        } catch (const std::exception &e) {
            if (!job->json_schema.empty()) {
                error = std::string("Invalid json_schema: ") + e.what();
                return false;
            }
            // Without the grammar tools still work, only less reliably.
            fprintf(stderr, "[plm_bridge] tool grammar: %s\n", e.what());
        }
    }

    llama_sampler *smpl =
        llama_sampler_chain_init(llama_sampler_chain_default_params());
    llama_sampler_chain_add(smpl,
                            llama_sampler_init_min_p((float)job->min_p, 1));
    llama_sampler_chain_add(
        smpl, llama_sampler_init_temp_ext((float)job->temperature, 0.0, 0.0));
    llama_sampler_chain_add(smpl,
                            llama_sampler_init_top_p((float)job->top_p, 1));
    llama_sampler_chain_add(smpl, llama_sampler_init_top_k(job->top_k));
    llama_sampler_chain_add(
        smpl, llama_sampler_init_penalties(
                  llama_vocab_n_tokens(llama_model_get_vocab(g_model)),
                  job->repeat_last_n, (float)job->repeat_penalty, 0.0f, 0.0f));
    llama_sampler_chain_add(
        smpl, llama_sampler_init_dist(job->seed < 0 ? LLAMA_DEFAULT_SEED
                                                    : (uint32_t)job->seed));
    job->smpl = smpl;
    return true;
}

// Drops the least recently used idle cache. False when there is none.
static bool evict_idle_slot(int except = -1) {
    int victim = -1;
    for (int i = 0; i < (int)g_slots.size(); i++) {
        if (i == except || g_slots[i].job || g_slots[i].cached.empty()) continue;
        if (victim < 0 || g_slots[i].last_used < g_slots[victim].last_used) {
            victim = i;
        }
    }
    if (victim < 0) return false;
    clear_slot(victim);
    return true;
}

// Puts a prepared job into a free slot. False: no room yet, keep waiting.
static bool admit_job(const GenJobPtr &job, uint64_t now) {
    const size_t n_ctx = llama_n_ctx(g_ctx);
    size_t running_tokens = 0;
    bool any_running = false;
    int best = -1;
    size_t best_common = 0;
    for (int i = 0; i < (int)g_slots.size(); i++) {
        const GenSlot &slot = g_slots[i];
        if (slot.job) {
            any_running = true;
            running_tokens += slot.job->tokens.size();
            continue;
        }
        size_t common = 0;
        if (g_prefix_reuse) {
            const size_t max_common =
                std::min(slot.cached.size(), job->tokens.size());
            while (common < max_common &&
                   slot.cached[common] == job->tokens[common]) {
                common++;
            }
        }
        // Longest shared prefix wins, then an empty slot, then the oldest.
        const bool better =
            best < 0 || common > best_common ||
            (common == best_common &&
             (g_slots[best].cached.empty() ? false
                                           : slot.cached.empty() ||
                                                 slot.last_used <
                                                     g_slots[best].last_used));
        if (better) {
            best = i;
            best_common = common;
        }
    }
    if (best < 0) return false;
    // Leave some room to answer; alone, a job may always try.
    if (any_running && running_tokens + job->tokens.size() + 64 > n_ctx) {
        return false;
    }

    // The timing counters belong to the context; with parallel answers they
    // cover everything since the engine was last idle.
    if (!any_running) llama_perf_context_reset(g_ctx);

    // The last prompt token stays pending for the first sample.
    size_t keep = std::min(best_common, job->tokens.size() - 1);
    for (const auto &media : job->media) {
        // An image is reused as a whole or not at all.
        if (keep > media.start && keep < media.start + media.n_tokens) {
            keep = media.start;
        }
    }
    if (keep < 8) keep = 0;
    GenSlot &slot = g_slots[best];
    if (keep == 0 ||
        !llama_memory_seq_rm(llama_get_memory(g_ctx), best,
                             position_of(*job, keep), -1)) {
        clear_slot(best);
        keep = 0;
    }
    slot.cached.clear();
    slot.job = job;
    slot.last_used = now;
    job->slot = best;
    job->n_past = keep;
    job->waiting = false;

    for (;;) {
        size_t cached = 0;
        for (const auto &s : g_slots) cached += s.cached.size();
        if (cached == 0 ||
            cached + running_tokens + job->tokens.size() + 64 <= n_ctx) {
            break;
        }
        if (!evict_idle_slot()) break;
    }
    return true;
}

// Queues the text of one token. False when it completed a stop sequence of
// the chat template, which ends the answer.
static bool emit_token(const GenJobPtr &job, llama_token id) {
    std::string piece = common_token_to_piece(g_ctx, id, true);
    if (piece.empty()) return true;
    job->n_tokens++;
    if (job->session) {
        std::string &raw = job->raw_output;
        raw += piece;
        // The stop text itself is neither parsed nor streamed.
        for (const auto &stop : job->session->additional_stops()) {
            if (!stop.empty() && raw.size() >= stop.size() &&
                raw.compare(raw.size() - stop.size(), stop.size(), stop) == 0) {
                return false;
            }
        }
        const std::string &content =
            job->session->feed(common_chat_input(piece)).content;
        // Content normally only grows: stream the new suffix. When a partial
        // parse revised emitted text (rare), continue from the new prefix.
        const bool grew =
            content.size() > job->sent_content.size() &&
            content.compare(0, job->sent_content.size(), job->sent_content) == 0;
        piece = grew ? content.substr(job->sent_content.size()) : "";
        job->sent_content = content;
        if (piece.empty()) return true;
    }
    if (job->opens_thought) {
        job->opens_thought = false;
        piece.insert(0, "<think>");
    }
    std::lock_guard<std::mutex> lock(job->out_mutex);
    job->out.push_back(std::move(piece));
    return true;
}

static void scheduler_loop() {
    // One micro batch per step: between steps a stop is seen and progress
    // grows. A larger batch would be computed in the same pieces anyway.
    const int n_batch = (int)llama_n_ubatch(g_ctx);
    // Prompt tokens per step, adapted so that a step takes at most seconds
    // even on a slow device.
    int prefill = g_loaded_on_gpu ? n_batch : std::min(n_batch, 128);

    // Ends a stopped job whose batch was interrupted: only the part before it
    // is still valid.
    auto finish_interrupted = [](const GenJobPtr &job) {
        const int index = job->slot;
        const auto keep = position_of(*job, job->n_past);
        finish_job(job, GEN_DONE);
        if (keep == 0 ||
            !llama_memory_seq_rm(llama_get_memory(g_ctx), index, keep, -1)) {
            clear_slot(index);
        }
    };
    // The shared KV buffer is full. Free an idle cache first; otherwise the
    // newest job steps back and resumes from its own tokens once there is room
    // again.
    auto make_room = [](const std::vector<GenJobPtr> &running) {
        if (evict_idle_slot()) return;
        if (running.size() > 1) {
            GenJobPtr newest = running.front();
            for (auto &job : running) {
                if (g_slots[job->slot].last_used >
                    g_slots[newest->slot].last_used) {
                    newest = job;
                }
            }
            const int index = newest->slot;
            g_slots[index].job.reset();
            clear_slot(index);
            newest->slot = -1;
            newest->n_past = 0;
            newest->waiting = true;
            std::lock_guard<std::mutex> lock(g_jobs_mutex);
            g_job_queue.push_front(newest);
            return;
        }
        finish_job(running.front(), GEN_FAILED, "Decode failed: context full");
    };
    const llama_vocab *vocab = llama_model_get_vocab(g_model);
    llama_batch batch = llama_batch_init(n_batch, 0, 1);
    uint64_t clock = 0;
    size_t rotate = 0; // which job prefills first, so none starves

    for (;;) {
        std::vector<GenJobPtr> running;
        for (auto &slot : g_slots) {
            if (slot.job) running.push_back(slot.job);
        }

        // Sleep only when nothing is running and nothing waits.
        {
            std::unique_lock<std::mutex> lock(g_jobs_mutex);
            if (running.empty()) {
                g_jobs_cv.wait(lock, [] {
                    return g_scheduler_exit || !g_job_queue.empty() ||
                           g_clear_idle;
                });
            }
            if (g_scheduler_exit) {
                std::deque<GenJobPtr> queued;
                queued.swap(g_job_queue);
                lock.unlock();
                for (auto &job : running) finish_job(job, GEN_DONE);
                for (auto &job : queued) finish_job(job, GEN_DONE);
                break;
            }
        }
        if (g_clear_idle.exchange(false)) {
            while (evict_idle_slot()) {
            }
        }

        for (auto &job : running) {
            if (job->stop) finish_job(job, GEN_DONE);
        }

        // Admit waiting jobs in order.
        for (;;) {
            GenJobPtr job;
            {
                std::lock_guard<std::mutex> lock(g_jobs_mutex);
                // Stopped jobs must not block the line.
                for (auto it = g_job_queue.begin(); it != g_job_queue.end();) {
                    if ((*it)->stop) {
                        finish_job(*it, GEN_DONE);
                        it = g_job_queue.erase(it);
                    } else {
                        ++it;
                    }
                }
                if (g_job_queue.empty()) break;
                job = g_job_queue.front();
            }
            bool drop = false;
            if (!job->prepared) {
                std::string error;
                if (!prepare_job(job, error)) {
                    finish_job(job, GEN_FAILED, error);
                    drop = true;
                } else if (job->tokens.size() >= llama_n_ctx(g_ctx)) {
                    finish_job(job, GEN_FAILED, "Decode failed: context full");
                    drop = true;
                }
            }
            if (!drop && !admit_job(job, ++clock)) break;
            // Only this thread removes from the front.
            std::lock_guard<std::mutex> lock(g_jobs_mutex);
            g_job_queue.pop_front();
        }

        running.clear();
        for (auto &slot : g_slots) {
            if (slot.job) running.push_back(slot.job);
        }
        if (running.empty()) continue;

        // Images take a step of their own.
        bool image_done = false;
        for (auto &job : running) {
            GenMedia *media = next_media(*job);
            if (!media) continue;
            image_done = true;
            const int rc = decode_media(*job, *media);
            if (rc == 0) {
                job->n_past += media->n_tokens;
                job->progress += (int)media->n_tokens;
                g_tokens_used = (int)job->n_past;
            } else if (rc == 2) {
                finish_interrupted(job);
            } else if (rc == 1) {
                // A part of the image may be in the cache already.
                if (!llama_memory_seq_rm(llama_get_memory(g_ctx), job->slot,
                                         position_of(*job, job->n_past), -1)) {
                    clear_slot(job->slot);
                    job->n_past = 0;
                }
                make_room(running);
            } else {
                const int index = job->slot;
                finish_job(job, GEN_FAILED, "The image could not be processed");
                clear_slot(index);
            }
            break;
        }
        if (image_done) continue;

        // One pending token per streaming job, then prompt pieces.
        batch.n_tokens = 0;
        auto add_tokens = [&](GenJob &job, size_t count) {
            for (size_t i = 0; i < count; i++) {
                const size_t pos = job.n_past + job.n_added;
                const int at = batch.n_tokens++;
                const bool last = pos + 1 == job.tokens.size();
                batch.token[at] = job.tokens[pos];
                batch.pos[at] = position_of(job, pos);
                batch.n_seq_id[at] = 1;
                batch.seq_id[at][0] = job.slot;
                batch.logits[at] = last;
                if (last) job.logits_at = at;
                job.n_added++;
            }
        };
        bool streaming = false;
        for (auto &job : running) {
            job->n_added = 0;
            job->logits_at = -1;
            if (job->tokens.size() - job->n_past == 1 &&
                batch.n_tokens < n_batch) {
                add_tokens(*job, 1);
                streaming = true;
            }
        }
        rotate++;
        int budget = n_batch - batch.n_tokens;
        budget = std::min(budget, streaming ? kSharedPrefillChunk : prefill);
        for (size_t i = 0; i < running.size() && budget > 0; i++) {
            GenJob &job = *running[(i + rotate) % running.size()];
            if (job.n_added > 0) continue;
            size_t end = job.tokens.size();
            for (const auto &media : job.media) {
                if (media.start > job.n_past) end = std::min(end, media.start);
            }
            const size_t take = std::min((size_t)budget, end - job.n_past);
            add_tokens(job, take);
            budget -= (int)take;
        }

        g_batch_jobs.clear();
        if (batch.n_tokens > (int)running.size()) {
            for (auto &job : running) {
                if (job->n_added > 0) g_batch_jobs.push_back(job.get());
            }
        }
        const auto decode_start = std::chrono::steady_clock::now();
        const int rc = llama_decode(g_ctx, batch);
        // GPU work is only queued so far. Driver errors must surface here.
        if (rc == 0) llama_synchronize(g_ctx);
        g_batch_jobs.clear();
        if (rc == 0 && !streaming && batch.n_tokens >= std::min(prefill, 32)) {
            const double seconds = std::chrono::duration<double>(
                std::chrono::steady_clock::now() - decode_start).count();
            const double fits = batch.n_tokens * 4.0 / std::max(seconds, 1e-3);
            prefill = (int)std::min(std::max(fits, 32.0), (double)n_batch);
        }
        if (rc == 2) {
            // Interrupted: every chat in the batch was stopped.
            for (auto &job : running) {
                if (job->n_added > 0) finish_interrupted(job);
            }
            continue;
        }
        if (rc == 1) {
            make_room(running); // the state is unchanged
            continue;
        }
        if (rc != 0) {
            // The cache may hold a partial batch now: trust none of it.
            for (auto &job : running) {
                finish_job(job, GEN_FAILED,
                           "Decode failed (" + std::to_string(rc) + ")");
            }
            llama_memory_clear(llama_get_memory(g_ctx), true);
            for (auto &slot : g_slots) slot.cached.clear();
            continue;
        }

        for (auto &job : running) {
            job->n_past += job->n_added;
            job->progress += (int)job->n_added;
            if (job->n_added > 0) g_tokens_used = (int)job->n_past;
        }
        const auto perf = llama_perf_context(g_ctx);
        g_perf_prompt_tokens = perf.n_p_eval;
        g_perf_prompt_ms = perf.t_p_eval_ms;
        g_perf_decode_tokens = perf.n_eval;
        g_perf_decode_ms = perf.t_eval_ms;
        for (auto &job : running) {
            if (job->logits_at < 0 || job->stop) continue;
            if (job->produced >= job->max_tokens) {
                finish_job(job, GEN_DONE);
                continue;
            }
            bool more = true;
            try {
                llama_token id;
                if (job->tool_smpl) {
                    id = common_sampler_sample(job->tool_smpl, g_ctx,
                                               job->logits_at);
                    common_sampler_accept(job->tool_smpl, id, true);
                } else {
                    id = llama_sampler_sample(job->smpl, g_ctx, job->logits_at);
                }
                if (llama_vocab_is_eog(vocab, id)) {
                    finish_job(job, GEN_DONE);
                    continue;
                }
                job->tokens.push_back(id);
                job->produced++;
                more = emit_token(job, id);
            } catch (const std::exception &e) {
                const bool usable =
                    job->session && complete_calls(job->session->msg());
                finish_job(job, usable ? GEN_DONE : GEN_FAILED,
                           usable ? ""
                                  : std::string("Generation failed: ") + e.what());
                continue;
            }
            if (!more || job->produced >= job->max_tokens) {
                finish_job(job, GEN_DONE);
            }
        }
    }
    llama_batch_free(batch);
}

static void scheduler_main() {
    try {
        scheduler_loop();
    } catch (const std::exception &e) {
        // The graphics driver gave up. No more calls into the context: they
        // would throw again.
        g_device_lost = true;
        g_ctx_lost = true;
        const std::string error =
            std::string("The graphics driver failed. Restart the app. ") + e.what();
        for (auto &slot : g_slots) {
            const auto job = slot.job; // finish_job() clears the slot
            if (job) finish_job(job, GEN_FAILED, error);
        }
        std::lock_guard<std::mutex> lock(g_jobs_mutex);
        for (auto &job : g_job_queue) finish_job(job, GEN_FAILED, error);
        g_job_queue.clear();
    }
}

static GenJobPtr find_job(int id) {
    std::lock_guard<std::mutex> lock(g_jobs_mutex);
    const auto it = g_jobs.find(id);
    return it == g_jobs.end() ? nullptr : it->second;
}

static int take_piece(const GenJobPtr &job, char *out, int cap) {
    if (!job || !out || cap <= 1) return -1;
    std::lock_guard<std::mutex> lock(job->out_mutex);
    if (job->out.empty()) return job->state == GEN_RUNNING ? 0 : -1;
    std::string &piece = job->out.front();
    const size_t n = std::min(piece.size(), (size_t)cap - 1);
    memcpy(out, piece.data(), n);
    out[n] = '\0';
    if (n < piece.size()) {
        piece.erase(0, n);
    } else {
        job->out.pop_front();
    }
    return (int)n;
}

extern "C" void plm_free();

// Queues a generation. Null (with plm_last_error set) when it can't start.
static GenJobPtr submit_job(GenJobPtr job) {
    std::lock_guard<std::mutex> engine_lock(g_engine_mutex);
    if (!g_model || !g_ctx) {
        set_error("No model loaded");
        return nullptr;
    }
    job->id = g_next_job_id++;
    if (!g_scheduler.joinable()) {
        // A process that exits with a running scheduler would abort. By now
        // the GPU backend is set up, so this handler runs before its cleanup.
        static const int registered = std::atexit(plm_free);
        (void)registered;
        g_scheduler_exit = false;
        g_scheduler = std::thread(scheduler_main);
    }
    {
        std::lock_guard<std::mutex> lock(g_jobs_mutex);
        // Checked under the lock that the failing scheduler takes last.
        if (g_ctx_lost) {
            set_error("The graphics driver failed. Restart the app.");
            return nullptr;
        }
        g_job_queue.push_back(job);
    }
    g_jobs_cv.notify_all();
    return job;
}

static GenJobPtr submit_job(const char **roles, const char **contents,
                            int n_messages, double temperature, double top_p,
                            int top_k, double min_p, double repeat_penalty,
                            int repeat_last_n, int max_tokens) {
    if (n_messages <= 0) {
        set_error("Invalid generation arguments");
        return nullptr;
    }
    auto job = std::make_shared<GenJob>();
    for (int i = 0; i < n_messages; i++) {
        common_chat_msg msg;
        msg.role = roles[i] ? roles[i] : "user";
        msg.content = contents[i] ? contents[i] : "";
        job->messages.push_back(std::move(msg));
    }
    job->temperature = temperature;
    job->top_p = top_p;
    job->top_k = top_k;
    job->min_p = min_p;
    job->repeat_penalty = repeat_penalty;
    job->repeat_last_n = repeat_last_n;
    job->max_tokens = max_tokens;
    return submit_job(std::move(job));
}

static std::string base64_decode(const std::string &text, size_t start) {
    std::string out;
    out.reserve((text.size() - start) / 4 * 3);
    uint32_t bits = 0;
    int count = 0;
    for (size_t i = start; i < text.size() && text[i] != '='; i++) {
        const char c = text[i];
        int value;
        if (c >= 'A' && c <= 'Z') value = c - 'A';
        else if (c >= 'a' && c <= 'z') value = c - 'a' + 26;
        else if (c >= '0' && c <= '9') value = c - '0' + 52;
        else if (c == '+' || c == '-') value = 62;
        else if (c == '/' || c == '_') value = 63;
        else if (c == '\n' || c == '\r') continue;
        else throw std::invalid_argument("the image is not valid base64");
        bits = (bits << 6) | (uint32_t)value;
        count += 6;
        if (count >= 8) {
            count -= 8;
            out.push_back((char)((bits >> count) & 0xff));
        }
    }
    return out;
}

static constexpr size_t kMaxImageBytes = 64 * 1024 * 1024;

static std::string read_image(const std::string &url, bool local_files) {
    if (url.compare(0, 5, "data:") == 0) {
        const size_t comma = url.find(',');
        if (comma == std::string::npos ||
            url.compare(comma - std::min<size_t>(comma, 7), 7, ";base64") != 0) {
            throw std::invalid_argument("the image data URL must be base64");
        }
        if (url.size() / 4 * 3 > kMaxImageBytes) {
            throw std::invalid_argument("the image is too large");
        }
        return base64_decode(url, comma + 1);
    }
    if (url.compare(0, 8, "file:///") != 0 || !local_files) {
        throw std::invalid_argument("images must be sent as data: URLs");
    }
    std::string path;
    for (size_t i = 7; i < url.size(); i++) {
        if (url[i] == '%' && i + 2 < url.size()) {
            path.push_back((char)std::stoi(url.substr(i + 1, 2), nullptr, 16));
            i += 2;
        } else {
            path.push_back(url[i]);
        }
    }
#ifdef _WIN32
    path.erase(0, 1); // "/C:/..." -> "C:/..."
#endif
    const auto file_path = std::filesystem::u8path(path);
    std::error_code failed;
    const auto size = std::filesystem::file_size(file_path, failed);
    if (failed || size > kMaxImageBytes) {
        throw std::invalid_argument("the image file could not be read");
    }
    std::ifstream file(file_path, std::ios::binary);
    std::string bytes((std::istreambuf_iterator<char>(file)),
                      std::istreambuf_iterator<char>());
    if (bytes.empty()) {
        throw std::invalid_argument("the image file could not be read");
    }
    return bytes;
}

// Replaces the image parts of all messages by the marker the projector looks
// for and collects their files in the same order.
static void take_images(common_json &messages, bool local_files,
                        std::vector<std::string> &images) {
    for (auto &message : messages) {
        if (!message.is_object() || !message.contains("content") ||
            !message.at("content").is_array()) {
            continue;
        }
        for (auto &part : message.at("content")) {
            if (!part.is_object() || !part.contains("type")) continue;
            const std::string type = part.at("type").get<std::string>();
            if (type == "media_marker") {
                throw std::invalid_argument("unsupported content part");
            }
            if (type != "image_url") continue;
            const auto &image = part.at("image_url");
            images.push_back(read_image(
                (image.is_object() ? image.at("url") : image).get<std::string>(),
                local_files));
            common_json marker = common_json::object();
            marker["type"] = "media_marker";
            marker["text"] = g_media_marker;
            part = marker;
        }
    }
}

// ── C ABI ───────────────────────────────────────────────────────────────────

extern "C" {

int plm_version() { return PLM_BRIDGE_VERSION; }

const char *plm_last_error() { return g_last_error.c_str(); }

// Controls llama.cpp log spam: 1 = only warnings and errors (default).
void plm_set_quiet(int quiet) {
    g_quiet = quiet != 0;
    llama_log_set(bridge_log, nullptr);
    mtmd_helper_log_set(bridge_log, nullptr);
}

// KV prefix reuse between chat turns (default on). Disabling it makes every
// request prefill its whole prompt, like the old stateless behaviour.
void plm_set_prefix_reuse(int enabled) { g_prefix_reuse = enabled != 0; }

// Drops the cached KV state of finished chats. Running ones are untouched.
void plm_reset_conversation() {
    std::lock_guard<std::mutex> engine_lock(g_engine_mutex);
    // No scheduler means nothing was ever generated, so nothing is cached.
    if (!g_scheduler.joinable()) return;
    {
        std::lock_guard<std::mutex> lock(g_jobs_mutex);
        g_clear_idle = true;
    }
    g_jobs_cv.notify_all();
}

// How many chats may generate at once. Applies to the next model load.
void plm_set_parallel(int count) { g_parallel = count > 0 ? count : 1; }

// Slots the loaded model really got (0 without a model).
int plm_parallel() {
    return g_loaded_slots;
}

void plm_set_cluster(const char **endpoints, const float *weights, int count,
                     float local_weight) {
    std::lock_guard<std::mutex> lock(g_cluster_mutex);
    g_cluster_endpoints.clear();
    g_cluster_weights.clear();
    g_cluster_local_weight = local_weight;
    for (int i = 0; i < count; ++i) {
        if (endpoints && endpoints[i] && *endpoints[i]) {
            g_cluster_endpoints.emplace_back(endpoints[i]);
            g_cluster_weights.push_back(weights ? weights[i] : 1.0f);
        }
    }
}

int plm_worker_start(const char *endpoint, int threads) {
    if (g_worker_running || g_worker_starting) return 0;
    g_worker_starting = true;
    g_worker_thread =
        std::thread([endpoint = std::string(endpoint), threads]() {
            // Respect the user's GPU selection so a desktop instance can act
            // as one specific device (e.g. only the second GPU) in a mesh of
            // several instances on one machine.
            auto devices = gpu_devices(/* respect_selection */ true);
            if (devices.empty()) {
                auto cpu = ggml_backend_dev_by_type(
                    GGML_BACKEND_DEVICE_TYPE_CPU);
                if (cpu) devices.push_back(cpu);
            } else {
                auto cpu = ggml_backend_dev_by_type(
                    GGML_BACKEND_DEVICE_TYPE_CPU);
                if (cpu) devices.push_back(cpu);
            }
            if (devices.empty()) {
                g_worker_starting = false;
                return;
            }
            g_worker_running = true;
            g_worker_starting = false;
            ggml_backend_rpc_start_server(
                endpoint.c_str(), nullptr, threads > 0 ? (size_t)threads : 0,
                devices.size(), devices.data());
            g_worker_running = false;
        });
    g_worker_thread.detach();
    return 0;
}

int plm_worker_running() { return g_worker_running ? 1 : 0; }

int plm_worker_stop() {
    // llama.cpp's RPC server currently has no cancellation API.
    return g_worker_running ? 0 : -1;
}

int plm_gpu_count() {
    refresh_gpu_info(false);
    std::lock_guard<std::mutex> lock(g_gpu_info_mutex);
    return (int)g_gpu_names.size();
}

// count 0 clears the selection (all GPUs); a single -1 means "no GPU".
void plm_set_gpu_selection(const int *indices, int count) {
    std::lock_guard<std::mutex> lock(g_gpu_selection_mutex);
    g_gpu_selection.clear();
    g_gpu_selection_set = indices && count > 0;
    for (int i = 0; i < count; ++i) {
        if (indices && indices[i] >= 0) g_gpu_selection.insert(indices[i]);
    }
}

const char *plm_gpu_name(int index) {
    refresh_gpu_info(false);
    std::lock_guard<std::mutex> lock(g_gpu_info_mutex);
    return index >= 0 && (size_t)index < g_gpu_names.size()
               ? g_gpu_names[index].c_str()
               : "";
}

// PCI address ("0000:03:00.0"), empty when the driver does not report one.
const char *plm_gpu_pci_id(int index) {
    const auto devices = gpu_devices();
    if (index < 0 || (size_t)index >= devices.size()) return "";
    ggml_backend_dev_props props{};
    ggml_backend_dev_get_props(devices[index], &props);
    return props.device_id ? props.device_id : "";
}

uint64_t plm_gpu_free_memory(int index) {
    // Queried live: this is how the user sees which card is busy right now.
    const auto devices = gpu_devices();
    size_t free = 0;
    size_t total = 0;
    if (index >= 0 && (size_t)index < devices.size()) {
        ggml_backend_dev_memory(devices[index], &free, &total);
    }
    return index >= 0 && (size_t)index < devices.size()
               ? free
               : 0;
}

uint64_t plm_gpu_total_memory(int index) {
    refresh_gpu_info(false);
    std::lock_guard<std::mutex> lock(g_gpu_info_mutex);
    return index >= 0 && (size_t)index < g_gpu_total.size()
               ? g_gpu_total[index]
               : 0;
}

double plm_gpu_memory_speed(int index) {
    refresh_gpu_info(true);
    std::lock_guard<std::mutex> lock(g_gpu_info_mutex);
    return index >= 0 && (size_t)index < g_gpu_speed.size()
               ? g_gpu_speed[index]
               : 0.0;
}

double plm_gpu_memory_check_speed(int index) {
    refresh_gpu_info(true);
    std::lock_guard<std::mutex> lock(g_gpu_info_mutex);
    return index >= 0 && (size_t)index < g_gpu_check_speed.size()
               ? g_gpu_check_speed[index]
               : 0.0;
}

int plm_gpu_memory_error(int index) {
    refresh_gpu_info(true);
    std::lock_guard<std::mutex> lock(g_gpu_info_mutex);
    return index >= 0 && (size_t)index < g_gpu_errors.size() &&
                   g_gpu_errors[index]
               ? 1
               : 0;
}

// 1 when the device is an integrated GPU whose memory comes out of system
// RAM (so that RAM must be subtracted from the CPU's share), else 0.
int plm_gpu_is_igpu(int index) {
    refresh_gpu_info(false);
    std::lock_guard<std::mutex> lock(g_gpu_info_mutex);
    return index >= 0 && (size_t)index < g_gpu_is_igpu.size() &&
                   g_gpu_is_igpu[index]
               ? 1
               : 0;
}

// Maps a llama.cpp KV cache type name ("f16", "q8_0", "q4_0", …) to the
// ggml_type value the load call expects. Returns 0 for unknown names.
int plm_kv_type_from_name(const char *name) {
    if (!name || !*name) return 0;
    std::string s(name);
    if (s == "f16") return GGML_TYPE_F16;
    if (s == "bf16") return GGML_TYPE_BF16;
    if (s == "q8_0") return GGML_TYPE_Q8_0;
    if (s == "q5_1") return GGML_TYPE_Q5_1;
    if (s == "q5_0") return GGML_TYPE_Q5_0;
    if (s == "q4_1") return GGML_TYPE_Q4_1;
    if (s == "q4_0") return GGML_TYPE_Q4_0;
    return 0;
}

static int load_start_impl(const char *model_path, int n_ctx, int n_threads,
                           int n_gpu_layers, PlmLoadConfig cfg,
                           void (*progress_cb)(float),
                           const char *extra_shard_path = nullptr) {
    std::lock_guard<std::mutex> engine_lock(g_engine_mutex);
    if (g_model) {
        set_error("A model is already loaded");
        return -1;
    }

    if (g_load_state == 1) {
        set_error("A model load is already running");
        return -1;
    }
    if (!model_path || !*model_path) {
        set_error("No model path given");
        return -1;
    }
    g_progress_cb = progress_cb;
    g_stop = false;
    g_load_state = 1; // synchronous, so a poll right after start sees "running"
    g_load_progress = 0.0f;
    {
        std::lock_guard<std::mutex> lock(g_load_error_mutex);
        g_load_error.clear();
        g_vision_error.clear();
        cfg.mmproj.swap(g_next_mmproj);
        g_next_mmproj.clear();
    }
    std::thread(load_launch, std::string(model_path),
                extra_shard_path && *extra_shard_path
                    ? std::string(extra_shard_path) : std::string(),
                n_ctx, n_threads, n_gpu_layers, cfg)
        .detach();
    return 0;
}

int plm_load_start(const char *model_path, const char * /*mmproj_path*/,
                   int n_ctx, int n_threads, int n_gpu_layers,
                   void (*progress_cb)(float)) {
    return load_start_impl(model_path, n_ctx, n_threads, n_gpu_layers,
                           PlmLoadConfig{}, progress_cb);
}

// Extended load: every knob is optional (0 / -1 = llama.cpp default). The
// Dart side passes measured values (see LinuxLlamaEngine.loadModel).
int plm_load_start_ex(const char *model_path, int n_ctx, int n_threads,
                      int n_threads_batch, int n_gpu_layers, int n_batch,
                      int n_ubatch, int flash_attn, int type_k, int type_v,
                      int use_mmap, int use_mlock,
                      void (*progress_cb)(float)) {
    PlmLoadConfig cfg;
    cfg.n_batch = n_batch;
    cfg.n_ubatch = n_ubatch;
    cfg.n_threads_batch = n_threads_batch;
    cfg.flash_attn = flash_attn;
    cfg.type_k = type_k;
    cfg.type_v = type_v;
    cfg.use_mmap = use_mmap;
    cfg.use_mlock = use_mlock;
    return load_start_impl(model_path, n_ctx, n_threads, n_gpu_layers, cfg,
                           progress_cb);
}

// Extended load with one optional PLE/Engram sidecar. Keep the existing ABI
// stable for older Dart clients and bridge consumers.
int plm_load_start_ex_with_shard(
        const char *model_path, const char *extra_shard_path,
        int n_ctx, int n_threads, int n_threads_batch, int n_gpu_layers,
        int n_batch, int n_ubatch, int flash_attn, int type_k, int type_v,
        int use_mmap, int use_mlock, void (*progress_cb)(float)) {
    PlmLoadConfig cfg;
    cfg.n_batch = n_batch;
    cfg.n_ubatch = n_ubatch;
    cfg.n_threads_batch = n_threads_batch;
    cfg.flash_attn = flash_attn;
    cfg.type_k = type_k;
    cfg.type_v = type_v;
    cfg.use_mmap = use_mmap;
    cfg.use_mlock = use_mlock;
    return load_start_impl(model_path, n_ctx, n_threads, n_gpu_layers, cfg,
                           progress_cb, extra_shard_path);
}

// 0 = idle, 1 = running, 2 = success, 3 = failed
int plm_load_state() { return g_load_state; }

float plm_load_progress() { return g_load_progress; }

const char *plm_load_error() {
    std::lock_guard<std::mutex> lock(g_load_error_mutex);
    return g_load_error.c_str();
}

// Image projector (mmproj GGUF) for the next load only. Null or "" = none.
void plm_set_mmproj(const char *path) {
    std::lock_guard<std::mutex> lock(g_load_error_mutex);
    g_next_mmproj = path ? path : "";
}

// 1 when the loaded model accepts images.
int plm_vision_loaded() { return g_vision_loaded ? 1 : 0; }

// Why it does not, although a projector was given; else "". Valid until the
// next call.
const char *plm_vision_error() {
    static std::string copy;
    std::lock_guard<std::mutex> lock(g_load_error_mutex);
    copy = g_vision_error;
    return copy.c_str();
}

int plm_supports_json_schema() { return 1; }

// A model whose graphics driver failed can't answer any more.
int plm_is_loaded() { return g_loaded_ctx > 0 && !g_ctx_lost ? 1 : 0; }

// Stops every running generation, or a load.
void plm_stop() {
    g_stop = true;
    {
        std::lock_guard<std::mutex> lock(g_jobs_mutex);
        for (auto &entry : g_jobs) entry.second->stop = true;
        for (auto &job : g_job_queue) job->stop = true;
    }
    std::lock_guard<std::mutex> single_lock(g_single_mutex);
    if (g_single_job) g_single_job->stop = true;
}

// ── Parallel generation API ─────────────────────────────────────────────────

// Starts one generation and returns its id (> 0), or -1 on failure.
// roles/contents are parallel arrays of n_messages entries; they are copied.
// Finish every id with plm_gen_release().
int plm_gen_start(const char **roles, const char **contents, int n_messages,
                  double temperature, double top_p, int top_k, double min_p,
                  double repeat_penalty, int repeat_last_n, int max_tokens) {
    auto job = submit_job(roles, contents, n_messages, temperature, top_p,
                          top_k, min_p, repeat_penalty, repeat_last_n,
                          max_tokens);
    if (!job) return -1;
    std::lock_guard<std::mutex> lock(g_jobs_mutex);
    g_jobs[job->id] = job;
    return job->id;
}

// 0 = unknown id, 1 = running, 2 = success, 3 = failed
// Tool-capable variant of plm_gen_start(). request_json:
//   {"messages": [...OpenAI format incl. tool/tool_calls...],
//    "tools": [...]|null, "tool_choice": "auto"|"none"|"required"|null,
//    "json_schema": {...}|null,      the answer is JSON that matches it
//    "enable_thinking": false,       skips the reasoning, if the model can
//    "local_files": true}            allows file:// images
// Images are OpenAI content parts: {"type":"image_url","image_url":{"url":..}}
// with a data: URL. Messages may come from the network, so file:// URLs only
// work when the app itself sets "local_files".
// Messages and tools are validated here, so malformed input fails at once.
// [seed] -1 keeps the default. Read plm_gen_tool_calls() when it is done.
int plm_gen_json_start(const char *request_json, double temperature,
                       double top_p, int top_k, double min_p,
                       double repeat_penalty, int repeat_last_n, int max_tokens,
                       int seed) {
    if (!request_json || !*request_json) {
        set_error("Invalid generation arguments");
        return -1;
    }
    auto job = std::make_shared<GenJob>();
    job->temperature = temperature;
    job->top_p = top_p;
    job->top_k = top_k;
    job->min_p = min_p;
    job->repeat_penalty = repeat_penalty;
    job->repeat_last_n = repeat_last_n;
    job->max_tokens = max_tokens;
    job->seed = seed;
    try {
        const common_json root = common_json::parse(request_json);
        common_json msgs = root.at("messages");
        if (!msgs.is_array() || msgs.empty()) {
            throw std::invalid_argument("messages must be a non-empty array");
        }
        const auto flag = [&](const char *name, bool fallback) {
            if (!root.contains(name) || root.at(name).is_null()) return fallback;
            return root.at(name).get<bool>();
        };
        job->thinking = flag("enable_thinking", true);
        take_images(msgs, flag("local_files", false), job->images);
        if (!job->images.empty() && !g_vision_loaded) {
            throw std::invalid_argument("this model cannot read images");
        }
        if (root.contains("json_schema") && !root.at("json_schema").is_null()) {
            if (!root.at("json_schema").is_object()) {
                throw std::invalid_argument("json_schema must be an object");
            }
            job->json_schema = root.at("json_schema").dump();
        }
        job->messages = common_chat_msgs_parse_oaicompat(msgs);
        if (job->messages.empty()) {
            throw std::invalid_argument("no messages could be parsed");
        }
        if (root.contains("tools") && !root.at("tools").is_null() &&
            !common_chat_tools_parse_oaicompat(root.at("tools")).empty()) {
            job->tools_json = root.at("tools").dump();
        }
        if (root.contains("tool_choice") && !root.at("tool_choice").is_null()) {
            if (!root.at("tool_choice").is_string()) {
                throw std::invalid_argument("tool_choice must be a string");
            }
            job->tool_choice = root.at("tool_choice").get<std::string>();
        }
        if (!job->tools_json.empty()) {
            common_chat_tool_choice_parse_oaicompat(
                job->tool_choice.empty() ? "auto" : job->tool_choice);
        }
    } catch (const std::exception &e) {
        set_error(std::string("Invalid request: ") + e.what());
        return -1;
    }
    job = submit_job(std::move(job));
    if (!job) return -1;
    std::lock_guard<std::mutex> lock(g_jobs_mutex);
    g_jobs[job->id] = job;
    return job->id;
}

// JSON array of the tool calls of a finished generation, "[]" when it made
// none. Returns the length in bytes; [out] is filled only when that and the
// terminating zero fit into [cap]. -1 for an unknown id.
int plm_gen_tool_calls(int id, char *out, int cap) {
    auto job = find_job(id);
    if (!job) return -1;
    std::lock_guard<std::mutex> lock(job->out_mutex);
    const int length = (int)job->tool_calls.size();
    if (out && cap > length) {
        memcpy(out, job->tool_calls.c_str(), (size_t)length + 1);
    }
    return length;
}

// Tokens generated so far, including tool-call syntax. -1 for an unknown id.
int plm_gen_tokens(int id) {
    auto job = find_job(id);
    return job ? job->n_tokens.load() : -1;
}

// Tokens of the whole prompt, cached ones included. -1 for an unknown id or
// while the prompt was not read yet.
int plm_gen_prompt_tokens(int id) {
    auto job = find_job(id);
    return job ? job->n_prompt.load() : -1;
}

int plm_gen_state(int id) {
    auto job = find_job(id);
    return job ? job->state.load() : GEN_IDLE;
}

// 1 while the generation waits for a free slot or for KV space.
int plm_gen_waiting(int id) {
    auto job = find_job(id);
    return job && job->waiting ? 1 : 0;
}

// Tokens decoded so far (prompt and answer); grows while the job is alive.
int plm_gen_progress(int id) {
    auto job = find_job(id);
    return job ? job->progress.load() : 0;
}

// Same contract as plm_generate_take(), for one generation.
int plm_gen_take(int id, char *out, int cap) {
    return take_piece(find_job(id), out, cap);
}

// Copies the error text into [out]; returns its length.
int plm_gen_error(int id, char *out, int cap) {
    auto job = find_job(id);
    if (!out || cap <= 0) return 0;
    std::string error;
    if (job) {
        std::lock_guard<std::mutex> lock(job->out_mutex);
        error = job->error;
    }
    const size_t n = std::min(error.size(), (size_t)cap - 1);
    memcpy(out, error.data(), n);
    out[n] = '\0';
    return (int)n;
}

void plm_gen_stop(int id) {
    if (auto job = find_job(id)) job->stop = true;
}

// Forgets a generation, stopping it first when it still runs.
void plm_gen_release(int id) {
    std::lock_guard<std::mutex> lock(g_jobs_mutex);
    const auto it = g_jobs.find(id);
    if (it == g_jobs.end()) return;
    it->second->stop = true;
    g_jobs.erase(it);
}

// ── Single generation API (flint_server.dart, older app builds) ─────────────

// Starts an async chat generation; drain it via plm_generate_take().
// Returns 0 on success (poll plm_generate_state), -1 on immediate failure.
int plm_generate_chat_start(const char **roles, const char **contents,
                            int n_messages, double temperature, double top_p,
                            int top_k, double min_p, double repeat_penalty,
                            int repeat_last_n, int max_tokens) {
    std::lock_guard<std::mutex> lock(g_single_mutex);
    if (g_single_job && g_single_job->state == GEN_RUNNING) {
        set_error("A generation is already running");
        return -1;
    }
    auto job = submit_job(roles, contents, n_messages, temperature, top_p,
                          top_k, min_p, repeat_penalty, repeat_last_n,
                          max_tokens);
    if (!job) return -1;
    g_single_job = job;
    return 0;
}

static GenJobPtr single_job() {
    std::lock_guard<std::mutex> lock(g_single_mutex);
    return g_single_job;
}

// 0 = idle, 1 = running, 2 = success, 3 = failed
int plm_generate_state() {
    auto job = single_job();
    return job ? job->state.load() : GEN_IDLE;
}

int plm_generate_tokens() {
    auto job = single_job();
    return job ? job->n_tokens.load() : 0;
}

int plm_prompt_eval_tokens() {
    return g_perf_prompt_tokens;
}

double plm_prompt_eval_ms() {
    return g_perf_prompt_ms.load();
}

int plm_decode_eval_tokens() {
    return g_perf_decode_tokens;
}

double plm_decode_eval_ms() {
    return g_perf_decode_ms.load();
}

// Drains one token piece into [out] (capacity [cap] bytes).
// Returns the piece length, 0 while the queue is empty but the generation
// still runs, and -1 once it finished and the queue is drained.
int plm_generate_take(char *out, int cap) {
    return take_piece(single_job(), out, cap);
}

const char *plm_generate_error() {
    std::lock_guard<std::mutex> lock(g_single_mutex);
    g_single_error.clear();
    if (g_single_job) {
        std::lock_guard<std::mutex> out_lock(g_single_job->out_mutex);
        g_single_error = g_single_job->error;
    }
    return g_single_error.c_str();
}

// Context used by the generation that advanced last.
int plm_tokens_used() { return g_tokens_used; }

int plm_context_size() {
    return g_loaded_ctx;
}

const char *plm_chat_template_source() { return g_template_source.c_str(); }

// Frees the loaded model. Cancels a running load and ends every generation
// first, and waits for both, so it may block for a moment.
void plm_free() {
    std::lock_guard<std::mutex> engine_lock(g_engine_mutex);
    g_stop = true;
    while (g_load_state == 1) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    g_loaded_ctx = 0;
    g_loaded_slots = 0;
    if (g_scheduler.joinable()) {
        {
            std::lock_guard<std::mutex> lock(g_jobs_mutex);
            g_scheduler_exit = true;
        }
        g_jobs_cv.notify_all();
        g_scheduler.join();
    }
    g_slots.clear();
    g_tokens_used = 0;
    g_clear_idle = false;
    g_tmpls.reset();
    g_vision_loaded = false;
    if (!g_ctx_lost) {
        if (g_mtmd) mtmd_free(g_mtmd);
        if (g_ctx) llama_free(g_ctx);
        if (g_model) llama_model_free(g_model);
    }
    g_mtmd = nullptr;
    g_ctx_lost = false;
    g_perf_prompt_tokens = 0;
    g_perf_decode_tokens = 0;
    g_perf_prompt_ms = 0.0;
    g_perf_decode_ms = 0.0;
    g_ctx = nullptr;
    g_model = nullptr;
    g_load_state = 0;
}

} // extern "C"
