#import "MetalProbeRunner.h"

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "ggml-backend.h"
#include "ggml.h"
#include "llama.h"

namespace {

constexpr double kBytesPerMiB = 1048576.0;
constexpr int32_t kNumQuestions = 3;

const char *kSyntheticStatePrefix =
    "<|im_start|>system\n"
    "Answer the question about the state using the option code.<|im_end|>\n"
    "<|im_start|>user\n"
    "State:\n"
    "Dzisiaj na spotkaniu zespołu omówiliśmy architekturę lokalnego przetwarzania tekstu, "
    "budżety pamięci w MiB oraz stabilność rozszerzenia Safari na komputerach Mac. "
    "Wszyscy zgodzili się, że prywatność użytkownika i brak wysyłania wpisów na serwery "
    "zewnętrzne pozostają najważniejszym celem projektu, a testy wydajnościowe muszą "
    "powtarzalnie przechodzić na docelowym sprzęcie bez wyjątków.\n";

const char *kSyntheticQuestionTails[kNumQuestions] = {
    "\nQuestion: Czy ten wpis zawiera agresję lub obraźliwy język?\n"
    "Options:\nA: Tak, zawiera agresję\nB: Nie, jest neutralny\nC: Trudno powiedzieć\n"
    "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n{\"answer\": \"",
    "\nQuestion: Czy ten wpis jest reklamą lub spamem komercyjnym?\n"
    "Options:\nA: Tak, to reklama\nB: Nie, to zwykły wpis\nC: Częściowo promocyjny\n"
    "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n{\"answer\": \"",
    "\nQuestion: Czy ten wpis dotyczy technologii lub programowania?\n"
    "Options:\nA: Tak, bezpośrednio\nB: Nie dotyczy\nC: Tylko pośrednio\n"
    "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n{\"answer\": \"",
};

struct SystemMemorySnapshot {
    uint64_t phys_footprint_bytes;
    uint64_t peak_footprint_bytes;
    uint64_t resident_bytes;
    uint64_t host_wired_bytes;
    uint64_t host_active_bytes;
    uint64_t host_compressed_bytes;
    uint64_t vm_page_size_bytes;
    uint64_t task_gpu_utilisation;
    int32_t power_info_kern_return;
    double mtl_gpu_time_ms;
    uint64_t mtl_cmd_buf_count;
    double monotonic_ms;
};

struct LogCaptureState {
    double shader_compile_sec;
    int32_t shader_library_count;
    bool residency_sets_created;
    bool residency_sets_disabled_opt_out;
    char metal_device_name[128];
};

struct ResidentProbeSession {
    struct llama_model *model;
    struct llama_context *ctx;
    SystemMemorySnapshot before_load;
    bool active;
};

static LogCaptureState g_log_state;
static ResidentProbeSession g_session = {};

void reset_resident_session(void) {
    if (g_session.ctx != nullptr) {
        llama_free(g_session.ctx);
        g_session.ctx = nullptr;
    }
    if (g_session.model != nullptr) {
        llama_model_free(g_session.model);
        g_session.model = nullptr;
    }
    g_session.active = false;
}

double monotonic_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<double>(ts.tv_sec) * 1000.0 + static_cast<double>(ts.tv_nsec) / 1.0e6;
}

void probe_llama_log_callback(enum ggml_log_level level, const char *text, void *user_data) {
    (void)level;
    (void)user_data;
    if (text == nullptr) {
        return;
    }
    int lib_count = 0;
    double sec = 0.0;
    if (sscanf(text, "%*[^:]: loaded %d libraries from embedded data in %lf sec",
               &lib_count, &sec) == 2 ||
        sscanf(text, "%*[^:]: loaded %d libraries from source in %lf sec",
               &lib_count, &sec) == 2) {
        g_log_state.shader_library_count = lib_count;
        g_log_state.shader_compile_sec = sec;
    }
    if (strstr(text, "creating a residency set collection") != nullptr) {
        g_log_state.residency_sets_created = true;
    }
    if (strstr(text, "residency sets disabled by 069p probe opt-out") != nullptr) {
        g_log_state.residency_sets_disabled_opt_out = true;
    }
    const char *dev_marker = strstr(text, "GPU name:");
    if (dev_marker != nullptr) {
        const char *name_start = dev_marker + strlen("GPU name:");
        while (*name_start == ' ') {
            ++name_start;
        }
        size_t i = 0;
        while (name_start[i] != '\0' && name_start[i] != '\n' &&
               i + 1 < sizeof(g_log_state.metal_device_name)) {
            g_log_state.metal_device_name[i] = name_start[i];
            ++i;
        }
        g_log_state.metal_device_name[i] = '\0';
    }
}

