import Foundation

/// What the account (task 14) needs from Google Calendar: the device token
/// and a Google token for account deletion, and stopping this phone's push
/// channels when the session ends (task 223's review: the server cannot
/// find another phone's channels, so each phone stops its own when it
/// learns it is signed out).
///
/// Since task 238 push waits for a session (and a subscription): the app's
/// wiring (`SeasignApp.wireGooglePush`) pauses it while signed out, so a
/// connected Google does not watch again at the next app open.
extension GoogleCalendarModel: AccountGoogleHooks {
    var accountDeviceToken: APNsDeviceToken? {
        watch.deviceToken
    }

    func accountGoogleToken() async -> GoogleSecret? {
        guard watchCalendars != nil else { return nil }
        return try? await watchToken()
    }

    /// Pauses push (the same pause the app's wiring makes when the session
    /// reads absent, so the channels are stopped once, not twice), then
    /// waits for the unwatch.
    func stopPushAfterSessionEnded() async {
        watch.setPermit(.paused)
        await watch.idle()
    }

    func forgetPushAfterDeletion() {
        watch.forget()
    }
}
