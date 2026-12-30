# 078p Measurement Record: iOS Real-Load Jetsam & `mmap` Thrashing Qualification

Date (UTC): `2026-12-30T14:58:59Z`
Ticket: `078p` (admitted `>= 8 GiB` mobile floor, ADR-0072 / ADR-0085)
Source commit: `a94c34204bc9bb10b4ba909d09f08297dfc269f6`
Runtime build: `llamacpp-b12110-54c34245c6b8` (`ios-arm64` SHA-256 `05b1df33d1a5803a510b80b69fd70a79ff8d0a28875d138f4b7147e4ce9411a4`)
Model: `pico-t-Q8_0.gguf` (SHA-256 `ba99856d723aa132568e8959fef94f52ba60a7cce51042c0b255d2c2ef3dd89e`)
Device: `iPad Air 11-inch (M3)` (`iPad15,3`, `8 GiB` RAM, `27.2.1` `24B156`)
Process: `safari_web_extension_handler` (`3` fresh-PID runs; peak PID `2138`)
Memory unit: **binary MiB** (`1 MiB = 1,048,576 bytes`)
Gate verdict: **PASS**

## 1. Session Summary

| Profile | Peak (`phys_footprint_peak_mib`) | Cap (MiB) | Cap Headroom (MiB) | Kernel Limit (MiB) | Jetsam Headroom (MiB) | Real-Load Limit (MiB) | Verdict |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `ios-decision` | `108.60` | `124.00` | `15.40` | `180.00` | `71.40` | `< 115.00` | **PASS** |

## 2. Telemetry & Gate Criteria

| Metric | Value | Gate |
| --- | ---: | --- |
| `phys_footprint_peak_mib` | `108.60 MiB` | `< 115.00 MiB` |
| `cap_headroom_mib` | `15.40 MiB` | `> 9.00 MiB` (`124.0 - peak`) |
| `jetsam_headroom_mib` | `71.40 MiB` | `> 65.00 MiB` (`180.0 - peak`) |
| `idle_baseline_mib` / `after_load_mib` / `after_unload_mib` | `2.95` / `69.88` / `6.10 MiB` | diagnostic |
| `ru_majflt_delta` (session) | `35052` | required |
| `task_pageins_delta` (session) | `35052` | required |
| `during_posts_ru_majflt_delta` | `1095` | thrashing check |
| `during_posts_task_pageins_delta` | `1095` | thrashing check |
| `prefill_p50_ms` / `prefill_p95_ms` | `601.34` / `1194.56 ms` | required (`seq 0`) |
| `per_question_p50_ms` / `per_question_p95_ms` | `168.33` / `209.12 ms` | required (post-`llama_memory_seq_cp`) |
| Observed active Safari tabs | `14` | `12–15` |
| Sequential posts x filters | `20` x `3–5` | `>= 20` x `3–5` |
| Consecutive fresh-PID runs | `3` | `>= 3` distinct PIDs |
| `jetsam_kills` / `unmatched_terminations` | `0` / `0` | `0` / `0` |
| `in_flight_marker_cleared` / `ui_test_passed` | `true` / `true` | `true` / `true` |
| `systemCrashLogs` count (pre -> post) | `74` -> `74` | audited |

## 3. Consecutive Fresh-PID Completions

| Run | PID | Start (us) | Tabs | Posts | Peak (MiB) | `ru_majflt_delta` | `task_pageins_delta` | Prefill p50/p95 (ms) | Post-`seq_cp` p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| 1 | `2138` | `1798642712467717` | 14 | 20 | 108.60 | 35048 | 35048 | 594.47 / 1095.70 | 167.87 / 209.12 |
| 2 | `2159` | `1798642757501202` | 14 | 20 | 108.50 | 35052 | 35052 | 600.87 / 1194.56 | 168.90 / 213.12 |
| 3 | `2176` | `1798642802801574` | 14 | 20 | 108.44 | 35052 | 35052 | 601.34 / 1156.53 | 170.24 / 213.10 |

