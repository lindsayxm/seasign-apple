import Foundation
import Testing

@testable import Seasign

/// A Devanagari conjunct: one character, three UTF-16 units.
private let conjunct = "\u{0915}\u{094D}\u{0937}"
private let family = "\u{1F469}\u{200D}\u{1F469}\u{200D}\u{1F467}"

/// Task 240: the notes editor (`SavedModel.fittedNotes`) after the fourth
/// review of task 237. An insertion at the cap never splits an old
/// character, refusing a long paste is quick, and a deletion is always
/// taken, even one that raises the character count. The task 237
/// invariant holds throughout: the editor never shortens text the person
/// did not delete, and trims added text only at whole characters.
@Suite struct NotesEditorTests {
    // MARK: An insertion never splits an old character

    /// The reviewer's probe: "क" and a return typed before an old "क्ष"
    /// at the cap. The common scalar prefix runs into the old conjunct
    /// ("क" matches its first scalar), so the insertion was placed inside
    /// it and the old conjunct lost its "क".
    @Test func anInsertionBeforeAnOldConjunctKeepsTheConjunctWhole() {
        let filler = String(repeating: conjunct, count: 1331) + "xyz"
        let previous = filler + conjunct
        #expect(previous.utf16.count == 3999)
        let typed = filler + "\u{0915}\n" + conjunct
        let kept = SavedModel.fittedNotes(typed, previous: previous)
        #expect(Array(kept).last.map(String.init) == conjunct)
        #expect(kept == filler + "\u{0915}" + conjunct)
    }

    /// The same with a decomposed accent: "e" and a return typed before an
    /// old decomposed "é".
    @Test func anInsertionBeforeAnOldAccentKeepsTheAccentOnItsLetter() {
        let filler = String(repeating: conjunct, count: 1331) + "xyz"
        let previous = filler + "e\u{301}" + "B"
        #expect(previous.utf16.count == 3999)
        let typed = filler + "e\n" + "e\u{301}" + "B"
        let kept = SavedModel.fittedNotes(typed, previous: previous)
        #expect(Array(kept).suffix(2).map(String.init) == ["e\u{301}", "B"])
        #expect(kept == filler + "e" + "e\u{301}" + "B")
    }

    /// An insertion whose first scalar is the old conjunct's last one,
    /// typed after it: placed after the conjunct, and trimmed there.
    @Test func anInsertionAfterAnOldConjunctIsTrimmedAfterIt() {
        let filler = String(repeating: conjunct, count: 1331) + "xy"
        let previous = filler + conjunct + "B"
        #expect(previous.utf16.count == 3999)
        // "ष" typed after the old conjunct, before "B": one unit left.
        let typed = filler + conjunct + "\u{0937}" + "B"
        let kept = SavedModel.fittedNotes(typed, previous: previous)
        #expect(kept == typed)
        // Two units typed with one left: none fits whole, nothing is cut.
        let two = filler + conjunct + "\n\u{0937}" + "B"
        #expect(SavedModel.fittedNotes(two, previous: previous) == filler + conjunct + "\n" + "B")
    }

    // MARK: A deletion is always taken

    /// The reviewer's probe: deleting one joiner of a family emoji, or one
    /// virama of a conjunct, in an over-cap note raises the character count
    /// (one character becomes two). It is still a deletion: taken.
    @Test func aDeletionThatRaisesTheCharacterCountIsTaken() {
        let previous = String(repeating: "a", count: 2100) + family
        let typed = String(repeating: "a", count: 2100) + "\u{1F469}\u{1F469}\u{200D}\u{1F467}"
        #expect(typed.count == previous.count + 1)
        #expect(SavedModel.fittedNotes(typed, previous: previous) == typed)
        let deva = String(repeating: conjunct, count: 1800)
        let withoutVirama = "\u{0915}\u{0937}" + String(repeating: conjunct, count: 1799)
        #expect(withoutVirama.count == deva.count + 1)
        #expect(SavedModel.fittedNotes(withoutVirama, previous: deva) == withoutVirama)
        // A note at the character cap: a joiner deleted takes it past.
        let full = String(repeating: "a", count: 1999) + family
        let split = String(repeating: "a", count: 1999) + "\u{1F469}" + "\u{1F469}\u{200D}\u{1F467}"
        #expect(SavedModel.fittedNotes(split, previous: full) == split)
    }

    /// Text that lost scalars in two places is not one deletion: an
    /// over-cap note that would grow by it stays as it was.
    @Test func twoChangesThatGrowAFullNoteAreStillRefused() {
        let previous = family + String(repeating: "a", count: 2100) + family
        let typed = "\u{1F469}\u{1F469}\u{200D}\u{1F467}" + String(repeating: "a", count: 2100) + "\u{1F469}\u{1F469}\u{200D}\u{1F467}x"
        #expect(SavedModel.fittedNotes(typed, previous: previous) == previous)
    }

    // MARK: Refusing a long paste is quick

