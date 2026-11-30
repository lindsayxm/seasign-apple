import Foundation
import Testing

@testable import Seasign

@Suite struct InterestListTests {
    @Test func splitsTrimsAndDropsEmptiesAndRepeats() {
        let parsed = InterestList.parse("  tide pools, ,New Telescopes,new telescopes ,, lake\n ice ,TIDE POOLS")
        #expect(parsed.interests == ["tide pools", "New Telescopes", "lake ice"])
        #expect(parsed.trim.isEmpty)
        #expect(parsed.trim.message == nil)
    }

    @Test func nothingTypedIsNoInterests() {
        #expect(InterestList.parse("").interests.isEmpty)
        #expect(InterestList.parse(" , ,\n,").interests.isEmpty)
    }

    @Test func invisibleCharactersAreDropped() {
        #expect(InterestList.parse("tide\u{200B} pools\u{202E}").interests == ["tide pools"])
    }

    @Test func atMostTwentyAndEightyCharactersWithAMessage() {
        let many = (1...25).map { "topic \($0)" }.joined(separator: ",")
        let parsed = InterestList.parse(many)
        #expect(parsed.interests.count == 20)
        #expect(parsed.interests.last == "topic 20")
        #expect(parsed.trim.dropped == 5)
        #expect(parsed.trim.message == "Only the first 20 interests are used.")

        let long = String(repeating: "a", count: 81) + ", short"
        let cut = InterestList.parse(long)
        #expect(cut.interests == [String(repeating: "a", count: 80), "short"])
        #expect(cut.trim.shortened == 1)
        #expect(cut.trim.message == "Interests are cut to 80 characters (an emoji can count as several).")
    }

    // The API's rule: at most 400 UTF-16 units as sent, and 1 to 80 code
    // points (Unicode scalars). These sit on both sides of the boundary
    // with characters made of several scalars.

    /// A flag is two scalars (regional indicators): 40 fit, 41 do not.
    @Test func flagsAreCountedAsTheAPICountsThem() {
        let flag = "\u{1F1FA}\u{1F1F8}"
        let forty = String(repeating: flag, count: 40)
        #expect(forty.count == 40 && forty.unicodeScalars.count == 80 && forty.utf16.count == 160)
        let fits = InterestList.parse(forty)
        #expect(fits.interests == [forty])
        #expect(fits.trim.isEmpty)

        let cut = InterestList.parse(String(repeating: flag, count: 41))
        #expect(cut.interests == [forty])
        #expect(cut.trim.shortened == 1)
        // Swift counted 41 characters, under the old 80-character rule.
        #expect(String(repeating: flag, count: 41).count == 41)
    }

    /// A family is seven scalars joined by ZWJ: 11 fit (77), a 12th does not
    /// and is not split, so no half family is sent.
    @Test func familyEmojiAreNeverSplit() {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        #expect(family.count == 1 && family.unicodeScalars.count == 7)
        let eleven = String(repeating: family, count: 11)
        #expect(InterestList.parse(eleven).interests == [eleven])
        #expect(InterestList.parse(eleven).trim.isEmpty)

        let twelve = InterestList.parse(String(repeating: family, count: 12))
        #expect(twelve.interests == [eleven])
        #expect(twelve.trim.shortened == 1)

        // 77 scalars of families plus "abc" is exactly 80; one letter more is
        // cut back to 80 at the letter, not inside a family.
        #expect(InterestList.parse(eleven + "abc").interests == [eleven + "abc"])
        #expect(InterestList.parse(eleven + "abcd").interests == [eleven + "abc"])
    }

