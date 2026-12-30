# 078p Measurement Record: iOS Real-Load Jetsam & `mmap` Thrashing Qualification

Date (UTC): `2026-12-30T14:33:03Z`
Ticket: `078p` (admitted `>= 8 GiB` mobile floor, ADR-0072 / ADR-0085)
Source commit: `0fe36c7f8d2f5589473df29faa9fc102d8731e17`
Runtime build: `llamacpp-b12110-54c34245c6b8` (`ios-arm64` SHA-256 `05b1df33d1a5803a510b80b69fd70a79ff8d0a28875d138f4b7147e4ce9411a4`)
Model: `pico-t-Q8_0.gguf` (SHA-256 `ba99856d723aa132568e8959fef94f52ba60a7cce51042c0b255d2c2ef3dd89e`)
Device: `iPad Air 11-inch (M3)` (`iPad15,3`, `8 GiB` RAM, `27.2.1` `24B156`)
Process: `safari_web_extension_handler` (`3` fresh-PID runs; peak PID `2070`)
Memory unit: **binary MiB** (`1 MiB = 1,048,576 bytes`)
Gate verdict: **PASS**

## 1. Session Summary

| Profile | Peak (`phys_footprint_peak_mib`) | Cap (MiB) | Cap Headroom (MiB) | Kernel Limit (MiB) | Jetsam Headroom (MiB) | Real-Load Limit (MiB) | Verdict |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `ios-decision` | `108.58` | `124.00` | `15.42` | `180.00` | `71.42` | `< 115.00` | **PASS** |

## 2. Telemetry & Gate Criteria

| Metric | Value | Gate |
| --- | ---: | --- |
| `phys_footprint_peak_mib` | `108.58 MiB` | `< 115.00 MiB` |
| `cap_headroom_mib` | `15.42 MiB` | `> 9.00 MiB` (`124.0 - peak`) |
| `jetsam_headroom_mib` | `71.42 MiB` | `> 65.00 MiB` (`180.0 - peak`) |
| `idle_baseline_mib` / `after_load_mib` / `after_unload_mib` | `2.88` / `69.77` / `6.00 MiB` | diagnostic |
| `ru_majflt_delta` (session) | `35049` | required |
| `task_pageins_delta` (session) | `35049` | required |
| `during_posts_ru_majflt_delta` | `1095` | thrashing check |
| `during_posts_task_pageins_delta` | `1095` | thrashing check |
| `prefill_p50_ms` / `prefill_p95_ms` | `606.77` / `1208.89 ms` | required (`seq 0`) |
| `per_question_p50_ms` / `per_question_p95_ms` | `171.54` / `222.70 ms` | required (post-`llama_memory_seq_cp`) |
| Observed active Safari tabs | `14` | `12–15` |
| Sequential posts x filters | `20` x `3–5` | `>= 20` x `3–5` |
| Consecutive fresh-PID runs | `3` | `>= 3` distinct PIDs |
| `jetsam_kills` / `unmatched_terminations` | `0` / `0` | `0` / `0` |
| `in_flight_marker_cleared` / `ui_test_passed` | `true` / `true` | `true` / `true` |
| `systemCrashLogs` count (pre -> post) | `74` -> `74` | audited |

## 3. Consecutive Fresh-PID Completions

| Run | PID | Tabs | Posts | Peak (MiB) | `ru_majflt_delta` | `task_pageins_delta` | Prefill p50/p95 (ms) | Post-`seq_cp` p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| 1 | `2070` | 14 | 20 | 108.58 | 35048 | 35048 | 605.30 / 1107.51 | 168.10 / 206.13 |
| 2 | `2085` | 14 | 20 | 108.41 | 35049 | 35049 | 599.97 / 1145.67 | 168.75 / 205.22 |
| 3 | `2099` | 14 | 20 | 108.49 | 2 | 2 | 618.05 / 1216.14 | 179.84 / 270.97 |

## Per-Item Telemetry (Peak Fresh-PID Run)

| # | State | Filters | Current (MiB) | Peak (MiB) | `ru_majflt_delta` | `task_pageins_delta` | Prefill (ms) | Post-`seq_cp` q (ms) | Total (ms) |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: |
| 1 | `median_pl` | 3 | 108.14 | 108.28 | 1095 | 1095 | 605.30 | 206.13, 187.06, 196.19 | 1197.42 |
| 2 | `window_pl` | 4 | 108.39 | 108.58 | 0 | 0 | 1208.89 | 202.88, 192.75, 191.21, 188.31 | 1988.46 |
| 3 | `median_en` | 5 | 108.33 | 108.58 | 0 | 0 | 332.53 | 162.00, 151.52, 152.11, 153.28, 147.60 | 1102.32 |
| 4 | `window_en` | 3 | 108.24 | 108.58 | 0 | 0 | 612.84 | 153.69, 145.68, 144.57 | 1060.16 |
| 5 | `median_pl` | 4 | 108.14 | 108.58 | 0 | 0 | 517.65 | 183.63, 173.32, 170.66, 168.13 | 1216.10 |
| 6 | `window_pl` | 5 | 108.05 | 108.58 | 0 | 0 | 1093.23 | 199.19, 169.65, 173.73, 176.14, 212.63 | 2029.40 |
| 7 | `median_en` | 3 | 108.05 | 108.58 | 0 | 0 | 296.35 | 152.71, 144.72, 143.85 | 739.86 |
| 8 | `window_en` | 4 | 108.05 | 108.58 | 0 | 0 | 606.77 | 149.66, 148.77, 146.34, 152.72 | 1208.47 |
| 9 | `median_pl` | 5 | 108.06 | 108.58 | 0 | 0 | 519.68 | 199.34, 168.24, 170.61, 168.10, 215.94 | 1445.09 |
| 10 | `window_pl` | 3 | 108.13 | 108.58 | 0 | 0 | 1094.32 | 186.85, 169.84, 178.69 | 1633.28 |
| 11 | `median_en` | 4 | 108.06 | 108.58 | 0 | 0 | 295.73 | 147.08, 149.35, 143.71, 151.60 | 890.20 |
| 12 | `window_en` | 5 | 108.08 | 108.58 | 0 | 0 | 606.48 | 153.14, 145.29, 144.36, 153.35, 154.06 | 1361.65 |
| 13 | `median_pl` | 3 | 108.08 | 108.58 | 0 | 0 | 532.27 | 186.33, 168.35, 180.52 | 1069.78 |
| 14 | `window_pl` | 4 | 108.08 | 108.58 | 0 | 0 | 1095.23 | 192.02, 169.96, 173.39, 175.72 | 1810.76 |
| 15 | `median_en` | 5 | 108.08 | 108.58 | 0 | 0 | 296.20 | 151.47, 144.96, 143.68, 151.54, 152.38 | 1043.31 |
| 16 | `window_en` | 3 | 108.08 | 108.58 | 0 | 0 | 655.45 | 151.45, 148.43, 147.72 | 1106.55 |
| 17 | `median_pl` | 4 | 108.08 | 108.58 | 0 | 0 | 523.77 | 195.90, 169.65, 172.27, 175.46 | 1240.01 |
| 18 | `window_pl` | 5 | 108.08 | 108.58 | 0 | 0 | 1107.51 | 206.03, 175.08, 185.21, 175.52, 221.73 | 2076.62 |
| 19 | `median_en` | 3 | 108.08 | 108.58 | 0 | 0 | 303.25 | 155.05, 159.10, 162.03 | 781.66 |
| 20 | `window_en` | 4 | 108.08 | 108.58 | 0 | 0 | 632.87 | 150.44, 146.58, 150.37, 155.07 | 1239.83 |
