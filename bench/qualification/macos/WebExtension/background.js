browser.runtime.onConnect.addListener((port) => {
  port.onMessage.addListener(() => {
    try {
      port.postMessage({ ok: true });
    } catch (_) {}
  });
});

browser.runtime.onMessage.addListener((message) => {
  if (message && message.__keepalive) {
    return Promise.resolve({ ok: true });
  }
  return browser.runtime.sendNativeMessage("org.unpolar.MacOSMetalProbe", message);
});
