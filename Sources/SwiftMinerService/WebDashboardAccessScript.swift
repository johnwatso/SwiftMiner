extension WebDashboardAssets {
    static let accessJS = """
    let accessBusy = false;
    let inviteOwner = null;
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
      const domain = (session.host ? '@' + esc(session.host) + ' · ' : '') + esc(location.host);
      let title = 'Open your invitation';
      let copy = 'Open the one-time link from your host in this browser to connect Twitch to your Discord account.';
      let actions = '';
      let code = '';
      if (item) {
        const id = item.id;
        const name = '@' + esc(item.identity.login);
        const cancel = accessButton('cancel','Cancel request',id,true);
        const expired = Date.parse(item.expiresAt) <= Date.now() && ['ready','approved','pending','waiting','starting'].includes(item.status);
        const state = expired ? 'expired' : item.status;
        title = 'Ask your host to add you';
        copy = 'Your host will see ' + name + '. Once they approve, you’ll confirm the connection on Twitch.';
        actions = accessButton('request','Ask host to add me');
        if (state === 'pending') {
          title = 'Waiting for host approval';
          copy = 'Your host can now review ' + name + ' in their dashboard. This page updates automatically.';
          actions = cancel;
        } else if (state === 'approved') {
          title = 'Connect ' + name;
          copy = 'Your host approved your request. Continue to get your private Twitch activation code.';
          actions = accessButton('activate','Start Twitch authorisation',id) + cancel;
        } else if (state === 'waiting' && item.userCode) {
          title = 'Authorise ' + name;
          copy = 'Enter this code on Twitch yourself. Never share it. Check the account before approving access for the host’s Mac.';
          code = `<div class="onboarding-actions"><div class="activation-code">${esc(item.userCode)}</div><a class="btn-primary" href="https://www.twitch.tv/activate" target="_blank" rel="noreferrer">Open Twitch</a></div>
            <p role="status" class="muted activation-code-note">Waiting for Twitch · expires ${esc(new Date(item.expiresAt).toLocaleTimeString())}</p>`;
          actions = cancel;
        } else if (['starting','saving','connected'].includes(state)) {
          title = state === 'connected' ? 'Account connected' : 'Connecting ' + name;
          copy = state === 'connected' ? 'Your miner is ready.' : 'Keep this page open while SwiftMiner connects to Twitch.';
          actions = state === 'connected' ? accessButton('finish','Open dashboard',id) : state === 'starting' ? cancel : '';
        } else if (state !== 'ready') {
          title = ({declined:'Request declined', cancelled:'Request cancelled', expired:'Request expired'})[state] || 'Could not connect';
          copy = 'No connection was made. Ask your host for a new invitation to try again.';
          actions = '';
        }
        if (item.identity.discordID) copy += ' This request includes your Discord account.';
      }
      if (!session.twitchSetup && (!item || item.status === 'ready')) {
        title = 'Remote setup unavailable';
        copy = 'Ask the host to enable Twitch sign-in in Web settings.';
        actions = '';
      }
      return `<section id="route-connection" class="invite">
        \(invitationIcon)
        <p class="invite-label">${domain}</p>
        <div role="status"><h2>${title}</h2><p class="invite-copy">${copy}</p></div>${code}
        <div class="onboarding-actions">${actions}</div>
        \(invitationNote)
      </section>`;
    }

    function inviteShare() {
      if (!SESSION.canInvite) return '';
      return `<section class="card access-queue">
        <h2>Invite a friend</h2>
        <p class="muted">Each link works once and expires after 30 minutes. You’ll review their Twitch name before they connect.</p>
        <div class="invite-share">
          <button type="button" class="btn-primary" id="createinvite">Create invite</button>
          <input readonly hidden aria-label="Invitation link" id="inviteurl">
          <button type="button" hidden class="btn-secondary" id="copyinvite">Copy link</button>
          <p class="muted" id="invitenotice" role="status"></p>
        </div>
      </section>`;
    }

    function wireAccess() {
      const create = $('createinvite');
      if (create) {
        inviteOwner = SESSION.csrfToken;
        const link = $('inviteurl');
        const copy = $('copyinvite');
        const notice = $('invitenotice');
        link.onclick = () => link.select();
        create.onclick = async () => {
          if (create.disabled) return;
          create.disabled = true;
          link.hidden = copy.hidden = true;
          link.value = notice.textContent = '';
          try {
            const r = await api('/me/invites', {method:'POST'});
            if (!r) return;
            const result = await r.json();
            if (!r.ok || !result.inviteURL) throw new Error(result.message || 'Could not create an invitation.');
            link.value = result.inviteURL;
            setTimeout(() => {
              if (!link.isConnected || link.value !== result.inviteURL) return;
              link.hidden = copy.hidden = true;
              link.value = '';
              notice.textContent = 'This invitation has expired.';
              create.textContent = 'Create invite';
            }, 30 * 60 * 1000);
            link.hidden = copy.hidden = false;
            create.textContent = 'Create another';
            notice.textContent = 'Share this link privately with one person.';
          } catch (error) {
            notice.textContent = error.message || 'Could not create an invitation.';
          } finally {
            create.disabled = false;
          }
        };
        copy.onclick = async () => {
          try {
            await navigator.clipboard.writeText(link.value);
            notice.textContent = 'Link copied. Share it privately with one person.';
          } catch {
            link.focus();
            link.select();
            notice.textContent = 'Copy the selected link to share it.';
          }
        };
      }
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
          if (error) {
            // Reconcile with the host before asking the user to repeat a decision.
            dashboardNotice(error, () => load(false), 'loadnotice', 'Check status');
          }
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
