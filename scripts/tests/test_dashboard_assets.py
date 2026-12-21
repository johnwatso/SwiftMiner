"""Execute embedded dashboard scripts in Node with a synthetic DOM and no network."""

import re
import subprocess
import textwrap
import unittest
from pathlib import Path


SERVICE = Path(__file__).resolve().parents[2] / "Sources" / "SwiftMinerService"


def literal(file, name):
    source = (SERVICE / f"WebDashboard{file}.swift").read_text()
    match = re.search(rf'static let {name} = """\n(.*?)\n    """', source, re.S)
    return textwrap.dedent(match[1])


def dashboard():
    login = "LoginAssets"
    access = literal("AccessScript", "accessJS")
    for name in ["invitationIcon", "invitationNote"]:
        access = access.replace(f"\\({name})", literal(login, name))
    script = literal("AppScript", "appJS")
    return (script.replace(r"\(routingJS)", literal("RoutingScript", "routingJS"))
            .replace(r"\(accessJS)", access).replace(r"\(assetVersion)", "fixture"))


class DashboardAssetsTests(unittest.TestCase):
    def run_node(self, script, fixture):
        result = subprocess.run(
            ["node", "-e", """
                const assert = require('node:assert/strict');
                const vm = require('node:vm');
                const script = require('node:fs').readFileSync(0, 'utf8');
                (async () => {
            """ + fixture + """
                })().catch(error => { console.error(error); process.exitCode = 1; });
            """],
            input=script, capture_output=True, text=True, timeout=10
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_login_honours_motion_changes_and_redraws_after_resize(self):
        self.run_node(literal("LoginAssets", "loginJS"), """
            let paints = 0, id = 0;
            const frames = new Map(), listeners = {};
            const motion = { matches: true, addEventListener(name, f) { listeners[name] = f; } };
            const context = {
                clearRect() { paints++; }, beginPath() {}, arc() {}, fill() {},
                createRadialGradient() { return { addColorStop() {} }; }
            };
            const canvas = { getContext: () => context };
            const window = {
                innerWidth: 640, innerHeight: 480, matchMedia: () => motion,
                addEventListener(name, f) { listeners[name] = f; }
            };
            vm.runInNewContext(script, {
                window, document: { getElementById: () => canvas, querySelector() {}, addEventListener() {} },
                requestAnimationFrame(f) { frames.set(++id, f); return id; },
                cancelAnimationFrame(key) { frames.delete(key); }
            });
            assert.equal(paints, 1);
            assert.equal(frames.size, 0);
            window.innerWidth = 820;
            listeners.resize();
            assert.equal(canvas.width, 820);
            assert.equal(paints, 2);
            motion.matches = false;
            listeners.change();
            assert.equal(frames.size, 1);
            listeners.resize();
            assert.equal(frames.size, 1);
            motion.matches = true;
            listeners.change();
            assert.equal(frames.size, 0);
        """)

    def test_exclusions_controls_follow_session_scope(self):
        app = dashboard()
        row = app[app.index("function exclusionsRow(p)"):app.index("function prioritiesCard(p)")]
        self.run_node(row, """
            for (const provider of ['twitch', 'discord']) {
                const scope = {esc: String, SESSION: {provider, editableExclusions: ['own', 'other']}};
                vm.createContext(scope);
                vm.runInContext(script, scope);
                const row = () => scope.exclusionsRow({account: {twitchAccountId: 'other'}});
                assert.match(row(), /id="manageexclusions"/);
                scope.SESSION.editableExclusions = ['own'];
                assert.match(row(), /Read only/);
                assert.doesNotMatch(row(), /id="manageexclusions"/);
            }
        """)

    def test_reopen_during_notification_save_preserves_first_edit(self):
        app = dashboard()
        wire = app[app.index("function wireNotificationSettings("):app.index("function campaignArtworkURL(")]
        self.run_node(wire, """
            const notificationSettings = new Map(['a', 'b'].map(id => [
                id, {events: {campaignClaimed: true, campaignDetected: false, accountLinking: false}}
            ]));
            let resolveFirst;
            const firstSave = new Promise(resolve => { resolveFirst = resolve; });
            const writes = [];
            const api = async (path, req) => {
                const data = JSON.parse(req.body);
                writes.push({path, events: data.events});
                if (writes.length === 1) {
                    await firstSave;
                    // The server's confirmed preferences take precedence over the pending form.
                    return {ok: true, json: async () => ({events: {...data.events, accountLinking: true}})};
                }
                if (writes.length === 4) throw new Error('Connection lost');
                return {ok: true, json: async () => data};
            };
            const scope = {
                api, notificationSettings, pendingNotificationSaves: new Map(),
                LINK_WARNINGS: new Map([['a', []], ['b', []]]), renderSuppressedReminders() {}
            };
            vm.createContext(scope);
            vm.runInContext(script, scope);
            function open(id) {
                const switches = Object.entries(notificationSettings.get(id).events).map(
                    ([key, checked]) => ({dataset: {notificationEvent: key}, checked}));
                const save = {
                    setAttribute(key, value) { this[key] = value; },
                    removeAttribute(key) { delete this[key]; }
                };
                const message = {};
                const form = {querySelectorAll: () => switches, querySelector: () => message};
                const card = {querySelector: sel => sel.includes('save') ? save : form};
                scope.wireNotificationSettings(card, id);
                return {switches, save, message};
            }
            const first = open('a');
            first.switches[0].checked = false;
            const saving = first.save.onclick();
            const other = open('b');
            await other.save.onclick();
            assert.equal(writes[1].path, '/me/miners/b/notifications');
            assert.equal(writes[1].events.campaignClaimed, true);

            const reopened = open('a');
            assert.equal(reopened.switches[0].checked, false);
            assert.ok(reopened.switches.every(input => input.disabled));
            assert.equal(reopened.save['aria-disabled'], 'true');
            await reopened.save.onclick();
            assert.equal(writes.length, 2);

            resolveFirst();
            await saving;
            assert.equal(reopened.message.textContent, 'Saved.');
            assert.ok(reopened.switches.every(input => !input.disabled));
            assert.equal(reopened.save['aria-disabled'], undefined);
            reopened.switches[1].checked = true;
            await reopened.save.onclick();
            assert.deepEqual(writes[2], {
                path: '/me/miners/a/notifications',
                events: {campaignClaimed: false, campaignDetected: true, accountLinking: true}
            });

            reopened.switches[0].checked = true;
            const failing = reopened.save.onclick();
            const retry = open('a');
            await failing;
            assert.equal(retry.message.textContent, 'Connection lost');
            assert.equal(notificationSettings.get('a').events.campaignClaimed, false);
            assert.equal(retry.switches[0].checked, true);
            assert.ok(retry.switches.every(input => !input.disabled));
            await retry.save.onclick();
            assert.equal(notificationSettings.get('a').events.campaignClaimed, true);
        """)

    def test_subscription_card_includes_deep_link_beyond_preview(self):
        app = dashboard()
        card = app[app.index("function subscriptionRequiredCard(p)"):app.index("function completedTitle(c)")]
        self.run_node(card, """
            const scope = {
                ROUTE: {name: 'home'}, esc: String, endsIn: () => '',
                p: {campaigns: Array.from({length: 13}, (_, i) => ({
                    campaignId: 'paid-' + (i + 1), requiresSubscription: true, status: 'available'
                }))}
            };
            vm.createContext(scope);
            vm.runInContext(script, scope);
            const html = () => vm.runInContext('subscriptionRequiredCard(p)', scope);
            assert.equal(html().match(/data-campaign-id=/g).length, 6);
            scope.ROUTE = {name: 'campaign', id: 'paid-13'};
            assert.match(html(), /data-campaign-id="paid-13"/);
            assert.doesNotMatch(html(), /data-campaign-id="paid-8"/);
            scope.ROUTE = {name: 'campaign', id: 'gone'};
            assert.equal(html().match(/data-campaign-id=/g).length, 6);
        """)

    def test_idle_render_poll_and_refresh_error(self):
        self.run_node(dashboard(), """
            const nodes = {}, clicks = [], requests = [];
            let poll, parses = 0, renders = 0;
            const node = () => ({
                dataset: {}, addEventListener(name, f) { this[name] = f; }, setAttribute() {}, replaceChildren() {},
                insertAdjacentHTML() {}, querySelector() {}, querySelectorAll: () => []
            });
            for (const id of ['app','signout','accountmenu','dashboardnav','roster','backdashboard',
                             'navdrops','loadnotice','toast','manageexclusions']) nodes[id] = node();
            let html;
            Object.defineProperty(nodes.app, 'innerHTML', {set(value) { renders++; html = value; }});
            const shell = node();
            const document = {
                body: {classList: {add() {}, contains: () => true}},
                addEventListener(name, f) { if (name === 'click') clicks.push(f); },
                getElementById: id => nodes[id],
                querySelector: selector => selector === '.shell' ? shell : null,
                querySelectorAll: () => []
            };
            let username = "O'Neil <test>";
            const fetch = async (url, options) => {
                requests.push([url, options]);
                if (url === '/me/session') return {ok: true, json: () => ({provider:'twitch', csrfToken:'fixture', editableExclusions:['123']})};
                if (url === '/me/games') return {ok: true, json: () => ({games:['Game <one>', 'Other']})};
                if (url === '/me/projection') return {ok: true, text: () => JSON.stringify({
                    state: 'idle', account: {twitchAccountId:'123', username}
                })};
                if (url === '/me/miners/123/control/refresh') return {ok: false, json: () => ({message:'Try <later>'})};
                throw Error('Unexpected request ' + url);
            };
            vm.runInNewContext(script, {
                window: {addEventListener() {}}, document, fetch, location: {hash:''},
                JSON: {stringify: JSON.stringify, parse(text) { parses++; return JSON.parse(text); }},
                CSS: {escape: String}, AbortController, setTimeout() {}, clearTimeout() {},
                setInterval(f) { poll = f; }, console: {error(label, err) { throw err; }}
            });
            await new Promise(resolve => setImmediate(resolve));
            assert.match(html, /O&#39;Neil &lt;test&gt;/);
            assert.match(html, /class="up-to-date-state"/);
            assert.doesNotMatch(html, /role="progressbar"/);
            await poll();
            assert.equal(renders, 1);
            assert.equal(parses, 1);
            username = 'Changed';
            await poll();
            assert.match(html, /Changed/);
            assert.equal(renders, 2);
            const button = {...node(), dataset: {accountId:'123'}};
            for (const listener of clicks) await listener({
                target: {closest: selector => selector === '.refresh-btn' ? button : null},
                preventDefault() {}, stopPropagation() {}
            });
            assert.equal(requests.at(-1)[1].headers['X-SM-CSRF'], 'fixture');
            assert.equal(button.disabled, false);
            assert.match(nodes.toast.innerHTML, /Try &lt;later&gt;/);

            assert.ok(!requests.some(([path]) => path === '/me/games'));
            nodes.exclusionsmodal = {...node(), querySelector: () => ({focus() {}})};
            nodes.closeexclusions = node();
            nodes.exclusionoptions = node();
            nodes.exclusionsearch = {...node(), value:''};
            nodes.manageexclusions.click();
            await new Promise(resolve => setImmediate(resolve));
            assert.equal(requests.at(-1)[0], '/me/games');
            nodes.exclusionsearch.value = 'game';
            nodes.exclusionsearch.input();
            assert.match(nodes.exclusionoptions.innerHTML, /Game &lt;one&gt;/);
            assert.doesNotMatch(nodes.exclusionoptions.innerHTML, /Other/);
        """)
