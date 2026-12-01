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
    private func pre(_ session: SessionStatus = .present, _ provider: AIKeyProvider? = .anthropic, _ key: KeyStatus = .saved, _ interests: [String] = ["x"]) -> AIPrecondition {
        AIPrecondition(session: session, provider: provider, key: key, interests: interests)
    }

    /// The sign-in first, then the provider, the key and the interests.
    @Test func theOrderIsSessionProviderKeyInterests() {
        #expect(pre() == .ready)
        #expect(pre(.absent) == .signInNeeded)
        #expect(pre(.absent, nil, .missing, []) == .signInNeeded)
        #expect(pre(.unknown) == .sessionUnreadable)
        #expect(pre(.present, nil) == .needsProvider)
        #expect(pre(.present, nil, .missing, []) == .needsProvider)
        #expect(pre(.present, .openai, .missing) == .needsKey)
        #expect(pre(.present, .openai, .saved, []) == .needsInterests)
        #expect(pre(.present, .openai, .missing, []) == .needsKeyAndInterests)
        #expect(pre(.present, .anthropic, .unknown) == .keyUnreadable)
        #expect(pre(.present, .anthropic, .unknown, []) == .keyUnreadable)
    }

    /// "Could not read the Keychain" is not "signed out" nor "no key".
    @Test func unreadableIsNotMissing() throws {
        let session = try #require(AIPrecondition.sessionUnreadable.message)
        #expect(!session.localizedCaseInsensitiveContains("sign in."))
        let key = try #require(AIPrecondition.keyUnreadable.message)
        #expect(!key.localizedCaseInsensitiveContains("add your"))
    }

    /// The wording: reused from before 2026-11-27 and from task 257, plus
    /// one new line for the provider.
    @Test func theMessages() {
        #expect(AIPrecondition.ready.message == nil)
        #expect(AIPrecondition.signInNeeded.message == "AI search needs you to sign in.")
        #expect(AIPrecondition.sessionUnreadable.message == "AI search waits until your sign-in can be read on this phone.")
        #expect(AIPrecondition.needsProvider.message == "Choose a provider and add your API key below to let AI search.")
        #expect(AIPrecondition.needsKey.message == "Add your API key below to let AI search.")
        #expect(AIPrecondition.needsInterests.message == "Add at least one interest below to let AI search.")
        #expect(AIPrecondition.needsKeyAndInterests.message == "Add your API key and at least one interest below to let AI search.")
        #expect(AIPrecondition.keyUnreadable.message == "AI search waits until your saved key can be read.")
    }

    /// No wording of the subscription era or of Seasign's own key is left.
    @Test func noMessageMentionsASubscriptionOrADailyLimit() {
        var texts = [AIPrecondition.ready, .signInNeeded, .sessionUnreadable, .needsProvider, .needsKey, .needsInterests, .needsKeyAndInterests, .keyUnreadable].compactMap(\.message)
        texts += AISearchProblem.all.map(\.message)
        for provider in AIKeyProvider.allCases {
            texts += [AISharingNotice.line(provider), AISharingNotice.title(provider), AISharingNotice.message(provider)]
        }
        texts += [AISharingNotice.line(nil), AISharingNotice.confirm, AISharingNotice.decline]
        texts += [AISetUpHereNotice.chooseProvider, AISetUpHereNotice.addKey, AISetUpHereNotice.confirm]
        for text in texts {
            #expect(!text.localizedCaseInsensitiveContains("subscription"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("plan"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("once a day"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("today's search"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("Claude"), "\(text)")
        }
    }

    /// The sharing line and the confirmation name the chosen provider.
    @Test func theNoticeNamesTheProvider() {
        #expect(AISharingNotice.line(.anthropic) == "AI search sends your interests to Anthropic.")
        #expect(AISharingNotice.line(.openai) == "AI search sends your interests to OpenAI.")
        #expect(AISharingNotice.line(nil) == "AI search sends your interests to the provider you choose.")
        #expect(AISharingNotice.title(.openai) == "Send your interests to OpenAI?")
        #expect(AISharingNotice.message(.openai) == "AI search sends your interests to OpenAI, which searches the web for new articles on them, using your own API key. Your interests are kept in your Seasign account. Seasign asks you once for each provider.")
        #expect(AISharingNotice.message(.anthropic).contains("Anthropic"))
        #expect(!AISharingNotice.message(.anthropic).contains("OpenAI"))
        #expect(AISharingNotice.confirm == "Turn on AI search")
        #expect(AISharingNotice.decline == "Not now")
    }
}