    /// A subdivision flag (England) is seven scalars, tag characters included.
    @Test func tagSequenceFlagsKeepTheirTags() {
        let england = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}"
        #expect(england.unicodeScalars.count == 7)
        let interest = String(repeating: "a", count: 73) + england
        #expect(InterestList.parse(interest).interests == [interest])
        let over = String(repeating: "a", count: 74) + england
        #expect(InterestList.parse(over).interests == [String(repeating: "a", count: 74)])
    }

    /// "é" written as e + combining acute is two scalars: 40 fit, 41 do not.
    @Test func combiningSequencesAreCountedByScalar() {
        let e = "e\u{0301}"
        let forty = String(repeating: e, count: 40)
        #expect(InterestList.parse(forty).interests == [forty])
        let cut = InterestList.parse(String(repeating: e, count: 41))
        #expect(cut.interests == [forty])
        #expect(cut.interests[0].unicodeScalars.count == 80)
    }

    /// A cut that ends at a space does not leave it at the end.
    @Test func aCutEndingInASpaceIsTrimmed() {
        let text = String(repeating: "a", count: 79) + " bcd"
        #expect(InterestList.parse(text).interests == [String(repeating: "a", count: 79)])
    }

    /// One character of more than 80 scalars cannot be cut to fit: it is
    /// left out and Settings says it is too long, instead of the API
    /// refusing every search with it.
    @Test func anInterestNoCutCanFitIsLeftOutWithAMessage() {
        let tower = "e" + String(repeating: "\u{0301}", count: 80)
        #expect(tower.count == 1 && tower.unicodeScalars.count == 81)
        let parsed = InterestList.parse(tower + ", tide pools")
        #expect(parsed.interests == ["tide pools"])
        #expect(parsed.trim.tooLong == 1)
        #expect(parsed.trim.shortened == 0)
        #expect(parsed.trim.message == "One interest is too long to use and was left out.")
        #expect(InterestList.parse(tower + "," + tower).trim.message == "2 interests are too long to use and were left out.")
        // Exactly 80 scalars in one character fits.
        let eighty = "e" + String(repeating: "\u{0301}", count: 79)
        #expect(InterestList.parse(eighty).interests == [eighty])
    }

    /// Everything `parse` returns meets the API's rule, for a mix of scripts
    /// and emoji at every length up to well past the limit.
    @Test func everyParsedInterestFitsTheAPI() {
        let pieces = ["a", " ", "\u{1F1EF}\u{1F1F5}", "e\u{0301}", "\u{1F469}\u{1F3FD}\u{200D}\u{1F52C}", "漢", "\u{1F600}", "ß"]
        for length in 1...120 {
            let text = (0..<length).map { pieces[$0 % pieces.count] }.joined()
            for interest in InterestList.parse(text).interests {
                #expect(InterestList.fits(interest))
                #expect((1...80).contains(interest.unicodeScalars.count))
                #expect(interest.utf16.count <= 400)
                #expect(interest == interest.trimmingCharacters(in: .whitespaces))
            }
        }
    }

    /// Repeats do not use up the twenty.
    @Test func repeatsDoNotCountTowardTheLimit() {
        let text = (Array(repeating: "same", count: 30) + (1...20).map { "t\($0)" }).joined(separator: ",")
        let parsed = InterestList.parse(text)
        #expect(parsed.interests.count == 20)
        #expect(parsed.interests.first == "same")
        #expect(parsed.trim.dropped == 1)
    }
}

@Suite struct AIPreconditionTests {
    /// On the AI tier: signed in and an interest make it ready.
    @Test func needsASessionAndAnInterest() {
        #expect(AIPrecondition(subscription: aiTierAccess, session: .present, interests: ["x"]) == .ready)
        #expect(AIPrecondition(subscription: aiTierAccess, session: .present, interests: []) == .needsInterests)
        #expect(AIPrecondition(subscription: aiTierAccess, session: .absent, interests: ["x"]) == .signInNeeded)
        #expect(AIPrecondition(subscription: aiTierAccess, session: .absent, interests: []) == .signInNeeded)
        #expect(AIPrecondition.ready.message == nil)
        #expect(AIPrecondition.needsInterests.message?.contains("interest") == true)
        #expect(AIPrecondition.signInNeeded.message == "AI search needs you to sign in.")
        // Only the interests can be fixed right there; everything else locks the pill.
        #expect(!AIPrecondition.ready.locksToggle)
        #expect(!AIPrecondition.needsInterests.locksToggle)
        for locked in [AIPrecondition.signInNeeded, .sessionUnreadable, .subscriptionNeeded, .subscriptionNotActive, .subscriptionUnchecked, .aiTierNeeded] {
            #expect(locked.locksToggle)
        }
    }

