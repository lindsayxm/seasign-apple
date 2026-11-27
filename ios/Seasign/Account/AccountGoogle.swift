import Foundation

/// What the account (task 14) needs from Google Calendar: the device token
/// and a Google token for account deletion, and stopping this phone's push
/// channels when the session ends (task 223's review: the server cannot
/// find another phone's channels, so each phone stops its own when it
/// learns it is signed out).
///
/// Known gap, reported with task 14: Google push does not wait for a
/// session yet, so while Google stays connected the next app open watches
/// again (`GoogleWatchKeeper.sync`). Pausing push while signed out belongs
/// to the sync task that follows.
extension GoogleCalendarModel: AccountGoogleHooks {
    var accountDeviceToken: APNsDeviceToken? {
        watch.deviceToken
    }

    func accountGoogleToken() async -> GoogleSecret? {
        guard watchCalendars != nil else { return nil }
        return try? await watchToken()
    }

    func stopPushAfterSessionEnded() async {
        guard watch.mayNeedUnwatch else { return }
        let token = await accountGoogleToken()
        await watch.stop(using: token, channelsLeft: watch.channelsMayBeLeft)
    }

    func forgetPushAfterDeletion() {
        watch.forget()
    }
}
