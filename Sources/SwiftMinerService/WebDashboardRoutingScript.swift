extension WebDashboardAssets {
    /// Embedded in the app script so the desktop app and service serve the same routes.
    static let routingJS = """
    // ---------- deep-link routing ----------
    // Discord DMs link straight at the thing they are about. The portal is a
    // single page, so destinations are fragment routes and "navigating" means
    // rendering as normal, then scrolling the matching card into view. Routes
    // are mirrored in SwiftMinerPortalLink.swift, which builds these URLs.
    //
    //   #/miner/<twitchAccountId>   #/campaign/<campaignId>
    //   #/campaigns                 #/account/connection
    //   #/drops
    let ROUTE = { name: 'home' };
    let lastAppliedRouteKey = null;
    /// Set when we wrote the fragment ourselves, so the resulting hashchange
    /// does not re-render a view that is already on screen.
    let suppressHashChange = false;

    function parseRoute() { return parseRouteHash(location.hash); }

    function parseRouteHash(hash) {
      const raw = String(hash || '');
      let path = raw.charAt(0) === '#' ? raw.slice(1) : raw;
      while (path.charAt(0) === '/') path = path.slice(1);
      if (!path) return { name: 'home' };
      const parts = path.split('/').filter(Boolean).map(part => {
        try { return decodeURIComponent(part); } catch { return part; }
      });
      switch (parts[0]) {
        case 'miner':     return parts[1] ? { name: parts[2] === 'drops' ? 'drops' : 'miner', id: parts[1] } : { name: 'home' };
        case 'campaign':  return parts[1] ? { name: 'campaign', id: parts[1] } : { name: 'campaigns' };
        case 'campaigns': return { name: 'campaigns' };
        case 'requests':  return { name: 'requests' };
        case 'drops':     return { name: 'drops' };
        case 'account':   return { name: 'account', section: parts[1] || 'overview' };
        default:          return { name: 'home' };
      }
    }

    function routeKey(r) {
      return r.name + ':' + (r.id || r.section || '');
    }

    /// The element a route wants in view, or null when this page has nothing
    /// matching — a campaign that has since ended, for instance.
    function routeTarget(r) {
      // The identity card always renders on a miner page, so it is the last
      // resort that keeps a deep link from silently doing nothing.
      if (r.name === 'miner') return $('route-identity');
      if (r.name === 'campaign' && r.id) {
        return document.querySelector('[data-campaign-id="' + cssEscape(r.id) + '"]');
      }
      if (r.name === 'campaigns') return $('route-campaigns') || $('route-subscription');
      if (r.name === 'drops') return $('route-drops');
      if (r.name === 'account') {
        if (r.section === 'connection') {
          return $('route-connection') || $('route-issues') || $('route-identity');
        }
        return $('route-identity');
      }
      return null;
    }

    function cssEscape(value) {
      const s = String(value);
      if (window.CSS && typeof window.CSS.escape === 'function') return window.CSS.escape(s);
      let out = '';
      for (const ch of s) {
        out += /[a-zA-Z0-9_-]/.test(ch) ? ch : '_';
      }
      return out;
    }

    /// Called after every render. Scrolls once per distinct route so a
    /// background refresh never yanks the page out from under the reader.
    function applyRoute() {
      if (['home','miner','drops'].includes(ROUTE.name)) { lastAppliedRouteKey = null; return; }
      const key = routeKey(ROUTE);
      if (key === lastAppliedRouteKey) return;
      if (PROJ && !needsOnboarding(PROJ) && (ROUTE.name === 'campaigns' || ROUTE.name === 'campaign')) {
        const id = ROUTE.id;
        // Older link warnings used #/campaigns. Keep Connect visible when
        // there are no browsable rows instead of opening an empty dialog.
        if (!id && !(PROJ.campaigns || []).some(c => !c.requiresSubscription)) {
          lastAppliedRouteKey = key;
          return;
        }
        const match = (PROJ.campaigns || []).find(c => c.campaignId === id);
        const visible = id && routeTarget(ROUTE);
        if (!visible || !visible.getClientRects().length) {
          if (!id || (match && !match.requiresSubscription)) {
            // Mark the route before the recursive render, but let a missing
            // campaign resolve when a later projection includes it.
            lastAppliedRouteKey = key;
            campaignsModalFocusId = id || null;
            campaignsModalOpen = true;
            render(PROJ);
          } else {
            dashboardNotice('This campaign has ended or is unavailable for this miner.', () => openMinerPage('miner'), 'loadnotice', 'Back to overview');
          }
          return;
        }
      }
      const target = routeTarget(ROUTE);
      if (!target) return;
      lastAppliedRouteKey = key;
      window.requestAnimationFrame(() => {
        if (!target.isConnected) return;
        if (ROUTE.name === 'campaign') {
          target.tabIndex = -1;
          target.focus({ preventScroll: true });
        }
        target.scrollIntoView({ block: 'nearest' });
        target.classList.add('route-focus');
        window.setTimeout(() => target.classList.remove('route-focus'), 2600);
      });
    }

    /// Updates the fragment without re-entering the router: the caller is
    /// already rendering the view this route describes.
    function setRoute(next) {
      ROUTE = next;
      lastAppliedRouteKey = routeKey(next);
      const hash = next.id && (next.name === 'miner' || next.name === 'drops')
        ? '#/miner/' + encodeURIComponent(next.id) + (next.name === 'drops' ? '/drops' : '')
        : next.name === 'drops' ? '#/drops' : next.name === 'requests' ? '#/requests' : '#/';
      if (location.hash !== hash) {
        suppressHashChange = true;
        location.hash = hash;
      }
    }
    """
}
