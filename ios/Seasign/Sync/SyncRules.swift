import CryptoKit
import Foundation

// The pure rules sync shares with the server (task 237; the server's side is
// `api/src/lib/sync-ids.ts` and `api/src/routes/sync.ts`, task 222 and 233).
// Nothing here touches a store or the network.

/// The synced collections, by the server's names (Listen links since task
/// 252).
enum SyncTable: String, CaseIterable, Sendable, Codable {
    case calendarLinks
    case sites
    case savedItems
    case listItems
    case listenLinks

    /// The server's live-row limit per account (`SYNC_TABLES` in
    /// `api/src/lib/sync-store.ts`); past it a new row is `limit_reached`.
    var serverCap: Int {
        switch self {
        case .calendarLinks: 10
        case .sites: 50
        case .savedItems: 1000
        case .listItems: 500
        case .listenLinks: 20
        }
    }

    /// The order a sync cycle takes them in.
    static let cycleOrder: [SyncTable] = [.calendarLinks, .sites, .savedItems, .listItems, .listenLinks]
}

/// Row IDs for sync (`api/src/lib/sync-ids.ts`).
///
/// A site's ID is the UUIDv5 (RFC 9562, SHA-1) of its page address exactly
/// as stored; a saved article's is the UUIDv5 of its link; both in
/// `namespace`, so one page or article on two phones is one row; a Listen
/// link's is the UUIDv5 of its canonical form (task 249). Calendar
/// links and list items take any UUID; the two starter list items have fixed
/// ones. The server compares IDs in lower case.
enum SyncIDs {
    /// `SYNC_ID_NAMESPACE`. Fixed for good.
    static let namespace = UUID(uuidString: "30e52bf9-b327-4203-8d86-34699adc1d77")!

    /// The starter list items' fixed IDs (`STARTER_LIST_ITEM_IDS`).
    static let goOutside = UUID(uuidString: "bf5c04cb-06dd-55d8-9ea4-8d5a5d696974")!
    static let concertTickets = UUID(uuidString: "91928e8f-224c-5416-8417-78246ee4e83f")!

    /// The UUIDv5 of `name` (its UTF-8 bytes) in `namespace`.
    static func v5(_ name: String, namespace: UUID = SyncIDs.namespace) -> UUID {
        var input = Data()
        withUnsafeBytes(of: namespace.uuid) { input.append(contentsOf: $0) }
        input.append(contentsOf: Array(name.utf8))
        var bytes = Array(Insecure.SHA1.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// A followed site's ID: the UUIDv5 of its page address.
    static func site(url: String) -> UUID { v5(url) }

    /// A saved article's ID: the UUIDv5 of its link.
    static func saved(link: String) -> UUID { v5(link) }

    /// A Listen link's ID: the UUIDv5 of its canonical form, bare.
    static func listen(canonical: String) -> UUID { v5(canonical) }

    /// How an ID travels: lower case.
    static func wire(_ id: UUID) -> String { id.uuidString.lowercased() }
}

/// Times as the server takes them: whole Unix milliseconds.
enum SyncTime {
    /// `STARTER_UPDATED_AT`: the time of a starter row (or setting) the
    /// person has not touched, and the earliest the server accepts. Any real
    /// change on any phone is later and wins.
    static let starter = 1_600_000_000_000
    /// The latest the server accepts (`1e13 - 1`).
    static let latest = 9_999_999_999_999

    /// `date` in whole milliseconds, rounded to the nearest, so a time
    /// read back from `date(ms)` gives the same number again.
    static func ms(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 * 1000).rounded())
    }

