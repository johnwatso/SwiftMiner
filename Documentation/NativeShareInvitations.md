# Remote account setup

Add the host account locally on the Mac. Configure a public HTTPS Web Dashboard and enable Twitch sign-in. Local additions and reconnects remain available.

On the host Mac, choose **Add Account → Set Up Remotely → Email Invitation…**. Allow SwiftMiner to control Mail when prompted. Review the draft, address it to one friend and send it yourself. SwiftMiner creates a fresh link for each draft. The link expires 30 minutes after creation, even if the draft stays open. Use **Open Dashboard** to review requests.

1. To share without Mail, open **Requests**, choose **Create invite**, then **Copy link**. Send the link privately to one friend. For either method, confirm the dashboard address separately. To link Discord too, the friend signs into the dashboard with Discord first and opens the invitation in that browser.
   Each link expires after 30 minutes. Opening the page or cancelling Twitch sign-in leaves it available. The first successful Twitch sign-in for a new miner claims it for that browser session. Normal sign-in still works for existing miners. A new miner needs an invitation.
2. A new Twitch account gets a setup-only session. It can request access and read its own status. It cannot use the miner APIs. A host sees the verified login and can approve or decline.
3. After approval the friend starts authorisation. Only their setup session receives the temporary code. They enter it directly on Twitch. The host's Mac receives a mining token on approval. The Twitch account ID must match the request before credentials are saved.
4. The friend can cancel, and the host can revoke approval until saving begins. A request lasts up to 30 minutes. Reloading the same browser recovers it. Signing out cancels pending setup. Restarting SwiftMiner clears invitations, requests and approvals. After a declined, cancelled, failed or expired setup, create a fresh link.

Old links to `swiftminer.app/setup/` have been retired. The Mail draft and the dashboard now use the same one-time link on the host’s dashboard. Never forward a Twitch activation code.