bool check_app_sandbox_entitlement(bool *has_container_env) {
    const char *container_id = getenv("APP_SANDBOX_CONTAINER_ID");
    *has_container_env = (container_id != nullptr && container_id[0] != '\0');

    SecCodeRef self_code = nullptr;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &self_code) != errSecSuccess || self_code == nullptr) {
        return false;
    }
    CFDictionaryRef info = nullptr;
    OSStatus status = SecCodeCopySigningInformation(
        self_code, kSecCSSigningInformation | kSecCSRequirementInformation, &info);
    CFRelease(self_code);
    if (status != errSecSuccess || info == nullptr) {
        return false;
    }
    bool entitled = false;
    NSDictionary *dict = (__bridge NSDictionary *)info;
    NSDictionary *entitlements = dict[(__bridge NSString *)kSecCodeInfoEntitlementsDict];
    id sandbox_val = entitlements[@"com.apple.security.app-sandbox"];
    if ([sandbox_val isKindOfClass:[NSNumber class]] && [sandbox_val boolValue]) {
        entitled = true;
    }
    CFRelease(info);
    return entitled;
}

SystemMemorySnapshot capture_snapshot(void) {
    SystemMemorySnapshot snap = {};
    snap.monotonic_ms = monotonic_now_ms();
    snap.vm_page_size_bytes = static_cast<uint64_t>(vm_page_size);

    task_vm_info_data_t vm_info = {};
    mach_msg_type_number_t vm_count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm_info),
                  &vm_count) == KERN_SUCCESS) {
        snap.phys_footprint_bytes = vm_info.phys_footprint;
        snap.resident_bytes = vm_info.resident_size;
        if (vm_count >= TASK_VM_INFO_REV4_COUNT) {
            snap.peak_footprint_bytes = vm_info.ledger_phys_footprint_peak;
        }
    }

    vm_statistics64_data_t host_vm = {};
    mach_msg_type_number_t host_count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64,
                          reinterpret_cast<host_info64_t>(&host_vm),
                          &host_count) == KERN_SUCCESS) {
        snap.host_wired_bytes = static_cast<uint64_t>(host_vm.wire_count) * snap.vm_page_size_bytes;
        snap.host_active_bytes =
            static_cast<uint64_t>(host_vm.active_count) * snap.vm_page_size_bytes;
        snap.host_compressed_bytes =
            static_cast<uint64_t>(host_vm.compressor_page_count) * snap.vm_page_size_bytes;
    }

    task_power_info_v2_data_t power_info = {};
    mach_msg_type_number_t power_count = TASK_POWER_INFO_V2_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_POWER_INFO_V2,
                                 reinterpret_cast<task_info_t>(&power_info), &power_count);
    snap.power_info_kern_return = static_cast<int32_t>(kr);
    if (kr == KERN_SUCCESS) {
        snap.task_gpu_utilisation = power_info.gpu_energy.task_gpu_utilisation;
    }

    snap.mtl_gpu_time_ms = unpolar_probe_metal_gpu_time_ms();
    snap.mtl_cmd_buf_count = unpolar_probe_metal_cmd_buf_count();
    return snap;
}

