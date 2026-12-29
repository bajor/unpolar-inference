(async () => {
  if (window.location.hostname !== "127.0.0.1" || window.location.port !== "41975") {
    return;
  }
  if (window.__unpolarQualRan) {
    return;
  }
  window.__unpolarQualRan = true;
  const params = new URLSearchParams(window.location.search);
  const command = params.get("command");
  const runToken = params.get("run_token") || "";
  if (!command) {
    return;
  }

  // Keep Safari MV3 non-persistent background page awake while sendNativeMessage is in flight.
  // Sends lightweight JS-only pings to background.js (never crosses to .appex or ExtXPC).
  let keepalivePort = null;
  try {
    keepalivePort = browser.runtime.connect({ name: "unpolar-qual-keepalive" });
  } catch (_) {}
  const keepaliveTimer = setInterval(() => {
    try {
      if (keepalivePort) {
        keepalivePort.postMessage({ ping: Date.now() });
      }
      browser.runtime.sendMessage({ __keepalive: true }).catch(() => {});
    } catch (_) {}
  }, 1500);

  const sendNative = async (msg) => {
    const res = await browser.runtime.sendMessage(msg);
    if (!res || typeof res !== "object") {
      return { status: "error", error: "native_message_empty_or_timeout" };
    }
    return res;
  };

  const postProgress = async (stage, detail) => {
    try {
      await fetch("/progress", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ run_token: runToken, stage, detail })
      });
    } catch (_) {}
  };

  let response;
  try {
    if (command === "qualify_chunked") {
      const runIndex = Number.parseInt(params.get("run_index") || "1", 10);
      const nUbatch = Number.parseInt(params.get("n_ubatch") || "128", 10);
      const repetitions = Number.parseInt(params.get("repetitions") || "5", 10);

      await postProgress("start_begin", { runIndex });
      const start = await sendNative({
        command: "qualify_start",
        run_index: runIndex,
        n_ubatch: nUbatch,
        repetitions,
        keep_connection: true
      });
      await postProgress("start_done", { status: start.status, pid: start.pid, loadMS: start.loadMS });
      if (start.status !== "ok") {
        response = start;
      } else {
        const expectedPid = start.pid;
        const shapes = [];
        for (const stateKey of ["median_pl", "window_pl", "median_en", "window_en"]) {
          for (const qCount of [0, 1, 3, 9]) {
            shapes.push({ state_key: stateKey, fixture_profile: "typical", question_count: qCount });
          }
        }
        for (const qCount of [1, 3, 9]) {
          shapes.push({ state_key: "window_pl", fixture_profile: "worst_case_pl_5ans", question_count: qCount });
        }

        let failed = null;
        for (const shape of shapes) {
          await postProgress("shape_begin", shape);
          const stepRes = await sendNative({
            command: "qualify_shape",
            state_key: shape.state_key,
            fixture_profile: shape.fixture_profile,
            question_count: shape.question_count,
            repetitions: shape.fixture_profile === "typical" ? repetitions : 3,
            keep_connection: true
          });
          await postProgress("shape_done", { shape, status: stepRes.status, pid: stepRes.pid });
          if (stepRes.status !== "ok" || stepRes.pid !== expectedPid) {
            failed = { status: "error", error: "shape_failed_or_pid_changed", expectedPid, stepRes, shape };
            break;
          }
        }
        if (!failed) {
          await postProgress("agreement_begin", {});
          const agreeRes = await sendNative({ command: "qualify_agreement", keep_connection: true });
          await postProgress("agreement_done", { status: agreeRes.status, pid: agreeRes.pid });
          if (agreeRes.status !== "ok" || agreeRes.pid !== expectedPid) {
            failed = { status: "error", error: "agreement_failed_or_pid_changed", expectedPid, agreeRes };
          }
        }
        if (failed) {
          response = failed;
        } else {
          await postProgress("finish_begin", {});
          const finished = await sendNative({ command: "qualify_finish", keep_connection: true });
          if (finished && typeof finished === "object" && start.shader_check) {
            finished.shader_check = start.shader_check;
          }
          response = finished;
        }
      }
    } else {
      const payload = {
        command,
        run_index: Number.parseInt(params.get("run_index") || "1", 10),
        n_ubatch: Number.parseInt(params.get("n_ubatch") || "128", 10),
        repetitions: Number.parseInt(params.get("repetitions") || "5", 10),
        elapsed_seconds: Number.parseInt(params.get("elapsed_seconds") || "0", 10),
        keep_connection: params.get("keep_connection") === "1",
        run_decode: params.get("run_decode") === "1",
        timeout_seconds: Number.parseInt(params.get("timeout_seconds") || "300", 10)
      };
      if (params.get("state_key")) payload.state_key = params.get("state_key");
      if (params.get("fixture_profile")) payload.fixture_profile = params.get("fixture_profile");
      if (params.get("question_count")) payload.question_count = Number.parseInt(params.get("question_count"), 10);
      response = await sendNative(payload);
    }
  } catch (err) {
    response = { status: "error", error: String(err) };
  } finally {
    clearInterval(keepaliveTimer);
    try {
      if (keepalivePort) keepalivePort.disconnect();
    } catch (_) {}
  }

  if (response && typeof response === "object" && runToken) {
    response.run_token = runToken;
  }
  const out = document.getElementById("probe-result");
  if (out) {
    out.textContent = JSON.stringify(response);
  }
  try {
    await fetch("/result", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(response)
    });
  } catch (err) {
    if (out) {
      out.setAttribute("data-post-error", String(err));
    }
  }
})();