@Suite struct AIKeyProviderTests {
    /// The choice offers exactly Anthropic and OpenAI.
    @Test func exactlyTwoProviders() {
        #expect(AIKeyProvider.allCases == [.anthropic, .openai])
        #expect(AIKeyProvider.allCases.map(\.displayName) == ["Anthropic", "OpenAI"])
        #expect(AIKeyProvider.allCases.map(\.payload.rawValue) == ["anthropic", "openai"])
        #expect(AIKeyProvider.allCases.map(\.provider) == [.anthropic, .openai])
    }

    /// A provider stored by a build before 2026-11-27 that can no longer be
    /// chosen reads as no choice made, as does nothing stored.
    @Test(arguments: ["gemini", "perplexity", "", "Anthropic", "OPENAI", "claude"])
    func anOldOrUnknownStoredValueIsNoChoice(stored: String) {
        #expect(AIKeyProvider(stored: stored) == nil)
    }

    @Test func storedChoicesRead() {
        #expect(AIKeyProvider(stored: nil) == nil)
        #expect(AIKeyProvider(stored: "anthropic") == .anthropic)
        #expect(AIKeyProvider(stored: "openai") == .openai)
    }

    /// Items found earlier by Gemini or Perplexity keep their "Found by" line.
    @Test func oldItemsKeepTheirProvider() {
        #expect(AILabel.foundBy(AIProvider(rawValue: "gemini")) == "AI search · Google Gemini")
        #expect(AILabel.foundBy(AIProvider(rawValue: "perplexity")) == "AI search · Perplexity")
    }
}

@Suite struct AISetUpHereNoticeTests {
    /// The line shows only when Let AI Search is stored with an interest and
    /// what is missing is this phone's own: the provider, the key, or the
    /// confirmation.
    @Test func theLineSaysWhatToDoHere() {
        func line(_ precondition: AIPrecondition, mode: AIMode = .aiSearch, interests: [String] = ["x"], confirmed: Bool = false) -> String? {
            AISetUpHereNotice.line(storedMode: mode, interests: interests, confirmed: confirmed, precondition: precondition)
        }
        #expect(line(.needsProvider) == "To use Let AI Search on this iPhone, choose a provider and add your API key below.")
        #expect(line(.needsKey) == "To use Let AI Search on this iPhone, add your API key below.")
        #expect(line(.ready) == "Turn on Let AI Search on this iPhone to use it here.")
        #expect(line(.ready, confirmed: true) == nil)
        #expect(line(.needsKey, confirmed: true) == AISetUpHereNotice.addKey)
        // Other reasons keep their own line.
        for other in [AIPrecondition.signInNeeded, .sessionUnreadable, .keyUnreadable, .needsInterests, .needsKeyAndInterests] {
            #expect(line(other) == nil)
        }
        // Use My List stored, or no interest: no line.
        #expect(line(.needsKey, mode: .myList) == nil)
        #expect(line(.needsProvider, interests: []) == nil)
    }
}

@Suite struct DailyCapTests {
    @Test func theCapIsOneToTwentyAndThreeByDefault() {
        #expect(DailyCap.clamp(nil) == 3)
        #expect(DailyCap.clamp(0) == 1)
        #expect(DailyCap.clamp(-4) == 1)
        #expect(DailyCap.clamp(21) == 20)
        #expect(DailyCap.clamp(7) == 7)
        #expect(DailyCap.range == 1...20)
    }