    /// "Could not read the Keychain" is not "signed out": it never asks to
    /// sign in, whatever the interests.
    @Test func anUnreadableKeychainIsNotSignedOut() throws {
        #expect(AIPrecondition(subscription: aiTierAccess, session: .unknown, interests: ["x"]) == .sessionUnreadable)
        #expect(AIPrecondition(subscription: aiTierAccess, session: .unknown, interests: []) == .sessionUnreadable)
        let message = try #require(AIPrecondition.sessionUnreadable.message)
        #expect(!message.localizedCaseInsensitiveContains("sign in."))
    }

    /// No word about a key or a provider is left anywhere the person reads.
    @Test func noMessageMentionsAKeyOrAProvider() {
        var texts = [AIPrecondition.ready, .needsInterests, .signInNeeded, .sessionUnreadable, .subscriptionNeeded,
                     .subscriptionNotActive, .subscriptionUnchecked, .aiTierNeeded].compactMap(\.message)
        texts += AISearchProblem.all.map(\.message)
        texts += [AISharingNotice.line, AISharingNotice.title, AISharingNotice.message, AISharingNotice.confirm, AISharingNotice.decline]
        for text in texts {
            #expect(!text.localizedCaseInsensitiveContains("key"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("provider"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("billed"), "\(text)")
        }
    }

    /// The user's wording for the AI section (2026-11-27).
    @Test func theSharingLineIsTheUsersWording() {
        #expect(AISharingNotice.line == "AI search sends your interests to Anthropic's Claude.")
    }

    /// The one-time confirmation's message as the user approved it (2026-11-30).
    @Test func theConfirmationMessageIsTheUsersWording() {
        #expect(AISharingNotice.message == "AI search sends your interests to Anthropic's Claude, which searches the web for new articles on them. Your interests are kept in your Seasign account. Seasign asks you once.")
    }
}

@Suite struct SearchDayTests {
    private let newYork = TimeZone(identifier: "America/New_York")!
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!

    /// The server's day is the UTC day: the next one starts at UTC midnight.
    @Test func theNextSearchDayIsTheNextUTCDay() {
        let late = instant("2026-11-16T04:30:00Z")
        #expect(SearchDay.nextUTCDay(after: late) == instant("2026-11-17T00:00:00Z"))
        #expect(SearchDay.nextUTCDay(after: instant("2026-11-15T23:59:59Z")) == instant("2026-11-16T00:00:00Z"))
        #expect(SearchDay.secondsToNextUTCDay(after: instant("2026-11-15T23:59:59Z")) == 1)
        #expect(SearchDay.secondsToNextUTCDay(after: instant("2026-11-16T00:00:00Z")) == 86_400)
    }

    @Test func onlyIANANamesAreSent() {
        #expect(SearchDay.ianaName(newYork) == "America/New_York")
        #expect(SearchDay.ianaName(TimeZone(identifier: "UTC")!) == "UTC")
        #expect(SearchDay.ianaName(TimeZone(secondsFromGMT: -5 * 3600)!) == nil)
        #expect(SearchDay.ianaName(TimeZone(secondsFromGMT: 0)!) == "UTC")
    }

    /// The API refuses (400) a zone it does not know, which would refuse
    /// every search; a doubtful name is left out instead.
    @Test(arguments: [
        ("America/Chicago", "America/Chicago"),
        ("Asia/Tokyo", "Asia/Tokyo"),
        // Not in Foundation's list (it has Asia/Calcutta) but what phones
        // in India report, and an IANA name the API knows.
        ("Asia/Kolkata", "Asia/Kolkata"),
        ("America/Argentina/Buenos_Aires", "America/Argentina/Buenos_Aires"),
        ("GMT", "UTC"),
        ("Etc/UTC", "UTC"),
        ("UTC", "UTC"),
    ] as [(String, String?)])
    func knownNamesAreKept(identifier: String, expected: String?) {
        #expect(SearchDay.ianaName(identifier: identifier) == expected)
    }

