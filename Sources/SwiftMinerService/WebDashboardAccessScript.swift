extension WebDashboardAssets {
    static let accessJS = """
    let accessBusy = false;
    let accessTimer;
    let accessFailures = 0;

    function accessButton(action, title, id = '', secondary = false) {
      return `<button type="button" class="btn-${secondary ? 'secondary' : 'primary'}" data-access="${action}" data-request="${esc(id)}">${title}</button>`;
    }

    function accessQueue() {
      const queue = SESSION.requests || [];
      if (!queue.length) return '';
      return `<section class="card access-queue"><h2>Access requests</h2><p class="muted">Only approve Twitch accounts you recognise.</p>
        ${queue.map(item => `<div class="access-row"><div><strong>@${esc(item.identity.login)}</strong>
          <p class="muted">${item.identity.discordID ? 'With Discord · ' : ''}${item.status === 'pending' ? 'Awaiting review' : item.status === 'saving' ? 'Connecting' : 'Approved · waiting for Twitch'}</p></div>
          <div class="onboarding-actions">${item.status === 'pending' ? accessButton('approve','Approve',item.id) : ''}
          ${item.status !== 'saving' ? accessButton('decline', item.status === 'pending' ? 'Decline' : 'Revoke approval',item.id,true) : ''}</div></div>`).join('')}
        </section>`;
    }

    function setupHTML(session) {
      const item = session.setup;
      const domain = esc(location.host);
      let title = 'Verify your Twitch account';
      let copy = 'Sign in with Twitch to request access for this Discord account.';
      let actions = session.twitchSetup ? '<a class="btn-primary" href="/login/twitch?setup=discord">Verify with Twitch</a>' : '';
      let code = '';
      if (item) {
        const id = item.id;
        const name = '@' + esc(item.identity.login);
        const cancel = accessButton('cancel','Cancel request',id,true);
        const expired = Date.parse(item.expiresAt) <= Date.now() && ['approved','pending','waiting','starting'].includes(item.status);
        const state = expired ? 'expired' : item.status;
        title = 'Request access for ' + name;
        copy = 'The host will see your Twitch identity and can approve or decline your request.';
        actions = accessButton('request','Request access');
        if (state === 'pending') {
          title = 'Waiting for host approval';
          copy = 'Your request for ' + name + ' is pending. This page updates automatically.';
          actions = cancel;
        } else if (state === 'approved') {
          title = 'Connect ' + name;
          copy = 'The host approved your request. Authorising mining gives the host’s Mac a Twitch access token for this account. Continue only if you trust the host.';
          actions = accessButton('activate','Start Twitch authorisation',id) + cancel;
        } else if (state === 'waiting' && item.userCode) {
          title = 'Authorise ' + name;
          copy = 'Enter this code on Twitch yourself. Never share it. Check the account before approving access for the host’s Mac.';
          code = `<div class="onboarding-actions"><div class="activation-code">${esc(item.userCode)}</div><a class="btn-primary" href="https://www.twitch.tv/activate" target="_blank" rel="noreferrer">Open Twitch</a></div>
            <p role="status" class="muted">Waiting for Twitch · expires ${esc(new Date(item.expiresAt).toLocaleTimeString())}</p>`;
          actions = cancel;
        } else if (['starting','saving','connected'].includes(state)) {
          title = state === 'connected' ? 'Account connected' : 'Connecting ' + name;
          copy = state === 'connected' ? 'Your miner is ready.' : 'Keep this page open while SwiftMiner connects to Twitch.';
          actions = state === 'connected' ? accessButton('finish','Open dashboard',id) : state === 'starting' ? cancel : '';
        } else if (state !== 'ready') {
          title = ({declined:'Request declined', cancelled:'Request cancelled', expired:'Request expired'})[state] || 'Could not connect';
          copy = 'No connection was made. Check that you use ' + name + ' on Twitch before requesting access again.';
          actions = accessButton('request','Start again');
        }
        if (item.identity.discordID) copy += ' This request includes your Discord account.';
      }
      if (!session.twitchSetup && (!item || item.status === 'ready')) {
        title = 'Remote setup unavailable';
        copy = 'Ask the host to enable Twitch sign-in in Web settings.';
        actions = '';
      }
      return `<section class="onboarding-hero"><p class="eyebrow">Dashboard · ${domain}</p>
        <h2 class="onboarding-title">${title}</h2><p class="onboarding-copy">${copy}</p>${code}
        <div class="onboarding-actions">${actions}</div></section>`;
    }

    function wireAccess() {
      document.querySelectorAll('[data-access]').forEach(button => {
        button.onclick = async () => {
          if (accessBusy) return;
          const { access, request } = button.dataset;
          accessBusy = true;
          clearTimeout(accessTimer);
          document.querySelectorAll('[data-access]').forEach(b => b.disabled = true);
          let error = '';
          try {
            const path = '/me/access' + (request ? '/' + encodeURIComponent(request) + '/' + access : '');
            const r = await api(path, { method:'POST' });
            if (!r) return;
            if (!r.ok) error = (await r.json().catch(() => ({}))).message || 'Could not update request.';
            else if (access === 'finish') { location.replace('/app/'); return; }
          } catch { error = 'Could not confirm the change. Check your connection and retry.'; }
          finally {
            accessBusy = false;
            document.querySelectorAll('[data-access]').forEach(b => b.disabled = false);
          }
          accessFailures = 0;
          await load(true);
          if (error) dashboardNotice(error);
        };
      });
    }

    function scheduleAccess(session) {
      clearTimeout(accessTimer);
      if (accessBusy || accessFailures >= 3) return;
      const status = session?.setup?.status;
      const waiting = ['pending','approved','starting','waiting','saving'].includes(status);
      if (waiting || session?.requests?.length) {
        accessTimer = setTimeout(() => load(true), (status === 'waiting' ? 3000 : 7000) * (1 + accessFailures));
      }
    }
    """
}
