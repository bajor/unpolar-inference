(async () => {
  if (window.location.hostname !== "example.com" || !window.location.hash.startsWith("#qualify?")) {
    return;
  }
  const rawParams = window.location.hash.slice("#qualify?".length);

  const params = new URLSearchParams(rawParams);
  const command = params.get("command");
  if (!command) {
    return;
  }

  const sendNative = async (msg) => {
    const res = await browser.runtime.sendMessage(msg);
    if (!res || typeof res !== "object") {
      return { status: "error", error: "native_message_empty_or_timeout" };
    }
    return res;
  };

  let response;
  try {
    if (command === "qualify_chunked") {
      const runIndex = Number.parseInt(params.get("run_index") || "1", 10);
      const repetitions = Number.parseInt(params.get("repetitions") || "3", 10);
      const resultFile = params.get("result_file") || "";
      const freshPIDExit = params.get("fresh_pid_exit") === "1";

      const start = await sendNative({
        command: "qualify_start",
        run_index: runIndex,
        repetitions
      });
      if (start.status !== "ok") {
        response = start;
      } else {
        const expectedPid = start.pid;
        const shapes = [];
        for (const stateKey of ["median_pl", "window_pl", "median_en", "window_en"]) {
          for (const qCount of [0, 1, 3]) {
            shapes.push({ state_key: stateKey, fixture_profile: "typical", question_count: qCount });
          }
        }
        for (const qCount of [1, 3]) {
          shapes.push({ state_key: "window_pl", fixture_profile: "worst_case_pl_5ans", question_count: qCount });
        }

        let failed = null;
        for (const shape of shapes) {
          const stepRes = await sendNative({
            command: "qualify_shape",
            state_key: shape.state_key,
            fixture_profile: shape.fixture_profile,
            question_count: shape.question_count,
            repetitions: shape.fixture_profile === "typical" ? repetitions : 2
          });
          if (stepRes.status !== "ok" || stepRes.pid !== expectedPid) {
            failed = { status: "error", error: "shape_failed_or_pid_changed", expectedPid, stepRes, shape };
            break;
          }
        }
        if (!failed) {
          const agreeRes = await sendNative({ command: "qualify_agreement" });
          if (agreeRes.status !== "ok" || agreeRes.pid !== expectedPid) {
            failed = { status: "error", error: "agreement_failed_or_pid_changed", expectedPid, agreeRes };
          }
        }
        if (failed) {
          response = failed;
        } else {
          response = await sendNative({
            command: "qualify_finish",
            result_file: resultFile,
            fresh_pid_exit: freshPIDExit
          });
        }
      }
    } else if (command === "real_load_session") {
      const runIndex = Number.parseInt(params.get("run_index") || "1", 10);
      const posts = Number.parseInt(params.get("posts") || "20", 10);
      const minFilters = Number.parseInt(params.get("min_filters") || "3", 10);
      const maxFilters = Number.parseInt(params.get("max_filters") || "5", 10);
      const targetTabs = Number.parseInt(params.get("target_tabs") || "14", 10);
      const resultDir = params.get("result_dir") || "qualify-078p";
      const resultFile = params.get("result_file") || `ios-078p-run-${runIndex}.json`;
      const freshPIDExit = params.get("fresh_pid_exit") === "1";

      const tabInfo = await sendNative({
        command: "__prepare_safari_tabs__",
        target_tabs: targetTabs
      });
      const observedLoadedTabs =
        tabInfo && tabInfo.status === "ok"
          ? Number(tabInfo.loaded_non_discarded_tab_count)
          : 0;
      const observedOpenTabs =
        tabInfo && tabInfo.status === "ok" ? Number(tabInfo.open_tab_count) : 0;
      const preTabsValid =
        Number.isInteger(observedLoadedTabs) &&
        observedLoadedTabs >= 12 &&
        observedLoadedTabs <= 15 &&
        observedOpenTabs <= 15;
      if (!preTabsValid) {
        await sendNative({ command: "__cleanup_safari_tabs__" });
        response = {
          status: "error",
          error: "loaded_non_discarded_tabs_out_of_range",
          observed_tabs: observedLoadedTabs,
          tab_info: tabInfo
        };
      } else {
        const start = await sendNative({
          command: "real_load_start",
          run_index: runIndex,
          posts,
          min_filters: minFilters,
          max_filters: maxFilters,
          tabs: observedLoadedTabs,
          result_dir: resultDir
        });
        if (start.status !== "ok") {
          await sendNative({ command: "__cleanup_safari_tabs__" });
          response = start;
        } else {
          const expectedPid = start.pid;
          const stateKeys = ["median_pl", "window_pl", "median_en", "window_en"];
          const filterSpan = Math.max(1, maxFilters - minFilters + 1);
          let minObservedLoadedTabs = observedLoadedTabs;
          for (let idx = 1; idx <= posts; idx += 1) {
            const stateKey = stateKeys[(idx - 1) % stateKeys.length];
            const filterCount = minFilters + ((idx - 1) % filterSpan);
            const postRes = await sendNative({
              command: "real_load_post",
              item_index: idx,
              state_key: stateKey,
              filter_count: filterCount,
              result_dir: resultDir
            });
            if (postRes.status !== "ok" || postRes.pid !== expectedPid) {
              response = {
                status: "error",
                error: "real_load_post_failed_or_pid_changed",
                expectedPid,
                item_index: idx,
                postRes
              };
              break;
            }
            const midTabInfo = await sendNative({ command: "__query_safari_tabs__" });
            const midLoadedTabs =
              midTabInfo && midTabInfo.status === "ok"
                ? Number(midTabInfo.loaded_non_discarded_tab_count)
                : 0;
            const midOpenTabs =
              midTabInfo && midTabInfo.status === "ok" ? Number(midTabInfo.open_tab_count) : 0;
            const midTabsValid =
              midTabInfo &&
              midTabInfo.status === "ok" &&
              Number.isInteger(midLoadedTabs) &&
              midLoadedTabs >= 12 &&
              midLoadedTabs <= 15 &&
              midOpenTabs <= 15;
            if (!midTabsValid) {
              response = {
                status: "error",
                error: "tabs_evicted_during_workload",
                item_index: idx,
                observed_tabs: midLoadedTabs,
                mid_tab_info: midTabInfo
              };
              break;
            }
            minObservedLoadedTabs = Math.min(minObservedLoadedTabs, midLoadedTabs);
          }
          if (!response) {
            const postTabInfo = await sendNative({ command: "__query_safari_tabs__" });
            const finalLoadedTabs =
              postTabInfo && postTabInfo.status === "ok"
                ? Number(postTabInfo.loaded_non_discarded_tab_count)
                : 0;
            const finalOpenTabs =
              postTabInfo && postTabInfo.status === "ok" ? Number(postTabInfo.open_tab_count) : 0;
            const postTabsValid =
              postTabInfo &&
              postTabInfo.status === "ok" &&
              Number.isInteger(finalLoadedTabs) &&
              finalLoadedTabs >= 12 &&
              finalLoadedTabs <= 15 &&
              finalOpenTabs <= 15;
            if (!postTabsValid) {
              response = {
                status: "error",
                error: "post_run_loaded_tabs_unverified_or_evicted",
                observed_tabs: finalLoadedTabs,
                post_tab_info: postTabInfo
              };
            } else {
              response = await sendNative({
                command: "real_load_finish",
                tabs: Math.min(minObservedLoadedTabs, finalLoadedTabs),
                result_dir: resultDir,
                result_file: resultFile,
                fresh_pid_exit: freshPIDExit
              });
            }
          }
          await sendNative({ command: "__cleanup_safari_tabs__" });
        }
      }
    } else {
      const payload = {
        command,
        run_index: Number.parseInt(params.get("run_index") || "1", 10),
        repetitions: Number.parseInt(params.get("repetitions") || "3", 10),
        fresh_pid_exit: params.get("fresh_pid_exit") === "1",
        result_file: params.get("result_file") || ""
      };
      response = await sendNative(payload);
    }
  } catch (err) {
    response = { status: "error", error: String(err) };
  }

  const marker = document.createElement("pre");
  marker.id = "qualify-marker";
  const statusVal = response && response.status ? response.status : "error";
  const pidVal = response && response.pid ? response.pid : 0;
  const tabVal =
    response && (response.safari_tabs_open ?? response.open_tab_count ?? response.observed_tabs);
  const errVal = response && response.error ? `:err=${response.error}` : "";
  const tabPart = tabVal !== undefined ? `:tabs=${tabVal}` : "";
  marker.textContent = `QUALIFY_DONE:${command}:${statusVal}:pid=${pidVal}${tabPart}${errVal}`;
  document.body.prepend(marker);
})();