    /// At least 24 h / cap apart, never closer than the feed's refresh.
    @Test func automaticSearchesAreSpreadThroughTheDay() {
        #expect(DailyCap.spacing(cap: 3) == 8 * 3600)
        #expect(DailyCap.spacing(cap: 1) == 86_400)
        #expect(DailyCap.spacing(cap: 20) == 86_400 / 20)
        #expect(DailyCap.spacing(cap: 1000) == 86_400 / 20)
        #expect(DailyCap.spacing(cap: 20) >= FeedModel.refreshInterval)
    }

    @Test func theUsageLine() {
        #expect(DailyCap.usage(used: 2, cap: 3) == "2 of 3 searches used today")
        #expect(DailyCap.usage(used: 0, cap: 1) == "0 of 1 search used today")
    }
}

@Suite struct SearchDayTests {
    private let newYork = TimeZone(identifier: "America/New_York")!
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!

    /// Searches are counted on the local day of the zone given.
    @Test func theDayFollowsTheZone() {
        let late = instant("2026-11-16T04:30:00Z")
        #expect(SearchDay.key(late, timeZone: newYork) == "2026-11-15")
        #expect(SearchDay.key(late, timeZone: tokyo) == "2026-11-16")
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
        session: SessionStatus = .present,
        provider: AIKeyProvider? = .anthropic,
        key: KeyStatus = .saved,
        confirmed: Bool = true,
        mode: AIMode = .aiSearch,
        interests: [String] = ["tide pools"],
        cap: Int = 3,
        usedToday: Int = 0,
        lastSentAt: Date? = nil,
        keyRefused: Bool = false,
        isSearching: Bool = false,
        heldAfterInvalidRequest: Bool = false,
        notBefore: Date? = nil
    ) -> SearchGate {
        SearchGate(
            session: session, provider: provider, key: key, confirmed: confirmed,
            mode: mode, interests: interests, cap: cap, usedToday: usedToday, lastSentAt: lastSentAt,
            keyRefused: keyRefused, isSearching: isSearching,
            heldAfterInvalidRequest: heldAfterInvalidRequest, notBefore: notBefore
        )
    }

    /// THE HARD RULE: no session, no provider, no key or no confirmation for
    /// it, and nothing is sent, by either trigger, whatever else holds.
    @Test func theHardRuleComesFirst() {
        let refused = [
            gate(session: .absent), gate(session: .unknown),
            gate(provider: nil), gate(key: .missing), gate(key: .unknown), gate(confirmed: false),
        ]
        for candidate in refused {
            for trigger in [SearchGate.Trigger.automatic, .manual] {
                #expect(candidate.decide(trigger, now: now) == .notAllowed)
            }
        }
        #expect(gate().decide(.manual, now: now) == .send)
        #expect(gate().decide(.automatic, now: now) == .send)
        #expect(AIRule.maySend(session: .present, provider: .openai, key: .saved, confirmed: true))
        for (session, provider, key, confirmed) in [
            (SessionStatus.absent, AIKeyProvider?.some(.openai), KeyStatus.saved, true),
            (.present, nil, .saved, true), (.present, .openai, .missing, true), (.present, .openai, .saved, false),
        ] {
            #expect(!AIRule.maySend(session: session, provider: provider, key: key, confirmed: confirmed))
        }
    }

    @Test func myListModeNeverSends() {
        for trigger in [SearchGate.Trigger.automatic, .manual] {
            #expect(gate(mode: .myList).decide(trigger, now: now) == .myListMode)
        }
    }

    @Test func needsInterests() {
        #expect(gate(interests: []).decide(.manual, now: now) == .notReady(.needsInterests))
    }

    /// The cap stops both triggers.
    @Test func theCapStopsEverySearch() {
        #expect(gate(cap: 3, usedToday: 3).decide(.manual, now: now) == .capReached)
        #expect(gate(cap: 3, usedToday: 3).decide(.automatic, now: now) == .capReached)
        #expect(gate(cap: 3, usedToday: 2).decide(.manual, now: now) == .send)
        #expect(gate(cap: 1, usedToday: 1).decide(.manual, now: now) == .capReached)
    }

