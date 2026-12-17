import Foundation

/// The branded HTML invitation SwiftMiner hands to Apple Mail.
///
/// Mail's compose window is a WebKit editor, so a Mail draft can carry the
/// invitation card. The markup is deliberately plain,
/// table-based and inline-styled — the shapes email clients agree on — and the
/// icon is the hosted app icon rather than an embedded data URI, which several
/// clients strip.
struct InvitationEmailBody {
    private let inviter: String
    private let invitationURL: URL

    init(username: String?, invitationURL: URL) {
        let name = username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        inviter = name.isEmpty ? "A friend" : "@\(name)"
        self.invitationURL = invitationURL
    }

    var subject: String { "\(inviter) invited you to SwiftMiner" }
    var html: String { Self.render(inviter: inviter, invitationURL: invitationURL) }

    /// The app icon as served by the website, so the image survives sending.
    static let iconURL = "https://swiftminer.app/icon-192.png"

    /// Written for the recipient: what they are approving, what the inviter can
    /// see, and how to disconnect. Linked rather than summarised, so the mail
    /// stays short and the explanation stays honest.
    static let explainerURL = "https://swiftminer.app/help/invited-to-swiftminer/"

    private static let purple = "#7651d6"
    private static let ink = "#1c1822"
    private static let secondary = "#68616f"
    private static let tertiary = "#706778"
    private static let hairline = "rgba(43, 30, 55, 0.11)"
    private static let fontStack = "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'Helvetica Neue', Helvetica, Arial, sans-serif"

    private static func render(inviter: String, invitationURL: URL) -> String {
        let inviter = escaped(inviter)
        let link = escaped(invitationURL.absoluteString)
        let dashboard = escaped((invitationURL.host ?? "") + (invitationURL.port.map { ":\($0)" } ?? ""))

        return """
        <div style="margin:0;padding:0;background:#ffffff;">
        <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" style="border-collapse:collapse;background:#ffffff;">
        <tr><td align="left" style="padding:4px 0;">
        <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" style="width:100%;max-width:560px;border-collapse:separate;border:1px solid \(hairline);border-radius:20px;background:#ffffff;">
        <tr><td style="padding:30px 26px;overflow-wrap:anywhere;font-family:\(fontStack);color:\(ink);">
        <img src="\(iconURL)" width="56" height="56" alt="SwiftMiner" style="display:block;width:56px;height:56px;border-radius:13px;">
        <p style="margin:22px 0 7px 0;font-family:\(fontStack);font-size:11px;font-weight:700;letter-spacing:1.6px;color:\(purple);">INVITATION</p>
        <h1 style="margin:0 0 12px 0;font-family:\(fontStack);font-size:29px;line-height:1.15;font-weight:700;letter-spacing:-0.02em;color:\(ink);">You&rsquo;ve been invited to SwiftMiner</h1>
        <p style="margin:0 0 26px 0;font-family:\(fontStack);font-size:16px;line-height:1.5;color:\(secondary);">\(inviter) has invited you to earn Twitch Drops on their Mac.</p>
        <a href="\(link)" style="display:block;padding:15px 24px;border-radius:12px;background:\(purple);font-family:\(fontStack);font-size:16px;font-weight:600;color:#ffffff;text-align:center;text-decoration:none;">View invitation</a>
        <p style="margin:10px 0 0 0;font-family:\(fontStack);font-size:12px;line-height:1.5;color:\(tertiary);text-align:center;">Confirm <strong>\(dashboard)</strong> with your host before opening this link.</p>
        <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" style="border-collapse:separate;margin:24px 0 0 0;background:rgba(118, 81, 214, 0.08);border-radius:12px;">
        <tr><td style="padding:14px 16px;font-family:\(fontStack);font-size:13px;line-height:1.5;color:\(secondary);">
        <span style="color:\(ink);font-weight:600;">Sign in with Twitch and request access.</span> Your host reviews your Twitch name. Once approved, you can authorise their Mac to earn Drops for you. Enter your activation code only on Twitch. Never send it to anyone.
        </td></tr>
        <tr><td style="padding:0 16px 14px 16px;font-family:\(fontStack);font-size:13px;line-height:1.5;">
        <a href="\(explainerURL)" style="color:\(purple);font-weight:600;text-decoration:none;">New to SwiftMiner? What this invitation means &rsaquo;</a>
        </td></tr></table>
        <p style="margin:18px 0 0 0;font-family:\(fontStack);font-size:12px;color:\(tertiary);">This private link works once and expires 30 minutes after creation.</p>
        </td></tr>
        <tr><td style="padding:15px 26px;border-top:1px solid \(hairline);font-family:\(fontStack);font-size:11px;color:\(tertiary);">
        <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" style="border-collapse:collapse;">
        <tr>
        <td align="left" style="font-family:\(fontStack);font-size:11px;color:\(tertiary);">SwiftMiner invitation</td>
        <td align="right" style="font-family:\(fontStack);font-size:11px;color:\(tertiary);">swiftminer.app</td>
        </tr></table>
        </td></tr></table>
        <p style="margin:14px 0 0 0;width:100%;max-width:560px;overflow-wrap:anywhere;font-family:\(fontStack);font-size:12px;line-height:1.5;color:\(tertiary);word-break:break-all;">If the button does not work, open <a href="\(link)" style="color:\(tertiary);">\(link)</a></p>
        </td></tr></table>
        </div>
        """
    }

    private static func escaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