    static func date(_ ms: Int) -> Date {
        Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    /// Held to what the server accepts for `updatedAt` and the other times.
    static func clamped(_ ms: Int) -> Int {
        min(max(ms, starter), latest)
    }
}

/// The server's field caps, in UTF-16 code units (task 233).
enum SyncCaps {
    static let address = 2048
    static let calendarName = 200
    static let siteTitle = 240
    static let siteCategory = 100
    static let savedTitle = 600
    static let savedSource = 240
    static let savedExcerpt = 4000
    static let savedCategory = 200
    static let savedNotes = 4000
    static let savedInterest = 200
    static let listTitle = 1000
    /// The interests setting (`INTERESTS_MAX_UTF16`, task 244).
    static let aiInterests = 8000
    /// A Listen link's name (task 249): third-party text, trimmed in the
    /// pushed copy like a site's title.
    static let listenName = 240
    /// A Listen link's canonical form.
    static let listenCanonical = 2048
}

/// A Listen link's kind and canonical form as the server takes them
/// (`listenLinkFits` and `LISTEN_CANONICAL` in `api/src/routes/sync.ts`, task
/// 249). Only the cheap shape is checked here: a channel ID, a playlist ID,
/// or an https address with nothing hidden; whether a podcast's host is one
/// the server reads (public, no port, not YouTube's) is the server's to say,
/// and a push it refuses is held by the engine (400: never sent again
/// unchanged), not looped.
enum SyncListenShape {
    static func fits(kind: String, canonical: String, opensIn: String?) -> Bool {
        guard canonical.utf16.count >= 1, canonical.utf16.count <= SyncCaps.listenCanonical else { return false }
        switch kind {
        case "youtube_channel":
            return opensIn == nil && canonical.wholeMatch(of: /UC[A-Za-z0-9_-]{22}/) != nil
        case "youtube_playlist":
            guard opensIn == nil || opensIn == "youtube" || opensIn == "youtube_music" else { return false }
            return !canonical.hasPrefix("UC") && canonical.wholeMatch(of: /[A-Za-z0-9_-]{2,64}/) != nil
        case "podcast":
            guard opensIn == nil, canonical.lowercased().hasPrefix("https://"), canonical.unicodeScalars.count > 8 else { return false }
            // `[^\s\u0000-\u001f\u007f-\u009f]+` after the scheme, and the
            // address rule every synced address passes.
            let hidden = canonical.unicodeScalars.contains {
                $0.properties.isWhitespace || $0.value <= 0x1F || (0x7F...0x9F).contains($0.value)
            }
            return !hidden && SyncAddress.isWebAddress(canonical)
        default:
            return false
        }
    }
}

/// Synced text by the server's hidden-character rule (`hasNoHiddenCharacters`
/// in `api/src/routes/sync.ts`), ported scalar by scalar:
///
/// 1. a subdivision flag (U+1F3F4, 1 to 6 tag digits or lower-case tag
///    letters, U+E007F) counts as its U+1F3F4 alone;
/// 2. U+200C and U+200D are allowed directly after a letter or a mark, or
///    directly between two characters that are neither Cc, Cf, Cs, Z nor
///    JavaScript white space, each joiner judged by the text as it is;
/// 3. tab, line feed and carriage return are allowed, and so are the
///    direction marks LRM, RLM and ALM (U+200E, U+200F, U+061C; task 235,
///    `api/src/lib/hidden-characters.ts`, in text fields, never addresses),
///    which still count as format characters beside a joiner (rule 2);
/// 4. anything else in Cc, Cf, Cs, Zl or Zp is refused.
///
/// Swift strings hold no lone surrogates, so Cs never occurs here.
enum SyncText {
    private static let joiners: Set<UInt32> = [0x200C, 0x200D]
    private static let kept: Set<UInt32> = [0x09, 0x0A, 0x0D]
    /// LRM, RLM, ALM (task 241 item (e), the vectors of task 235).
    private static let directionMarks: Set<UInt32> = [0x200E, 0x200F, 0x061C]
    /// JavaScript's `\s` beyond the Z category and the C0 controls.
    private static let jsSpace: Set<UInt32> = [
        0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF,
    ]

    /// True when the server's rule takes `text`.
    static func isClean(_ text: String) -> Bool {
        hiddenIndices(Array(text.unicodeScalars)).isEmpty
    }

    /// `text` with every scalar the rule refuses taken out, again until
    /// nothing is left to take (taking one out can leave a joiner with
    /// nothing allowed before it).
    static func clean(_ text: String) -> String {
        var scalars = Array(text.unicodeScalars)
        // Other characters first, then joiners: a joiner refused only
        // because of a character taken out may be fine once it is gone.
        while true {
            let bad = hiddenIndices(scalars)
            if bad.isEmpty { break }
            let others = bad.filter { !joiners.contains(scalars[$0].value) }
            let taken = others.isEmpty ? bad : others
            scalars = scalars.enumerated().filter { !taken.contains($0.offset) }.map(\.element)
        }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars)
        return String(out)
    }

