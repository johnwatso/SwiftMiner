extension WebDashboardAssets {
    static let invitationJS = """
    function invitationCountdown(expiresAt, now = Date.now()) {
      const remaining = Math.max(0, Math.ceil((Date.parse(expiresAt) - now) / 1000));
      if (!Number.isFinite(remaining)) return '—';
      return String(Math.floor(remaining / 60)).padStart(2, '0') + ':' + String(remaining % 60).padStart(2, '0');
    }

    function invitationStatus(invite) {
      return invite && invite.status || '';
    }

    function invitationDialog() {
      const availability = SESSION && SESSION.invitations || {};
      const invite = operatorInvitation;
      const status = invitationStatus(invite);
      const pending = status === 'pending';
      const choosingMember = invitationMethod === 'discord' && (!invite || pending && invite.delivery !== 'discord');
      const ready = pending && !choosingMember;
      const connected = status === 'connected';
      const account = invite && invite.connectedAccount || {};
      const avatar = secureProfileImageURL(account.profileImageURL);
      const linkIcon = `<svg class="invitation-link-glyph" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71"></path><path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"></path></svg>`;
      const sendIcon = `<svg class="invitation-link-glyph" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M14.536 21.686a.5.5 0 0 0 .937-.024l6.5-19a.496.496 0 0 0-.635-.635l-19 6.5a.5.5 0 0 0-.024.937l7.93 3.18a2 2 0 0 1 1.112 1.11z"></path><path d="m21.854 2.147-10.94 10.939"></path></svg>`;
      const title = connected ? 'Account connected' : ready ? (invite.delivery === 'discord' ? 'Invitation sent' : 'Invitation ready') : status === 'expired' ? 'This invitation expired' : status === 'failed' ? 'Connection unsuccessful' : status === 'cancelled' ? 'Invitation cancelled' : choosingMember ? 'Send through Discord' : 'Invite someone';
      let body = '';
      if (connected) {
        body = `<div class="invitation-result"><span class="invitation-success-mark" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 6 9 17l-5-5"></path></svg></span><div class="invitation-connected-avatar"><span aria-hidden="true">${esc(String(account.username || '?').slice(0, 2).toUpperCase())}</span>${avatar ? `<img src="${esc(avatar)}" alt="" referrerpolicy="no-referrer" data-invitation-avatar>` : ''}</div><h3>${esc(account.username || 'Twitch account')}</h3><p>Added to SwiftMiner. Mining starts automatically.</p></div><button id="doneinvitation" class="btn-primary" type="button">Done</button>`;
      } else if (status && !pending) {
        body = `<div class="invitation-result"><span class="section-icon" aria-hidden="true">${status === 'expired' ? '◷' : '!'}</span><p>${status === 'expired' ? 'The link is no longer valid. Create a fresh invitation to try again.' : status === 'cancelled' ? 'This link can no longer connect an account.' : 'The Twitch connection did not finish. Create a new invitation to try again.'}</p></div><button id="newinvitation" class="btn-primary" type="button">Create a new invitation</button>`;
      } else if (choosingMember) {
        body = `<p>Choose someone in your server. SwiftBot will send their invitation in a direct message.</p><label class="field-label" for="invitationmember">Server member</label><select id="invitationmember" ${invitationBusy ? 'disabled' : ''}><option value="">${invitationMembers === null ? 'Loading members…' : 'Select a member'}</option>${(invitationMembers || []).map(m => `<option value="${esc(m.discordId)}" ${m.discordId === invitationRecipientId ? 'selected' : ''}>${esc(m.displayName || m.username || 'Member')}</option>`).join('')}</select>${invitationMembers && !invitationMembers.length ? '<p>No eligible members are available.</p>' : ''}<button id="sendinvitation" class="btn-primary" type="button" ${invitationBusy || !invitationRecipientId ? 'disabled' : ''}>${sendIcon}<span>${invitationBusy ? 'Sending…' : 'Send invitation'}</span></button>${!invite ? '<button id="chooseinvitationmethod" class="text-action" type="button">‹ Other ways to invite</button>' : '<button id="cancelinvitation" class="text-action account-remove" type="button">Cancel invitation</button>'}`;
      } else if (ready) {
        body = `<div class="invitation-countdown"><span>Time remaining</span><strong id="invitationcountdown" role="timer" aria-live="off">${invitationCountdown(invite.expiresAt)}</strong></div>${invite.delivery === 'discord' ? `<div class="invitation-delivered"><span class="section-icon" aria-hidden="true">${sendIcon}</span><div><strong>Sent to ${esc(invite.recipient && invite.recipient.displayName || 'your server member')}</strong><p>Delivered by SwiftBot. This invitation is for one account.</p></div></div>` : `<label class="field-label" for="invitationlink">Invitation link</label><div class="invitation-link"><input id="invitationlink" type="text" readonly value="${esc(invite.invitationURL || '')}"><button id="copyinvitation" class="btn-secondary" type="button">${linkIcon}<span>Copy link</span></button></div><p>Share this single-use link directly with the person you want to invite.</p>`}<div class="invitation-waiting" role="status"><span class="invitation-spinner" aria-hidden="true"></span>Waiting for them to connect…</div><button id="cancelinvitation" class="text-action account-remove" type="button" ${invitationBusy ? 'disabled' : ''}>Cancel invitation</button>`;
      } else {
        body = `<p>How would you like to invite them?</p><button id="createinvitation" class="invitation-method" type="button" ${invitationBusy ? 'disabled' : ''}><span class="section-icon">${linkIcon}</span><span><strong>${invitationBusy ? 'Creating invitation…' : 'Share a link'}</strong><small>Copy a link to send however you like.</small></span><span aria-hidden="true">›</span></button><button id="chooseinvitationdiscord" class="invitation-method" type="button" ${invitationBusy || !availability.discordDelivery ? 'disabled' : ''}><span class="section-icon">${sendIcon}</span><span><strong>Send through Discord</strong><small>${availability.discordDelivery ? 'SwiftBot DMs someone in your server.' : 'Connect SwiftBot to send invitations through Discord.'}</small></span><span aria-hidden="true">›</span></button>`;
      }
      return `<div class="modal-backdrop" id="invitationmodal"><section class="modal-card invitation-dialog" role="dialog" aria-modal="true" aria-labelledby="invitationtitle" tabindex="-1"><div class="modal-header"><div class="copy"><div class="modal-title" id="invitationtitle">${title}</div><p class="modal-subtitle">${connected ? 'Their Twitch connection is confirmed.' : 'One invitation. One Twitch account.'}</p></div><button class="modal-close" id="closeinvitation" type="button" aria-label="Close invitation"><!-- @license lucide-static v0.460.0 - ISC --><svg class="lucide lucide-x" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 6 6 18" /><path d="m6 6 12 12" /></svg></button></div><div class="invitation-body">${body}<p id="invitationmessage" class="savemsg${invitationError ? ' err' : ''}" role="status">${esc(invitationMessage)}</p></div></section></div>`;
    }

    async function invitationRequest(path, options = {}) {
      const response = await api(path, options);
      if (!response) throw new Error('Sign in again to manage invitations.');
      let payload = {};
      try { payload = await response.json(); }
      catch (_) {
        if (response.ok) throw new Error('SwiftMiner returned an incomplete invitation response. Please try again.');
      }
      if (!response.ok) {
        const error = new Error(payload.message || 'The invitation request could not be completed. Please try again.');
        error.status = response.status;
        throw error;
      }
      return payload;
    }

    function stopInvitationMonitoring() {
      invitationMonitorGeneration += 1;
      clearInterval(invitationClockTimer);
      clearTimeout(invitationPollTimer);
      invitationClockTimer = invitationPollTimer = null;
      if (invitationPollController) invitationPollController.abort();
      invitationPollController = null;
    }

    function startInvitationMonitoring() {
      stopInvitationMonitoring();
      if (!invitationsModalOpen || invitationBusy || !operatorInvitation) return;
      if (invitationAvatarPolls.id !== operatorInvitation.id) invitationAvatarPolls = {id:operatorInvitation.id, remaining:3};
      const needsAvatar = () => operatorInvitation.status === 'connected' && !(operatorInvitation.connectedAccount && operatorInvitation.connectedAccount.profileImageURL) && invitationAvatarPolls.remaining > 0;
      if (operatorInvitation.status !== 'pending' && !needsAvatar()) return;
      const generation = invitationMonitorGeneration;
      const id = operatorInvitation.id;
      let checking = false;
      const isCurrent = () => invitationsModalOpen && generation === invitationMonitorGeneration && operatorInvitation && operatorInvitation.id === id;
      const poll = async () => {
        if (!isCurrent() || checking) return;
        clearTimeout(invitationPollTimer);
        checking = true;
        if (operatorInvitation.status === 'connected') invitationAvatarPolls.remaining -= 1;
        const controller = new AbortController();
        invitationPollController = controller;
        const timeout = setTimeout(() => controller.abort(), 15000);
        try {
          const next = await invitationRequest('/me/invitations/' + encodeURIComponent(id), {signal:controller.signal});
          if (!isCurrent()) return;
          const changed = JSON.stringify(next) !== JSON.stringify(operatorInvitation);
          operatorInvitation = next;
          if (changed) { invitationMessage = ''; invitationError = false; refreshInvitationDialog(); return; }
          const message = $('invitationmessage');
          if (message && message.dataset.pollError) { message.textContent = ''; delete message.dataset.pollError; }
        } catch (error) {
          if (!isCurrent()) return;
          if (error.status === 404) {
            operatorInvitation = null;
            invitationMethod = null;
            invitationMembers = null;
            invitationMessage = 'That invitation is no longer available. Choose a new way to invite.';
            refreshInvitationDialog();
            return;
          }
          const message = $('invitationmessage');
          if (message) { message.textContent = 'Connection check interrupted. Retrying automatically…'; message.dataset.pollError = 'true'; }
        } finally {
          clearTimeout(timeout);
          if (invitationPollController === controller) invitationPollController = null;
          checking = false;
        }
        if (isCurrent() && (operatorInvitation.status === 'pending' || needsAvatar())) invitationPollTimer = setTimeout(poll, operatorInvitation.status === 'pending' ? 3000 : 2000);
      };
      const tick = () => {
        if (!isCurrent()) return;
        const clock = $('invitationcountdown');
        const text = invitationCountdown(operatorInvitation.expiresAt);
        if (clock) clock.textContent = text;
        if (text === '00:00') { clearInterval(invitationClockTimer); void poll(); }
      };
      if (operatorInvitation.status === 'pending') {
        invitationClockTimer = setInterval(tick, 1000);
        invitationPollTimer = setTimeout(poll, 3000);
        tick();
      } else {
        invitationPollTimer = setTimeout(poll, 2000);
      }
    }

    function refreshInvitationDialog() {
      const current = $('invitationmodal');
      if (!current || !invitationsModalOpen) return;
      const focusId = current.contains(document.activeElement) ? document.activeElement.id : '';
      current.outerHTML = invitationDialog();
      wireInvitationDialog();
      if (focusId && $(focusId) && !$(focusId).disabled) $(focusId).focus();
    }

    async function runInvitationAction(action) {
      if (invitationBusy) return;
      stopInvitationMonitoring();
      invitationBusy = true;
      invitationMessage = '';
      invitationError = false;
      refreshInvitationDialog();
      try { await action(); }
      catch (error) { invitationError = true; invitationMessage = error.message || 'Please try again.'; }
      finally { invitationBusy = false; if (invitationsModalOpen) refreshInvitationDialog(); }
    }

    function wireInvitationDialog() {
      const modal = $('invitationmodal');
      if (!modal) return;
      const close = () => {
        invitationsModalOpen = false;
        stopInvitationMonitoring();
        modal.remove();
        if ($('openinvitations')) $('openinvitations').focus();
        if (operatorInvitation && operatorInvitation.status === 'connected') {
          operatorInvitation = null;
          invitationMethod = null;
          invitationMembers = null;
          invitationRecipientId = '';
          invitationMessage = '';
          void load(false);
        }
      };
      const dialog = modal.querySelector('[role="dialog"]');
      dialog.focus();
      modal.querySelectorAll('[data-invitation-avatar]').forEach(hideOnError);
      $('closeinvitation').onclick = close;
      if ($('doneinvitation')) $('doneinvitation').onclick = close;
      modal.onclick = event => { if (event.target === modal) close(); };
      modal.onkeydown = event => {
        if (event.key === 'Escape') { event.preventDefault(); close(); }
        if (event.key !== 'Tab') return;
        const items = Array.from(modal.querySelectorAll('button:not(:disabled),input:not(:disabled),select:not(:disabled)')).filter(el => !el.hidden);
        const first = items[0], last = items[items.length - 1];
        if (event.shiftKey && (document.activeElement === first || document.activeElement === dialog)) { event.preventDefault(); last.focus(); }
        else if (!event.shiftKey && (document.activeElement === last || document.activeElement === dialog)) { event.preventDefault(); first.focus(); }
      };
      if ($('createinvitation')) $('createinvitation').onclick = () => runInvitationAction(async () => {
        invitationMethod = 'link';
        operatorInvitation = await invitationRequest('/me/invitations', {method:'POST', headers:{'Content-Type':'application/json'}, body:'{}'});
      });
      if ($('chooseinvitationdiscord')) $('chooseinvitationdiscord').onclick = () => runInvitationAction(async () => {
        invitationMethod = 'discord';
        invitationRecipientId = '';
        invitationMembers = (await invitationRequest('/me/invitations/members')).members || [];
      });
      if ($('chooseinvitationmethod')) $('chooseinvitationmethod').onclick = () => {
        invitationMethod = null;
        invitationMessage = '';
        refreshInvitationDialog();
      };
      if ($('invitationmember')) $('invitationmember').onchange = event => {
        invitationRecipientId = event.target.value;
        $('sendinvitation').disabled = invitationBusy || !invitationRecipientId;
      };
      if ($('copyinvitation')) $('copyinvitation').onclick = async () => {
        try {
          await navigator.clipboard.writeText(operatorInvitation.invitationURL);
          if ($('invitationmessage')) $('invitationmessage').textContent = 'Invitation link copied.';
        } catch (_) {
          if ($('invitationlink')) { $('invitationlink').focus(); $('invitationlink').select(); }
          if ($('invitationmessage')) $('invitationmessage').textContent = 'Select and copy the link above.';
        }
      };
      if ($('sendinvitation')) $('sendinvitation').onclick = () => {
        const discordId = invitationRecipientId;
        if (!discordId) { $('invitationmember').focus(); return; }
        runInvitationAction(async () => {
          // A failed delivery retries the same invitation, preserving its single-use code.
          if (!operatorInvitation) operatorInvitation = await invitationRequest('/me/invitations', {method:'POST', headers:{'Content-Type':'application/json'}, body:'{}'});
          operatorInvitation = await invitationRequest('/me/invitations/' + encodeURIComponent(operatorInvitation.id) + '/send', {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({discordId})});
        });
      };
      if ($('cancelinvitation')) $('cancelinvitation').onclick = () => runInvitationAction(async () => {
        await invitationRequest('/me/invitations/' + encodeURIComponent(operatorInvitation.id), {method:'DELETE'});
        operatorInvitation = {...operatorInvitation, status:'cancelled'};
      });
      if ($('newinvitation')) $('newinvitation').onclick = () => {
        stopInvitationMonitoring();
        operatorInvitation = null;
        invitationMethod = null;
        invitationMembers = null;
        invitationRecipientId = '';
        invitationMessage = '';
        invitationError = false;
        refreshInvitationDialog();
      };
      startInvitationMonitoring();
    }
    """
}
