# Remote account setup

Add the host account locally on the Mac. Configure a public HTTPS Web Dashboard and enable Twitch sign-in. The native **Add Account → Set Up Remotely** screen opens the dashboard for review. Local additions and reconnects remain available.

1. Open **Requests**, choose **Create invite**, then **Copy link**. Send the link privately to one friend. Confirm the dashboard address separately. To link Discord too, the friend signs into the dashboard with Discord first and opens the invitation in that browser.
   Each link expires after 30 minutes. Opening the page or cancelling Twitch sign-in leaves it available. The first successful Twitch sign-in for a new miner claims it for that browser session. Normal sign-in still works for existing miners. A new miner needs an invitation.
2. A new Twitch account gets a setup-only session. It can request access and read its own status. It cannot use the miner APIs. A host sees the verified login and can approve or decline.
3. After approval the friend starts authorisation. Only their setup session receives the temporary code. They enter it directly on Twitch. The host's Mac receives a mining token on approval. The Twitch account ID must match the request before credentials are saved.
4. The friend can cancel, and the host can revoke approval until saving begins. A request lasts up to 30 minutes. Reloading the same browser recovers it. Signing out cancels pending setup. Restarting SwiftMiner clears invitations, requests and approvals. After a declined, cancelled, failed or expired setup, create a fresh link.

The old Mail, share sheet and SwiftBot invitation options have been retired. The public setup page ignores all old link data. Old clients cannot complete those invitations through that page once the site update is deployed. Never forward a Twitch activation code.