NSDictionary *snapshot_to_dict(const SystemMemorySnapshot &s) {
    return @{
        @"phys_footprint_bytes": @(s.phys_footprint_bytes),
        @"phys_footprint_mib": @(static_cast<double>(s.phys_footprint_bytes) / kBytesPerMiB),
        @"peak_footprint_bytes": @(s.peak_footprint_bytes),
        @"peak_footprint_mib": @(static_cast<double>(s.peak_footprint_bytes) / kBytesPerMiB),
        @"resident_bytes": @(s.resident_bytes),
        @"host_wired_bytes": @(s.host_wired_bytes),
        @"host_wired_mib": @(static_cast<double>(s.host_wired_bytes) / kBytesPerMiB),
        @"host_active_mib": @(static_cast<double>(s.host_active_bytes) / kBytesPerMiB),
        @"host_compressed_mib": @(static_cast<double>(s.host_compressed_bytes) / kBytesPerMiB),
        @"task_gpu_utilisation": @(s.task_gpu_utilisation),
        @"power_info_kern_return": @(s.power_info_kern_return),
        @"mtl_gpu_time_ms": @(s.mtl_gpu_time_ms),
        @"mtl_cmd_buf_count": @(s.mtl_cmd_buf_count),
    };
}

int decode_token_sequence(struct llama_context *ctx,
                          struct llama_batch *batch,
                          int32_t n_batch,
                          const llama_token *tokens,
                          int32_t count,
                          llama_seq_id seq_id,
                          int32_t start_pos) {
    int32_t offset = 0;
    while (offset < count) {
        int32_t chunk = count - offset;
        if (chunk > n_batch) {
            chunk = n_batch;
        }
        batch->n_tokens = chunk;
        for (int32_t i = 0; i < chunk; ++i) {
            batch->token[i] = tokens[offset + i];
            batch->pos[i] = start_pos + offset + i;
            batch->n_seq_id[i] = 1;
            batch->seq_id[i][0] = seq_id;
            batch->logits[i] = (offset + i == count - 1) ? 1 : 0;
        }
        int status = llama_decode(ctx, *batch);
        if (status != 0) {
            return status;
        }
        offset += chunk;
    }
    return 0;
}

struct PlacementCounters {
    uint64_t total_nodes;
    uint64_t mtl_nodes;
    uint64_t cpu_nodes;
    uint64_t other_nodes;
    uint64_t mul_mat_mtl;
    uint64_t mul_mat_cpu;
    uint64_t get_rows_mtl;
    uint64_t get_rows_cpu;
    uint64_t deltanet_mtl;
    uint64_t deltanet_cpu;
};

bool placement_eval_callback(struct ggml_tensor *t, bool ask, void *user_data) {
    if (ask || t == nullptr || user_data == nullptr) {
        return true;
    }
    PlacementCounters *c = static_cast<PlacementCounters *>(user_data);
    if (t->op == GGML_OP_NONE || t->buffer == nullptr) {
        return true;
    }
    const char *buf_name = ggml_backend_buffer_name(t->buffer);
    bool is_mtl = (buf_name != nullptr && strncmp(buf_name, "MTL", 3) == 0);
    bool is_cpu = (buf_name != nullptr &&
                   (strncmp(buf_name, "CPU", 3) == 0 || strncmp(buf_name, "BLAS", 4) == 0));

    c->total_nodes += 1;
    if (is_mtl) {
        c->mtl_nodes += 1;
    } else if (is_cpu) {
        c->cpu_nodes += 1;
    } else {
        c->other_nodes += 1;
    }

    if (t->op == GGML_OP_MUL_MAT || t->op == GGML_OP_MUL_MAT_ID) {
        if (is_mtl) {
            c->mul_mat_mtl += 1;
        } else {
            c->mul_mat_cpu += 1;
        }
    } else if (t->op == GGML_OP_GET_ROWS) {
        if (is_mtl) {
            c->get_rows_mtl += 1;
        } else {
            c->get_rows_cpu += 1;
        }
    } else if (t->op == GGML_OP_SSM_CONV || t->op == GGML_OP_SSM_SCAN ||
               t->op == GGML_OP_GATED_DELTA_NET || t->op == GGML_OP_L2_NORM) {
        if (is_mtl) {
            c->deltanet_mtl += 1;
        } else {
            c->deltanet_cpu += 1;
        }
    }
    return true;
}

