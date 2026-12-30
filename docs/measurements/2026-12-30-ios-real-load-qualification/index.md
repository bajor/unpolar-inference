# 078p Measurement Record: iOS Real-Load Jetsam & `mmap` Thrashing Qualification

Date (UTC): `2026-12-30T13:50:59Z`
Ticket: `078p` (admitted `>= 8 GiB` mobile floor, ADR-0072 / ADR-0085)
Source commit: `800ce098da788f6283effd1eef6f258d915c0772`
Runtime build: `llamacpp-b12110-54c34245c6b8` (`ios-arm64` SHA-256 `05b1df33d1a5803a510b80b69fd70a79ff8d0a28875d138f4b7147e4ce9411a4`)
Model: `pico-t-Q8_0.gguf` (SHA-256 `ba99856d723aa132568e8959fef94f52ba60a7cce51042c0b255d2c2ef3dd89e`)
Device: `iPad Air 11-inch (M3)` (`iPad15,3`, `8 GiB` RAM, `27.2.1` `24B156`)
Process: `safari_web_extension_handler` (`3` fresh-PID runs; peak PID `1914`)
Memory unit: **binary MiB** (`1 MiB = 1,048,576 bytes`)
Gate verdict: **PASS**

## 1. Session Summary

| Profile | Peak (`phys_footprint_peak_mib`) | Cap (MiB) | Cap Headroom (MiB) | Kernel Limit (MiB) | Jetsam Headroom (MiB) | Real-Load Limit (MiB) | Verdict |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `ios-decision` | `108.44` | `124.00` | `15.56` | `180.00` | `71.56` | `< 115.00` | **PASS** |

## 2. Telemetry & Gate Criteria

| Metric | Value | Gate |
| --- | ---: | --- |
| `phys_footprint_peak_mib` | `108.44 MiB` | `< 115.00 MiB` |
| `cap_headroom_mib` | `15.56 MiB` | `> 9.00 MiB` (`124.0 - peak`) |
| `jetsam_headroom_mib` | `71.56 MiB` | `> 65.00 MiB` (`180.0 - peak`) |
| `idle_baseline_mib` / `after_load_mib` / `after_unload_mib` | `2.88` / `69.78` / `6.14 MiB` | diagnostic |
| `ru_majflt_delta` (session) | `35053` | required |
| `task_pageins_delta` (session) | `35053` | required |
| `during_posts_ru_majflt_delta` | `1097` | thrashing check |
| `during_posts_task_pageins_delta` | `1097` | thrashing check |
| `prefill_p50_ms` / `prefill_p95_ms` | `609.65` / `1167.05 ms` | required (`seq 0`) |
| `per_question_p50_ms` / `per_question_p95_ms` | `173.84` / `260.55 ms` | required (post-`llama_memory_seq_cp`) |
| Observed active Safari tabs | `14` | `12–15` |
| Sequential posts x filters | `20` x `3–5` | `>= 20` x `3–5` |
| Consecutive fresh-PID runs | `3` | `>= 3` distinct PIDs |
| `jetsam_kills` / `unmatched_terminations` | `0` / `0` | `0` / `0` |
| `in_flight_marker_cleared` / `ui_test_passed` | `true` / `true` | `true` / `true` |
| `systemCrashLogs` count (pre -> post) | `73` -> `73` | audited |

## 3. Consecutive Fresh-PID Completions

| Run | PID | Tabs | Posts | Peak (MiB) | `ru_majflt_delta` | `task_pageins_delta` | Prefill p50/p95 (ms) | Post-`seq_cp` p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| 1 | `1886` | 14 | 20 | 108.35 | 35051 | 35051 | 582.68 / 1157.76 | 169.54 / 215.96 |
| 2 | `1914` | 14 | 20 | 108.44 | 35051 | 35051 | 559.56 / 1167.05 | 169.14 / 224.96 |
| 3 | `1942` | 14 | 20 | 108.39 | 35053 | 35053 | 613.63 / 1593.61 | 197.01 / 274.70 |