    /// The longest start of `text` of at most `maxUnits` UTF-16 units that
    /// ends on a character boundary (never half an emoji or cluster). Used
    /// only where the person types (the notes editor's limit); sync never
    /// cuts stored text.
    static func clip(_ text: String, maxUnits: Int) -> String {
        guard text.utf16.count > maxUnits else { return text }
        var units = 0
        var end = text.startIndex
        for character in text {
            let size = character.utf16.count
            if units + size > maxUnits { break }
            units += size
            end = text.index(after: end)
        }
        return String(text[..<end])
    }

    /// The indices of the scalars the rule refuses.
    static func hiddenIndices(_ scalars: [Unicode.Scalar]) -> Set<Int> {
        // Step 1: flags count as their black flag; their tags are fine.
        var judged: [(scalar: Unicode.Scalar, index: Int)] = []
        var i = 0
        while i < scalars.count {
            if scalars[i].value == 0x1F3F4 {
                var run = 0
                while i + 1 + run < scalars.count, isFlagTag(scalars[i + 1 + run]) { run += 1 }
                let end = i + 1 + run
                if (1...6).contains(run), end < scalars.count, scalars[end].value == 0xE007F {
                    judged.append((scalars[i], i))
                    i = end + 1
                    continue
                }
            }
            judged.append((scalars[i], i))
            i += 1
        }
        var bad = Set<Int>()
        for (position, entry) in judged.enumerated() {
            let value = entry.scalar.value
            if joiners.contains(value) {
                let before = position > 0 ? judged[position - 1].scalar : nil
                let after = position + 1 < judged.count ? judged[position + 1].scalar : nil
                if let before, isLetterOrMark(before) { continue }
                if let before, let after, !isExcludedNeighbour(before), !isExcludedNeighbour(after) { continue }
                bad.insert(entry.index)
                continue
            }
            if kept.contains(value) || directionMarks.contains(value) { continue }
            if isHidden(entry.scalar) { bad.insert(entry.index) }
        }
        return bad
    }

    private static func isFlagTag(_ scalar: Unicode.Scalar) -> Bool {
        (0xE0030...0xE0039).contains(scalar.value) || (0xE0061...0xE007A).contains(scalar.value)
    }

    private static func isLetterOrMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark:
            true
        default:
            false
        }
    }

    /// Cc, Cf, Cs, Z, or JavaScript white space.
    private static func isExcludedNeighbour(_ scalar: Unicode.Scalar) -> Bool {
        if jsSpace.contains(scalar.value) { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .spaceSeparator, .lineSeparator, .paragraphSeparator:
            return true
        default:
            return false
        }
    }

    /// Cc, Cf, Cs, Zl, Zp.
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .lineSeparator, .paragraphSeparator:
            true
        default:
            false
        }
    }
}

/// Addresses as the server takes them (`isCleanAddress` and the address
/// patterns in `api/src/routes/sync.ts`). Never altered: an address that
/// does not pass stays on this phone.
enum SyncAddress {
    /// A followed site's page or feed, or a saved article's link: http(s).
    static func isWebAddress(_ text: String) -> Bool {
        passes(text, schemes: ["http://", "https://"])
    }

    /// A calendar link as pasted: https, http or webcal.
    static func isCalendarAddress(_ text: String) -> Bool {
        passes(text, schemes: ["http://", "https://", "webcal://"])
    }

    private static func passes(_ text: String, schemes: [String]) -> Bool {
        let count = text.utf16.count
        guard count >= 1, count <= SyncCaps.address else { return false }
        let lower = text.lowercased()
        guard let scheme = schemes.first(where: { lower.hasPrefix($0) }) else { return false }
        let rest = text.unicodeScalars.dropFirst(scheme.unicodeScalars.count)
        guard !rest.isEmpty else { return false }
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .spaceSeparator, .lineSeparator, .paragraphSeparator:
                return false
            default:
                // JavaScript's `\s` in the pattern (U+FEFF is Cf, above).
                if scalar.value == 0x85 || (0x7F...0x9F).contains(scalar.value) { return false }
            }
        }
        return true
    }
}
