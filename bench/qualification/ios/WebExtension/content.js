(async () => {
  let rawParams = "";
  if (window.location.hostname === "127.0.0.1" && window.location.port === "41975") {
    rawParams = window.location.search.replace(/^\?/, "");
  } else if (window.location.hostname === "example.com" && window.location.hash.startsWith("#qualify?")) {
    rawParams = window.location.hash.slice("#qualify?".length);
  } else {
    return;
  }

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
