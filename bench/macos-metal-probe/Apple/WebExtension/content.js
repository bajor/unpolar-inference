(async () => {
  if (window.location.hostname !== "127.0.0.1" || window.location.port !== "41975") {
    return;
  }
  const params = new URLSearchParams(window.location.search);
  const command = params.get("command");
  if (!command) {
    return;
  }
  const payload = {
    command,
    target: params.get("target") || "ext_xpc",
    variant: params.get("variant") || "default",
    device_mode: params.get("device_mode") || "metal_explicit",
    idle_hold_seconds: Number.parseInt(params.get("idle_hold_seconds") || "0", 10),
    elapsed_seconds: Number.parseInt(params.get("elapsed_seconds") || "0", 10),
    run_placement_pass: params.get("placement") === "1"
  };

  let response;
  try {
    response = await browser.runtime.sendMessage(payload);
  } catch (err) {
    response = { status: "error", error: String(err) };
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
