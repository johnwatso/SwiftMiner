"""Offline checks for the static site and the invitation verification gate."""
import re
import subprocess
import unittest
from pathlib import Path
from xml.etree import ElementTree

SITE = Path(__file__).resolve().parents[2] / "Website/public"


class WebsiteSafetyTests(unittest.TestCase):
    def test_help_icons_resolve_locally(self):
        sprite = ElementTree.parse(SITE / "help/assets/icons.svg")
        icons = {node.get("id") for node in sprite.iter()}
        for page in (SITE / "help").rglob("index.html"):
            markup = page.read_text()
            self.assertNotIn("unpkg.com", markup)
            self.assertNotRegex(markup, r'<script[^>]+src="https?:')
            for name in re.findall(r'/help/assets/icons.svg#([\w-]+)', markup):
                self.assertIn(name, icons, page)

    def test_setup_requires_independent_code_and_never_forwards_it(self):
        harness = r"""
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const { createHash, webcrypto } = require("node:crypto");
const script = fs.readFileSync(process.argv[1], "utf8");
const seconds = Math.floor(Date.now() / 1000) + 600;
const digest = createHash("sha256").update("SwiftMiner:v2:" + seconds + ":ABCDEFGH").digest("hex");
const legacy = Buffer.from("ABCD-EFGH").toString("base64url");

function setup(payload) {
  const elements = {};
  function getElementById(id) {
    return elements[id] ||= {
      hidden: true, classList: { add(){}, remove(){} },
      addEventListener(name, fn) { this[name] = fn; },
      setAttribute(key, value) { this[key] = value; },
      removeAttribute(key) { delete this[key]; }
    };
  }
  let expire;
  vm.runInNewContext(script, {
    document: {getElementById}, window: {addEventListener(){}},
    location: {hash: "#invitation=" + payload}, TextEncoder, URLSearchParams, atob,
    crypto: webcrypto, setTimeout: fn => { expire = fn; }
  });
  return { input: elements["host-code"], panel: elements.verification,
           link: elements["connect-button"], status: elements.status, expire };
}

(async () => {
  for (const payload of ["v2." + seconds + "." + digest, "v1." + seconds + "." + legacy + ".bmFtZQ"]) {
    const {input, panel, link, status, expire} = setup(payload);
    assert.equal(panel.hidden, false);
    assert.equal(link.href, undefined);
    input.value = "OTHER123"; await input.input();
    assert.equal(link.href, undefined);
    input.value = "abcd-efgh"; await input.input();
    assert.equal(link.href, "https://www.twitch.tv/activate");
    assert(!status.textContent.includes("ABCDEFGH"));
    input.value = ""; await input.input();
    assert.equal(link.href, undefined);
    input.value = "abcdefgh"; await input.input();
    expire();
    assert.equal(link.href, undefined);
    assert.equal(panel.hidden, true);
  }
  for (const payload of ["", "v2.1000000000." + digest, "v2." + seconds + ".invalid"]) {
    const {panel, link} = setup(payload);
    assert.equal(panel.hidden, true);
    assert.equal(link.href, undefined);
  }
})().catch(error => { console.error(error); process.exit(1); });
"""
        subprocess.run(["node", "-e", harness, str(SITE / "setup/verify.js")], check=True)
