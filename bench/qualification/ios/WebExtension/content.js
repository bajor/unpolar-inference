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
      const posts = Number.parseInt(params.get("posts") || "20", 10);
      const minFilters = Number.parseInt(params.get("min_filters") || "3", 10);
      const maxFilters = Number.parseInt(params.get("max_filters") || "5", 10);
      const tabs = Number.parseInt(params.get("tabs") || "14", 10);
      const resultDir = params.get("result_dir") || "qualify-078p";
      const resultFile = params.get("result_file") || "ios-078p-real-load.json";
      const freshPIDExit = params.get("fresh_pid_exit") === "1";

      const start = await sendNative({
        command: "real_load_start",
        posts,
        min_filters: minFilters,
        max_filters: maxFilters,
        tabs,
        result_dir: resultDir
      });
      if (start.status !== "ok") {
        response = start;
      } else {
        const expectedPid = start.pid;
        const stateKeys = ["median_pl", "window_pl", "median_en", "window_en"];
        const filterSpan = Math.max(1, maxFilters - minFilters + 1);
        let failed = null;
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
            failed = {
              status: "error",
              error: "real_load_post_failed_or_pid_changed",
              expectedPid,
              item_index: idx,
              postRes
            };
            break;
          }
        }
        if (failed) {
          response = failed;
        } else {
          response = await sendNative({
            command: "real_load_finish",
            tabs,
            result_dir: resultDir,
            result_file: resultFile,
            fresh_pid_exit: freshPIDExit
          });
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
  marker.textContent = `QUALIFY_DONE:${command}:${response && response.status ? response.status : "error"}:pid=${response && response.pid ? response.pid : 0}`;
  document.body.prepend(marker);
})();