    /// The reviewer's probe: a 6,000-character paste whose first character
    /// joins the old text is refused whole. It took about 0.3 s on the main
    /// actor (each shorter cut was rebuilt and compared in full); the seams
    /// are now checked on their own.
    @Test func refusingALongPasteIsQuick() {
        let previous = "e"
        let typed = "e\u{301}" + String(repeating: "abcd", count: 1500)
        let start = ContinuousClock.now
        let kept = SavedModel.fittedNotes(typed, previous: previous)
        let took = ContinuousClock.now - start
        #expect(kept == previous)
        #expect(took < .milliseconds(60), "took \(took)")
    }

    /// A paste before an old lone accent (one that follows a line break):
    /// every cut would put a letter under the accent, so none is taken,
    /// and walking down through the cuts is quick too.
    @Test func aLongPasteThatJoinsTheTextAfterItIsRefusedQuickly() {
        let previous = String(repeating: "a", count: 10) + "\n\u{301}B"
        #expect(previous.count == 13)
        let typed = String(repeating: "a", count: 10) + "\n" + String(repeating: "abcd", count: 1500) + "\u{301}B"
        let start = ContinuousClock.now
        let kept = SavedModel.fittedNotes(typed, previous: previous)
        let took = ContinuousClock.now - start
        #expect(kept == previous)
        #expect(took < .milliseconds(60), "took \(took)")
    }

    // MARK: The same answers as before where nothing was split

    /// Seeded random insertions at the cap, placed so that the old scalar
    /// comparison already found them at a character boundary: the faster
    /// seam check gives exactly what the full comparison
    /// (`fittedNotesBefore240`, the task 237 code) gave. 400 rounds: the
    /// old code is slow enough to make more cost seconds.
    @Test func seamChecksAgreeWithTheFullComparison() {
        var rng = NotesSeededGenerator(seed: 240)
        var compared = 0
        var trimmed = 0
        for round in 0..<400 {
            let filler = round.isMultiple(of: 2)
                ? String(repeating: conjunct, count: 1326)
                : String(repeating: "a", count: 1990)
            let tail = randomText(Int.random(in: 0...6, using: &rng), using: &rng)
            let previous = filler + tail
            // A boundary between the old text's characters near its end
            // (the tail's own boundaries are not always the note's: a
            // mark at its start joins the filler's last letter).
            var boundaries: [Int] = []
            var offset = 0
            for character in previous {
                offset += character.unicodeScalars.count
                if offset >= filler.unicodeScalars.count - 6 { boundaries.append(offset) }
            }
            let at = boundaries[Int.random(in: 0..<boundaries.count, using: &rng)]
            let old = Array(previous.unicodeScalars)
            let added = Array(randomText(Int.random(in: 1...14, using: &rng), using: &rng).unicodeScalars)
            // Only cases the old comparison placed where they were typed.
            guard at == old.count || added.first != old[at],
                  at == 0 || added.last != old[at - 1] else { continue }
            var typedScalars = String.UnicodeScalarView()
            typedScalars.append(contentsOf: old[..<at])
            typedScalars.append(contentsOf: added)
            typedScalars.append(contentsOf: old[at...])
            let typed = String(typedScalars)
            let now = SavedModel.fittedNotes(typed, previous: previous)
            let before = fittedNotesBefore240(typed, previous: previous)
            #expect(now == before, "round \(round): \(scalars(typed)) after \(scalars(previous))")
            compared += 1
            if now != typed, now != previous { trimmed += 1 }
        }
        // The cases cover trims, not only whole takes and refusals.
        #expect(compared > 300)
        #expect(trimmed > 10)
    }

