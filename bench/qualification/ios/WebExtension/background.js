const BACKGROUND_URLS = [
  "https://www.apple.com/",
  "https://developer.apple.com/",
  "https://webkit.org/",
  "https://www.swift.org/",
  "https://en.wikipedia.org/wiki/WebKit",
  "https://en.wikipedia.org/wiki/Safari_(web_browser)",
  "https://en.wikipedia.org/wiki/Swift_(programming_language)",
  "https://en.wikipedia.org/wiki/Memory-mapped_file",
  "https://www.w3.org/TR/",
  "https://www.iana.org/domains/reserved",
  "https://www.rfc-editor.org/",
  "https://httpbin.org/html",
  "https://www.gnu.org/",
  "https://www.kernel.org/"
];

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function prepareSafariTabs(targetTabs, keepTabId) {
  const existing = await browser.tabs.query({});
  const toClose = existing
    .map((t) => t.id)
    .filter((id) => id !== undefined && id !== keepTabId);
  if (toClose.length > 0) {
    await browser.tabs.remove(toClose);
  }
  const needed = Math.max(0, targetTabs - 1);
  for (let i = 0; i < needed; i += 1) {
    await browser.tabs.create({
      url: BACKGROUND_URLS[i % BACKGROUND_URLS.length],
      active: false
    });
  }
  // Wait up to 20 s for background WebKit WebContent processes to load into RAM.
  const deadline = Date.now() + 20000;
  let tabs = await browser.tabs.query({});
  while (Date.now() < deadline) {
    const completeCount = tabs.filter((t) => t.status === "complete").length;
    if (tabs.length >= targetTabs && completeCount >= Math.min(targetTabs, 12)) {
      break;
    }
    await sleep(1000);
    tabs = await browser.tabs.query({});
  }
  return {
    status: "ok",
    open_tab_count: tabs.length,
    non_discarded_tab_count: tabs.filter((t) => !t.discarded).length,
    complete_tab_count: tabs.filter((t) => t.status === "complete").length
  };
}

browser.runtime.onMessage.addListener((message, sender) => {
  if (message && message.command === "__prepare_safari_tabs__") {
    const keepId = sender && sender.tab ? sender.tab.id : null;
    const targetTabs = Number(message.target_tabs) || 14;
    return prepareSafariTabs(targetTabs, keepId);
  }
  if (message && message.command === "__query_safari_tabs__") {
    return browser.tabs.query({}).then((allTabs) => ({
      status: "ok",
      open_tab_count: allTabs.length,
      non_discarded_tab_count: allTabs.filter((t) => !t.discarded).length,
      complete_tab_count: allTabs.filter((t) => t.status === "complete").length
    }));
  }
  return browser.runtime.sendNativeMessage("org.unpolar.HandlerMemoryProbe", message);
});