## Per-Item Telemetry (Peak Fresh-PID Run)

| # | State | Filters | Current (MiB) | Peak (MiB) | `ru_majflt_delta` | `task_pageins_delta` | Prefill (ms) | Post-`seq_cp` q (ms) | Total (ms) |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: |
| 1 | `median_pl` | 3 | 108.16 | 108.30 | 1095 | 1095 | 594.47 | 202.46, 194.56, 191.06 | 1186.45 |
| 2 | `window_pl` | 4 | 108.28 | 108.47 | 0 | 0 | 1212.54 | 203.38, 193.65, 190.53, 188.91 | 1993.45 |
| 3 | `median_en` | 5 | 108.28 | 108.47 | 0 | 0 | 334.80 | 161.78, 156.75, 148.08, 153.70, 148.68 | 1106.94 |
| 4 | `window_en` | 3 | 108.31 | 108.47 | 0 | 0 | 626.66 | 153.88, 145.54, 144.68 | 1074.19 |
| 5 | `median_pl` | 4 | 108.31 | 108.47 | 0 | 0 | 518.10 | 183.28, 174.02, 170.87, 167.87 | 1216.88 |
| 6 | `window_pl` | 5 | 108.33 | 108.47 | 0 | 0 | 1095.70 | 190.69, 169.69, 173.19, 183.58, 209.12 | 2026.82 |
| 7 | `median_en` | 3 | 108.33 | 108.47 | 0 | 0 | 295.80 | 152.61, 144.11, 144.06 | 738.74 |
| 8 | `window_en` | 4 | 108.39 | 108.53 | 0 | 0 | 609.21 | 153.66, 146.74, 145.01, 152.85 | 1211.54 |
| 9 | `median_pl` | 5 | 108.39 | 108.53 | 0 | 0 | 517.58 | 200.04, 168.33, 170.97, 168.63, 213.02 | 1441.77 |
| 10 | `window_pl` | 3 | 108.39 | 108.53 | 0 | 0 | 1094.56 | 185.49, 170.20, 178.16 | 1631.82 |
| 11 | `median_en` | 4 | 108.39 | 108.53 | 0 | 0 | 297.21 | 147.43, 149.87, 143.90, 151.52 | 892.55 |
| 12 | `window_en` | 5 | 108.39 | 108.53 | 0 | 0 | 607.48 | 152.89, 146.56, 144.92, 153.14, 153.91 | 1363.79 |
| 13 | `median_pl` | 3 | 108.46 | 108.60 | 0 | 0 | 518.74 | 188.06, 168.08, 171.24 | 1048.41 |
| 14 | `window_pl` | 4 | 108.36 | 108.60 | 0 | 0 | 1095.17 | 192.81, 170.10, 172.94, 175.02 | 1810.13 |
| 15 | `median_en` | 5 | 108.27 | 108.60 | 0 | 0 | 295.59 | 147.24, 149.22, 143.70, 151.69, 147.52 | 1038.06 |
| 16 | `window_en` | 3 | 108.17 | 108.60 | 0 | 0 | 662.79 | 150.50, 147.60, 147.16 | 1111.48 |
| 17 | `median_pl` | 4 | 108.17 | 108.60 | 0 | 0 | 523.91 | 191.79, 168.05, 170.72, 182.29 | 1239.57 |
| 18 | `window_pl` | 5 | 108.17 | 108.60 | 0 | 0 | 1091.53 | 210.11, 176.38, 176.15, 179.23, 216.83 | 2055.38 |
| 19 | `median_en` | 3 | 108.17 | 108.60 | 0 | 0 | 302.04 | 148.61, 157.02, 152.90 | 762.85 |
| 20 | `window_en` | 4 | 108.08 | 108.60 | 0 | 0 | 625.29 | 148.35, 145.22, 144.63, 158.91 | 1226.67 |