NSString *encode_json_dict(NSDictionary *dict) {
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict
                                                   options:NSJSONWritingSortedKeys
                                                     error:&err];
    if (data == nullptr) {
        return @"{\"status\":\"error\",\"error\":\"json_serialization_failed\"}";
    }
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

char *copy_nsstring_utf8(NSString *str) {
    const char *utf8 = [str UTF8String];
    if (utf8 == nullptr) {
        return nullptr;
    }
    return strdup(utf8);
}

double wired_delta_mib(const SystemMemorySnapshot &now, const SystemMemorySnapshot &baseline) {
    return (static_cast<double>(now.host_wired_bytes) -
            static_cast<double>(baseline.host_wired_bytes)) /
           kBytesPerMiB;
}

NSDictionary *run_placement_check(struct llama_model *model,
                                  struct llama_context_params base_params,
                                  const llama_token *prefix_tokens,
                                  int32_t prefix_count) {
    PlacementCounters counters = {};
    struct llama_context_params place_params = base_params;
    place_params.cb_eval = placement_eval_callback;
    place_params.cb_eval_user_data = &counters;
    struct llama_context *place_ctx = llama_init_from_model(model, place_params);
    int place_status = -1;
    if (place_ctx != nullptr) {
        struct llama_batch place_batch = llama_batch_init(512, 0, 2);
        llama_memory_clear(llama_get_memory(place_ctx), true);
        place_status = decode_token_sequence(
            place_ctx, &place_batch, 512, prefix_tokens, prefix_count, 0, 0);
        llama_batch_free(place_batch);
        llama_free(place_ctx);
    }
    return @{
        @"status": @(place_status),
        @"total_nodes": @(counters.total_nodes),
        @"mtl_nodes": @(counters.mtl_nodes),
        @"cpu_nodes": @(counters.cpu_nodes),
        @"other_nodes": @(counters.other_nodes),
        @"mul_mat_mtl": @(counters.mul_mat_mtl),
        @"mul_mat_cpu": @(counters.mul_mat_cpu),
        @"get_rows_mtl": @(counters.get_rows_mtl),
        @"get_rows_cpu": @(counters.get_rows_cpu),
        @"deltanet_mtl": @(counters.deltanet_mtl),
        @"deltanet_cpu": @(counters.deltanet_cpu),
    };
}

