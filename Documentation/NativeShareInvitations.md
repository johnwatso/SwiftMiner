# Friend invitations

"Share With a Friend" creates one temporary invitation — an HTTPS link to
`swiftminer.app/setup/` with a verification fingerprint in the URL fragment —
and offers three ways to hand it over. Every path delivers the same link; only
the carrier differs.

| Option | Mechanism |
|---|---|
| **Email Invitation…** | Apple Mail scripting (`html content` on an outgoing message) |
| **Share Invitation…** | `NSSharingServicePicker` — the standard macOS share sheet |
| **Share via SwiftBot…** | Existing SwiftBot DM transport, `friend_invitation` message type |

SwiftMiner never sends anything itself on the first two paths: Mail opens an
unaddressed draft the user reviews and sends, and the share sheet hands off to
whichever destination the user picks.

## What Apple Mail accepts

Checked on macOS Tahoe 26.5.1 against the installed Mail share extension and
Mail's scripting interface.

### Through the share sheet

`MailShareExtension.appex` advertises `NSExtensionActivationSupportsText`,
`…SupportsWebURLWithMaxCount`, and file/image/movie rules — there is no HTML
activation type, and `NSSharingService.canPerform(withItems:)` is false for raw
HTML `Data`.

What the extension does consume:

- **Plain and attributed text** — an `NSAttributedString` arrives as rich text.
  Bold, point sizes, colours, kerning, background colours and links all survive.
- **A URL**, appended to the body as a link.
- **`NSSharingService.subject`**, which fills the Subject field.

What it will not do:

- **Inline images are hoisted out of the flow.** RTFD attachments (an icon, a
  drawn CTA) arrive as attachments *after* all of the text regardless of where
  they sit in the attributed string, so a card layout is not reachable this way.
- **SwiftUI's `ShareLink` drops `subject` and `message` on macOS.** A
  `ShareLink(item:subject:message:)` reaches Mail as an empty subject and a bare
  URL, which is why the share sheet is now driven by `NSSharingServicePicker`
  with a delegate that sets `subject` on the chosen service.

### Through Mail's scripting interface

An outgoing message accepts `html content`, and the compose window is a WebKit
editor that renders it: rounded CTA buttons, tinted panels, type hierarchy and a
remote `<img>` all appear as authored. This is what "Email Invitation…" uses.

Four behaviours matter, and three of them cost a round of debugging each:

1. **Mail only realises a compose window while it has at least one message
   viewer open.** With every window closed — a normal way to leave Mail running
   — the outgoing message is created and Mail comes to the front showing
   nothing, which reads as a crash. A first Apple Event opens a viewer when
   there is none.
2. **Subject, body and visibility all have to be set in the one `make new`.**
   Creating the message with `visible:false` and revealing it afterwards races
   with Mail's own window handling: the window flashes up as "New Message" and
   disappears a second later, leaving an orphaned outgoing message behind. And
   setting `html content` on an already-visible message leaves the body empty.
   Passing `subject`, `html content` and `visible:true` together in the
   properties record avoids both.
3. **A compose window created while Mail is still launching gets torn down.**
   The viewer event runs first and absorbs the startup, with a short settle
   before the compose event.
4. The icon is referenced as `https://swiftminer.app/icon-192.png` rather than an
   embedded `data:` URI, because several mail clients strip data URIs on receipt.

`NSAppleScript` is not thread-safe, and the Apple Event it sends needs a run loop
on the calling thread to receive Mail's reply, so the script runs on the main
actor. Mail is launched first through `NSWorkspace`, which keeps that main-thread
call brief instead of blocking on a cold launch.

Bringing Mail forward takes three steps, because activating another app is
cooperative on modern macOS and the compose window is created after the
activation:

1. `NSApp.yieldActivation(toApplicationWithBundleIdentifier:)` before launching,
   so macOS lets SwiftMiner hand the front to Mail at all.
2. An `activate` at the end of the compose script, once the draft window exists.
3. A plain `NSRunningApplication.activate()` afterwards — deliberately *not*
   `.activateAllWindows`, which raises Mail's inbox over the new draft.

Apple Events from a hardened-runtime app need the
`com.apple.security.automation.apple-events` entitlement (in
`Sources/SwiftMiner/SwiftMiner.entitlements`) and `NSAppleEventsUsageDescription`
in `Info.plist`. Verified working from a hardened, entitled build. macOS asks the
user for Automation permission the first time; a refusal surfaces as AppleScript
error `-1743` and `MailInvitationComposer` turns it into a plain instruction
rather than a silent failure.

**Release signing note:** the entitlement must survive ShipHook's signing. If a
release build is re-signed without it, "Email Invitation…" fails with the
Automation message while the other two options keep working.

## What each destination receives

- **Email Invitation…** — subject `<inviter> invited you to SwiftMiner`, and the
  branded HTML card: app icon, `INVITATION` label, headline, inviter line, purple
  "Connect to SwiftMiner" button, the credentials reassurance, the live expiry,
  and a `swiftminer.app` footer. The raw link follows in small text so the mail
  still works where the button does not.
- **Share Invitation… → Mail** — subject, the formatted body (headline, inviter
  line, reassurance, expiry) and the invitation URL appended as a link.
- **Share Invitation… → Messages** — the URL only. The macOS Messages share
  extension discards any accompanying text item, plain or attributed. The link
  unfurls into a native rich card from the setup page's Open Graph metadata.
- **Share Invitation… → AirDrop / Copy / Notes / Reminders** — the URL, with the
  text where the destination takes it.
- **Share via SwiftBot…** — a `friend_invitation` DM carrying
  `activation_url` (the setup link), `activation_expires_in_minutes` and
  `inviter_display_name`. No Twitch device code and no `twitch.tv/activate` URL.

The share sheet itself shows a `Connect to SwiftMiner · swiftminer.app` link
preview, fetched by LinkPresentation from the page metadata.

## Hosted preview metadata

`Website/public/setup/index.html` carries Open Graph and Twitter cards pointing
at `https://swiftminer.app/assets/share/swiftminer-invitation.png` (generic
1200×630 artwork, no per-inviter generation). `LPMetadataProvider` resolves the
title, description, image and icon for the invitation URL.

The static setup page and its link preview have a generic title. The sender
name in a message is a display name. Verify the sender independently.

## Explaining it to the recipient

`swiftminer.app/help/invited-to-swiftminer/` is written for the person receiving
the invitation rather than the operator: what the token actually is, what the
inviter can and cannot see, the reasons to decline (including "do you trust this
person and their Mac?"), what SwiftMiner cannot do, and how to revoke the grant
at Twitch without the operator's help.

It is linked from the setup page above the expiry line, from inside the Mail
invitation's reassurance panel, and as `help_url` on the SwiftBot
`friend_invitation` DM.

## Invitation integrity

The host shares a link, then reads the Twitch user code to the recipient on
a separate call. Use a phone number or other contact method already known
to the recipient. Never put the code in the invitation message.

The v2 fragment contains the expiry and a SHA-256 fingerprint of the expiry
and normalised user code. It contains no inviter identity or user code. Older
v1 links still require manual entry. The page ignores their sender names and
never displays or forwards an embedded code. The recipient must enter the
independently obtained code again on Twitch and review the permissions there.

The comparison checks that the code matches the link. Only the independent
call establishes who sent it. Expiry in the UI is advisory. Twitch decides
whether a device grant is still valid. Approval gives the host's Mac a token
for the recipient's account.
