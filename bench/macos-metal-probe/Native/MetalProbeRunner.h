#ifndef UNPOLAR_METAL_PROBE_RUNNER_H
#define UNPOLAR_METAL_PROBE_RUNNER_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *model_path;
    const char *variant_name;
    const char *device_mode;
    const char *process_role;
    const char *bundle_id;
    int32_t idle_hold_seconds;
    bool run_placement_pass;
} UnpolarMetalProbeConfig;

// Executes one full sandboxed macOS Metal probe run and returns a newly allocated
// UTF-8 JSON object string in *json_out (caller frees with unpolar_free_probe_json).
int32_t unpolar_run_metal_probe(const UnpolarMetalProbeConfig *config, char **json_out);

int32_t unpolar_probe_session_start(const UnpolarMetalProbeConfig *config, char **json_out);
int32_t unpolar_probe_session_sample(int32_t elapsed_seconds, char **json_out);
int32_t unpolar_probe_session_unload(char **json_out);

void unpolar_free_probe_json(char *json_ptr);

// Probe-only C getters implemented inside patched ggml-metal-context.m.
void unpolar_probe_metal_reset_gpu_stats(void);
double unpolar_probe_metal_gpu_time_ms(void);
uint64_t unpolar_probe_metal_cmd_buf_count(void);

#ifdef __cplusplus
}
#endif

#endif
