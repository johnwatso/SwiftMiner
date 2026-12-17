import AppKit
import Foundation

/// Opens a branded SwiftMiner invitation as an Apple Mail draft.
///
/// Mail's share extension only accepts text, attributed text and URLs, and it
/// moves any inline image to the end of the body, so the share sheet cannot
/// produce the invitation card. Mail's own scripting interface can: an outgoing
/// message accepts `html content`, and its compose window renders it.
///
/// SwiftMiner only ever *composes*. The draft opens with no recipient and is
/// never sent programmatically — the user addresses and sends it themselves.
@MainActor
enum MailInvitationComposer {
    private static let mailBundleIdentifier = "com.apple.mail"

    enum Failure: Error {
        /// The user has not granted SwiftMiner permission to control Mail.
        case automationDenied
        /// Mail is missing, or refused to open the draft.
        case mailUnavailable(String)

        var message: String {
            switch self {
            case .automationDenied:
                return "SwiftMiner needs permission to control Mail. Allow it in System Settings › Privacy & Security › Automation, then try again."
            case .mailUnavailable(let detail):
                return detail.isEmpty ? "Mail could not open the invitation." : detail
            }
        }
    }

    /// Request Automation access before issuing a time-limited invitation.
    static func prepare() async throws(Failure) {
        try await launchMail()

        // Two separate Apple Events. The first absorbs whatever Mail still has
        // to finish after launching; a compose window created while Mail is
        // still starting up gets torn down again a second later, which looks
        // like the draft flashing up and vanishing.
        if let failure = runScript(prepareSource) { throw failure }
        try? await Task.sleep(for: .milliseconds(400))
    }

    static func composeDraft(_ invitation: InvitationEmailBody) throws(Failure) {
        if let failure = runScript(composeSource(subject: invitation.subject, html: invitation.html)) {
            throw failure
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: mailBundleIdentifier).first?.activate()
    }

    /// Brings Mail up before scripting it, so the Apple Events below run against
    /// a live app and return promptly instead of blocking on a cold launch.
    private static func launchMail() async throws(Failure) {
        guard let mailURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: mailBundleIdentifier) else {
            throw Failure.mailUnavailable("Apple Mail is not installed on this Mac. Use Copy link in the Web Dashboard instead.")
        }

        // macOS only lets the frontmost app hand activation to another app when
        // it yields first; without this, Mail is scripted while SwiftMiner stays
        // in front and the draft opens behind the sheet.
        NSApp.yieldActivation(toApplicationWithBundleIdentifier: mailBundleIdentifier)

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let mail: NSRunningApplication
        do {
            mail = try await NSWorkspace.shared.openApplication(at: mailURL, configuration: configuration)
        } catch {
            throw Failure.mailUnavailable("Mail could not be opened: \(error.localizedDescription)")
        }

        // Give a cold launch a moment to finish before scripting it.
        for _ in 0..<20 where !mail.isFinishedLaunching {
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Mail only realises a compose window while it has at least one message
    /// viewer open. With every window closed — a normal way to leave Mail
    /// running — the draft is created but never appears, and the app looks like
    /// it did nothing.
    private static let prepareSource = """
        with timeout of 30 seconds
            tell application "Mail"
                activate
                if (count of message viewers) is 0 then make new message viewer
            end tell
        end timeout
        """

    /// The subject, body and visibility are all set in the one `make new`, which
    /// matters: creating the message hidden and revealing it afterwards races
    /// with Mail's own window handling and often loses the window, and setting
    /// `html content` on an already-visible message leaves the body empty.
    static func composeSource(subject: String, html: String) -> String {
        """
        with timeout of 30 seconds
            tell application "Mail"
                make new outgoing message with properties {subject:"\(appleScriptLiteral(subject))", html content:"\(appleScriptLiteral(html))", visible:true}
                activate
            end tell
        end timeout
        """
    }

    /// `NSAppleScript` is not thread-safe, and the Apple Event it sends needs a
    /// run loop on the calling thread to receive Mail's reply, so this runs on
    /// the main actor. Mail is already up by this point, which keeps it brief.
    private static func runScript(_ source: String) -> Failure? {
        guard let script = NSAppleScript(source: source) else {
            return .mailUnavailable("SwiftMiner could not build the Mail invitation.")
        }

        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        guard let errorInfo else { return nil }

        let code = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
        // Mail errors can include the full outgoing message and private URL.
        return code == -1743 || code == -10004 ? .automationDenied : .mailUnavailable("")
    }

    /// Escapes a value for inclusion in an AppleScript string literal.
    ///
    /// The HTML is generated as a single line, so only the quote and escape
    /// characters need handling; any stray newline would still be legal inside
    /// an AppleScript literal but is normalised for safety.
    private static func appleScriptLiteral(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}
