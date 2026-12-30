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

let createdHarnessTabIds = [];

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function summarizeTabs(tabs) {
  const loadedNonDiscarded = tabs.filter((t) => !t.discarded && t.status === "complete").length;
  return {
    status: "ok",
    open_tab_count: tabs.length,
    non_discarded_tab_count: tabs.filter((t) => !t.discarded).length,
    complete_tab_count: tabs.filter((t) => t.status === "complete").length,
    loaded_non_discarded_tab_count: loadedNonDiscarded
  };
}

async function cleanupHarnessTabs() {
  if (createdHarnessTabIds.length === 0) {
    return { status: "ok", closed_count: 0 };
  }
  const toClose = createdHarnessTabIds.slice();
  createdHarnessTabIds = [];
  try {
    await browser.tabs.remove(toClose);
  } catch (_err) {
    // Some harness tabs may already have been closed by Safari.
  }
  return { status: "ok", closed_count: toClose.length };
}

async function prepareSafariTabs(targetTabs, senderTabId) {
  await cleanupHarnessTabs();
  const initialTabs = await browser.tabs.query({});
  const staleTriggerIds = initialTabs
    .filter(
      (t) =>
        t.id !== undefined &&
        t.id !== senderTabId &&
        typeof t.url === "string" &&
        t.url.startsWith("https://example.com/") &&
        t.url.includes("#qualify?")
    )
    .map((t) => t.id);
  if (staleTriggerIds.length > 0) {
    try {
      await browser.tabs.remove(staleTriggerIds);
    } catch (_err) {
      // Stale trigger tabs may already have been closed by Safari.
    }
  }
  const existing = await browser.tabs.query({});
  if (existing.length > 15) {
    return {
      status: "error",
      error: "too_many_preexisting_tabs",
      ...summarizeTabs(existing)
    };
  }
  const needed = Math.max(0, targetTabs - existing.length);
  for (let i = 0; i < needed; i += 1) {
    const created = await browser.tabs.create({
      url: BACKGROUND_URLS[i % BACKGROUND_URLS.length],
      active: false
    });
    if (created && created.id !== undefined) {
      createdHarnessTabIds.push(created.id);
    }
  }
  // Wait up to 30 s for all target tabs to finish loading and stay non-discarded in RAM.
  const deadline = Date.now() + 30000;
  let tabs = await browser.tabs.query({});
  let summary = summarizeTabs(tabs);
  while (Date.now() < deadline) {
    if (summary.loaded_non_discarded_tab_count >= Math.min(targetTabs, 12)) {
      break;
    }
    await sleep(1000);
    tabs = await browser.tabs.query({});
    summary = summarizeTabs(tabs);
  }
  return summary;
}

browser.runtime.onMessage.addListener((message, sender) => {
  if (message && message.command === "__prepare_safari_tabs__") {
    const targetTabs = Number(message.target_tabs) || 14;
    const senderTabId = sender && sender.tab ? sender.tab.id : undefined;
    return prepareSafariTabs(targetTabs, senderTabId);
  }
  if (message && message.command === "__query_safari_tabs__") {
    return browser.tabs.query({}).then((allTabs) => summarizeTabs(allTabs));
  }
  if (message && message.command === "__cleanup_safari_tabs__") {
    return cleanupHarnessTabs();
  }
  return browser.runtime.sendNativeMessage("org.unpolar.HandlerMemoryProbe", message);
});
