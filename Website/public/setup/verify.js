(() => {
  "use strict";
  const input = document.getElementById("host-code");
  const panel = document.getElementById("verification");
  const link = document.getElementById("connect-button");
  const status = document.getElementById("status");
  const parts = (new URLSearchParams(location.hash.slice(1)).get("invitation") || "").split(".");
  const [version, seconds, fingerprint] = parts;
  const expires = Number(seconds) * 1000;
  const normalize = value => value.toUpperCase().replace(/[-\s]/g, "");
  const codePattern = /^[A-Z0-9]{6,12}$/;

  function disable(message) {
    link.removeAttribute("href");
    link.classList.add("disabled");
    link.setAttribute("aria-disabled", "true");
    status.textContent = message;
  }

  // Legacy links also require an independent code. Ignore all identity claims.
  let legacy;
  if (version === "v1" && parts.length === 4 && /^[\w-]{8,24}$/.test(fingerprint)) {
    try {
      legacy = normalize(atob(fingerprint.replace(/-/g, "+").replace(/_/g, "/")));
    } catch { /* Invalid invitation. */ }
  }
  const current = version === "v2" && parts.length === 3 && /^[a-f0-9]{64}$/.test(fingerprint);
  window.addEventListener("hashchange", () => location.reload());
  if ((!current && !codePattern.test(legacy || "")) || !/^\d{10}$/.test(seconds)
      || expires <= Date.now() || expires > Date.now() + 31 * 60 * 1000) {
    disable("Invalid or expired invitation. Ask the host to create a new one.");
    return;
  }

  panel.hidden = false;
  disable("Waiting for the code from your host.");
  function expire() {
    panel.hidden = true;
    input.value = "";
    disable("This invitation has expired.");
  }
  setTimeout(expire, expires - Date.now());
  link.addEventListener("click", event => {
    if (Date.now() >= expires) {
      event.preventDefault();
      expire();
    }
  });
  input.addEventListener("input", async () => {
    disable("Enter the code you heard on the call.");
    const code = normalize(input.value);
    if (!codePattern.test(code)) return;
    let match = code === legacy;
    if (current) {
      const binding = new TextEncoder().encode("SwiftMiner:v2:" + seconds + ":" + code);
      const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", binding));
      match = Array.from(hash, byte => byte.toString(16).padStart(2, "0")).join("") === fingerprint;
    }
    if (code !== normalize(input.value)) return;
    if (Date.now() >= expires) return expire();
    if (!match) return disable("Code does not match. Check with your host before continuing.");
    status.textContent = "Codes match. Continue only if you trust the host.";
    link.href = "https://www.twitch.tv/activate";
    link.classList.remove("disabled");
    link.setAttribute("aria-disabled", "false");
  });
})();
