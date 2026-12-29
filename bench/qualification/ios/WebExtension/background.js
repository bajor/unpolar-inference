browser.runtime.onMessage.addListener((message) => {
  return browser.runtime.sendNativeMessage("org.unpolar.HandlerMemoryProbe", message);
});