## Per-Item Telemetry (Peak Fresh-PID Run)

| # | State | Filters | Current (MiB) | Peak (MiB) | `ru_majflt_delta` | `task_pageins_delta` | Prefill (ms) | Post-`seq_cp` q (ms) | Total (ms) |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: |
| 1 | `median_pl` | 3 | 108.08 | 108.22 | 1095 | 1095 | 553.59 | 201.82, 183.24, 233.01 | 1175.73 |
| 2 | `window_pl` | 4 | 108.27 | 108.44 | 0 | 0 | 1167.05 | 189.15, 179.45, 174.50, 182.63 | 1897.21 |
| 3 | `median_en` | 5 | 108.28 | 108.44 | 0 | 0 | 314.57 | 151.22, 146.07, 149.57, 152.78, 149.74 | 1067.09 |
| 4 | `window_en` | 3 | 108.19 | 108.44 | 0 | 0 | 613.66 | 151.68, 148.16, 145.59 | 1062.51 |
| 5 | `median_pl` | 4 | 108.16 | 108.44 | 0 | 0 | 527.41 | 191.29, 177.43, 174.11, 169.14 | 1242.21 |
| 6 | `window_pl` | 5 | 108.14 | 108.44 | 0 | 0 | 1101.71 | 190.32, 177.75, 174.93, 171.42, 224.96 | 2046.26 |
| 7 | `median_en` | 3 | 108.03 | 108.44 | 0 | 0 | 296.48 | 152.48, 144.48, 144.83 | 740.46 |
| 8 | `window_en` | 4 | 108.05 | 108.44 | 0 | 0 | 608.20 | 148.99, 150.99, 145.25, 153.35 | 1210.95 |
| 9 | `median_pl` | 5 | 108.05 | 108.44 | 0 | 0 | 532.26 | 191.80, 176.87, 174.41, 171.61, 225.81 | 1476.18 |
| 10 | `window_pl` | 3 | 108.08 | 108.44 | 0 | 0 | 1107.48 | 195.91, 176.95, 185.09 | 1669.31 |
| 11 | `median_en` | 4 | 108.14 | 108.44 | 0 | 0 | 304.49 | 149.93, 154.01, 146.63, 155.59 | 913.40 |
| 12 | `window_en` | 5 | 108.14 | 108.44 | 0 | 0 | 617.20 | 156.20, 147.22, 146.47, 154.70, 155.80 | 1382.61 |
| 13 | `median_pl` | 3 | 108.14 | 108.44 | 0 | 0 | 546.72 | 193.57, 173.11, 181.76 | 1097.55 |
| 14 | `window_pl` | 4 | 108.14 | 108.44 | 0 | 0 | 1170.95 | 200.54, 180.36, 188.44, 178.20 | 1923.37 |
| 15 | `median_en` | 5 | 108.14 | 108.44 | 0 | 0 | 310.67 | 152.34, 147.52, 146.62, 161.97, 151.29 | 1073.64 |
| 16 | `window_en` | 3 | 108.14 | 108.44 | 0 | 0 | 621.53 | 151.22, 147.16, 165.34 | 1088.73 |
| 17 | `median_pl` | 4 | 108.14 | 108.44 | 0 | 0 | 559.56 | 199.92, 176.68, 199.97, 192.17 | 1331.35 |
| 18 | `window_pl` | 5 | 108.14 | 108.44 | 0 | 0 | 1159.66 | 210.66, 177.29, 181.74, 188.32, 228.29 | 2151.57 |
| 19 | `median_en` | 3 | 108.14 | 108.44 | 0 | 0 | 304.97 | 155.73, 150.18, 148.75 | 762.01 |
| 20 | `window_en` | 4 | 108.14 | 108.44 | 0 | 0 | 620.93 | 155.74, 151.84, 149.01, 160.13 | 1242.11 |
