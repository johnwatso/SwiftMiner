extension WebDashboardAssets {
    static let appJS = """
    (() => {
    const $ = (id) => document.getElementById(id);
    let CSRF = null;
    let SESSION = null;
    let PROJ = null;          // last projection (user sessions)
    const notificationSettings = new Map();
    const pendingNotificationSaves = new Map();
    let notificationModalOpen = false;
    // Account-link warnings per miner: { warnings, suppressed }, from the server.
    const LINK_WARNINGS = new Map();
    let linkWarningMenuClose = null;
    let toastTimer = null;
    let globalPrioritiesModalOpen = false;
    let campaignsModalOpen = false;
    let campaignsModalFocusId = null;
    let accountMenuClose = null;
    let completedDropsPage = 0;
    const COMPLETED_PAGE_SIZE = 20;
    let completedDropsFilter = readCompletedDropsFilter();
    var exclusionsModalOpen = false;
    var excludedGames = [];
    var accountRemovalModalOpen = false;
    var accountRemovalAccountId = null;
    var accountRemovalReturnToOverview = false;
    var accountRemovalNotice = '';
    const pendingExclusions = new Set();
    let OPERATOR_MINERS = [];
    let OPERATOR_STATE = { host: false, selectedMinerId: null };

    \(routingJS)

    async function api(path, opts = {}) {
      const timeoutMs = opts.timeoutMs || 15000;
      delete opts.timeoutMs;
      const controller = new AbortController();
      const timeout = setTimeout(() => controller.abort(), timeoutMs);
      opts.headers = opts.headers || {};
      if (CSRF && opts.method && opts.method !== 'GET') opts.headers['X-SM-CSRF'] = CSRF;
      opts.credentials = 'same-origin';
      opts.signal = opts.signal || controller.signal;
      try {
        const r = await fetch(path, opts);
        if (r.status === 401) { location.href = '/login'; return null; }
        return r;
      } catch (err) {
        if (err && err.name === 'AbortError') {
          throw new Error('The request timed out. Check your connection and try again.');
        }
        throw err;
      } finally {
        clearTimeout(timeout);
      }
    }

    function esc(s) {
      return String(s ?? '').replace(/[&<>"']/g, c => ({
        '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;', "'":'&#39;'
      })[c]);
    }
    function endsIn(iso) {
      if (!iso) return '';
      const ms = new Date(iso) - Date.now();
      if (isNaN(ms) || ms <= 0) return '';
      const h = Math.floor(ms / 3600000);
      if (h >= 48) return 'ends in ' + Math.floor(h / 24) + 'd';
      if (h >= 1) return 'ends in ' + h + 'h';
      return 'ends in ' + Math.max(1, Math.floor(ms / 60000)) + 'm';
    }
    function endsInPhrase(iso) {
      if (!iso) return '';
      const ms = new Date(iso) - Date.now();
      if (isNaN(ms) || ms <= 0) return '';
      const plural = (n, word) => n + ' ' + word + (n === 1 ? '' : 's');
      const h = Math.floor(ms / 3600000);
      if (h >= 48) return 'Ends in ' + plural(Math.floor(h / 24), 'day');
      if (h >= 1) return 'Ends in ' + plural(h, 'hour');
      return 'Ends in ' + plural(Math.max(1, Math.floor(ms / 60000)), 'minute');
    }
    function agoText(iso) {
      if (!iso) return '';
      const ms = Date.now() - new Date(iso);
      if (isNaN(ms) || ms < 0) return '';
      const h = Math.floor(ms / 3600000);
      if (h >= 48) return Math.floor(h / 24) + 'd ago';
      if (h >= 1) return h + 'h ago';
      return Math.max(1, Math.floor(ms / 60000)) + 'm ago';
    }
    function dateLabel(iso, prefix) {
      if (!iso) return '';
      const d = new Date(iso);
      if (isNaN(d)) return '';
      return prefix + ' ' + d.toLocaleDateString([], { month: 'short', day: 'numeric' });
    }
    function boxart(name, w = 144, h = 192) {
      return 'https://static-cdn.jtvnw.net/ttv-boxart/' + encodeURIComponent(name) + '-' + w + 'x' + h + '.jpg';
    }
    function hideOnError(img) {
      const hide = () => img.removeAttribute('src');
      img.addEventListener('error', hide);
      if (img.hasAttribute('src') && img.complete && !img.naturalWidth) hide();
    }
    // ---------- user dashboard ----------

    function getStatusConfig(p) {
      const diagnostics = p.diagnostics || {};
      const hasAuthenticationIssue = (p.issues || []).some(is => /auth|link_account|account_not_linked/i.test(String(is.type || '') + ' ' + String(is.action || '')));
      if (diagnostics.isRunning === false && p.state !== 'notConfigured') {
        return {
          kind: 'offline',
          headline: 'Offline', subtitle: 'SwiftMiner is not currently running for this account.', color: '#8e8e93',
          icon: `<svg class="status-svg" viewBox="0 0 24 24" fill="none" stroke="#8e8e93" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 2v10"></path><path d="M18.4 6.6a9 9 0 1 1-12.77.04"></path></svg>`
        };
      }
      if (diagnostics.isStalled || diagnostics.health === 'stalled') {
        return {
          kind: 'error',
          headline: 'Mining stalled', subtitle: diagnostics.statusLabel || 'Drop progress has stopped.', color: '#ff453a',
          icon: `<svg class="status-svg" viewBox="0 0 24 24" fill="none" stroke="#ff453a" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="10"></circle><line x1="12" x2="12" y1="8" y2="12"></line><line x1="12" x2="12.01" y1="16" y2="16"></line></svg>`
        };
      }
      if (p.state === 'active') {
        if (p.activeCampaign) {
          const streamer = p.activeCampaign.currentChannelName;
          return {
            kind: 'mining',
            headline: 'Mining',
            subtitle: streamer ? 'Watching ' + streamer + ' for ' + p.activeCampaign.game : 'Earning drops for ' + p.activeCampaign.game,
            color: '#34c759',
            icon: `<svg class="status-svg" viewBox="0 0 24 24" fill="none" stroke="#34c759" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M4.9 19.1C1 15.2 1 8.8 4.9 4.9"></path><path d="M7.8 16.2c-2.3-2.3-2.3-6.1 0-8.5"></path><circle cx="12" cy="12" r="2"></circle><path d="M16.2 7.8c2.3 2.3 2.3 6.1 0 8.5"></path><path d="M19.1 4.9C23 8.8 23 15.1 19.1 19"></path></svg>`
          };
        } else {
          return {
            kind: 'waiting',
            headline: 'Waiting for stream',
            subtitle: 'No participating channels are live right now.',
            color: '#56bcff',
            icon: `<svg class="status-svg" viewBox="0 0 24 24" fill="none" stroke="#56bcff" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M5 22h14"></path><path d="M5 2h14"></path><path d="M17 22v-4.172a2 2 0 0 0-.586-1.414L12 12l-4.414 4.414A2 2 0 0 0 7 17.828V22"></path><path d="M7 2v4.172a2 2 0 0 0 .586 1.414L12 12l4.414-4.414A2 2 0 0 0 17 6.172V2"></path></svg>`
          };
        }
      } else if (p.state === 'blocked') {
        const hasUnlinked = hasAuthenticationIssue;
        return {
          kind: 'blocked',
          headline: hasUnlinked ? 'Authentication required' : 'Needs attention',
          subtitle: p.issues && p.issues.length ? p.issues[0].message : 'Link your account to earn drops.',
          color: '#ff9f0a',
          // A padlock for sign-in problems; a warning triangle for anything else.
          icon: hasUnlinked
            ? `<svg class="status-svg" viewBox="0 0 24 24" fill="none" stroke="#ff9f0a" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="16" r="1"></circle><rect x="3" y="10" width="18" height="12" rx="2"></rect><path d="M7 10V7a5 5 0 0 1 10 0v3"></path></svg>`
            : `<svg class="status-svg" viewBox="0 0 24 24" fill="none" stroke="#ff9f0a" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="m21.73 18-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3"></path><path d="M12 9v4"></path><path d="M12 17h.01"></path></svg>`
        };
      } else if (p.state === 'idle') {
        return {
          kind: 'idle',
          headline: 'Up to Date',
          subtitle: 'All currently available drops are complete.',
          color: '#34c759',
          icon: `<svg class="status-svg" viewBox="0 0 24 24" fill="none" stroke="#34c759" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21.801 10A10 10 0 1 1 17 3.335"></path><path d="m9 11 3 3L22 4"></path></svg>`
        };
      } else {
        return {
          kind: 'notConfigured',
          headline: 'Authentication required',
          subtitle: SESSION && SESSION.provider === 'discord'
            ? 'Link Twitch to start mining.'
            : (sharedPriorityHandle(p) ? `Ask ${sharedPriorityHandle(p)} to finish setting this miner up.` : 'Ask whoever set up SwiftMiner to finish setting this miner up.'),
          color: '#8e8e93',
          icon: `<svg class="status-svg" viewBox="0 0 24 24" fill="none" stroke="#8e8e93" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="16" r="1"></circle><rect x="3" y="10" width="18" height="12" rx="2"></rect><path d="M7 10V7a5 5 0 0 1 10 0v3"></path></svg>`
        };
      }
    }

    function activeCampaignSubtitle(c, campaigns) {
      const name = c.campaignName || campaigns.find(item => item.campaignId === c.campaignId)?.campaignName;
      const campaign = name && name.toLowerCase() !== c.game.toLowerCase() ? name : '';
      return [campaign, c.currentChannelName ? 'Watching ' + c.currentChannelName : ''].filter(Boolean).join(' · ');
    }

    function rewardArt(url) {
      if (typeof url !== 'string' || !url.toLowerCase().startsWith('https://')) return '';
      return `<img alt="" referrerpolicy="no-referrer" data-reward-art="${esc(url)}">`;
    }

    /// "34 min remaining" when the campaign is measured in minutes, and the raw
    /// tally otherwise — some campaigns count other units. The percentage is
    /// rendered beside the bar, so it is deliberately not repeated here.
    function progressSummary(pr) {
      const pct = Math.max(0, Math.min(100, Number(pr.pct || 0)));
      const current = Number(pr.current || 0);
      const required = Number(pr.required || 0);
      const unit = String(pr.unit || '');
      // SwiftMiner claims earned drops itself, so there is nothing to prompt.
      if (pct >= 100) return 'Drop earned';
      const left = required - current;
      if (left > 0 && /^min/i.test(unit)) return `${left} min remaining`;
      if (left > 0 && unit) return `${left} ${unit} remaining`;
      return `${current} / ${required} ${unit}`.trim();
    }

    /// One adaptive surface for "what is my miner doing, and what happens
    /// next?". Mining, a known next campaign, a miner-level problem and the
    /// idle case are the same card in different shapes — never two cards saying
    /// the same thing twice. Campaign-specific blockers stay in their own
    /// conditional cards below.
    function minerStateCard(p) {
      const cfg = getStatusConfig(p);
      const accId = p.account && p.account.twitchAccountId ? String(p.account.twitchAccountId) : '';
      const refresh = accId
        ? `<button class="btn-secondary status-refresh refresh-btn" data-account-id="${esc(accId)}">
             <svg class="refresh-glyph" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12a9 9 0 1 1-9-9c2.52 0 4.93 1 6.74 2.74L21 8"></path><path d="M21 3v5h-5"></path></svg>
             <span class="refresh-label">Refresh</span>
           </button>`
        : '';
      const open = `<section class="card status-card" id="route-campaigns" style="--status-color:${cfg.color}" aria-label="Miner state">`;

      // Problem states keep the plain status shape and their own semantics —
      // there is no "next" worth promising while the miner cannot mine.
      const problem = cfg.kind === 'offline' || cfg.kind === 'error'
        || cfg.kind === 'blocked' || cfg.kind === 'notConfigured';
      // Waiting for a stream keeps the tall feature shape when we know which
      // game it is waiting on, so the page does not jump when mining resumes.
      const waitingFor = !problem && !p.activeCampaign && cfg.kind === 'waiting' ? upNextDecision(p) : null;
      if (waitingFor && waitingFor.kind === 'campaign') {
        const c = waitingFor.campaign;
        const ends = endsInPhrase(c.endsAt);
        return `${open}
          <div class="state-head">
            <span class="state-eyebrow live">Waiting for stream</span>
            ${refresh}
          </div>
          <div class="state-feature" data-campaign-id="${esc(c.campaignId || '')}">
            <img class="state-art" alt="" data-game="${esc(c.game)}" data-art="${esc(c.boxArtURL || '')}">
            <div class="state-feature-copy">
              <div class="state-title">${esc(c.game)}</div>
              <div class="state-detail">No live channels for ${esc(c.game)} right now</div>
              ${ends ? `<div class="state-detail">${esc(ends)}</div>` : ''}
            </div>
          </div>
          <div class="section-foot">
            <button class="text-action" id="viewcampaigns" data-focus-campaign="${esc(c.campaignId || '')}" type="button">View campaign →</button>
          </div>
        </section>`;
      }
      if (problem || waitingFor) {
        const recovery = cfg.kind === 'error'
          ? (SESSION?.provider === 'local'
            ? 'Refresh to check progress. If it stays stalled, check this miner in SwiftMiner on your Mac.'
            : 'Refresh to check progress. If it stays stalled, ask your host to check this miner on their Mac.')
          : '';
        return `${open}
          <div class="status-head">
            <span class="status-icon-container" aria-hidden="true">${cfg.icon}</span>
            <div class="status-card-copy">
              <h3>${esc(cfg.headline)}</h3>
              ${cfg.subtitle ? `<p>${esc(cfg.subtitle)}</p>` : ''}
              ${recovery ? `<p class="status-recovery">${recovery}</p>` : ''}
            </div>
            ${refresh}
          </div>
        </section>`;
      }

      // Currently mining: the strongest state, because it is the literal answer
      // to what the miner is doing.
      if (p.activeCampaign) {
        const c = p.activeCampaign;
        const pr = c.progress || {};
        const pct = Math.max(0, Math.min(100, Number(pr.pct || 0)));
        const done = pct >= 100;
        const ends = endsInPhrase(c.endsAt);
        const next = upNextDecision(p);
        const subtitle = activeCampaignSubtitle(c, p.campaigns || []);
        const reward = !done && c.nextDropName;
        return `${open}
          <div class="state-feature mining-feature" data-campaign-id="${esc(c.campaignId || '')}">
            <img class="state-art" alt="" data-game="${esc(c.game)}" data-art="${esc(c.boxArtURL || '')}">
            <div class="state-feature-copy">
              <div class="state-head"><span class="state-eyebrow live">Mining</span>${refresh}</div>
              <div class="state-title">${esc(c.game)}</div>
              ${subtitle ? `<div class="state-detail">${esc(subtitle)}</div>` : ''}
            </div>
            <div class="campaign-progress">
              <div class="state-meta">
                <span class="state-pct${done ? ' done' : ''}">${pct}%</span>
                <span class="state-progress${done ? ' done' : ''}">${esc(progressSummary(pr))}</span>
              </div>
              <div class="bar" role="progressbar" aria-label="Campaign progress" aria-valuenow="${pct}"><i style="width:${pct}%"></i></div>
              <div class="state-reward">
                ${reward ? `${rewardArt(c.nextDropImageURL)}<span>Next drop</span><strong>${esc(reward)}</strong>` : ''}
                ${ends ? `<span class="campaign-end">${esc(ends)}</span>` : ''}
              </div>
              <div class="campaign-links">
                ${next.kind === 'campaign' ? `<div class="state-detail">Up next · ${esc(next.campaign.game)}</div>` : ''}
                <button type="button" class="text-action" id="viewcampaigns">View campaigns</button>
              </div>
            </div>
          </div>
        </section>`;
      }

      const decision = upNextDecision(p);

      // A named next campaign turns the same card into Up Next.
      if (decision.kind === 'campaign') {
        const c = decision.campaign;
        const ends = endsInPhrase(c.endsAt);
        return `${open}
          <div class="state-head">
            <span class="state-eyebrow">Up next</span>
            ${refresh}
          </div>
          <div class="state-feature" data-campaign-id="${esc(c.campaignId || '')}">
            <img class="state-art" alt="" data-game="${esc(c.game)}" data-art="${esc(c.boxArtURL || '')}">
            <div class="state-feature-copy">
              <div class="state-title">${esc(c.game)}</div>
              <div class="state-detail">Next eligible campaign · ${esc(upNextReason(p, c.game))}</div>
              ${ends ? `<div class="state-detail">${esc(ends)}</div>` : ''}
            </div>
          </div>
          <div class="section-foot">
            <button class="text-action" id="viewcampaigns" data-focus-campaign="${esc(c.campaignId || '')}" type="button">View campaign →</button>
          </div>
        </section>`;
      }

      // Eligible campaigns exist but nothing ranks them, so the miner has not
      // made a choice we can report. Say that rather than picking one.
      if (decision.kind === 'unranked') {
        return `${open}
          <div class="state-head">
            <span class="state-eyebrow">Up next</span>
            ${refresh}
          </div>
          <div class="status-head">
            <span class="status-icon-container" style="background:rgba(86,188,255,0.15)" aria-hidden="true">
              <svg class="status-svg" viewBox="0 0 24 24" fill="none" stroke="var(--blue-a)" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="10"></circle><polyline points="12 6 12 12 16 14"></polyline></svg>
            </span>
            <div class="status-card-copy">
              <h3>${decision.count} eligible ${decision.count === 1 ? 'campaign' : 'campaigns'}</h3>
              <p>None of them are on this miner’s priority list, so SwiftMiner will pick one as channels go live.</p>
            </div>
          </div>
          <div class="section-foot">
            <button class="text-action" id="viewcampaigns" type="button">View all campaigns →</button>
          </div>
        </section>`;
      }

      // Keep the idle summary compact within the same space as active mining.
      const checked = agoText(
        (p.diagnostics && (p.diagnostics.lastCampaignRefreshAt || p.diagnostics.lastSuccessfulPollAt)) || ''
      );
      const upcoming = decision.upcoming;
      const starts = upcoming ? dateLabel(upcoming.startsAt, 'starts') : '';
      const detail = ['Nothing waiting to be mined'];
      if (checked) detail.push('Checked ' + checked);
      if (upcoming && starts) detail.push('Next: ' + upcoming.game + ' ' + starts);
      const summary = esc(detail.join(' · '));
      return `<section class="card status-card status-strip" id="route-campaigns" style="--status-color:${cfg.color}" aria-label="Miner state">
        <span class="status-strip-icon" aria-hidden="true">${cfg.icon}</span>
        <div class="status-strip-copy">
          <h3 class="up-to-date-state">${esc(cfg.headline)}</h3>
          <p title="${summary}">${summary}</p>
        </div>
        ${refresh}
      </section>`;
    }

    /// Profile pictures are third-party URLs, so only HTTPS is accepted — an
    /// http:// avatar would be mixed content and a plain-text request for a
    /// picture that identifies the account. The one exception is the marketing
    /// fixture's own same-origin portrait, and only when a debug build has set
    /// the global: with it undefined this reads exactly as the check above it.
    function allowedProfileImageURL(url) {
      if (typeof url !== 'string') return false;
      if (url.toLowerCase().startsWith('https://')) return true;
      return typeof MARKETING_PORTRAIT === 'string' && url === MARKETING_PORTRAIT;
    }

    function customProfileImageURL(...urls) {
      return urls.find((url) => {
        if (!allowedProfileImageURL(url)) return false;
        const value = url.toLowerCase();
        return !value.includes('/xarth/404_user_') && !value.includes('discordapp.com/embed/avatars/');
      });
    }

    function secureProfileImageURL(url) {
      return allowedProfileImageURL(url) ? url : undefined;
    }

    // Honours the account's picture source from the app, trying the other
    // service second so the dashboard resolves exactly as the app does.
    // One sentence covering the whole fleet, so the header answers "is everything OK?"
    // on its own rather than leaving the reader to add up stat tiles.
    function fleetSummary(total, active, attention, idle) {
      if (!total) return 'No miners configured yet';
      const miners = total === 1 ? 'miner' : 'miners';
      if (attention > 0) {
        const needs = attention === 1 ? 'needs' : 'need';
        return `${attention} of ${total} ${miners} ${needs} attention`;
      }
      if (total === 1) return active ? '1 miner active' : '1 miner waiting';
      if (active === total) return `All ${total} ${miners} operational`;
      if (active > 0) return `${active} of ${total} ${miners} mining, ${idle} waiting`;
      return `${total} ${miners} idle or waiting`;
    }

    // The app's miner list leads with the nickname and keeps the Twitch login
    // as the secondary line. The dashboard reads the same way, so a fleet named
    // in the app is recognisable here.
    function accountDisplayName(acc) {
      const nickname = typeof acc.nickname === 'string' ? acc.nickname.trim() : '';
      return nickname || acc.username || '';
    }

    // The Twitch login, but only when it isn't already the headline.
    function accountSecondaryName(acc) {
      const nickname = typeof acc.nickname === 'string' ? acc.nickname.trim() : '';
      return nickname && acc.username && nickname !== acc.username ? acc.username : '';
    }

    function accountProfileImageURL(acc) {
      return acc.prefersDiscordProfileImage
        ? secureProfileImageURL(acc.discordProfileImageURL) || customProfileImageURL(acc.profileImageURL)
        : customProfileImageURL(acc.profileImageURL, acc.discordProfileImageURL);
    }

    function minerIdentity(p) {
      const acc = p.account || {};
      const twitchIcon = `<svg viewBox="0 0 24 24" fill="currentColor"><path d="M11.571 4.714h1.715v5.143h-1.715Zm4.715 0H18v5.143h-1.714ZM6 0 1.714 4.286V19.714H6.857V24l4.286-4.286h3.428L22.286 12V0Zm14.571 11.143-3.428 3.428h-3.429l-3 3v-3H6.857V1.714h13.714ZM11.571 4.714h1.715v5.143h-1.715Zm4.715 0H18v5.143h-1.714Z"/></svg>`;
      const profileImageURL = accountProfileImageURL(acc);
      const twitchAvatar = twitchIcon + (profileImageURL
        ? `<img src="${esc(profileImageURL)}" alt="" referrerpolicy="no-referrer">`
        : '');
      // A row rather than a centred portrait: the account still leads the page,
      // but the status card now starts within the first screen.
      return `
        <section class="miner-identity" id="route-identity" aria-label="Twitch account">
          <div class="miner-avatar">${twitchAvatar}</div>
          <div class="miner-identity-copy">
            <h2>${esc(accountDisplayName(acc) || 'Twitch account')}</h2>
            ${accountSecondaryName(acc) ? `<p class="miner-handle">${esc(accountSecondaryName(acc))}${twitchIcon}</p>` : ''}
            <p class="miner-linked${acc.twitchAccountId ? '' : ' unlinked'}">${acc.twitchAccountId ? 'Twitch connected' : 'Twitch not connected'}</p>
          </div>
          ${OPERATOR_MINERS.length ? '<button type="button" id="switchminer" aria-label="Switch miner" title="All miners"><!-- @license lucide-static v0.460.0 - ISC --> <svg aria-hidden="true" class="lucide lucide-chevrons-up-down" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" > <path d="m7 15 5 5 5-5" /> <path d="m7 9 5-5 5 5" /> </svg></button>' : ''}
        </section>
      `;
    }

    function needsOnboarding(p) {
      return SESSION && (SESSION.provider === 'setup' || (SESSION.provider === 'discord' && !p?.account?.twitchAccountId));
    }

    function renderOnboarding(p) {
      PROJ = p;
      delete $('app').dataset.stale;
      notificationModalOpen = false;
      setNotificationsButton(false);
      clearMinerNavigation();
      $('app').innerHTML = setupHTML(SESSION);
      wireAccess();
    }

    function issueButtons(is) {
      const action = String(is.action || '');
      let buttons = '';
      if (action.includes('link_account') && is.game && !(SESSION && SESSION.provider === 'discord' && !(PROJ && PROJ.account))) {
        buttons += `<a class="btn-secondary issue-link" href="https://www.twitch.tv/drops/campaigns" target="_blank" rel="noopener noreferrer">Link ${esc(is.game)} account on Twitch</a>`;
      }
      if (action.includes('ignore_campaign') && is.campaignId) {
        buttons += `<button class="btn-secondary issue-action" data-action="ignore" data-campaign="${esc(is.campaignId)}" data-scope="campaign">Ignore campaign</button>`;
      }
      if (action.includes('ignore_game') && is.campaignId) {
        buttons += `<button class="btn-secondary issue-action" data-action="ignore" data-campaign="${esc(is.campaignId)}" data-scope="game">Ignore game</button>`;
      }
      return buttons ? `<div class="issue-actions">${buttons}</div>` : '';
    }

    /// The compact banner under the miner header. One row per game whose
    /// account isn't linked and that the owner hasn't hidden; nothing at all
    /// (not even spacing) when there are none.
    function linkWarningsBanner(accountId) {
      const state = LINK_WARNINGS.get(String(accountId || ''));
      const warnings = state ? state.warnings || [] : [];
      if (!warnings.length) return '';
      const rows = warnings.map(w => {
        const key = esc(w.gameKey);
        const detail = w.awaitingDelivery ? 'Account not linked · rewards waiting to be delivered' : 'Account not linked';
        return `<div class="link-warning" data-link-warning="${key}">
          <span class="link-warning-icon"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-triangle-alert" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m21.73 18-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3" /><path d="M12 9v4" /><path d="M12 17h.01" /></svg></span>
          <p class="link-warning-text"><strong>${esc(w.gameName)}</strong><span> — ${detail}</span></p>
          <div class="link-warning-actions">
            <a class="link-warning-connect" href="https://www.twitch.tv/drops/campaigns" target="_blank" rel="noopener noreferrer" aria-label="Connect ${esc(w.gameName)} on Twitch">Connect <!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-arrow-up-right" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M7 7h10v10" /><path d="M7 17 17 7" /></svg></a>
            <div class="link-warning-more">
              <button class="link-warning-menu-btn" type="button" aria-haspopup="menu" aria-expanded="false" aria-label="Reminder options for ${esc(w.gameName)}" data-link-warning-menu="${key}"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-ellipsis" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="1" /><circle cx="19" cy="12" r="1" /><circle cx="5" cy="12" r="1" /></svg></button>
              <div class="account-menu-pop link-warning-pop" role="menu" aria-label="Reminder options for ${esc(w.gameName)}" hidden>
                <button class="account-menu-item" type="button" role="menuitem" data-link-suppress="remindLater" data-game-key="${key}"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-clock" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="10" /><polyline points="12 6 12 12 16 14" /></svg><span>Remind me tomorrow</span></button>
                <button class="account-menu-item" type="button" role="menuitem" data-link-suppress="campaign" data-game-key="${key}"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-calendar-x" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M8 2v4" /><path d="M16 2v4" /><rect width="18" height="18" x="3" y="4" rx="2" /><path d="M3 10h18" /><path d="m14 14-4 4" /><path d="m10 14 4 4" /></svg><span>Dismiss for this campaign</span></button>
                <button class="account-menu-item" type="button" role="menuitem" data-link-suppress="game" data-game-key="${key}"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-bell-off" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M8.7 3A6 6 0 0 1 18 8a21.3 21.3 0 0 0 .6 5" /><path d="M17 17H3s3-2 3-9a4.67 4.67 0 0 1 .3-1.7" /><path d="M10.3 21a1.94 1.94 0 0 0 3.4 0" /><path d="m2 2 20 20" /></svg><span>Don't remind me for this game</span></button>
              </div>
            </div>
          </div>
        </div>`;
      }).join('');
      return `<section class="link-warnings" aria-label="Game accounts to link">${rows}</section>`;
    }

    /// Redraws only the banner, so a refresh of the warnings never disturbs
    /// the rest of the page.
    function renderLinkWarnings() {
      const slot = $('linkwarnings');
      if (!slot) return;
      if (linkWarningMenuClose) linkWarningMenuClose(false);
      slot.innerHTML = linkWarningsBanner(slot.dataset.accountId);
      wireLinkWarnings(slot);
      renderSuppressedReminders();
    }

    async function loadLinkWarnings(accountId) {
      if (!accountId) return;
      try {
        const r = await api('/me/miners/' + encodeURIComponent(accountId) + '/link-warnings');
        if (!r || !r.ok) return;
        const next = await r.json();
        const previous = LINK_WARNINGS.get(String(accountId));
        if (previous && JSON.stringify(previous) === JSON.stringify(next)) return;
        LINK_WARNINGS.set(String(accountId), next);
        renderLinkWarnings();
      } catch (err) {
        console.warn('Could not load link warnings:', err);
      }
    }

    function wireLinkWarnings(root) {
      root.querySelectorAll('[data-link-warning-menu]').forEach(trigger => {
        const menu = trigger.parentElement.querySelector('.link-warning-pop');
        if (!menu) return;
        const onPointerDown = (event) => {
          if (menu.contains(event.target) || trigger.contains(event.target)) return;
          close(false);
        };
        const onKeydown = (event) => {
          if (event.key !== 'Escape') return;
          event.stopPropagation();
          close(true);
        };
        const close = (returnFocus) => {
          if (menu.hidden) return;
          menu.hidden = true;
          trigger.setAttribute('aria-expanded', 'false');
          document.removeEventListener('pointerdown', onPointerDown, true);
          document.removeEventListener('keydown', onKeydown, true);
          if (linkWarningMenuClose === close) linkWarningMenuClose = null;
          if (returnFocus) trigger.focus();
        };
        const open = () => {
          if (linkWarningMenuClose) linkWarningMenuClose(false);
          menu.hidden = false;
          trigger.setAttribute('aria-expanded', 'true');
          document.addEventListener('pointerdown', onPointerDown, true);
          document.addEventListener('keydown', onKeydown, true);
          linkWarningMenuClose = close;
          const first = menu.querySelector('button');
          if (first) first.focus();
        };
        menu.addEventListener('keydown', (event) => {
          const items = Array.from(menu.querySelectorAll('button'));
          let index = items.indexOf(document.activeElement);
          if (event.key === 'ArrowDown') index = (index + 1) % items.length;
          else if (event.key === 'ArrowUp') index = (index - 1 + items.length) % items.length;
          else if (event.key === 'Home') index = 0;
          else if (event.key === 'End') index = items.length - 1;
          else return;
          event.preventDefault();
          if (items[index]) items[index].focus();
        });
        trigger.addEventListener('click', () => { if (menu.hidden) open(); else close(true); });
      });
      root.querySelectorAll('[data-link-suppress]').forEach(button => {
        button.addEventListener('click', () => suppressLinkWarning(root.dataset.accountId, button.dataset.gameKey, button.dataset.linkSuppress));
      });
    }

    const LINK_SUPPRESS_COPY = {
      remindLater: name => `${name} reminder snoozed until tomorrow.`,
      campaign: name => `${name} reminder dismissed for this campaign.`,
      game: name => `You won't be reminded about ${name}.`
    };

    /// Hides the row at once, then asks the server; a failure puts it back.
    async function suppressLinkWarning(accountId, gameKey, kind) {
      const id = String(accountId || '');
      const state = LINK_WARNINGS.get(id);
      if (!state) return;
      const warning = (state.warnings || []).find(w => w.gameKey === gameKey);
      if (!warning) return;
      LINK_WARNINGS.set(id, { ...state, warnings: state.warnings.filter(w => w.gameKey !== gameKey) });
      renderLinkWarnings();
      try {
        const r = await api('/me/miners/' + encodeURIComponent(id) + '/link-warnings/suppress', {
          method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ gameKey, kind })
        });
        if (!r || !r.ok) throw new Error('suppress failed');
        LINK_WARNINGS.set(id, await r.json());
        renderLinkWarnings();
        showToast((LINK_SUPPRESS_COPY[kind] || LINK_SUPPRESS_COPY.game)(warning.gameName), () => restoreLinkWarnings(id, gameKey));
      } catch (err) {
        LINK_WARNINGS.set(id, state);
        renderLinkWarnings();
        showToast('Could not update that reminder. Try again.');
      }
    }

    /// `gameKey` null restores every game for the miner.
    async function restoreLinkWarnings(accountId, gameKey) {
      const id = String(accountId || '');
      try {
        const r = await api('/me/miners/' + encodeURIComponent(id) + '/link-warnings/restore', {
          method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(gameKey ? { gameKey } : {})
        });
        if (!r || !r.ok) throw new Error('restore failed');
        LINK_WARNINGS.set(id, await r.json());
        renderLinkWarnings();
        return true;
      } catch (err) {
        showToast('Could not restore that reminder. Try again.');
        return false;
      }
    }

    /// A small temporary confirmation, with an optional Undo.
    function showToast(message, undo) {
      let toast = $('toast');
      if (!toast) {
        toast = document.createElement('div');
        toast.id = 'toast';
        toast.className = 'toast';
        toast.setAttribute('role', 'status');
        toast.setAttribute('aria-live', 'polite');
        document.body.appendChild(toast);
      }
      clearTimeout(toastTimer);
      toast.innerHTML = `<span>${esc(message)}</span>${undo ? '<button class="toast-undo" type="button">Undo</button>' : ''}`;
      toast.hidden = false;
      const hide = () => { toast.hidden = true; };
      const button = toast.querySelector('.toast-undo');
      if (button) button.addEventListener('click', async () => { hide(); clearTimeout(toastTimer); await undo(); });
      toastTimer = setTimeout(hide, undo ? 7000 : 4000);
    }

    /// The hidden reminders inside Notification settings, kept apart from the
    /// excluded-games list on purpose: hiding a reminder changes nothing else.
    function suppressedRemindersHTML(accountId) {
      const state = LINK_WARNINGS.get(String(accountId || ''));
      if (!state) return '<p class="notification-note">Loading hidden reminders…</p>';
      const list = state.suppressed || [];
      if (!list.length) return '<p class="notification-note">You haven’t snoozed or dismissed any reminders to link a game account.</p>';
      const describe = s => {
        if (s.kind === 'game') return "Hidden for this game";
        if (s.kind === 'campaign') return 'Hidden until a new campaign starts';
        const until = s.until ? new Date(s.until) : null;
        return until && !isNaN(until) ? 'Snoozed until ' + until.toLocaleString([], { weekday: 'short', hour: 'numeric', minute: '2-digit' }) : 'Snoozed';
      };
      const rows = list.map(s => `<div class="suppressed-row"><span><strong>${esc(s.gameName)}</strong><small>${esc(describe(s))}</small></span><button class="text-action" type="button" data-restore-reminder="${esc(s.gameKey)}"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-bell-ring" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6 8a6 6 0 0 1 12 0c0 7 3 9 3 9H3s3-2 3-9" /><path d="M10.3 21a1.94 1.94 0 0 0 3.4 0" /><path d="M4 2C2.8 3.7 2 5.7 2 8" /><path d="M22 8c0-2.3-.8-4.3-2-6" /></svg><span>Restore</span></button></div>`).join('');
      const all = list.length > 1 ? '<button class="text-action suppressed-restore-all" type="button" data-restore-reminder-all>Restore all</button>' : '';
      return rows + all;
    }

    function renderSuppressedReminders() {
      const box = $('suppressedreminders');
      if (!box) return;
      const accountId = box.dataset.accountId;
      box.innerHTML = suppressedRemindersHTML(accountId);
      box.querySelectorAll('[data-restore-reminder]').forEach(button => {
        button.addEventListener('click', async () => {
          button.disabled = true;
          if (await restoreLinkWarnings(accountId, button.dataset.restoreReminder)) showToast('Reminder restored.');
          else button.disabled = false;
        });
      });
      const all = box.querySelector('[data-restore-reminder-all]');
      if (all) all.addEventListener('click', async () => {
        all.disabled = true;
        if (await restoreLinkWarnings(accountId, null)) showToast('All reminders restored.');
        else all.disabled = false;
      });
    }

    function issuesCard(p) {
      // Game account links have their own compact banner.
      const issues = (p.issues || []).filter(is => !(String(is.action || '').includes('link_account') && is.game));
      if (!issues.length) return '';
      let rows = '';
      for (const is of issues) {
        const action = String(is.action || '');
        const message = action.includes('link_account') && is.game
          ? `Link your ${esc(is.game)} account to earn these drops.`
          : esc(is.message || is.type);
        rows += `<div class="issue-row"><span class="issue-icon" aria-hidden="true">!</span><div class="issue-body"><div>${message}</div>${issueButtons(is)}</div></div>`;
      }
      return `<section class="card section-card exception-card" id="route-issues" aria-label="Needs attention">
        <div class="section-head">
          <span class="section-icon" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="m21.73 18-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3"></path><path d="M12 9v4"></path><path d="M12 17h.01"></path></svg>
          </span>
          <div class="section-title"><h3>Needs attention</h3></div>
        </div>
        <div>${rows}</div>
      </section>`;
    }

    function globalPriorityGames(p) {
      const source = p.prioritySource || (p.includesGlobalPriorityGames === false ? 'personal' : 'global');
      const personalSet = source === 'globalAndPersonal'
        ? new Set((p.personalPriorityGames || []).map(g => g.toLowerCase()))
        : new Set();
      return (p.priorityGames || []).filter(g => !personalSet.has(g.toLowerCase()));
    }

    /// A wildcard entry stands for a whole franchise. The list carries it as an
    /// opaque token; the projection says what the token means.
    function priorityFamily(p, rule) {
      const families = p && p.priorityFamilies;
      return families && families[rule] ? families[rule] : null;
    }

    function priorityLabel(p, rule) {
      const family = priorityFamily(p, rule);
      return family ? family.name : String(rule);
    }

    function normalizedTitle(name) {
      return String(name || '').toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();
    }

    /// Whether a list entry covers a game: a wildcard by franchise (the same
    /// word-boundary rule the engine applies), anything else by exact name.
    function priorityRuleMatches(p, rule, game) {
      const family = priorityFamily(p, rule);
      if (!family) return String(rule).toLowerCase() === String(game || '').toLowerCase();
      const title = normalizedTitle(game);
      return title === family.matchPrefix || title.startsWith(family.matchPrefix + ' ');
    }

    function priorityRuleIndex(p, rules, game) {
      return (rules || []).findIndex(rule => priorityRuleMatches(p, rule, game));
    }

    function wildcardBadge(p, rule) {
      const family = priorityFamily(p, rule);
      if (!family) return '';
      return `<span class="wildcard-badge" title="${esc(family.detail)}"><span class="wildcard-holo">&#10022; Wildcard</span></span>`;
    }

    /// Art for a wildcard: the franchise's current campaign, newest first.
    function familyArtworkURL(p, rule) {
      const matches = (p.campaigns || [])
        .filter(c => priorityRuleMatches(p, rule, c.game) && typeof c.boxArtURL === 'string' && c.boxArtURL.toLowerCase().startsWith('https://'))
        .sort((a, b) => (b.status === 'available') - (a.status === 'available') || new Date(b.startsAt || 0) - new Date(a.startsAt || 0));
      return matches.length ? matches[0].boxArtURL : '';
    }

    function priorityArtworkURL(p, game) {
      const key = String(game || '').trim().toLowerCase();
      const url = p && p.priorityGameArtwork ? p.priorityGameArtwork[key] : '';
      const projected = typeof url === 'string' && url.toLowerCase().startsWith('https://') ? url : '';
      // A wildcard prefers a live campaign it covers, then the newest title
      // the app resolved for it. Never the bare series name: Twitch's art for
      // that category belongs to an old game.
      if (priorityFamily(p, game)) return familyArtworkURL(p, game) || projected;
      return projected;
    }

    function prioritySourceOf(p) {
      const source = (p && p.prioritySource) || (p && p.includesGlobalPriorityGames === false ? 'personal' : 'global');
      return source === 'personal' ? 'personal' : 'global';
    }

    /// The one place the dashboard turns the shared list's owner into words.
    /// The projection has already picked the identity — SwiftBot / Discord
    /// first, the Twitch login second — so this only decides how to write it,
    /// and returns '' when nobody can be named rather than an empty "@".
    function sharedPriorityHandle(p) {
      const owner = p && p.sharedPriorityOwner;
      const handle = owner && typeof owner.handle === 'string' ? owner.handle.trim() : '';
      return handle ? '@' + handle.replace(/^@+/, '') : '';
    }

    /// Attribution for a shared list: a person, never "your operator".
    function sharedPriorityAttribution(p) {
      const handle = sharedPriorityHandle(p);
      return handle ? `Set by ${handle}` : 'Using shared priorities';
    }

    function priorityFollowSwitch(p) {
      const following = prioritySourceOf(p) === 'global';
      return `<div class="priority-follow"><div><span id="priorityfollowlabel">Follow shared priorities</span><p id="priorityhelp">When off, this miner can earn drops in any eligible game you haven’t excluded.</p></div><button class="priority-switch" id="followsharedpriorities" type="button" role="switch" aria-checked="${following}" aria-labelledby="priorityfollowlabel" aria-describedby="priorityhelp"><span aria-hidden="true"></span></button></div><p class="savemsg" id="prioritysavemsg" role="status"></p>`;
    }

    /// The games this miner's configuration actually queues, so the preview
    /// shows the effective list rather than always the operator's one.
    function priorityPreviewGames(p) {
      return prioritySourceOf(p) === 'global' ? globalPriorityGames(p) : [];
    }

    /// With shared priorities off there is no list to show, so the card shows
    /// what this miner has actually been earning: the game it's on now, then
    /// games from its own claim history, newest first. Read-only history.
    function minedGames(p) {
      const seen = new Set();
      const games = [];
      const add = (name, art) => {
        const label = String(name || '').trim();
        const key = label.toLowerCase();
        if (!label || seen.has(key)) return;
        seen.add(key);
        games.push({ name: label, art: typeof art === 'string' && art.toLowerCase().startsWith('https://') ? art : '' });
      };
      if (p && p.activeCampaign) add(p.activeCampaign.game, p.activeCampaign.boxArtURL);
      ((p && p.recentCompletedCampaigns) || []).forEach(c => add(c.game, c.boxArtURL));
      return games;
    }

    function minedGamesPreview(p) {
      const games = minedGames(p);
      if (!games.length) return '<div class="empty-activity">Nothing mined yet. This miner will pick up any available campaign.</div>';
      const tiles = games.slice(0, PRIORITY_PREVIEW_LIMIT).map(g =>
        `<figure><img alt="" data-game="${esc(g.name)}" data-art="${esc(g.art || campaignArtworkURL(g.name))}"><figcaption>${esc(g.name)}</figcaption></figure>`
      ).join('');
      const extra = Math.max(0, games.length - PRIORITY_PREVIEW_LIMIT);
      return `
        <div class="priority-preview">
          <div class="global-priority-artwork">${tiles}${extra ? `<span class="priority-art-more">+${extra} more</span>` : ''}</div>
          <div class="priority-preview-meta">
            <span class="priority-preview-count">${games.length} ${games.length === 1 ? 'game' : 'games'} mined</span>
          </div>
        </div>
      `;
    }

    /// A bounded collection preserves queue order and portrait game artwork.
    const PRIORITY_PREVIEW_LIMIT = 4;

    function priorityPreview(p) {
      if (prioritySourceOf(p) !== 'global') return minedGamesPreview(p);
      const games = priorityPreviewGames(p);
      if (!games.length) return '<div class="empty-activity">No priority games selected.</div>';
      const tiles = games.slice(0, PRIORITY_PREVIEW_LIMIT).map((g, i) =>
        `<figure><span class="priority-rank">${i + 1}</span><img alt="" data-game="${esc(priorityLabel(p, g))}"${priorityFamily(p, g) ? ' data-family="1"' : ''} data-art="${esc(priorityArtworkURL(p, g))}"><figcaption>${esc(priorityLabel(p, g))}</figcaption></figure>`
      ).join('');
      const extra = Math.max(0, games.length - PRIORITY_PREVIEW_LIMIT);
      const source = prioritySourceOf(p);
      const count = `${games.length} ${games.length === 1 ? 'game' : 'games'}`;
      const attribution = source === 'personal' ? '' : sharedPriorityAttribution(p);
      return `
        <div class="priority-preview">
          <div class="global-priority-artwork">${tiles}${extra ? `<span class="priority-art-more">+${extra} more</span>` : ''}</div>
          <div class="priority-preview-meta">
            <span class="priority-preview-count">${esc(count)}</span>
            ${attribution ? `<span class="priority-preview-attribution">${esc(attribution)}</span>` : ''}
          </div>
        </div>
      `;
    }

    function globalPrioritiesModal(p) {
      if (prioritySourceOf(p) !== 'global') return minedGamesModal(p);
      const games = priorityPreviewGames(p);
      let rows = '';
      games.forEach((game, index) => {
        rows += `<div class="campaign-row">
          <img class="boxart" alt="" data-game="${esc(priorityLabel(p, game))}"${priorityFamily(p, game) ? ' data-family="1"' : ''} data-art="${esc(priorityArtworkURL(p, game))}">
          <div class="copy">
            <div class="title">${esc(priorityLabel(p, game))} ${wildcardBadge(p, game)}</div>
            <div class="details">Priority ${index + 1}${priorityFamily(p, game) ? ' · ' + esc(priorityFamily(p, game).detail) : ''}</div>
          </div>
        </div>`;
      });
      return `<div class="modal-backdrop" id="globalprioritiesmodal">
          <section class="modal-card" role="dialog" aria-modal="true" aria-labelledby="globalprioritiestitle" tabindex="-1">
            <div class="modal-header">
              <div class="copy">
                <div class="modal-title" id="globalprioritiestitle">All priorities</div>
                <div class="modal-subtitle">The ordered list this miner follows.</div>
              </div>
              <button class="btn-secondary" id="closeglobalpriorities" type="button">Close</button>
            </div>
            <div class="campaign-list">${rows || '<div class="muted">No global priorities have been selected.</div>'}</div>
          </section>
        </div>`;
    }

    function minedGamesModal(p) {
      const rows = minedGames(p).map(g => `<div class="campaign-row">
          <img class="boxart" alt="" data-game="${esc(g.name)}" data-art="${esc(g.art || campaignArtworkURL(g.name))}">
          <div class="copy"><div class="title">${esc(g.name)}</div></div>
        </div>`).join('');
      return `<div class="modal-backdrop" id="globalprioritiesmodal">
          <section class="modal-card" role="dialog" aria-modal="true" aria-labelledby="globalprioritiestitle" tabindex="-1">
            <div class="modal-header">
              <div class="copy">
                <div class="modal-title" id="globalprioritiestitle">Mined games</div>
                <div class="modal-subtitle">Games this miner has earned drops in, newest first.</div>
              </div>
              <button class="btn-secondary" id="closeglobalpriorities" type="button">Close</button>
            </div>
            <div class="campaign-list">${rows || '<div class="muted">Nothing mined yet.</div>'}</div>
          </section>
        </div>`;
    }

    // WebKit can skip buttons during normal tab navigation. Move focus
    // explicitly and query each time because search results can change.
    function wireDialogKeys(modal, close) {
      const dialog = modal.querySelector('[role="dialog"]');
      dialog.focus();
      modal.addEventListener('keydown', event => {
        if (event.key === 'Escape') {
          event.preventDefault();
          close();
          return;
        }
        if (event.key !== 'Tab') return;
        event.preventDefault();
        const items = Array.from(dialog.querySelectorAll('button, input, select, textarea, a[href], [tabindex]'))
          .filter(el => el.tabIndex >= 0 && !el.matches(':disabled') && el.getClientRects().length);
        if (!items.length) { dialog.focus(); return; }
        const current = items.indexOf(document.activeElement);
        const next = event.shiftKey ? (current <= 0 ? items.length - 1 : current - 1) : (current + 1) % items.length;
        items[next].focus();
      });
    }

    function closeGlobalPrioritiesModal() {
      globalPrioritiesModalOpen = false;
      render(PROJ);
      $('viewglobalpriorities')?.focus({ preventScroll: true });
    }

    function wireGlobalPrioritiesModal() {
      const modal = $('globalprioritiesmodal');
      if (!modal) return;
      wireDialogKeys(modal, closeGlobalPrioritiesModal);
      $('closeglobalpriorities').addEventListener('click', closeGlobalPrioritiesModal);
      modal.addEventListener('click', (event) => {
        if (event.target === modal) closeGlobalPrioritiesModal();
      });
    }

    function exclusionsRow(p) {
      if (!(p && p.account && p.account.twitchAccountId)) return '';
      const canEdit = SESSION?.provider === 'local' || SESSION?.editableExclusions?.includes(String(p.account.twitchAccountId));
      const games = p.excludedGames || [];
      const summary = games.length
        ? `${games.length} ${games.length === 1 ? 'game' : 'games'} excluded`
        : 'No games excluded for this miner.';
      return `<div class="priority-exclusions">
        <span title="${esc(games.join(', '))}">${summary}</span>
        ${canEdit ? '<button class="text-action" id="manageexclusions" type="button">Manage</button>' : '<span class="muted">Read only</span>'}
      </div>`;
    }

    /// "How has SwiftMiner been told to choose what to mine?" — one card for the
    /// source, the shared list and this miner's own additions, instead of three
    /// cards describing one decision.
    function prioritiesCard(p) {
      const source = prioritySourceOf(p);
      const following = source === 'global';
      const title = following ? 'View all priorities →' : 'View all mined games →';
      return `<section class="card section-card priorities-card" id="route-priorities" aria-label="Priorities">
        <div class="section-head">
          <div class="section-title"><h3>Priorities</h3></div>
          <button class="text-action" id="viewglobalpriorities" type="button" aria-label="${title}">View all →</button>
        </div>
        ${priorityFollowSwitch(p)}
        ${following ? '' : '<h4 class="mined-label">Mined games</h4>'}
        ${priorityPreview(p)}
        ${exclusionsRow(p)}
      </section>`;
    }

    function notificationSettingsModal(p) {
      const accountId = p && p.account && p.account.twitchAccountId;
      if (!accountId) return '';
      const settings = notificationSettings.get(String(accountId));
      return `<div class="modal-backdrop" id="notificationsmodal" data-notification-account="${esc(accountId)}">
        <section class="modal-card notification-modal" role="dialog" aria-modal="true" aria-labelledby="notificationstitle" tabindex="-1">
          <div class="modal-header">
            <div class="copy"><div class="modal-title" id="notificationstitle">Notifications for @${esc(p.account.username || accountDisplayName(p.account))}</div><div class="modal-subtitle">These alerts go to the Discord account linked to this miner.</div></div>
            <button class="modal-close" id="closenotifications" type="button" aria-label="Close notification settings"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-x" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 6 6 18" /><path d="m6 6 12 12" /></svg></button>
          </div>
          <div id="notificationsbody" class="notification-body">${settings ? notificationSettingsForm(accountId, settings) : '<p class="muted" role="status">Loading notification preferences…</p>'}</div>
        </section>
      </div>`;
    }

    function openNotificationSettingsModal() {
      if (!PROJ || !PROJ.account || !PROJ.account.twitchAccountId) return;
      if (accountMenuClose) accountMenuClose();
      notificationModalOpen = true;
      render(PROJ);
    }

    function notificationSettingsForm(accountId, s) {
      const eventRow = (key, label, note, locked = false) => `<label class="notification-row"><span><strong>${label}</strong><small>${note}</small></span><input type="checkbox" role="switch" data-notification-event="${key}" ${s.events[key] || locked ? 'checked' : ''} ${locked ? 'disabled' : ''}></label>`;
      return `<div class="notification-settings" data-notification-form="${esc(accountId)}">
        <p class="notification-note">${s.discordAvailable ? 'Discord direct messages are available.' : 'Discord messages are unavailable. Your choices are saved until a Discord account and SwiftBot are connected.'}</p>
        ${eventRow('campaignClaimed', 'Campaign complete', 'Every reward in a campaign has been claimed.')}
        ${eventRow('accountLinking', 'Account linking required', 'You need to link a game account to Twitch to receive drops for a priority game.')}
        ${eventRow('campaignDetected', 'Priority campaign found', 'A new campaign matches your priority games.')}
        ${eventRow('signInRequired', 'Sign-in required', 'Mining pauses until you sign in again. Always sent.', true)}
        <div class="notification-actions">
          <p class="notification-message" data-notification-message role="status"></p>
          <button class="btn-primary notification-save" type="button" data-notification-save>Save changes</button>
        </div>
        <section class="suppressed-reminders" aria-labelledby="suppressedtitle">
          <h4 id="suppressedtitle">Hidden reminders</h4>
          <div id="suppressedreminders" data-account-id="${esc(accountId)}">${suppressedRemindersHTML(accountId)}</div>
        </section>
      </div>`;
    }

    async function loadNotificationSettings(accountId) {
      const modal = $('notificationsmodal');
      if (!modal || modal.dataset.notificationAccount !== String(accountId)) return;
      const body = modal.querySelector('#notificationsbody');
      try {
        const response = await api('/me/miners/' + encodeURIComponent(accountId) + '/notifications');
        if (!response?.ok) throw new Error();
        const settings = await response.json();
        if (!settings?.events) throw new Error();
        if (!modal.isConnected) return;
        notificationSettings.set(String(accountId), settings);
        body.innerHTML = notificationSettingsForm(accountId, settings);
        wireNotificationSettings(modal, accountId);
      } catch {
        if (!modal.isConnected) return;
        body.innerHTML = '<p role="alert">Couldn’t load notification settings. Check your connection and try again.</p><button type="button" class="btn-secondary">Retry</button>';
        body.querySelector('button').onclick = () => {
          modal.querySelector('[role="dialog"]').focus();
          body.innerHTML = '<p role="status">Loading notification preferences…</p>';
          loadNotificationSettings(accountId);
        };
      }
    }

    function wireNotificationModal(modal, accountId) {
      const close = () => {
        notificationModalOpen = false;
        render(PROJ);
        const bell = $('notificationsbtn');
        const trigger = bell && !bell.hidden ? bell : $('accountmenubtn');
        if (trigger) trigger.focus();
      };
      modal.querySelector('#closenotifications').addEventListener('click', close);
      modal.addEventListener('click', event => { if (event.target === modal) close(); });
      wireDialogKeys(modal, close);
      wireNotificationSettings(modal, accountId);
    }

    function wireNotificationSettings(card, accountId) {
      renderSuppressedReminders();
      const key = String(accountId);
      if (!LINK_WARNINGS.has(key)) loadLinkWarnings(accountId);
      const save = card.querySelector('[data-notification-save]');
      if (!save) return;
      const form = card.querySelector('[data-notification-form]');
      const switches = form.querySelectorAll('[data-notification-event]:not([disabled])');
      const message = form.querySelector('[data-notification-message]');
      function updateForm(events, status, busy = false) {
        switches.forEach(input => {
          input.checked = !!events[input.dataset.notificationEvent];
          input.disabled = busy;
        });
        if (busy) save.setAttribute('aria-disabled', 'true');
        else save.removeAttribute('aria-disabled');
        message.textContent = status;
      }

      // Reopening replaces the controls. Route the pending result to this form.
      const pending = pendingNotificationSaves.get(key);
      if (pending) {
        pending.updateForm = updateForm;
        updateForm(pending.events, 'Saving…', true);
      }
      save.onclick = async () => {
        if (pendingNotificationSaves.has(key)) return;
        const events = {};
        switches.forEach(input => { events[input.dataset.notificationEvent] = input.checked; });
        const request = { events, updateForm };
        pendingNotificationSaves.set(key, request);
        updateForm(events, 'Saving…', true);
        try {
          const r = await api('/me/miners/' + encodeURIComponent(accountId) + '/notifications', { method: 'PUT', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ events }) });
          if (!r || !r.ok) { const error = r ? await r.json().catch(() => ({})) : {}; throw new Error(error.message || 'Could not save notification settings.'); }
          const updated = await r.json();
          if (!updated?.events) throw new Error('Could not confirm notification settings. Try again.');
          notificationSettings.set(key, updated);
          request.updateForm(updated.events, 'Saved.');
        } catch (error) {
          request.updateForm(events, error.message || 'Could not save notification settings.');
        } finally {
          pendingNotificationSaves.delete(key);
        }
      };
    }

    function campaignArtworkURL(game) {
      const needle = String(game || '').trim().toLowerCase();
      const campaign = (PROJ?.campaigns || []).find(item => String(item.game || '').trim().toLowerCase() === needle);
      const url = campaign && campaign.boxArtURL;
      return typeof url === 'string' && url.toLowerCase().startsWith('https://') ? url : '';
    }

    function exclusionOption(game) {
      const selected = excludedGames.some(item => item.toLowerCase() === String(game).toLowerCase());
      return `<button class="pitem exclusion-option${selected ? ' selected' : ''}" data-exclusion-game="${esc(game)}" type="button">
        <img class="exclusion-art" alt="" data-game="${esc(game)}" data-art="${esc(campaignArtworkURL(game))}">
        <span class="rank" style="background:${selected ? 'linear-gradient(135deg,#ef5149,#c92d27)' : 'linear-gradient(135deg,var(--blue-a),var(--blue-c))'}">${selected ? '−' : '+'}</span>
        <span class="pname">${esc(game)}</span>
        <span class="muted" style="font-size:12px">${selected ? 'Excluded' : 'Exclude'}</span>
      </button>`;
    }

    function exclusionChips() {
      return excludedGames.map(game => `<span class="chip">${esc(game)} <button class="remove-btn" data-remove-exclusion="${esc(game)}" aria-label="Include ${esc(game)} again">Include</button></span>`).join('')
        || '<span class="muted">No games excluded.</span>';
    }

    function exclusionsModal(p) {
      return `<div class="modal-backdrop" id="exclusionsmodal">
        <section class="modal-card" role="dialog" aria-modal="true" aria-labelledby="exclusionstitle" tabindex="-1">
          <div class="modal-header">
            <div class="copy">
              <div class="modal-title" id="exclusionstitle">Excluded games</div>
              <div class="modal-subtitle">This miner will not watch or claim drops for these games. Other miners are unaffected.</div>
            </div>
          </div>
          <div class="chips" id="exclusionchips">${exclusionChips()}</div>
          <div class="addrow"><input id="exclusionsearch" aria-label="Search active games to exclude" placeholder="Search active games…" autocomplete="off"><button class="btn-secondary" id="closeexclusions" type="button">Close</button></div>
          <div class="savemsg" id="exclusionsmsg" role="status">Changes save automatically.</div>
          <div class="campaign-list" id="exclusionoptions"></div>
        </section>
      </div>`;
    }

    function closeExclusionsModal() {
      exclusionsModalOpen = false;
      render(PROJ);
      $('manageexclusions')?.focus({ preventScroll: true });
    }

    function wireExclusions() {
      const open = $('manageexclusions');
      if (open) open.addEventListener('click', () => {
        excludedGames = ((PROJ && PROJ.excludedGames) || []).slice();
        exclusionsModalOpen = true;
        render(PROJ);
      });
      const modal = $('exclusionsmodal');
      if (!modal) return;
      wireDialogKeys(modal, closeExclusionsModal);
      $('closeexclusions').addEventListener('click', closeExclusionsModal);
      modal.addEventListener('click', event => { if (event.target === modal) closeExclusionsModal(); });
      $('exclusionsearch').addEventListener('input', updateExclusionOptions);
      modal.addEventListener('click', event => {
        const option = event.target.closest('[data-exclusion-game], [data-remove-exclusion]');
        if (!option || pendingExclusions.has(minerId(PROJ))) return;
        const game = option.dataset.exclusionGame || option.dataset.removeExclusion;
        const index = excludedGames.findIndex(item => item.toLowerCase() === game.toLowerCase());
        if (index >= 0) excludedGames.splice(index, 1);
        else excludedGames.push(game);
        saveExclusions(option);
      });
      // The game catalogue is only used while editing exclusions.
      if (gameListState === 'idle' || gameListState === 'error') loadGames();
      else updateExclusionOptions();
    }

    function updateExclusionOptions() {
      const list = $('exclusionoptions');
      if (!list) return;
      const filter = $('exclusionsearch').value.trim().toLowerCase();
      if (gameListState === 'error') {
        list.innerHTML = '<div role="alert">Couldn’t load active games.</div><button type="button" class="btn-secondary">Retry</button>';
        list.querySelector('button').onclick = () => {
          $('exclusionsearch').focus();
          loadGames();
        };
      } else if (gameListState !== 'ready') {
        list.innerHTML = '<div class="muted" role="status">Loading active games…</div>';
      } else {
        const matches = [];
        if (filter) {
          for (const game of GAMES) {
            if (game.toLowerCase().includes(filter)) matches.push(game);
            if (matches.length === 60) break;
          }
        }
        list.innerHTML = matches.map(exclusionOption).join('') ||
          `<div class="muted" role="status">${filter ? 'No matching active games.' : 'Search for a game to exclude.'}</div>`;
        hydrateArt(list);
      }
      setExclusionBusy(pendingExclusions.has(minerId(PROJ)));
    }

    function setExclusionBusy(busy) {
      document.querySelectorAll('[data-exclusion-game], [data-remove-exclusion]').forEach(button => {
        button.disabled = busy;
      });
      if (busy) $('exclusionsmsg').textContent = 'Saving…';
    }

    async function saveExclusions(option) {
      const accountId = minerId(PROJ);
      if (!accountId) return;
      const target = PROJ;
      const games = excludedGames.slice();
      const modal = $('exclusionsmodal');
      const selected = option.dataset.exclusionGame;
      const restore = document.activeElement === option;
      pendingExclusions.add(accountId);
      setExclusionBusy(true);
      let saved = false;
      try {
        const r = await api('/me/miners/' + encodeURIComponent(accountId) + '/exclusions', {
          method: 'PUT', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ games })
        });
        if (!r?.ok) throw new Error();
        const data = await r.json();
        target.excludedGames = data.excluded_games || games;
        lastPayload = null;
        saved = true;
      } catch {
        // Revert to the last confirmed list below. A failed write is never replayed automatically.
      } finally {
        pendingExclusions.delete(accountId);
      }
      if (minerId(PROJ) === accountId && saved) PROJ.excludedGames = target.excludedGames;
      if (minerId(PROJ) === accountId && $('exclusionsmodal')) {
        excludedGames = (PROJ.excludedGames || []).slice();
        $('exclusionchips').innerHTML = exclusionChips();
        updateExclusionOptions();
        const message = $('exclusionsmsg');
        message.textContent = saved ? 'Saved.' : 'Couldn’t save changes. Try selecting the game again.';
        message.className = saved ? 'savemsg' : 'savemsg err';
        if (restore && modal.isConnected && document.activeElement === document.body) {
          const row = selected && Array.from(modal.querySelectorAll('[data-exclusion-game]')).find(el => el.dataset.exclusionGame === selected);
          (row || $('exclusionsearch')).focus({ preventScroll: true });
        }
      } else {
        const name = target.account.username;
        if (saved) {
          if (minerId(PROJ) === accountId && !document.querySelector('[aria-modal="true"]')) {
            const restore = rememberFocus();
            render(PROJ);
            restore?.();
          }
          showToast('Saved exclusions for ' + name + '.');
        } else dashboardNotice('Couldn’t save exclusions for ' + name + '. Reopen Manage to try again.', () => load(false), 'loadnotice', 'Check status');
      }
    }

    /// What SwiftMiner will actually do next, as far as the projection can say.
    /// A campaign is only named when it is eligible right now *and* the priority
    /// list ranks it — anything less is reported as waiting rather than guessed
    /// at, because this card must not imply a decision the miner has not made.
    function upNextDecision(p) {
      // A stopped miner is not about to choose anything, whatever the campaign
      // list says.
      if (p.diagnostics && p.diagnostics.isRunning === false) return { kind: 'stopped' };
      const excluded = new Set((p.excludedGames || []).map(g => String(g).toLowerCase()));
      // Games the projection is already reporting an issue for (an unlinked game
      // account, say) cannot be mined right now, so naming one as next would be
      // a guess the miner would not act on.
      const blocked = new Set((p.issues || []).map(is => String(is.game || '').toLowerCase()).filter(Boolean));
      const activeGame = p.activeCampaign ? String(p.activeCampaign.game || '').toLowerCase() : '';
      const campaigns = (p.campaigns || []).filter(c => !c.requiresSubscription);
      const eligible = campaigns.filter(c => {
        if (c.status !== 'available') return false;
        const game = String(c.game || '').toLowerCase();
        if (!game || game === activeGame || excluded.has(game) || blocked.has(game)) return false;
        // Account history can reflect a claim before the miner refreshes its catalogue.
        const history = (p.recentCompletedCampaigns || []).find(item => item.campaignId === c.campaignId);
        const earned = new Set((history?.rewards || []).filter(r => r.isClaimed || r.isClaimable).map(r => r.id));
        return (c.earnableDropIDs || []).some(id => !earned.has(id));
      });
      if (!eligible.length) {
        const upcoming = campaigns
          .filter(c => c.status === 'upcoming' && c.startsAt)
          .sort((a, b) => new Date(a.startsAt) - new Date(b.startsAt))[0];
        return { kind: 'none', upcoming: upcoming || null };
      }
      let best = null;
      for (const c of eligible) {
        const rank = priorityRuleIndex(p, p.priorityGames, c.game);
        if (rank < 0) continue;
        if (!best || rank < best.rank) best = { rank: rank, campaign: c };
      }
      if (!best) return { kind: 'unranked', count: eligible.length };
      return { kind: 'campaign', campaign: best.campaign };
    }

    /// Which list the pick came from, so the card explains the decision instead
    /// of only announcing it.
    function upNextReason(p, game) {
      const source = prioritySourceOf(p);
      const isPersonal = priorityRuleIndex(p, p.personalPriorityGames, game) >= 0;
      if (source === 'personal') return 'Your priority';
      if (source === 'globalAndPersonal' && isPersonal) return 'Your priority';
      return 'Shared priority';
    }

    /// The browsable campaign list, moved off the overview but kept whole — it
    /// is still where a game gets prioritised from.
    function campaignsModal(p) {
      const accountId = p && p.account && p.account.twitchAccountId;
      const campaigns = (p.campaigns || []).filter(c => !c.requiresSubscription);
      let rows = '';
      for (const c of campaigns) {
        const active = c.status === 'available';
        const when = active ? endsIn(c.endsAt) : dateLabel(c.startsAt, 'starts');
        const gatedCount = Number(c.subscriptionRequiredDropCount || 0);
        const gatedDetail = gatedCount ? ` · ${gatedCount} ${gatedCount === 1 ? 'drop needs' : 'drops need'} sub` : '';
        rows += `<div class="campaign-row" data-campaign-id="${esc(c.campaignId || '')}">
          <img class="boxart" alt="" data-game="${esc(c.game)}" data-art="${esc(c.boxArtURL || '')}">
          <div class="copy">
            <div class="title">${esc(c.game)}</div>
            <div class="details">${esc(c.dropCount || 0)} drops${gatedDetail}${when ? ' · ' + esc(when) : ''}</div>
          </div>
        </div>`;
      }
      return `<div class="modal-backdrop" id="campaignsmodal">
        <section class="modal-card" role="dialog" aria-modal="true" aria-labelledby="campaignstitle" tabindex="-1">
          <div class="modal-header">
            <div class="copy">
              <div class="modal-title" id="campaignstitle">Campaigns</div>
              <div class="modal-subtitle">Every campaign SwiftMiner can currently mine for this account.</div>
            </div>
            <button class="btn-secondary" id="closecampaigns" type="button">Close</button>
          </div>
          <div class="campaign-list">${rows || '<div class="muted">No campaigns are available right now.</div>'}</div>
        </section>
      </div>`;
    }

    function closeCampaignsModal() {
      campaignsModalOpen = false;
      campaignsModalFocusId = null;
      render(PROJ);
      const trigger = $('viewcampaigns');
      if (trigger) trigger.focus({ preventScroll: true });
      else focusPageHeading();
    }

    function wireCampaignsModal() {
      const open = $('viewcampaigns');
      if (open) open.addEventListener('click', () => {
        campaignsModalFocusId = open.dataset.focusCampaign || null;
        campaignsModalOpen = true;
        render(PROJ);
      });
      const modal = $('campaignsmodal');
      if (!modal) return;
      wireDialogKeys(modal, closeCampaignsModal);
      if (campaignsModalFocusId) {
        const row = modal.querySelector('[data-campaign-id="' + cssEscape(campaignsModalFocusId) + '"]');
        if (row) {
          row.tabIndex = -1;
          row.focus({ preventScroll: true });
          row.scrollIntoView({ block: 'center' });
          row.classList.add('route-focus');
          window.setTimeout(() => row.classList.remove('route-focus'), 2600);
        }
      }
      $('closecampaigns').addEventListener('click', closeCampaignsModal);
      modal.addEventListener('click', event => { if (event.target === modal) closeCampaignsModal(); });
    }

    function subscriptionRequiredCard(p) {
      // Keep the usual preview and render the linked row so applyRoute can focus it.
      const campaigns = (p.campaigns || []).filter(c => c.requiresSubscription)
        .filter((c, index) => index < 6 || (ROUTE.name === 'campaign' && c.campaignId === ROUTE.id));
      if (!campaigns.length) return '';
      let rows = '';
      for (const c of campaigns) {
        const active = c.status === 'available';
        const when = active ? endsIn(c.endsAt) : dateLabel(c.startsAt, 'starts');
        const gatedCount = Number(c.subscriptionRequiredDropCount || c.dropCount || 0);
        rows += `<div class="campaign-row" data-campaign-id="${esc(c.campaignId || '')}">
          <img class="boxart" alt="" data-game="${esc(c.game)}" data-art="${esc(c.boxArtURL || '')}">
          <div class="copy">
            <div class="title">${esc(c.game)}</div>
            <div class="details">${gatedCount} ${gatedCount === 1 ? 'drop' : 'drops'} · Paid Twitch sub required${when ? ' · ' + esc(when) : ''}</div>
          </div>
          <span class="campaign-gate">Needs Sub</span>
        </div>`;
      }
      return `<section class="card section-card exception-card" id="route-subscription" aria-label="Subscription required">
        <div class="section-head">
          <span class="section-icon" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect width="18" height="11" x="3" y="11" rx="2" ry="2"></rect><path d="M7 11V7a5 5 0 0 1 10 0v4"></path></svg>
          </span>
          <div class="section-title"><h3>Subscription required</h3></div>
          <span class="section-note">${campaigns.length} ${campaigns.length === 1 ? 'campaign' : 'campaigns'}</span>
        </div>
        <p class="section-explainer">These drops only unlock with a paid subscription to a participating channel. SwiftMiner can't earn them by watching, so it skips them.</p>
        <div class="campaign-list">${rows}</div>
      </section>`;
    }

    function completedTitle(c) {
      return c.campaignName && String(c.campaignName).toLowerCase() !== String(c.game).toLowerCase()
        ? `${esc(c.game)} — ${esc(c.campaignName)}`
        : esc(c.game);
    }

    // A reward only a paid subscription unlocks carries a card badge; tapping
    // it says why, without adding a line that pushes the rewards down.
    const SUBSCRIPTION_BADGE = `<button type="button" class="reward-mark reward-sub-info" aria-label="Why: needs a paid subscription" aria-expanded="false" data-sub-info><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect width="20" height="14" x="2" y="5" rx="2"></rect><line x1="2" x2="22" y1="10" y2="10"></line></svg></button><span class="reward-popover" role="tooltip" hidden>Needs a paid Twitch subscription to a participating channel. SwiftMiner can't unlock it by watching.</span>`;

    function wireSubscriptionInfo() {
      if (wireSubscriptionInfo.done) return;
      wireSubscriptionInfo.done = true;
      const closeAll = (except) => document.querySelectorAll('[data-sub-info][aria-expanded="true"]').forEach(button => {
        if (button === except) return;
        button.setAttribute('aria-expanded', 'false');
        if (button.nextElementSibling) button.nextElementSibling.hidden = true;
      });
      document.addEventListener('click', (event) => {
        const button = event.target.closest && event.target.closest('[data-sub-info]');
        closeAll(button);
        if (!button) return;
        const open = button.getAttribute('aria-expanded') !== 'true';
        button.setAttribute('aria-expanded', String(open));
        if (button.nextElementSibling) button.nextElementSibling.hidden = !open;
      });
      document.addEventListener('keydown', (event) => { if (event.key === 'Escape') closeAll(null); });
    }

    function completedRewards(c) {
      if (!Array.isArray(c.rewards) || !c.rewards.length) return '';
      return `<ul class="completed-rewards" aria-label="Campaign rewards">${c.rewards.map(r => {
        const name = String(r.name || 'Reward');
        // An earned reward is claimed automatically; a gated one can only be
        // unlocked by a paid subscription, which watching can't provide.
        const kind = r.isClaimed === true ? 'claimed' : r.isClaimable === true ? 'earned' : r.requiresSubscription === true ? 'subscription' : 'unclaimed';
        const state = { claimed: 'Claimed', earned: 'Earned', subscription: 'Needs a sub', unclaimed: 'Not earned' }[kind];
        let art = '';
        try {
          const url = new URL(r.imageURL);
          if (url.protocol === 'https:') art = url.href;
        } catch (_) {}
        return `<li class="completed-reward is-${kind}" title="${esc(name + ' · ' + state)}">
          <div class="reward-thumbnail"><span class="reward-placeholder" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="8" width="18" height="4" rx="1"></rect><path d="M12 8v13"></path><path d="M19 12v7a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2v-7"></path><path d="M7.5 8a2.5 2.5 0 0 1 0-5A4.8 8 0 0 1 12 8a4.8 8 0 0 1 4.5-5 2.5 2.5 0 0 1 0 5"></path></svg></span>${art ? `<img alt="" loading="lazy" referrerpolicy="no-referrer" data-reward-art="${esc(art)}">` : ''}${kind === 'subscription' ? SUBSCRIPTION_BADGE : `<span class="reward-mark" aria-hidden="true">${kind === 'claimed' || kind === 'earned' ? '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M20 6 9 17l-5-5"></path></svg>' : '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M5 12h14"></path></svg>'}</span>`}</div>
          <span class="reward-name">${esc(name)}</span><span class="reward-state">${state}</span>
        </li>`;
      }).join('')}</ul>`;
    }

    function completedRow(c) {
      const claimed = Math.max(0, Number(c.claimedDrops || 0));
      const total = Math.max(0, Number(c.totalDrops || 0));
      const complete = total > 0 && claimed >= total;
      const when = agoText(c.completedAt);
      const endsAt = c.endsAt ? new Date(c.endsAt).getTime() : NaN;
      const endStatus = !complete && Number.isFinite(endsAt)
        ? (endsAt > Date.now() ? endsInPhrase(c.endsAt) : 'Ended')
        : '';
      const timing = [when ? `Claimed ${when}` : '', endStatus].filter(Boolean).join(' · ');
      return `<article class="completed-row">
        <img class="completed-art" alt="" loading="lazy" data-game="${esc(c.game)}" data-art="${esc(c.boxArtURL || '')}">
        <div class="completed-copy">
          <h3 class="completed-title">${completedTitle(c)}</h3>
          <div class="completed-when">${claimed} / ${total} ${total === 1 ? 'reward' : 'rewards'} claimed${timing ? ' · ' + esc(timing) : ''}</div>
        </div>
        <span class="completion-state${complete ? ' is-complete' : ''}">${complete ? `<svg class="completion-check" aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 6 9 17l-5-5"></path></svg>Completed` : 'Partially claimed'}</span>
        ${completedRewards(c)}
      </article>`;
    }

    /// The Priorities / All choice is a viewing preference, so it lives in this
    /// browser only; storage can be unavailable, and the default still works.
    function readCompletedDropsFilter() {
      try {
        return localStorage.getItem('swiftminer.completedDropsFilter') === 'all' ? 'all' : 'priorities';
      } catch (_) {
        return 'priorities';
      }
    }

    function setCompletedDropsFilter(value) {
      completedDropsFilter = value === 'all' ? 'all' : 'priorities';
      try { localStorage.setItem('swiftminer.completedDropsFilter', completedDropsFilter); } catch (_) {}
      completedDropsPage = 0;
      render(PROJ);
      const selected = document.querySelector('[data-completed-filter="' + completedDropsFilter + '"]');
      if (selected) selected.focus({ preventScroll: true });
    }

    /// Completions for the games this miner is actually prioritising — the same
    /// effective list the Priorities card previews. With no priorities, show all games.
    function completedDropsView(p) {
      const all = p.recentCompletedCampaigns || [];
      const priorities = priorityPreviewGames(p);
      // Keep the chooser on screen either way, so toggling priorities doesn't
      // shift the card; with nothing to narrow to it just shows everything.
      if (!priorities.length) return { rows: all, filterable: true, prioritiesOnly: false, prioritiesDisabled: true };
      if (completedDropsFilter === 'all') return { rows: all, filterable: true, prioritiesOnly: false };
      const rows = all.filter(c => priorityRuleIndex(p, priorities, c.game) >= 0);
      return { rows, filterable: true, prioritiesOnly: true };
    }

    function completedDropsChooser(view = {}) {
      const option = (value, label) => {
        const disabled = value === 'priorities' && view.prioritiesDisabled;
        const chosen = view.prioritiesDisabled ? value === 'all' : completedDropsFilter === value;
        return `<button type="button" class="${chosen ? 'active' : ''}" data-completed-filter="${value}" aria-pressed="${chosen}"${disabled ? ' disabled title="Shared priorities are off"' : ''}>${label}</button>`;
      };
      return `<div class="segmented completed-filter" role="group" aria-label="Show completed drops for">
        ${option('priorities', 'Priorities')}${option('all', 'All games')}
      </div>`;
    }

    /// The most recent completions only. The full history is a click away
    /// rather than the tallest thing on the page.
    function dropsCard(p) {
      const view = completedDropsView(p);
      const recents = view.rows;
      const dropsThisWeek = Number(p.dropsClaimedThisWeek || 0);
      const rows = recents.slice(0, 4).map(c => {
        const claimed = (c.rewards || []).filter(r => r.isClaimed);
        const rewardName = claimed.length === 1 ? claimed[0].name : '';
        const count = Number(c.claimedDrops || 0) + ' / ' + Number(c.totalDrops || 0) + ' claimed';
        return `<article class="recent-drop">
          <img alt="" data-game="${esc(c.game)}" data-art="${esc(c.boxArtURL || '')}">
          <div><strong>${completedTitle(c)}</strong>
            <small>${rewardName ? esc(rewardName) + ' · ' : ''}${count}</small></div>
          <small>${esc(agoText(c.completedAt))}</small>
        </article>`;
      }).join('');
      const countLabel = `${dropsThisWeek} ${dropsThisWeek === 1 ? 'drop' : 'drops'} · Last 7 days`;
      const countTitle = `${dropsThisWeek} ${dropsThisWeek === 1 ? 'drop' : 'drops'} claimed in the last 7 days across all games`;
      const emptyCopy = view.prioritiesOnly
        ? 'No priority games completed yet.'
        : 'No campaign completions to show yet.';
      const empty = rows ? '' : `<div class="empty-activity">${emptyCopy} ${showAllGamesAction(p, view)}</div>`;
      return `<section class="card section-card" id="route-drops" aria-label="Recent completed drops">
        <div class="section-head">
          <div class="section-title"><h3>Recent drops</h3></div>
          <button class="text-action" id="viewalldrops" type="button" aria-label="View all completed drops">View all →</button>
        </div>
        ${view.filterable ? completedDropsChooser(view) : ''}
        <div class="recent-list">${rows || empty}</div>
        <div class="weekly-count" title="${esc(countTitle)}"><!-- @license lucide-static v0.460.0 - ISC --> <svg aria-hidden="true" class="lucide lucide-gift" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" > <rect x="3" y="8" width="18" height="4" rx="1" /> <path d="M12 8v13" /> <path d="M19 12v7a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2v-7" /> <path d="M7.5 8a2.5 2.5 0 0 1 0-5A4.8 8 0 0 1 12 8a4.8 8 0 0 1 4.5-5 2.5 2.5 0 0 1 0 5" /> </svg>${esc(countLabel)} · All games</div>
      </section>`;
    }

    function showAllGamesAction(p, view) {
      return view.prioritiesOnly && p.recentCompletedCampaigns?.length
        ? '<button type="button" class="text-action" data-completed-filter="all">Show all games</button>' : '';
    }

    function completedDropsPageHTML(p) {
      const view = completedDropsView(p);
      const pages = Math.max(1, Math.ceil(view.rows.length / COMPLETED_PAGE_SIZE));
      completedDropsPage = Math.min(completedDropsPage, pages - 1);
      const rows = view.rows.slice(completedDropsPage * COMPLETED_PAGE_SIZE, (completedDropsPage + 1) * COMPLETED_PAGE_SIZE).map(completedRow).join('');
      return `<section class="drops-page" id="route-drops" aria-labelledby="completed-title">
        <div class="drops-page-heading"><div><h2 id="completed-title" tabindex="-1">Completed Drops</h2><p class="muted">Campaign rewards claimed by this miner.</p></div>
        ${view.filterable ? completedDropsChooser(view) : ''}</div>
        <div class="weekly-summary card"><span class="section-icon" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 6 9 17l-5-5"></path></svg></span><div><span class="muted">Last 7 days</span><strong>${Number(p.dropsClaimedThisWeek || 0)} ${Number(p.dropsClaimedThisWeek) === 1 ? 'drop' : 'drops'} claimed</strong><span class="muted">Across all games</span></div></div>
        <div class="card completed-list">${rows || `<div class="empty-activity">${view.prioritiesOnly ? 'No priority games completed yet.' : 'No campaign rewards to show yet.'} ${showAllGamesAction(p, view)}</div>`}</div>
        <p class="history-retention muted">Only campaigns currently retained by SwiftMiner are shown.</p>
        ${pages > 1 ? `<nav class="history-pagination" aria-label="Campaign history pages"><button class="btn-secondary" id="dropsprevious" ${completedDropsPage === 0 ? 'disabled' : ''}>Previous</button><span role="status">Page ${completedDropsPage + 1} of ${pages}</span><button class="btn-secondary" id="dropsnext" ${completedDropsPage === pages - 1 ? 'disabled' : ''}>Next</button></nav>` : ''}
      </section>`;
    }

    function wireCompletedDrops() {
      wireSubscriptionInfo();
      document.querySelectorAll('[data-completed-filter]').forEach(button => {
        button.addEventListener('click', () => setCompletedDropsFilter(button.dataset.completedFilter));
      });
      const open = $('viewalldrops');
      if (open) open.addEventListener('click', () => openMinerPage('drops'));
      ['dropsprevious', 'dropsnext'].forEach((id, index) => {
        const button = $(id);
        if (button) button.addEventListener('click', () => {
          completedDropsPage += index === 0 ? -1 : 1;
          render(PROJ);
          resetPageScroll();
          $('completed-title').focus({ preventScroll: true });
        });
      });
    }

    // Operators reach the fleet from the account menu, keeping the miner header uncluttered.
    function operatorBackMenuItem(p) {
      if (!OPERATOR_MINERS.length) return '';
      return `<button class="account-menu-item" id="backoverview" type="button" role="menuitem"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-layout-grid" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect width="7" height="7" x="3" y="3" rx="1" /><rect width="7" height="7" x="14" y="3" rx="1" /><rect width="7" height="7" x="14" y="14" rx="1" /><rect width="7" height="7" x="3" y="14" rx="1" /></svg><span>All miners</span></button>`;
    }

    function accountRemovalMenuItem(p) {
      if (!SESSION || !(p && p.account && p.account.twitchAccountId)) return '';
      if (SESSION.provider === 'local' && !SESSION.allows_operator_account_removal) return '';
      return `<button class="account-menu-item account-remove account-menu-remove" id="removeaccount" role="menuitem" data-remove-account-id="${esc(p.account.twitchAccountId)}" type="button"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-unlink" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m18.84 12.25 1.72-1.71h-.02a5.004 5.004 0 0 0-.12-7.07 5.006 5.006 0 0 0-6.95 0l-1.72 1.71" /><path d="m5.17 11.75-1.71 1.71a5.004 5.004 0 0 0 .12 7.07 5.006 5.006 0 0 0 6.95 0l1.71-1.71" /><line x1="8" x2="8" y1="2" y2="5" /><line x1="2" x2="5" y1="8" y2="8" /><line x1="16" x2="16" y1="19" y2="22" /><line x1="19" x2="22" y1="16" y2="16" /></svg><span>Disconnect Twitch…</span></button>`;
    }

    function accountRemovalUsesLegacyAndroidSignIn() {
      const target = accountRemovalTarget();
      return !!(target && target.usesLegacyAndroidSignIn);
    }

    function accountRemovalTarget() {
      const id = String(accountRemovalAccountId || '');
      const candidates = [PROJ, ...OPERATOR_MINERS];
      const match = candidates.find(p => p && p.account && String(p.account.twitchAccountId) === id);
      return match ? match.account : null;
    }

    function accountRemovalModal() {
      const target = accountRemovalTarget();
      const username = target && target.username ? target.username : 'the selected account';
      // Twitch no longer accepts the Android app for new sign-ins, so this session cannot be
      // recreated; say what re-adding the account would actually give.
      const legacyWarning = accountRemovalUsesLegacyAndroidSignIn()
        ? `<div class="savemsg err" role="note" style="margin:0 0 14px"><strong>This cannot be undone.</strong> ${esc(username)} uses Twitch's legacy Android app sign-in, which cannot be recreated. Disconnecting revokes that token. Signing in again uses a different Twitch session.</div>`
        : '';
      return `<div class="modal-backdrop" id="accountremovalmodal">
        <section class="modal-card" role="dialog" aria-modal="true" aria-labelledby="accountremovaltitle" tabindex="-1">
          <div class="modal-header">
            <div class="copy">
              <div class="modal-title" id="accountremovaltitle">Disconnect ${esc(username)} from SwiftMiner?</div>
              <div class="modal-subtitle">This stops mining for <strong>${esc(username)}</strong>, removes that account from SwiftMiner, and requests revocation of its Twitch authorization. It does not delete the Twitch account.</div>
            </div>
          </div>
          ${legacyWarning}
          <label class="muted" for="removalconfirmation" style="display:block;font-size:13px;margin:0 0 8px">Type <strong style="color:var(--text)">swiftminer</strong> to confirm.</label>
          <input id="removalconfirmation" autocomplete="off" autocapitalize="none" spellcheck="false" style="width:100%;font:15px inherit;font-family:inherit;color:var(--text);padding:11px 13px;border-radius:12px;background:var(--field);border:1px solid var(--field-stroke);outline:none" aria-describedby="removalerror">
          <div class="savemsg err" id="removalerror" role="alert">${target ? '' : 'The selected account is no longer available. Close this dialog and refresh.'}</div>
          <div class="modal-actions">
            <button class="btn-secondary" id="cancelaccountremoval" type="button">Cancel</button>
            <button class="btn-primary btn-danger" id="confirmaccountremoval" type="button" disabled>Disconnect Twitch</button>
          </div>
        </section>
      </div>`;
    }

    function closeAccountRemovalModal() {
      accountRemovalModalOpen = false;
      if (accountRemovalReturnToOverview) renderOverview(OPERATOR_MINERS);
      else render(PROJ);
      const trigger = $('accountmenubtn');
      if (trigger) trigger.focus();
    }

    function wireAccountRemoval() {
      const open = $('removeaccount');
      if (open) open.onclick = () => {
        if (accountMenuClose) accountMenuClose();
        accountRemovalAccountId = open.dataset.removeAccountId || null;
        accountRemovalReturnToOverview = false;
        accountRemovalModalOpen = true;
        render(PROJ);
      };
      document.querySelectorAll('[data-overview-remove-account-id]').forEach(button => {
        button.addEventListener('click', (event) => {
          event.stopPropagation();
          accountRemovalAccountId = button.dataset.overviewRemoveAccountId || null;
          accountRemovalReturnToOverview = true;
          accountRemovalModalOpen = true;
          renderOverview(OPERATOR_MINERS);
        });
      });
      const modal = $('accountremovalmodal');
      if (!modal) return;
      const dialog = modal.querySelector('[role="dialog"]');
      const input = $('removalconfirmation');
      const confirm = $('confirmaccountremoval');
      const error = $('removalerror');
      if (dialog) dialog.focus();
      if (input) {
        input.focus();
        input.addEventListener('input', () => { confirm.disabled = !accountRemovalTarget() || input.value !== 'swiftminer'; });
      }
      $('cancelaccountremoval').addEventListener('click', closeAccountRemovalModal);
      modal.addEventListener('click', (event) => { if (event.target === modal) closeAccountRemovalModal(); });
      modal.addEventListener('keydown', (event) => {
        if (event.key === 'Escape') closeAccountRemovalModal();
        if (event.key !== 'Tab') return;
        const items = Array.from(modal.querySelectorAll('button:not([disabled]), input'));
        const first = items[0], last = items[items.length - 1];
        if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last.focus(); }
        else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first.focus(); }
      });
      confirm.addEventListener('click', async () => {
        if (!accountRemovalTarget() || input.value !== 'swiftminer') return;
        confirm.disabled = true;
        const r = await api('/me/account/remove', {
          method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ confirmation: input.value, account_id: accountRemovalAccountId })
        });
        if (r && r.ok) {
          const result = await r.json();
          if (result.signed_in_account_removed === true) {
            await doLogout(true);
          } else {
            accountRemovalNotice = `${result.username} was removed from SwiftMiner. A Twitch authorization revocation was requested.`;
            accountRemovalModalOpen = false;
            accountRemovalAccountId = null;
            OPERATOR_STATE.selectedMinerId = null;
            setRoute({ name: 'home' });
            await load(false);
          }
          return;
        }
        let detail = 'Could not disconnect the selected Twitch account.';
        try { detail = (await r.json()).message || detail; } catch {}
        error.textContent = detail;
        confirm.disabled = !accountRemovalTarget() || input.value !== 'swiftminer';
      });
    }

    /// The header bell only means something on a single miner's page.
    function setNotificationsButton(visible) {
      const button = $('notificationsbtn');
      if (button) button.hidden = !visible;
    }

    function dashboardHTML(p) {
      const checked = agoText((p.diagnostics && (p.diagnostics.lastCampaignRefreshAt || p.diagnostics.lastSuccessfulPollAt)) || '');
      const kind = getStatusConfig(p).kind;
      const stalled = kind === 'error';
      const showChecked = checked && (p.activeCampaign
        || ['offline', 'error', 'blocked', 'notConfigured', 'waiting'].includes(kind)
        || ['campaign', 'unranked'].includes(upNextDecision(p).kind));
      const id = p.account?.twitchAccountId;
      const warnings = id
        ? `<div id="linkwarnings" class="link-warnings-slot" data-account-id="${esc(id)}">${linkWarningsBanner(id)}</div>`
        : '';
      return `<div class="account-status-header">${minerIdentity(p)}<div class="account-status-body">
        ${minerStateCard(p)}<p class="last-checked muted">${showChecked ? `Checked ${esc(checked)}` : ''}</p>
        </div></div>${warnings}${stalled ? issuesCard(p) : ''}<div class="dashboard-grid">${prioritiesCard(p)}${dropsCard(p)}</div>${stalled ? '' : issuesCard(p)}${subscriptionRequiredCard(p)}`;
    }

    function render(p) {
      if (PROJ?.account?.twitchAccountId !== p?.account?.twitchAccountId) {
        exclusionsModalOpen = notificationModalOpen = accountRemovalModalOpen = globalPrioritiesModalOpen = campaignsModalOpen = false;
      }
      PROJ = p;
      if (linkWarningMenuClose) linkWarningMenuClose(false);
      setNotificationsButton(!!(p && p.account && p.account.twitchAccountId) && !needsOnboarding(p));
      // A re-render replaces the menu's nodes; close it first so its document
      // listeners are not left pointing at detached elements.
      if (needsOnboarding(p)) {
        renderOnboarding(p);
        return;
      }
      const isDropsPage = ROUTE.name === 'drops';
      $('app').innerHTML = `<main class="miner-detail">${isDropsPage ? minerIdentity(p) + completedDropsPageHTML(p) : dashboardHTML(p)}${notificationModalOpen ? notificationSettingsModal(p) : ''}${globalPrioritiesModalOpen ? globalPrioritiesModal(p) : ''}${campaignsModalOpen ? campaignsModal(p) : ''}${exclusionsModalOpen ? exclusionsModal(p) : ''}${accountRemovalModalOpen ? accountRemovalModal() : ''}</main>`;
      for (const id of ['removeaccount', 'backoverview']) {
        const old = $(id);
        if (old) old.remove();
      }
      $('accountmenu').insertAdjacentHTML('beforeend', accountRemovalMenuItem(p));
      $('accountmenu').insertAdjacentHTML('afterbegin', operatorBackMenuItem(p));
      renderNavigation(isDropsPage ? 'drops' : 'overview');
      const switcher = $('switchminer');
      if (switcher) switcher.onclick = () => openHostPage('home');
      hydrateArt();
      wireOperatorBack();
      wireIssues();
      wirePrioritySource();
      const viewGlobalPriorities = $('viewglobalpriorities');
      if (viewGlobalPriorities) viewGlobalPriorities.addEventListener('click', () => {
        globalPrioritiesModalOpen = true;
        render(PROJ);
      });
      wireGlobalPrioritiesModal();
      wireCampaignsModal();
      wireCompletedDrops();
      wireExclusions();
      wireAccountRemoval();
      const linkSlot = $('linkwarnings');
      if (linkSlot) {
        wireLinkWarnings(linkSlot);
        loadLinkWarnings(linkSlot.dataset.accountId);
      }
      const notifications = $('notificationsmodal');
      if (notifications) {
        const accountId = notifications.dataset.notificationAccount;
        wireNotificationModal(notifications, accountId);
        if (!notificationSettings.has(String(accountId))) loadNotificationSettings(accountId);
      }
      applyRoute();
    }

    // Only the operator projection contains a roster, even on a one-account host.
    function renderNavigation(view) {
      const listScroll = document.querySelector('.miner-list')?.scrollTop || 0;
      const host = OPERATOR_STATE.host;
      document.querySelector('.shell').dataset.layout = host ? 'host' : view === 'setup' ? 'setup' : 'single';
      const nav = $('dashboardnav');
      const roster = $('roster');
      nav.replaceChildren();
      roster.replaceChildren();
      if (view === 'setup') return;

      const current = name => view === name ? ' aria-current="page"' : '';
      const pending = (SESSION.requests || []).filter(item => item.status === 'pending').length;
      if (PROJ || OPERATOR_MINERS.length) {
        nav.innerHTML = `<button type="button" id="backdashboard"${current('overview')}><!-- @license lucide-static v0.460.0 - ISC --> <svg aria-hidden="true" class="lucide lucide-panels-top-left" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" > <rect width="18" height="18" x="3" y="3" rx="2" /> <path d="M3 9h18" /> <path d="M9 21V9" /> </svg>Overview</button>
          <button type="button" id="navdrops"${current('drops')}><!-- @license lucide-static v0.460.0 - ISC --> <svg aria-hidden="true" class="lucide lucide-gift" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" > <rect x="3" y="8" width="18" height="4" rx="1" /> <path d="M12 8v13" /> <path d="M19 12v7a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2v-7" /> <path d="M7.5 8a2.5 2.5 0 0 1 0-5A4.8 8 0 0 1 12 8a4.8 8 0 0 1 4.5-5 2.5 2.5 0 0 1 0 5" /> </svg>Drops</button>`;
        $('backdashboard').onclick = () => openMinerPage('miner');
        $('navdrops').onclick = () => openMinerPage('drops');
      }
      if (!host) return;
      if (PROJ) OPERATOR_STATE.selectedMinerId = minerId(PROJ);
      nav.insertAdjacentHTML('beforeend', `<button type="button" id="navfleet"${current('fleet')}>All miners</button>`);
      $('navfleet').onclick = () => openHostPage('home');
      nav.insertAdjacentHTML('beforeend', `<button type="button" id="navrequests"${current('requests')}><!-- @license lucide-static v0.460.0 - ISC --> <svg aria-hidden="true" class="lucide lucide-inbox" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" > <polyline points="22 12 16 12 14 15 10 15 8 12 2 12" /> <path d="M5.45 5.11 2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z" /> </svg>Requests${pending ? `<span class="request-count">${pending}</span>` : ''}</button>`);
      $('navrequests').onclick = () => openHostPage('requests');
      roster.innerHTML = `<button type="button" id="allminers"${current('fleet')}>All miners <!-- @license lucide-static v0.460.0 - ISC --> <svg aria-hidden="true" class="lucide lucide-chevron-right" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" > <path d="m9 18 6-6-6-6" /> </svg></button>
        <div class="miner-list">${OPERATOR_MINERS.map(miner => {
          const id = minerId(miner);
          const account = miner.account || {};
          const name = accountDisplayName(account) || 'Account';
          const profile = accountProfileImageURL(account);
          const cfg = getStatusConfig(miner);
          const mining = cfg.kind === 'mining' && miner.activeCampaign;
          const warning = ['blocked','offline','error','notConfigured'].includes(cfg.kind);
          return `<button type="button" data-switch-miner="${esc(id)}"${PROJ && id === minerId(PROJ) ? ' aria-current="true"' : ''}>
            <span class="roster-avatar">${esc(Array.from(name)[0].toUpperCase())}${profile ? `<img src="${esc(profile)}" alt="" referrerpolicy="no-referrer">` : ''}</span>
            <span class="roster-copy"><strong>${esc(name)}</strong><small>${esc(mining ? mining.game : cfg.headline)}</small></span>
            ${warning ? '<!-- @license lucide-static v0.460.0 - ISC --> <svg aria-hidden="true" class="lucide lucide-triangle-alert" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" > <path d="m21.73 18-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3" /> <path d="M12 9v4" /> <path d="M12 17h.01" /> </svg>' : `<span class="miner-dot${mining ? ' live' : ''}" title="${esc(cfg.headline)}"></span>`}
          </button>`;
        }).join('')}</div>`;
      $('allminers').onclick = () => openHostPage('home');
      roster.querySelectorAll('[data-switch-miner]').forEach(button => {
        button.onclick = () => showOperatorMiner(button.dataset.switchMiner);
      });
      roster.querySelectorAll('img').forEach(hideOnError);
      roster.querySelector('.miner-list').scrollTop = listScroll;
    }

    function defaultMiner() {
      return OPERATOR_MINERS.find(m => minerId(m) === OPERATOR_STATE.selectedMinerId)
        || OPERATOR_MINERS.find(m => getStatusConfig(m).kind === 'mining') || OPERATOR_MINERS[0];
    }

    // The bare dashboard opens a miner. The explicit #/ route is the fleet.
    // A missing explicit miner ID must never silently open another account.
    function renderHostRoute() {
      const explicit = (ROUTE.name === 'miner' || ROUTE.name === 'drops') && ROUTE.id;
      let selected = explicit ? OPERATOR_MINERS.find(m => minerId(m) === ROUTE.id)
        : ROUTE.name === 'requests' || (ROUTE.name === 'home' && location.hash) ? null : defaultMiner();
      // Campaign links have no account ID. Keep the usual miner for shared or expired campaigns.
      if (selected && ROUTE.name === 'campaign' && ROUTE.id) {
        const hasCampaign = m => m.campaigns?.some(c => c.campaignId === ROUTE.id);
        if (!hasCampaign(selected)) selected = OPERATOR_MINERS.find(hasCampaign) || selected;
      }
      if (selected) render(selected);
      else renderOverview(OPERATOR_MINERS);
    }

    function resetPageScroll() {
      document.querySelector('.workspace').scrollTop = 0;
      if (window.scrollY) window.scrollTo({ top: 0 });
    }

    function focusPageHeading() {
      const heading = $('completed-title') || document.querySelector('#app h2');
      if (!heading || document.querySelector('[aria-modal="true"]')) return;
      heading.tabIndex = -1;
      heading.focus({ preventScroll: true });
    }

    function openMinerPage(name, p = PROJ || defaultMiner()) {
      if (!p) return;
      completedDropsPage = 0;
      setRoute({ name, id: minerId(p) });
      render(p);
      resetPageScroll();
      focusPageHeading();
    }

    function openHostPage(name) {
      setRoute({ name });
      renderHostRoute();
      resetPageScroll();
      focusPageHeading();
    }

    function clearMinerNavigation() {
      OPERATOR_STATE = { host: false, selectedMinerId: null };
      OPERATOR_MINERS.length = 0;
      setNotificationsButton(false);
      for (const id of ['removeaccount', 'backoverview']) $(id)?.remove();
      lastPayload = null;
      renderNavigation('setup');
    }

    function showGameInitial(img) {
      const tile = document.createElement('span');
      tile.className = img.className;
      tile.classList.add('art-fallback');
      tile.setAttribute('aria-hidden', 'true');
      tile.textContent = (Array.from(img.dataset.game.trim())[0] || '').toUpperCase();
      img.replaceWith(tile);
    }

    function hydrateArt(root = document) {
      root.querySelectorAll('.miner-avatar img, .operator-miner-avatar img').forEach(hideOnError);
      root.querySelectorAll('img[data-reward-art]').forEach(img => {
        hideOnError(img);
        img.src = img.dataset.rewardArt;
      });
      root.querySelectorAll('img[data-game]').forEach(img => {
        const real = img.dataset.art;
        // A wildcard's label is a series name, and Twitch's art for that bare
        // category is an old title, so it never gets a guessed URL.
        const guess = img.dataset.family ? '' : boxart(img.dataset.game);
        if (!real && !guess) { showGameInitial(img); return; }
        let fallback = real && real !== guess ? guess : '';
        img.addEventListener('error', () => {
          if (!fallback) { showGameInitial(img); return; }
          img.src = fallback;
          fallback = '';
        });
        if (img.classList.contains('state-art')) {
          img.addEventListener('load', () => {
            const tint = document.createElement('img');
            tint.alt = '';
            tint.className = 'art-tint';
            tint.src = img.currentSrc || img.src;
            img.closest('.status-card')?.prepend(tint);
          }, { once: true });
        }
        img.src = real || guess;
      });
    }

    function wirePrioritySource() {
      const toggle = $('followsharedpriorities');
      if (!toggle) return;
      toggle.onclick = async () => {
        const follow = toggle.getAttribute('aria-checked') !== 'true';
        const accountId = PROJ && PROJ.account && PROJ.account.twitchAccountId;
        const message = $('prioritysavemsg');
        if (!accountId) return;
        toggle.disabled = true;
        toggle.setAttribute('aria-checked', String(follow));
        if (message) { message.textContent = ''; message.className = 'savemsg'; }
        try {
          const response = await api('/me/miners/' + encodeURIComponent(accountId) + '/priorities', {
            method:'PUT', headers:{'Content-Type':'application/json'},
            body:JSON.stringify({games:[], include_global_priorities:follow, priority_source:follow ? 'global' : 'personal'})
          });
          if (!response) return;
          if (!response.ok) {
            let payload = {};
            try { payload = await response.json(); } catch (_) {}
            throw new Error(payload.message || 'Could not save shared priorities. Please try again.');
          }
          await load(false);
        } catch (error) {
          toggle.setAttribute('aria-checked', String(!follow));
          if (message) { message.textContent = error.message; message.className = 'savemsg err'; }
        } finally {
          toggle.disabled = false;
          if ($('followsharedpriorities')) $('followsharedpriorities').focus({ preventScroll: true });
        }
      };
    }

    function wireIssues() {
      document.querySelectorAll('.issue-action').forEach(btn => {
        btn.addEventListener('click', async () => {
          btn.disabled = true;
          const r = await api('/me/campaigns/' + encodeURIComponent(btn.dataset.campaign) + '/' + encodeURIComponent(btn.dataset.action), {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ scope: btn.dataset.scope || 'campaign' })
          });
          if (r && r.ok) await load(false);
          else btn.disabled = false;
        });
      });
    }

    // ---------- operator overview (local sign-in) ----------

    function minerId(p) {
      return p && p.account && p.account.twitchAccountId ? String(p.account.twitchAccountId) : '';
    }

    function operatorMinerCard(p) {
      const acc = p.account || {};
      const id = minerId(p);
      const cfg = getStatusConfig(p);
      const campaign = cfg.kind === 'mining' ? p.activeCampaign : null;
      const pr = campaign && campaign.progress || {};
      const pct = Math.max(0, Math.min(100, Number(pr.pct || 0)));
      const profile = accountProfileImageURL(acc);
      const name = accountDisplayName(acc) || 'Account';
      const initials = Array.from(name).slice(0, 2).join('').toUpperCase();
      const detail = campaign
        ? `<div class="operator-progress"><span>${esc(campaign.game)} · ${pct}%</span>
            <div class="bar"><i style="width:${pct}%"></i></div></div>`
        : `<div class="operator-resting">${esc(cfg.subtitle || cfg.headline)}</div>`;
      return `<article class="operator-miner-card" data-miner-id="${esc(id)}">
        <div class="operator-miner-heading">
          <div class="operator-miner-avatar">${esc(initials)}${profile ? `<img src="${esc(profile)}" alt="" referrerpolicy="no-referrer">` : ''}</div>
          <div class="operator-miner-name"><h3>${esc(name)}</h3>
            <p>${esc([accountSecondaryName(acc), cfg.headline].filter(Boolean).join(' · '))}</p>
            ${needsAttention(p) ? '<strong class="attention-label">Needs attention</strong>' : ''}
          </div>
        </div>
        ${detail}
        <div class="operator-miner-foot">
          <span>${Number(p.dropsClaimedThisWeek || 0)} ${Number(p.dropsClaimedThisWeek) === 1 ? 'drop' : 'drops'} · Last 7 days</span>
          <button class="btn-secondary refresh-btn" data-account-id="${esc(id)}" type="button"><span class="refresh-label">Refresh</span></button>
          <button class="text-action" data-open-miner="${esc(id)}" type="button">Open miner →</button>
        </div>
      </article>`;
    }

    function needsAttention(miner) {
      return ['blocked','error','offline','notConfigured'].includes(getStatusConfig(miner).kind)
        || ['blocked','needsAuth','stalled','attention'].includes(miner.diagnostics?.health);
    }

    let attentionOnly = false;

    \(accessJS)

    function fleetHTML(miners) {
      const active = miners.filter(m => getStatusConfig(m).kind === 'mining').length;
      const problems = miners.filter(needsAttention);
      const attention = problems.length;
      if (!attention) attentionOnly = false;
      const visible = attentionOnly ? problems : miners;
      const idle = Math.max(0, miners.length - active - attention);
      const notice = accountRemovalNotice ? `<div class="removal-notice" role="status"><strong>Account removed</strong> ${esc(accountRemovalNotice)}</div>` : '';
      return `<section aria-labelledby="operator-miners-title">
        <h2 id="operator-miners-title">All miners</h2>
        <p class="muted fleet-summary" role="status">${esc(fleetSummary(miners.length, active, attention, idle))}
          ${attention ? `<button type="button" class="text-action" id="attentionfilter" aria-pressed="${attentionOnly}">${attentionOnly ? 'Show all miners' : 'Show only miners needing attention'}</button>` : ''}
        </p>
        ${notice}
        <div class="operator-grid card">${visible.map(operatorMinerCard).join('') || '<p>Open Accounts in SwiftMiner on your Mac and choose Add Account.</p>'}</div>
      </section>`;
    }

    function renderOverview(miners) {
      exclusionsModalOpen = notificationModalOpen = globalPrioritiesModalOpen = campaignsModalOpen = false;
      setNotificationsButton(false);
      PROJ = null;
      for (const id of ['removeaccount', 'backoverview']) $(id)?.remove();
      const requests = ROUTE.name === 'requests';
      // A background poll must not discard a link while its host is copying it.
      const invitation = requests && SESSION.canInvite ? document.querySelector('.invite-share') : null;
      const guidance = SESSION.canInvite ? 'New requests will appear here after your friend signs in and asks to join.'
        : 'Enable Twitch sign-in and set a public HTTPS dashboard address to create invitations.';
      const page = requests
        ? inviteShare() + (accessQueue() || `<section class="card access-queue"><h2>Access requests</h2><p>No requests to review.</p><p class="muted">${guidance}</p></section>`)
        : fleetHTML(miners);
      renderNavigation(requests ? 'requests' : 'fleet');
      $('app').innerHTML = `<main>${page}${accountRemovalModalOpen ? accountRemovalModal() : ''}</main>`;
      if (invitation && inviteOwner === SESSION.csrfToken) {
        document.querySelector('.invite-share')?.replaceWith(invitation);
      }
      hydrateArt();
      wireOperatorOverview();
      wireAccess();
      wireAccountRemoval();
      applyRoute();
    }

    function showOperatorMiner(id) {
      const selected = OPERATOR_MINERS.find(m => minerId(m) === String(id));
      if (selected) openMinerPage('miner', selected);
    }

    function wireOperatorOverview() {
      const filter = $('attentionfilter');
      if (filter) filter.onclick = () => {
        attentionOnly = !attentionOnly;
        renderOverview(OPERATOR_MINERS);
        $('attentionfilter')?.focus({ preventScroll: true });
      };
      document.querySelectorAll('[data-open-miner]').forEach(button => {
        button.onclick = () => showOperatorMiner(button.dataset.openMiner);
      });
    }

    function wireOperatorBack() {
      const back = $('backoverview');
      if (!back) return;
      back.addEventListener('click', () => {
        if (accountMenuClose) accountMenuClose();
        openHostPage('home');
      });
    }

    // ---------- bootstrap ----------

    function wireAccountMenu() {
      const trigger = $('accountmenubtn');
      const menu = $('accountmenu');
      if (!trigger || !menu) return;
      const onPointerDown = (event) => {
        if (menu.contains(event.target) || trigger.contains(event.target)) return;
        close(false);
      };
      const onKeydown = (event) => {
        if (event.key !== 'Escape') return;
        event.stopPropagation();
        close(true);
      };
      const close = (returnFocus) => {
        if (menu.hidden) return;
        menu.hidden = true;
        trigger.setAttribute('aria-expanded', 'false');
        document.removeEventListener('pointerdown', onPointerDown, true);
        document.removeEventListener('keydown', onKeydown, true);
        if (returnFocus) trigger.focus();
      };
      const open = () => {
        menu.hidden = false;
        trigger.setAttribute('aria-expanded', 'true');
        document.addEventListener('pointerdown', onPointerDown, true);
        document.addEventListener('keydown', onKeydown, true);
        const first = menu.querySelector('button');
        if (first) first.focus();
      };
      accountMenuClose = () => close(false);
      menu.addEventListener('keydown', (event) => {
        const items = Array.from(menu.querySelectorAll('button'));
        let index = items.indexOf(document.activeElement);
        if (event.key === 'ArrowDown') index = (index + 1) % items.length;
        else if (event.key === 'ArrowUp') index = (index - 1 + items.length) % items.length;
        else if (event.key === 'Home') index = 0;
        else if (event.key === 'End') index = items.length - 1;
        else return;
        event.preventDefault();
        if (items[index]) items[index].focus();
      });
      trigger.addEventListener('click', () => { if (menu.hidden) open(); else close(true); });
    }

    async function doLogout(accountRemoved = false) {
      if (accountMenuClose) accountMenuClose();
      try {
        const response = await api('/logout', { method: 'POST' });
        if (!response) return;
        if (!response.ok) throw new Error('Sign-out failed');
        location.href = accountRemoved === true ? '/login?account_removed=1' : '/login';
      } catch {
        dashboardNotice('Could not confirm sign-out. You may still be signed in.', () => doLogout(accountRemoved), 'logoutnotice');
      }
    }

    function dashboardNotice(text, retry = () => load(false), id = 'loadnotice', label = 'Retry') {
      const el = $(id);
      el.hidden = false;
      el.textContent = text + ' ';
      const button = document.createElement('button');
      button.className = 'text-action';
      button.textContent = label;
      button.onclick = () => { el.hidden = true; retry(); };
      el.appendChild(button);
    }

    let lastSuccess = null;
    let loadGeneration = 0;
    let lastPayload = null;

    function editingNow() {
      const a = document.activeElement;
      return a && (a.id === 'addgame' || a.tagName === 'INPUT');
    }

    // A poll replaces controls. Never transfer focus to a different miner or request.
    function rememberFocus() {
      const element = document.activeElement;
      if (!element || element === document.body) return;
      const account = minerId(PROJ);
      const keys = ['switchMiner','openMiner','accountId','access','request','campaign','action','completedFilter','linkWarningMenu'];
      const attrs = keys.filter(key => element.dataset[key] != null);
      return () => {
        if (element.isConnected || document.activeElement !== document.body || minerId(PROJ) !== account) return;
        const replacement = element.id ? $(element.id) : attrs.length && Array.from(document.querySelectorAll('button, a')).find(
          candidate => attrs.every(key => candidate.dataset[key] === element.dataset[key])
        );
        if (replacement && replacement.getClientRects().length) replacement.focus({ preventScroll: true });
        else focusPageHeading();
      };
    }

    async function load(soft) {
      // Never clobber the page while the user is typing or mid-save.
      if (soft && accessFailures >= 3 && SESSION?.provider === 'setup') return;
      if (soft && (editingNow() || notificationModalOpen || accountRemovalModalOpen || globalPrioritiesModalOpen || campaignsModalOpen || exclusionsModalOpen)) return;
      try {
        const generation = ++loadGeneration;
        const sr = await api('/me/session');
        if (!sr) return;
        if (!sr.ok) throw new Error('Session request failed with status ' + sr.status);
        const session = await sr.json();
        if (generation !== loadGeneration || accessBusy) return;
        const sessionChanged = JSON.stringify(SESSION) !== JSON.stringify(session);
        SESSION = session;
        CSRF = session.csrfToken;
        updateFooter();
        if (session.provider === 'setup') {
          clearTimeout(accessTimer);
          if (!session.setup) throw new Error('Remote setup is unavailable.');
          if (sessionChanged || !soft || !lastSuccess || !$('loadnotice').hidden || $('app').dataset.stale) renderOnboarding(null);
          $('loadnotice').hidden = true;
          lastSuccess = new Date();
          document.body.classList.add('loaded');
          accessFailures = 0;
          scheduleAccess(session);
          return;
        }
        const pr = await api('/me/projection');
        if (!pr || generation !== loadGeneration || accessBusy) return;
        if (pr.status === 404) {
          lastPayload = null;
          PROJ = null;
          clearMinerNavigation();
          $('loadnotice').hidden = true;
          $('app').innerHTML = `<section class="invite missing-miner">
            <h2>No miner found</h2>
            <p class="invite-copy">Check that you signed in with the right account. If it’s correct, ask your host to check your connection.</p>
            <div class="onboarding-actions"><button type="button" class="btn-primary" id="checkminer">Check again</button></div>
          </section>`;
          $('checkminer').onclick = () => load(false);
          document.body.classList.add('loaded');
          return;
        }
        if (!pr.ok) throw new Error('Projection request failed with status ' + pr.status);
        const text = await pr.text();
        if (generation !== loadGeneration || accessBusy) return;
        // Parse only a new payload. An identical successful poll still
        // refreshes the independent link warnings and access timers.
        const unchanged = soft && !sessionChanged && text === lastPayload;
        const data = unchanged ? null : JSON.parse(text);
        $('loadnotice').hidden = true;
        accessFailures = 0;
        scheduleAccess(session);
        lastSuccess = new Date();
        // Background refresh with identical data: leave the DOM alone entirely.
        // The link-warning banner has its own state, so it still refreshes.
        if (unchanged) {
          const slot = $('linkwarnings');
          if (slot) loadLinkWarnings(slot.dataset.accountId);
          return;
        }
        // A dialog can open while the projection request is in flight.
        if (soft && (editingNow() || document.querySelector('[aria-modal="true"]'))) return;
        const restoreFocus = soft && rememberFocus();
        lastPayload = text;
        if (Array.isArray(data.miners)) {
          OPERATOR_MINERS = data.miners;
          OPERATOR_STATE.host = true;
          renderHostRoute();
        } else {
          OPERATOR_MINERS = [];
          OPERATOR_STATE = { host: false, selectedMinerId: null };
          render(data);
        }
        if (restoreFocus) restoreFocus();
        document.body.classList.add('loaded');
      } catch (err) {
        lastPayload = null;
        accessFailures++;
        if (SESSION?.provider === 'setup') {
          if (lastSuccess && $('route-connection')) {
            // Preserve the last confirmed step without leaving an old code or action usable.
            $('app').dataset.stale = 'true';
            $('route-connection').querySelectorAll('.onboarding-actions, .activation-code, .activation-code-note').forEach(el => el.remove());
            $('route-connection').querySelector('.invite-copy').textContent = 'This is the last confirmed step. Reconnect to check the current status.';
            dashboardNotice('Connection lost. Your setup status may have changed.', () => load(false), 'loadnotice', 'Reconnect');
            scheduleAccess(SESSION);
            return;
          }
          scheduleAccess(SESSION);
        }
        if (soft && lastSuccess) {
          dashboardNotice('Update failed. Last updated at ' + lastSuccess.toLocaleTimeString() + '.');
        }
        console.error('Failed to load dashboard:', err);
        if (!soft || !document.body.classList.contains('loaded')) {
          $('app').innerHTML = `
            <div class="card" style="padding: 30px; text-align: center; max-width: 400px; margin: 40px auto;">
              <div class="issue-icon" style="width: 42px; height: 42px; margin: 0 auto 16px; font-size: 22px;">!</div>
              <h2 style="margin: 0 0 10px 0; font-size: 20px;">Could not load dashboard</h2>
              <p class="muted" style="font-size: 14px; margin-bottom: 24px; line-height: 1.5;">We couldn’t get your miner status. Check your connection and try again. If this continues, ask your host to check SwiftMiner.</p>
              <button class="btn-primary" id="retryload" style="height: 40px; padding: 0 24px;">Retry</button>
            </div>
          `;
          const retry = $('retryload');
          if (retry) retry.addEventListener('click', () => window.location.reload());
          document.body.classList.add('loaded');
        }
      }
    }

    /// Understated version/attribution line. The version comes from whatever
    /// process is serving the dashboard, so it is simply left out when the
    /// service runs standalone and has no bundle version to report.
    function updateFooter() {
      const el = $('footer-meta');
      if (!el) return;
      const raw = SESSION && typeof SESSION.app_version === 'string' ? SESSION.app_version.trim() : '';
      const version = raw.replace(/^v/i, '');
      // The engine version is compiled into the service, so unlike the bundle
      // version it is always present, standalone or not.
      const engine = SESSION && typeof SESSION.engine_version === 'string' ? SESSION.engine_version.trim() : '';
      el.textContent = `© ${new Date().getFullYear()} SwiftMiner`
        + (version ? ` · v${version}` : '')
        + (engine ? ` · engine ${engine}` : '');
    }

    let GAMES = [];
    let gameListState = 'idle';
    async function loadGames() {
      if (gameListState === 'loading') return;
      gameListState = 'loading';
      updateExclusionOptions();
      try {
        const r = await api('/me/games');
        if (!r?.ok) throw new Error();
        const data = await r.json();
        if (!Array.isArray(data.games)) throw new Error();
        GAMES = data.games;
        gameListState = 'ready';
      } catch {
        gameListState = 'error';
      }
      updateExclusionOptions();
    }

    document.addEventListener('click', async (e) => {
      const btn = e.target.closest('.refresh-btn');
      if (!btn) return;
      e.stopPropagation();
      e.preventDefault();
      
      const accountId = btn.dataset.accountId;
      if (!accountId) return;
      
      // Keep the glyph: only the label swaps while the refresh is in flight,
      // then confirms for a moment so a successful refresh is visible.
      const label = btn.querySelector('.refresh-label') || btn;
      const originalText = 'Refresh';
      label.textContent = 'Refreshing…';
      btn.disabled = true;
      let done = originalText;
      
      try {
        const r = await api('/me/miners/' + encodeURIComponent(accountId) + '/control/refresh', {
          method: 'POST'
        });
        if (r && r.ok) {
          done = 'Refreshed';
          await load(true);
        } else if (r) {
          let detail = 'Refresh failed';
          try { detail = (await r.json()).message || detail; } catch {}
          showToast(detail);
        }
      } catch (err) {
        showToast('Failed to trigger refresh: ' + err.message);
      } finally {
        // load() may have re-rendered the card; update whichever button is live.
        const live = document.querySelector(`.refresh-btn[data-account-id="${CSS.escape(accountId)}"]`) || btn;
        const liveLabel = live.querySelector('.refresh-label') || live;
        liveLabel.textContent = done;
        live.disabled = false;
        if (done !== originalText) setTimeout(() => {
          const current = document.querySelector(`.refresh-btn[data-account-id="${CSS.escape(accountId)}"]`);
          if (current) (current.querySelector('.refresh-label') || current).textContent = originalText;
        }, 1500);
      }
    });

    window.addEventListener('pagehide', () => clearTimeout(accessTimer));

    window.addEventListener('hashchange', () => {
      if (suppressHashChange) { suppressHashChange = false; return; }
      ROUTE = parseRoute();
      campaignsModalOpen = false;
      campaignsModalFocusId = null;
      resetPageScroll();
      completedDropsPage = 0;
      lastAppliedRouteKey = null;
      if (OPERATOR_STATE.host) {
        if (!location.hash) OPERATOR_STATE.selectedMinerId = null;
        renderHostRoute();
      } else if (PROJ) render(PROJ);
      else applyRoute();
      if (['home','miner','drops','requests'].includes(ROUTE.name)) focusPageHeading();
    });

    const hdr = $('hdrlogo');
    if (hdr) hideOnError(hdr);
    $('signout').addEventListener('click', () => doLogout());
    // Signing out is account context, not a page action: it rests in the
    // profile menu rather than sitting in the chrome as a standing button.
    wireAccountMenu();
    const notificationsButton = $('notificationsbtn');
    if (notificationsButton) notificationsButton.addEventListener('click', openNotificationSettingsModal);
    ROUTE = parseRoute();
    load();
    // Keep progress fresh without being chatty.
    setInterval(() => load(true), 60000);
    })();
    """

}
