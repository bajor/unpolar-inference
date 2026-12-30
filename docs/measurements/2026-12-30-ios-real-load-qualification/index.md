# 078p Measurement Record: iOS Real-Load Jetsam & `mmap` Thrashing Qualification

Date (UTC): `2026-12-30T12:08:58Z`
Ticket: `078p` (admitted `>= 8 GiB` mobile floor, ADR-0072 / ADR-0085)
Device: `iPad Air 11-inch (M3)` (`iPad15,3`, `8 GiB` RAM, `27.2.1` `24B156`)
Process: `safari_web_extension_handler` (PID `1597`)
Memory unit: **binary MiB** (`1 MiB = 1,048,576 bytes`)
Gate verdict: **PASS**

## 1. Session Summary

| Profile | Peak (`phys_footprint_peak_mib`) | Cap (MiB) | Cap Headroom (MiB) | Kernel Limit (MiB) | Jetsam Headroom (MiB) | Real-Load Limit (MiB) | Verdict |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `ios-decision` | `108.53` | `124.00` | `15.47` | `180.00` | `71.47` | `< 115.00` | **PASS** |

## 2. Telemetry & Gate Criteria

| Metric | Value | Gate |
| --- | ---: | --- |
| `phys_footprint_peak_mib` | `108.53 MiB` | `< 115.00 MiB` |
| `cap_headroom_mib` | `15.47 MiB` | `> 9.00 MiB` (`124.0 - peak`) |
| `jetsam_headroom_mib` | `71.47 MiB` | `> 65.00 MiB` (`180.0 - peak`) |
| `idle_baseline_mib` / `after_load_mib` / `after_unload_mib` | `2.92` / `69.89` / `6.11 MiB` | diagnostic |
| `ru_majflt_delta` (session) | `35201` | required |
| `task_pageins_delta` (session) | `35201` | required |
| `during_posts_ru_majflt_delta` | `1151` | thrashing check |
| `during_posts_task_pageins_delta` | `1151` | thrashing check |
| `prefill_p50_ms` / `prefill_p95_ms` | `621.45` / `1167.62 ms` | required (`seq 0`) |
| `per_question_p50_ms` / `per_question_p95_ms` | `173.27` / `215.32 ms` | required (post-`llama_memory_seq_cp`) |
| Active Safari tabs | `14` | `12–15` |
| Sequential posts x filters | `20` x `3–5` | `>= 20` x `3–5` |
| `jetsam_kills` / `unmatched_terminations` | `0` / `0` | `0` / `0` |
| `in_flight_marker_cleared` | `true` | `true` |
| `systemCrashLogs` count (pre -> post) | `72` -> `72` | audited |

## Per-Item Telemetry

| # | State | Filters | Current (MiB) | Peak (MiB) | `ru_majflt_delta` | `task_pageins_delta` | Prefill (ms) | Post-`seq_cp` q (ms) | Total (ms) |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: |
| 1 | `median_pl` | 3 | 108.21 | 108.35 | 1150 | 1150 | 697.06 | 204.44, 205.74 | 1312.03 |
| 2 | `window_pl` | 4 | 108.35 | 108.53 | 0 | 0 | 1294.79 | 200.01, 201.45, 201.75 | 2100.03 |
| 3 | `median_en` | 5 | 108.22 | 108.53 | 1 | 1 | 353.32 | 160.75, 156.42, 169.52, 158.09 | 1156.47 |
| 4 | `window_en` | 3 | 108.22 | 108.53 | 0 | 0 | 644.75 | 156.80, 151.38 | 1104.84 |
| 5 | `median_pl` | 4 | 108.21 | 108.53 | 0 | 0 | 572.71 | 186.98, 180.92, 177.35 | 1299.23 |
| 6 | `window_pl` | 5 | 108.25 | 108.53 | 0 | 0 | 1164.33 | 181.14, 184.85, 184.36, 221.74 | 2121.33 |
| 7 | `median_en` | 3 | 108.19 | 108.53 | 0 | 0 | 321.01 | 153.22, 152.96 | 780.43 |
| 8 | `window_en` | 4 | 108.16 | 108.53 | 0 | 0 | 665.85 | 156.13, 149.33, 163.35 | 1291.36 |
| 9 | `median_pl` | 5 | 108.16 | 108.53 | 0 | 0 | 566.20 | 190.76, 185.91, 175.22, 215.32 | 1519.61 |
| 10 | `window_pl` | 3 | 108.16 | 108.53 | 0 | 0 | 1149.78 | 175.68, 179.19 | 1680.93 |
| 11 | `median_en` | 4 | 108.17 | 108.53 | 0 | 0 | 308.30 | 152.43, 148.41, 155.82 | 917.66 |
| 12 | `window_en` | 5 | 108.17 | 108.53 | 0 | 0 | 628.34 | 154.89, 148.85, 157.90, 157.72 | 1403.11 |
| 13 | `median_pl` | 3 | 108.11 | 108.53 | 0 | 0 | 552.83 | 173.27, 176.18 | 1075.87 |
| 14 | `window_pl` | 4 | 108.11 | 108.53 | 0 | 0 | 1141.50 | 174.61, 177.95, 180.51 | 1853.08 |
| 15 | `median_en` | 5 | 108.11 | 108.53 | 0 | 0 | 300.43 | 160.05, 161.58, 169.26, 158.86 | 1110.52 |
| 16 | `window_en` | 3 | 108.11 | 108.53 | 0 | 0 | 633.35 | 151.20, 152.46 | 1088.73 |
| 17 | `median_pl` | 4 | 108.11 | 108.53 | 0 | 0 | 560.66 | 174.76, 181.84, 173.74 | 1266.07 |
| 18 | `window_pl` | 5 | 108.11 | 108.53 | 0 | 0 | 1167.62 | 181.86, 179.30, 175.09, 233.92 | 2117.69 |
| 19 | `median_en` | 3 | 108.11 | 108.53 | 0 | 0 | 307.73 | 153.26, 149.13 | 759.54 |
| 20 | `window_en` | 4 | 108.11 | 108.53 | 0 | 0 | 621.45 | 154.69, 149.51, 158.82 | 1239.69 |