    @Test(arguments: [
        "", "GMT-0500", "GMT+05:30", "+05:00", "EST", "CST", "PST",
        "Mars/Olympus_Mons", "America/chicago", "America/Not_A_Zone", "Asia/", "America", "America/Chicago ", " America/Chicago",
        "America/Chicago\u{0}", "Europe/Kyiv\u{200B}", "Amérique/Montréal",
        String(repeating: "A", count: 65),
    ])
    func doubtfulNamesAreLeftOut(identifier: String) {
        #expect(SearchDay.ianaName(identifier: identifier) == nil)
    }

    /// Whatever Foundation calls the phone's zone, what is sent is UTC or a
    /// known name within the API's 64 characters.
    @Test func everyKnownNameFitsTheAPI() {
        for identifier in TimeZone.knownTimeZoneIdentifiers {
            guard let name = SearchDay.ianaName(identifier: identifier) else { continue }
            #expect(name.utf16.count <= 64)
            #expect(name == "UTC" || TimeZone.knownTimeZoneIdentifiers.contains(name))
        }
    }
}

@Suite struct SearchGateTests {
    private let now = instant("2026-11-15T23:05:00Z")

    private func gate(
        mode: AIMode = .aiSearch,
        interests: [String] = ["tide pools"],
        isSearching: Bool = false,
        refusedByServer: Bool = false,
        heldAfterInvalidRequest: Bool = false,
        notBefore: Date? = nil
    ) -> SearchGate {
        SearchGate(
            subscription: aiTierAccess, session: .present, confirmed: true,
            mode: mode, interests: interests, isSearching: isSearching,
            refusedByServer: refusedByServer, heldAfterInvalidRequest: heldAfterInvalidRequest,
            notBefore: notBefore
        )
    }

    /// Automatic searches wait for the instant the server's answers gave;
    /// Search now does not.
    @Test func automaticSearchesWaitForNotBefore() {
        let until = now.addingTimeInterval(60)
        #expect(gate(notBefore: until).decide(.automatic, now: now) == .tooSoon(until: until))
        #expect(gate(notBefore: until).decide(.manual, now: now) == .send)
        #expect(gate(notBefore: until).decide(.automatic, now: until) == .send)
        #expect(gate(notBefore: now.addingTimeInterval(-1)).decide(.automatic, now: now) == .send)
    }

    @Test func myListModeNeverSends() {
        for trigger in [SearchGate.Trigger.automatic, .manual] {
            #expect(gate(mode: .myList).decide(trigger, now: now) == .myListMode)
        }
    }

    @Test func needsInterests() {
        #expect(gate(interests: []).decide(.manual, now: now) == .notReady(.needsInterests))
    }

    /// No cap or spacing on the phone any more: the server counts.
    @Test func thereIsNoCapOnThePhone() {
        for _ in 0..<30 {
            #expect(gate().decide(.manual, now: now) == .send)
            #expect(gate().decide(.automatic, now: now) == .send)
        }
    }

    @Test func aServerRefusalStopsAutomaticSearchesOnly() {
        #expect(gate(refusedByServer: true).decide(.automatic, now: now) == .refusedByServer)
        #expect(gate(refusedByServer: true).decide(.manual, now: now) == .send)
    }

    /// Task 238: after a 400, automatic searches wait for other interests;
    /// Search now does not.
    @Test func aHeldInvalidRequestStopsAutomaticSearchesOnly() {
        #expect(gate(heldAfterInvalidRequest: true).decide(.automatic, now: now) == .heldAfterInvalidRequest)
        #expect(gate(heldAfterInvalidRequest: true).decide(.manual, now: now) == .send)
    }

    @Test func oneSearchAtATime() {
        #expect(gate(isSearching: true).decide(.manual, now: now) == .alreadySearching)
    }
}

@Suite struct AISearchProblemTests {
    /// Every answer has its own fixed problem, except "signed out", which
    /// sent nothing and is said by the toggle.
    @Test func eachFailureHasItsProblem() {
        #expect(AISearchProblem(.signedOut) == nil)
        #expect(AISearchProblem(.sessionEnded) == .sessionEnded)
        #expect(AISearchProblem(.subscriptionRequired) == .subscriptionRequired)
        #expect(AISearchProblem(.aiPlanRequired) == .aiPlanRequired)
        #expect(AISearchProblem(.limitedByServer(retryAfter: 60)) == .limitedByServer)
        #expect(AISearchProblem(.dailyLimitReached(retryAfter: 60)) == .dailyLimitReached)
        #expect(AISearchProblem(.serviceUnavailable) == .serviceUnavailable)
    }