    /// Seeded random edits at the cap of every kind (insertions anywhere,
    /// deletions, replacements): the result is the typed text, the old text
    /// unchanged, or the old text with whole added characters at one
    /// character boundary, none joined to the old ones.
    @Test func everyResultKeepsTheOldTextWhole() {
        var rng = NotesSeededGenerator(seed: 2401)
        for round in 0..<1500 {
            let filler = round.isMultiple(of: 2)
                ? String(repeating: conjunct, count: 1326)
                : String(repeating: "a", count: 1990)
            let previous = filler + randomText(Int.random(in: 0...6, using: &rng), using: &rng)
            var scalarsOfTyped = Array(previous.unicodeScalars)
            let start = Int.random(in: (filler.unicodeScalars.count - 1)...scalarsOfTyped.count, using: &rng)
            let removed = Int.random(in: 0...2, using: &rng)
            scalarsOfTyped.removeSubrange(start..<min(scalarsOfTyped.count, start + removed))
            scalarsOfTyped.insert(contentsOf: randomText(Int.random(in: 0...14, using: &rng), using: &rng).unicodeScalars, at: start)
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalarsOfTyped)
            let typed = String(view)
            let kept = SavedModel.fittedNotes(typed, previous: previous)
            guard kept != typed, kept != previous else { continue }
            #expect(keepsOldTextWhole(kept, previous: previous), "round \(round): \(scalars(kept)) from \(scalars(previous))")
            #expect(kept.utf16.count <= SyncCaps.savedNotes && kept.count <= SavedModel.notesLimit)
        }
    }

    // MARK: The counter line

    /// The full-note line reads "2,000" with a comma whatever the phone's
    /// region, since the line around it is English (task 245): never
    /// "2.000", "2 000" or "٢٬٠٠٠".
    @Test(arguments: ["en_US", "de_DE", "fr_FR", "hi_IN", "ar_SA", "ar_EG", "de_CH", "sv_SE", "pt_BR"])
    func theFullLineHasAPlainCommaInEveryRegion(region: String) {
        let locale = Locale(identifier: region)
        let line = SavedModel.notesCounter(String(repeating: "a", count: 2000), region: locale)
        #expect(line?.text == "Notes are full (2,000 characters)")
        #expect(line?.warning == true)
    }

    /// The same through the default, the phone's own region (run with
    /// `-testLanguage de -testRegion DE` to see it under another region).
    @Test func theFullLineHasAPlainCommaInThePhonesRegion() {
        let line = SavedModel.notesCounter(String(repeating: "a", count: 2000))
        #expect(line?.text == "Notes are full (2,000 characters)", "region \(Locale.current.identifier)")
    }

    /// The test's regions are ones that would write the number otherwise.
    @Test func theRegionsWriteTheNumberDifferently() {
        #expect(2000.formatted(.number.grouping(.automatic).locale(Locale(identifier: "de_DE"))) == "2.000")
        #expect(2000.formatted(.number.grouping(.automatic).locale(Locale(identifier: "ar_EG"))) != "2,000")
    }
}

// MARK: Helpers

/// The editor before task 240 (task 237 rework round 4), kept as the
/// oracle for `seamChecksAgreeWithTheFullComparison`.
private func fittedNotesBefore240(_ typed: String, previous: String) -> String {
    func fits(_ text: String) -> Bool { text.utf16.count <= SyncCaps.savedNotes && text.count <= SavedModel.notesLimit }
    if fits(typed) { return typed }
    if typed.count <= previous.count, typed.utf16.count <= previous.utf16.count { return typed }
    let old = Array(previous.unicodeScalars)
    let new = Array(typed.unicodeScalars)
    var head = 0
    while head < old.count, head < new.count, old[head] == new[head] { head += 1 }
    var tail = 0
    while tail < old.count - head, tail < new.count - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
    guard head + tail == old.count else { return previous }
    func text(_ scalars: some Sequence<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }
    let before = text(old[..<head])
    let after = text(old[(old.count - tail)...])
    let added = Array(text(new[head..<(new.count - tail)]))
    func joined(_ count: Int) -> String { before + String(added.prefix(count)) + after }
    var low = 0
    var high = added.count
    while low < high {
        let middle = (low + high + 1) / 2
        if fits(joined(middle)) { low = middle } else { high = middle - 1 }
    }
    func characters(_ string: String) -> [[Unicode.Scalar]] { string.map { Array($0.unicodeScalars) } }
    let beforeCharacters = characters(before)
    let afterCharacters = characters(after)
    let addedCharacters = added.map { Array($0.unicodeScalars) }
    for count in stride(from: low, to: 0, by: -1) {
        let result = joined(count)
        let apart: [[Unicode.Scalar]] = beforeCharacters + addedCharacters[..<count] + afterCharacters
        if characters(result) == apart { return result }
    }
    return previous
}

/// Whether `kept` is `previous` with whole characters added at one of its
/// character boundaries, every character of both kept apart.
private func keepsOldTextWhole(_ kept: String, previous: String) -> Bool {
    let old = Array(previous)
    let now = Array(kept)
    guard now.count > old.count else { return false }
    var head = 0
    while head < old.count, old[head] == now[head] { head += 1 }
    let tail = old.count - head
    return Array(now.suffix(tail)) == Array(old.suffix(tail))
        && kept.unicodeScalars.count > previous.unicodeScalars.count
        && Array(now.prefix(head)) == Array(old.prefix(head))
}

/// Scalars that join, split and pair: regional indicators, joiners,
/// viramas, combining marks, emoji, CR and LF, a prepended concatenation
/// mark.
private let alphabet: [String] = [
    "a", "e", "\u{0301}", "\u{1F1FA}", "\u{1F1F8}", "\u{1F1EB}", "\u{200D}", "\u{0915}", "\u{094D}", "\u{0937}",
    "\u{1F469}", "\u{1F467}", "\u{FE0F}", "\r", "\n", "\u{0600}", "\u{1F3FD}", " ",
]

private func randomText(_ length: Int, using rng: inout NotesSeededGenerator) -> String {
    (0..<length).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &rng)] }.joined()
}

private func scalars(_ text: String) -> String {
    text.unicodeScalars.suffix(24).map { String($0.value, radix: 16) }.joined(separator: " ")
}

/// SplitMix64: the same sequence on every run.
private struct NotesSeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