    /// Automatic searches wait for the spacing and for `notBefore`; Search
    /// now waits for neither.
    @Test func automaticSearchesWaitForTheSpacingAndTheWaits() {
        let sent = now.addingTimeInterval(-3600)
        let spaced = sent.addingTimeInterval(DailyCap.spacing(cap: 3))
        #expect(gate(lastSentAt: sent).decide(.automatic, now: now) == .tooSoon(until: spaced))
        #expect(gate(lastSentAt: sent).decide(.manual, now: now) == .send)
        #expect(gate(lastSentAt: sent).decide(.automatic, now: spaced) == .send)
        let until = now.addingTimeInterval(60)
        #expect(gate(notBefore: until).decide(.automatic, now: now) == .tooSoon(until: until))
        #expect(gate(notBefore: until).decide(.manual, now: now) == .send)
        #expect(gate(notBefore: now.addingTimeInterval(-1)).decide(.automatic, now: now) == .send)
        // The later of the two.
        let far = spaced.addingTimeInterval(600)
        #expect(gate(lastSentAt: sent, notBefore: far).decide(.automatic, now: now) == .tooSoon(until: far))
        // A clock set back past the last search is too soon too.
        #expect(gate(lastSentAt: now.addingTimeInterval(3600)).decide(.automatic, now: now) != .send)
    }

    @Test func aRefusedKeyStopsAutomaticSearchesOnly() {
        #expect(gate(keyRefused: true).decide(.automatic, now: now) == .stoppedAfterInvalidKey)
        #expect(gate(keyRefused: true).decide(.manual, now: now) == .send)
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
    @Test func eachFailureHasItsProblem() {
        #expect(AISearchProblem(.invalidRequest) == .invalidRequest)
        #expect(AISearchProblem(.invalidKey) == .invalidKey)
        #expect(AISearchProblem(.quotaExceeded) == .quotaExceeded)
        #expect(AISearchProblem(.rateLimited) == .rateLimited)
        #expect(AISearchProblem(.limitedByServer(retryAfter: 60)) == .limitedByServer)
        #expect(AISearchProblem(.providerError) == .providerError)
        #expect(AISearchProblem(.timeout) == .timeout)
        #expect(AISearchProblem(.internalError) == .internalError)
        #expect(AISearchProblem(.unavailable) == .unavailable)
    }

    /// Only answers that prove the provider was never called give the
    /// search back; only the refused key stops automatic searches.
    @Test func refundsAndStops() {
        let refunded = AISearchProblem.all.filter(\.refundsSearch)
        #expect(refunded == [.invalidRequest, .invalidKey, .limitedByServer])
        #expect(AISearchProblem.all.filter(\.stopsAutomaticSearch) == [.invalidKey])
        #expect(AISearchProblem.all.filter(\.waitsToRetry) == [.quotaExceeded, .rateLimited, .providerError, .timeout, .internalError, .unavailable])
    }

    /// The wording of the builds before 2026-11-27.
    @Test func theMessagesAreTheOldOnes() {
        #expect(AISearchProblem.invalidKey.message == "That key was refused by the provider. Check the key and the provider.")
        #expect(AISearchProblem.quotaExceeded.message == "Your provider account is out of credit.")
        #expect(AISearchProblem.rateLimited.message == "Your provider is limiting searches right now. Try again later.")
        #expect(AISearchProblem.limitedByServer.message == "Too many searches from this network. Try again in a minute.")
        #expect(AISearchProblem.providerError.message == "The provider couldn't run the search. Try again later.")
        #expect(AISearchProblem.timeout.message == "The provider took too long to answer. The search may still be billed.")
        #expect(AISearchProblem.internalError.message == "Seasign's server had a problem with the search. Try again later.")
    }

    @Test func messagesAreFixedAndRoundTrip() {
        #expect(AISearchProblem.limitedByServer.rawValue == "server_rate_limited")
        for problem in AISearchProblem.all {
            #expect(!problem.message.isEmpty)
            #expect(AISearchProblem(rawValue: problem.rawValue) == problem)
        }
        #expect(Set(AISearchProblem.all.map(\.rawValue)).count == AISearchProblem.all.count)
        // What the builds of 2026-11-27 to 2026-12-01 stored reads as no problem.
        for old in ["subscription_required", "ai_plan_required", "daily_limit_reached", "session_ended", "service_unavailable"] {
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