    /// Only the server's 403s turn AI off; 503 and 502 never read as a lapse.
    @Test func only403sTurnAIOff() {
        let off = SeasignAPI.DiscoverFailure.allCases.compactMap(AISearchProblem.init).filter(\.turnsAIOff)
        #expect(off == [.subscriptionRequired, .aiPlanRequired])
        #expect(!AISearchProblem.serviceUnavailable.message.localizedCaseInsensitiveContains("subscription"))
        #expect(!AISearchProblem.providerError.message.localizedCaseInsensitiveContains("subscription"))
    }

    /// Task 246 (the user's decision of 2026-11-30): since task 243 a search
    /// that reached Anthropic uses up the day, and the failed-search lines
    /// say so. A 503 is refused before the call and uses nothing.
    @Test func failedSearchLinesSayWhetherTheDayIsUsed() {
        #expect(AISearchProblem.providerError.message == "The search couldn't be completed. It counts as today's search.")
        #expect(AISearchProblem.internalError.message == "Seasign's server had a problem with the search. It may count as today's search.")
        #expect(AISearchProblem.timeout.message == "The search took too long. It counts as today's search.")
        #expect(AISearchProblem.serviceUnavailable.message == "AI search isn't available right now. Try again later.")
    }

    @Test func messagesAreFixedAndRoundTrip() {
        #expect(AISearchProblem.limitedByServer.message == "Too many searches from this network. Try again in a minute.")
        #expect(AISearchProblem.limitedByServer.rawValue == "server_rate_limited")
        #expect(AISearchProblem.subscriptionRequired.message == "AI search is off because your subscription isn't active.")
        for problem in AISearchProblem.all {
            #expect(!problem.message.isEmpty)
            #expect(AISearchProblem(rawValue: problem.rawValue) == problem)
        }
        #expect(Set(AISearchProblem.all.map(\.rawValue)).count == AISearchProblem.all.count)
        // What earlier builds stored reads as no problem.
        for old in ["invalid_key", "quota_exceeded", "key_unreadable", "count_not_saved", "rate_limited"] {
            #expect(AISearchProblem(rawValue: old) == nil)
        }
    }
}

@Suite struct AILabelTests {
    @Test func spokenLabelsSayAIFound() {
        #expect(AILabel.accessibility(title: "Tide pools", isAI: true) == "AI-found: Tide pools")
        #expect(AILabel.accessibility(title: "Tide pools", isAI: false) == "Tide pools")
        #expect(AILabel.foundBy(.openai) == "AI search · OpenAI")
        #expect(AILabel.foundBy(nil) == "AI search")
    }

    @Test func anInterestIsNeverTheSameChoiceAsACategoryOfTheSameName() {
        let site: CategoryChoice = "Space"
        let interest = CategoryChoice(name: "space", isAI: true)
        #expect(!site.matches(interest))
        #expect(interest.matches(CategoryChoice(name: "SPACE", isAI: true)))
        #expect(interest.label == "AI · space")
        #expect(CategoryChoice(name: "", isAI: true).label == "AI")
        let distinct = CategoryChoice.distinct([interest, "Sci", site, "sci", CategoryChoice(name: "Space", isAI: true)])
        #expect(distinct == ["Sci", "Space", interest])
        #expect(ArticleQuery(category: interest).matches(title: "t", source: "s", category: "Space", isAI: true))
        #expect(!ArticleQuery(category: interest).matches(title: "t", source: "s", category: "Space", isAI: false))
        #expect(!ArticleQuery(category: site).matches(title: "t", source: "s", category: "Space", isAI: true))
    }

    @Test func spellingsOfOneAddressMatch() {
        let key = ArticleLink.matchKey("https://www.Example.com/a/b/")
        #expect(ArticleLink.matchKey("https://example.com/a/b") == key)
        #expect(ArticleLink.matchKey("http://example.com/a/b#top") == key)
        #expect(ArticleLink.matchKey("https://example.com/a/b?id=2") != key)
        #expect(ArticleLink.matchKey("https://example.com/a/c") != key)
    }
}
