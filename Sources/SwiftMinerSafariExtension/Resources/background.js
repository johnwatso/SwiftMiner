// Relay between the Twitch content script and SwiftMiner.
//
// Safari does not let a content script talk to the containing app directly, so this is the
// only layer that speaks native messaging. It holds no state and watches nothing: it exists
// solely to forward what an active SwiftMiner update session has already found.
(() => {
  "use strict";

  const NATIVE_HOST = "com.swiftminer.app.SafariQueryHash";
  const PAGE_HOOK_ID = "swiftminer-query-hash-page-hook";
  const HASH_PATTERN = /^[0-9a-f]{64}$/;
  const allowedOperations = new Set([
    "DirectoryGameRedirect",
    "ViewerDropsDashboard",
    "DropCampaignDetails",
    "Inventory",
    "DropsPage_ClaimDropRewards",
    "PlaybackAccessToken",
    "DirectoryPage_Game",
    "VideoPlayerStreamInfoOverlayChannel",
    "DropCurrentSessionContext",
    "DropsHighlightService_AvailableDrops",
    "ChannelPointsContext",
    "ClaimCommunityPoints",
    "BrowsePage_Popular"
  ]);

  const toNative = payload =>
    browser.runtime.sendNativeMessage(NATIVE_HOST, payload)
      .catch(() => ({ accepted: false }));

  // Serialize registration and removal so a late completion cannot undo
  // a newer update. The native host still authorizes each operation.
  let hookChanges = Promise.resolve();
  let activeNonce;
  const changeHook = action => {
    const pending = hookChanges.then(action);
    hookChanges = pending.catch(() => {});
    return pending;
  };

  const ensurePageHookRegistered = async () => {
    const existing = await browser.scripting.getRegisteredContentScripts({
      ids: [PAGE_HOOK_ID]
    });
    const definition = {
      id: PAGE_HOOK_ID,
      matches: ["https://www.twitch.tv/*"],
      js: ["page-hook.js"],
      runAt: "document_start",
      world: "MAIN"
    };
    if (existing.length) {
      await browser.scripting.updateContentScripts([definition]);
    } else {
      await browser.scripting.registerContentScripts([definition]);
    }
    return { registered: true };
  };

  browser.runtime.onMessage.addListener((message, sender) => {
    if (!message || !/^[a-f0-9-]{36}$/i.test(message.nonce) ||
        !Number.isInteger(sender?.tab?.id) || (sender.frameId != null && sender.frameId !== 0)) return;
    try {
      const urls = [sender.url, sender.tab.url].filter(Boolean);
      if (!urls.length || urls.some(url => new URL(url).origin !== "https://www.twitch.tv")) return;
    } catch { return; }

    if (message.type === "swiftminer:install-page-hook") {
      if (!sender || !sender.tab || !Number.isInteger(sender.tab.id)) return;
      // Registered scripts are placed into the document before Twitch starts. A one-off
      // executeScript call arrives too late to see the page's startup GraphQL requests.
      return changeHook(async () => {
        const result = await toNative({ type: "queryHashSessionCheck", nonce: message.nonce });
        if (!result?.accepted) return { registered: false };
        activeNonce = message.nonce;
        return ensurePageHookRegistered();
      });
    }

    if (message.type === "swiftminer:hash") {
      // Re-validated here even though the content script already checked: this is the last
      // point before the value leaves the browser, and it is the only thing that does.
      if (!allowedOperations.has(message.operationName)) return;
      if (!HASH_PATTERN.test(message.sha256Hash)) return;
      return toNative({
        type: "queryHashCandidate", nonce: message.nonce,
        operationName: message.operationName,
        sha256Hash: message.sha256Hash
      });
    }

    if (message.type === "swiftminer:done") {
      const results = Array.isArray(message.results) ? message.results : [];
      return changeHook(async () => {
        const result = await toNative({
          type: "queryHashSessionFinished", nonce: message.nonce,
          succeeded: results.filter(r => r && r.ok === true).map(r => r.operation),
          failed: results.filter(r => r && r.ok !== true).map(r => r.operation)
        });
        if (result?.accepted && (!activeNonce || activeNonce === message.nonce)) {
          activeNonce = undefined;
          await browser.scripting.unregisterContentScripts({ ids: [PAGE_HOOK_ID] }).catch(() => {});
        }
        return result;
      });
    }
  });
})();
