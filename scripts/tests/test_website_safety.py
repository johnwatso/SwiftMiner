"""Offline checks for the static site and the retired invitation page."""
import re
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

    def test_old_setup_links_cannot_start_activation(self):
        page = (SITE / "setup/index.html").read_text()
        self.assertNotRegex(page, r"<(script|input|form)\b|twitch\.tv/activate|location\.hash")
        self.assertIn("Shared invitations have been retired", page)
        self.assertIn("request access", page)