int32_t run_probe_core(const UnpolarMetalProbeConfig *config,
                       bool keep_resident,
                       char **json_out) {
    @autoreleasepool {
        if (config == nullptr || config->model_path == nullptr || json_out == nullptr) {
            return 2;
        }
        if (keep_resident) {
            reset_resident_session();
        }
        memset(&g_log_state, 0, sizeof(g_log_state));
        llama_log_set(probe_llama_log_callback, nullptr);
        unpolar_probe_metal_reset_gpu_stats();

        bool has_container_env = false;
        bool sandbox_entitled = check_app_sandbox_entitlement(&has_container_env);
        SystemMemorySnapshot snap_before_load = capture_snapshot();

        ggml_backend_load_all();
        NSMutableArray<NSString *> *registered_backends = [NSMutableArray array];
        ggml_backend_dev_t metal_device = nullptr;
        for (size_t i = 0; i < ggml_backend_dev_count(); ++i) {
            ggml_backend_dev_t dev = ggml_backend_dev_get(i);
            const char *name = ggml_backend_dev_name(dev);
            if (name != nullptr) {
                [registered_backends addObject:[NSString stringWithUTF8String:name]];
            }
            if (metal_device == nullptr &&
                ggml_backend_dev_type(dev) == GGML_BACKEND_DEVICE_TYPE_GPU) {
                metal_device = dev;
            }
        }

        const char *device_mode =
            config->device_mode != nullptr ? config->device_mode : "metal_explicit";
        bool use_explicit_metal = (strcmp(device_mode, "metal_explicit") == 0);
        ggml_backend_dev_t explicit_devices[2] = {metal_device, nullptr};

        struct llama_model_params model_params = llama_model_default_params();
        model_params.n_gpu_layers = -1;
        model_params.split_mode = LLAMA_SPLIT_MODE_NONE;
        model_params.main_gpu = 0;
        model_params.load_mode = LLAMA_LOAD_MODE_MMAP;
        model_params.lazy_mode = LLAMA_LAZY_MODE_OFF;
        model_params.use_extra_bufts = false;
        if (use_explicit_metal) {
            if (metal_device == nullptr) {
                *json_out = copy_nsstring_utf8(encode_json_dict(@{
                    @"status": @"error",
                    @"error": @"metal_device_unavailable",
                    @"pid": @(getpid()),
                    @"sandbox_entitled": @(sandbox_entitled),
                    @"sandbox_container_present": @(has_container_env),
                    @"registered_backends": registered_backends,
                }));
                return 1;
            }
            model_params.devices = explicit_devices;
        }

        double t_load_start = monotonic_now_ms();
        struct llama_model *model = llama_model_load_from_file(config->model_path, model_params);
        double load_ms = monotonic_now_ms() - t_load_start;
        if (model == nullptr) {
            *json_out = copy_nsstring_utf8(encode_json_dict(@{
                @"status": @"error",
                @"error": @"model_load_failed",
                @"device_mode": [NSString stringWithUTF8String:device_mode],
                @"load_ms": @(load_ms),
                @"pid": @(getpid()),
                @"sandbox_entitled": @(sandbox_entitled),
                @"sandbox_container_present": @(has_container_env),
                @"registered_backends": registered_backends,
            }));
            return 1;
        }
        SystemMemorySnapshot snap_after_load = capture_snapshot();

        struct llama_context_params ctx_params = llama_context_default_params();
        ctx_params.n_ctx = 2048;
        ctx_params.n_batch = 512;
        ctx_params.n_ubatch = 128;
        ctx_params.n_seq_max = 2;
        ctx_params.n_outputs_max = 2;
        ctx_params.n_rs_seq = 0;
        ctx_params.n_threads = 4;
        ctx_params.n_threads_batch = 4;
        ctx_params.kv_unified = true;
        ctx_params.offload_kqv = true;
        ctx_params.op_offload = true;
        ctx_params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED;

        double t_ctx_start = monotonic_now_ms();
        struct llama_context *ctx = llama_init_from_model(model, ctx_params);
        double ctx_ms = monotonic_now_ms() - t_ctx_start;
        if (ctx == nullptr) {
            llama_model_free(model);
            *json_out = copy_nsstring_utf8(encode_json_dict(@{
                @"status": @"error",
                @"error": @"context_init_failed",
                @"device_mode": [NSString stringWithUTF8String:device_mode],
                @"load_ms": @(load_ms),
                @"context_ms": @(ctx_ms),
                @"pid": @(getpid()),
            }));
            return 1;
        }
        SystemMemorySnapshot snap_after_ctx = capture_snapshot();

        unpolar_probe_metal_reset_gpu_stats();
        SystemMemorySnapshot idle_start = capture_snapshot();
        usleep(1000000);
        SystemMemorySnapshot idle_end = capture_snapshot();
        uint64_t idle_task_gpu_delta =
            idle_end.task_gpu_utilisation >= idle_start.task_gpu_utilisation
                ? (idle_end.task_gpu_utilisation - idle_start.task_gpu_utilisation)
                : 0;
        double idle_mtl_gpu_ms = idle_end.mtl_gpu_time_ms;
        uint64_t idle_mtl_cmd_bufs = idle_end.mtl_cmd_buf_count;

        const struct llama_vocab *vocab = llama_model_get_vocab(model);
        llama_token code_tokens[3] = {0, 0, 0};
        const char *code_strs[3] = {"A", "B", "C"};
        for (int i = 0; i < 3; ++i) {
            llama_token tmp[8];
            int n = llama_tokenize(vocab, code_strs[i], 1, tmp, 8, false, false);
            code_tokens[i] = (n == 1) ? tmp[0] : -1;
        }

        llama_token prefix_tokens[512];
        int32_t prefix_count = llama_tokenize(
            vocab, kSyntheticStatePrefix, static_cast<int32_t>(strlen(kSyntheticStatePrefix)),
            prefix_tokens, 512, false, true);

        struct llama_batch batch = llama_batch_init(512, 0, 2);
        llama_memory_t memory = llama_get_memory(ctx);
        llama_memory_clear(memory, true);

        unpolar_probe_metal_reset_gpu_stats();
        SystemMemorySnapshot decode_start = capture_snapshot();
        double t_decode_start = monotonic_now_ms();

        int decode_status = decode_token_sequence(ctx, &batch, 512, prefix_tokens, prefix_count, 0, 0);
        double prefill_ms = monotonic_now_ms() - t_decode_start;
        bool all_finite = (decode_status == 0 && prefix_count > 0);
        NSMutableArray<NSArray<NSNumber *> *> *question_probs = [NSMutableArray array];

        for (int32_t q = 0; q < kNumQuestions && decode_status == 0; ++q) {
            llama_token tail_tokens[256];
            int32_t tail_count = llama_tokenize(
                vocab, kSyntheticQuestionTails[q],
                static_cast<int32_t>(strlen(kSyntheticQuestionTails[q])),
                tail_tokens, 256, false, true);
            llama_memory_seq_rm(memory, 1, -1, -1);
            llama_memory_seq_cp(memory, 0, 1, -1, -1);
            decode_status = decode_token_sequence(
                ctx, &batch, 512, tail_tokens, tail_count, 1, prefix_count);
            if (decode_status != 0) {
                all_finite = false;
                break;
            }
            const float *logits = llama_get_logits_ith(ctx, -1);
            if (logits == nullptr) {
                all_finite = false;
                break;
            }
            double vals[3] = {0.0, 0.0, 0.0};
            double max_v = -INFINITY;
            for (int c = 0; c < 3; ++c) {
                if (code_tokens[c] < 0) {
                    all_finite = false;
                    break;
                }
                double v = static_cast<double>(logits[code_tokens[c]]);
                if (!isfinite(v)) {
                    all_finite = false;
                }
                vals[c] = v;
                if (v > max_v) {
                    max_v = v;
                }
            }
            double sum = 0.0;
            for (int c = 0; c < 3; ++c) {
                vals[c] = exp(vals[c] - max_v);
                sum += vals[c];
            }
            [question_probs addObject:@[
                @(vals[0] / (sum > 0.0 ? sum : 1.0)),
                @(vals[1] / (sum > 0.0 ? sum : 1.0)),
                @(vals[2] / (sum > 0.0 ? sum : 1.0)),
            ]];
            llama_memory_seq_rm(memory, 1, -1, -1);
        }

        double decode_total_ms = monotonic_now_ms() - t_decode_start;
        llama_batch_free(batch);

        SystemMemorySnapshot snap_after_decode = capture_snapshot();
        uint64_t decode_task_gpu_delta =
            snap_after_decode.task_gpu_utilisation >= decode_start.task_gpu_utilisation
                ? (snap_after_decode.task_gpu_utilisation - decode_start.task_gpu_utilisation)
                : 0;
        double decode_mtl_gpu_ms = snap_after_decode.mtl_gpu_time_ms;
        uint64_t decode_mtl_cmd_bufs = snap_after_decode.mtl_cmd_buf_count;

        unpolar_probe_metal_reset_gpu_stats();
        SystemMemorySnapshot post_idle_start = capture_snapshot();
        usleep(1000000);
        SystemMemorySnapshot post_idle_end = capture_snapshot();
        uint64_t post_idle_task_gpu_delta =
            post_idle_end.task_gpu_utilisation >= post_idle_start.task_gpu_utilisation
                ? (post_idle_end.task_gpu_utilisation - post_idle_start.task_gpu_utilisation)
                : 0;
        double post_idle_mtl_gpu_ms = post_idle_end.mtl_gpu_time_ms;
        uint64_t post_idle_mtl_cmd_bufs = post_idle_end.mtl_cmd_buf_count;

        NSMutableArray<NSDictionary *> *idle_hold_samples = [NSMutableArray array];
        SystemMemorySnapshot snap_after_idle_hold = snap_after_decode;
        if (!keep_resident && config->idle_hold_seconds > 0) {
            int32_t elapsed = 0;
            const int32_t checkpoints[] = {10, 60, 120, 180, 200};
            for (size_t idx = 0; idx < sizeof(checkpoints) / sizeof(checkpoints[0]); ++idx) {
                int32_t target = checkpoints[idx];
                if (target > config->idle_hold_seconds) {
                    continue;
                }
                if (target > elapsed) {
                    sleep(static_cast<unsigned int>(target - elapsed));
                    elapsed = target;
                }
                SystemMemorySnapshot sample = capture_snapshot();
                [idle_hold_samples addObject:@{
                    @"elapsed_seconds": @(elapsed),
                    @"host_wired_mib": @(static_cast<double>(sample.host_wired_bytes) / kBytesPerMiB),
                    @"wired_delta_vs_before_load_mib": @(wired_delta_mib(sample, snap_before_load)),
                    @"phys_footprint_mib": @(static_cast<double>(sample.phys_footprint_bytes) / kBytesPerMiB),
                }];
                snap_after_idle_hold = sample;
            }
            if (config->idle_hold_seconds > elapsed) {
                sleep(static_cast<unsigned int>(config->idle_hold_seconds - elapsed));
                snap_after_idle_hold = capture_snapshot();
            }
        }

        if (!keep_resident) {
            llama_free(ctx);
        }

        NSDictionary *placement_dict = @{};
        if (config->run_placement_pass && decode_status == 0) {
            placement_dict = run_placement_check(model, ctx_params, prefix_tokens, prefix_count);
        }

        NSMutableDictionary *snapshots = [@{
            @"before_load": snapshot_to_dict(snap_before_load),
            @"after_load": snapshot_to_dict(snap_after_load),
            @"after_context": snapshot_to_dict(snap_after_ctx),
            @"after_first_decode": snapshot_to_dict(snap_after_decode),
        } mutableCopy];

        if (keep_resident) {
            g_session.model = model;
            g_session.ctx = ctx;
            g_session.before_load = snap_before_load;
            g_session.active = true;
        } else {
            llama_model_free(model);
            SystemMemorySnapshot snap_after_unload = capture_snapshot();
            snapshots[@"after_idle_200s"] = snapshot_to_dict(snap_after_idle_hold);
            snapshots[@"after_unload"] = snapshot_to_dict(snap_after_unload);
        }

        NSMutableDictionary *result = [@{
            @"status": (decode_status == 0 && all_finite) ? @"ok" : @"error",
            @"decode_status": @(decode_status),
            @"logits_finite": @(all_finite),
            @"pid": @(getpid()),
            @"process_role": [NSString stringWithUTF8String:(config->process_role ? config->process_role : "unknown")],
            @"bundle_id": [NSString stringWithUTF8String:(config->bundle_id ? config->bundle_id : "unknown")],
            @"variant": [NSString stringWithUTF8String:(config->variant_name ? config->variant_name : "default")],
            @"device_mode": [NSString stringWithUTF8String:device_mode],
            @"sandbox_entitled": @(sandbox_entitled),
            @"sandbox_container_present": @(has_container_env),
            @"registered_backends": registered_backends,
            @"metal_device_name": [NSString stringWithUTF8String:g_log_state.metal_device_name],
            @"residency_sets_created": @(g_log_state.residency_sets_created),
            @"residency_sets_disabled_opt_out": @(g_log_state.residency_sets_disabled_opt_out),
            @"shader_compile_ms": @(g_log_state.shader_compile_sec * 1000.0),
            @"shader_library_count": @(g_log_state.shader_library_count),
            @"load_ms": @(load_ms),
            @"context_ms": @(ctx_ms),
            @"prefill_ms": @(prefill_ms),
            @"decode_total_ms": @(decode_total_ms),
            @"prefix_tokens": @(prefix_count),
            @"question_probabilities": question_probs,
            @"wired_delta_after_load_mib": @(wired_delta_mib(snap_after_load, snap_before_load)),
            @"wired_delta_after_decode_mib": @(wired_delta_mib(snap_after_decode, snap_before_load)),
            @"gpu_signals": @{
                @"idle_pre_decode_task_gpu_utilisation_delta": @(idle_task_gpu_delta),
                @"idle_pre_decode_mtl_gpu_time_ms": @(idle_mtl_gpu_ms),
                @"idle_pre_decode_mtl_cmd_buf_count": @(idle_mtl_cmd_bufs),
                @"decode_task_gpu_utilisation_delta": @(decode_task_gpu_delta),
                @"decode_mtl_gpu_time_ms": @(decode_mtl_gpu_ms),
                @"decode_mtl_cmd_buf_count": @(decode_mtl_cmd_bufs),
                @"idle_post_decode_task_gpu_utilisation_delta": @(post_idle_task_gpu_delta),
                @"idle_post_decode_mtl_gpu_time_ms": @(post_idle_mtl_gpu_ms),
                @"idle_post_decode_mtl_cmd_buf_count": @(post_idle_mtl_cmd_bufs),
                @"power_info_kern_return": @(snap_after_decode.power_info_kern_return),
            },
            @"snapshots": snapshots,
            @"placement": placement_dict,
        } mutableCopy];

        if (!keep_resident) {
            result[@"wired_delta_after_idle_200s_mib"] =
                @(wired_delta_mib(snap_after_idle_hold, snap_before_load));
            result[@"idle_hold_seconds"] = @(config->idle_hold_seconds);
            result[@"idle_hold_samples"] = idle_hold_samples;
        }

        *json_out = copy_nsstring_utf8(encode_json_dict(result));
        return (decode_status == 0 && all_finite) ? 0 : 1;
    }
}

}  // namespace

