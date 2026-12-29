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

  let response;
  try {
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

    const res = await browser.runtime.sendMessage(payload);
    response =
      res && typeof res === "object"
        ? res
        : { status: "error", error: "native_message_empty_or_timeout" };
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