extern "C" int32_t unpolar_run_metal_probe(const UnpolarMetalProbeConfig *config,
                                           char **json_out) {
    return run_probe_core(config, false, json_out);
}

extern "C" int32_t unpolar_probe_session_start(const UnpolarMetalProbeConfig *config,
                                               char **json_out) {
    return run_probe_core(config, true, json_out);
}

extern "C" int32_t unpolar_probe_session_sample(int32_t elapsed_seconds, char **json_out) {
    @autoreleasepool {
        if (json_out == nullptr) {
            return 2;
        }
        SystemMemorySnapshot sample = capture_snapshot();
        double delta_mib = g_session.active ? wired_delta_mib(sample, g_session.before_load) : 0.0;
        NSDictionary *result = @{
            @"status": g_session.active ? @"ok" : @"error",
            @"session_active": @(g_session.active),
            @"pid": @(getpid()),
            @"elapsed_seconds": @(elapsed_seconds),
            @"host_wired_mib": @(static_cast<double>(sample.host_wired_bytes) / kBytesPerMiB),
            @"wired_delta_vs_before_load_mib": @(delta_mib),
            @"phys_footprint_mib": @(static_cast<double>(sample.phys_footprint_bytes) / kBytesPerMiB),
            @"peak_footprint_mib": @(static_cast<double>(sample.peak_footprint_bytes) / kBytesPerMiB),
            @"snapshot": snapshot_to_dict(sample),
        };
        *json_out = copy_nsstring_utf8(encode_json_dict(result));
        return g_session.active ? 0 : 1;
    }
}

extern "C" int32_t unpolar_probe_session_unload(char **json_out) {
    @autoreleasepool {
        if (json_out == nullptr) {
            return 2;
        }
        bool was_active = g_session.active;
        SystemMemorySnapshot before_load = g_session.before_load;
        reset_resident_session();
        SystemMemorySnapshot after_unload = capture_snapshot();
        double delta_mib = was_active ? wired_delta_mib(after_unload, before_load) : 0.0;
        NSDictionary *result = @{
            @"status": @"ok",
            @"was_active": @(was_active),
            @"pid": @(getpid()),
            @"wired_delta_after_unload_mib": @(delta_mib),
            @"snapshot": snapshot_to_dict(after_unload),
        };
        *json_out = copy_nsstring_utf8(encode_json_dict(result));
        return 0;
    }
}

extern "C" void unpolar_free_probe_json(char *json_ptr) {
    free(json_ptr);
}
