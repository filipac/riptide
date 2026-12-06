import Foundation
import Testing
@testable import TorrentKit

// Fake passkeys; real ones never belong in tests.
private let pk = "0123456789abcdef0123456789abcdef"
private func fileList(_ key: String = pk) -> [TrackerEntry] {
    [TrackerEntry(url: "http://reactor.filelist.io/\(key)/announce", tier: 0),
     TrackerEntry(url: "http://reactor.thefl.org/\(key)/announce", tier: 0)]
}
private let speedApp = [TrackerEntry(url: "https://tracker.speedapp.io/announce.php?passkey=\(pk)", tier: 0),
                        TrackerEntry(url: "https://tracker.speedapp.org/announce.php?passkey=\(pk)", tier: 0),
                        TrackerEntry(url: "https://tracker.speedappbits.net/announce.php?passkey=\(pk)", tier: 0)]

struct TrackerURLTests {
    @Test func hostIgnoresSchemeCredentialsPortAndCase() {
        #expect(TrackerURL.host("http://Reactor.FileList.io/\(pk)/announce") == "reactor.filelist.io")
        #expect(TrackerURL.host("udp://tracker.opentrackr.org:1337/announce") == "tracker.opentrackr.org")
        #expect(TrackerURL.host("https://user:secret@tracker.example.org:8443/a?x=1") == "tracker.example.org")
        #expect(TrackerURL.host("http://[2001:db8::1]:6969/announce") == "2001:db8::1")
        #expect(TrackerURL.host("not a url") == "not a url")
        #expect(TrackerURL.host("") == "")
    }

    @Test func validity() {
        #expect(TrackerURL.isValid("http://reactor.filelist.io/\(pk)/announce"))
        #expect(TrackerURL.isValid("udp://tracker.opentrackr.org:1337/announce"))
        #expect(!TrackerURL.isValid("ftp://example.org/announce"))
        #expect(!TrackerURL.isValid("reactor.filelist.io/announce"))
        #expect(!TrackerURL.isValid("http:///announce"))
        #expect(!TrackerURL.isValid("http://exa mple.org/announce"))
    }

    @Test func maskingHidesPasskeysButKeepsStructure() {
        #expect(TrackerURL.masked("http://reactor.filelist.io/\(pk)/announce") == "http://reactor.filelist.io/0123…/announce")
        #expect(TrackerURL.masked("https://tracker.speedapp.io/announce.php?passkey=\(pk)")
                == "https://tracker.speedapp.io/announce.php?passkey=0123…")
        // Named secret keys are masked even when short; a password in the authority too.
        #expect(TrackerURL.masked("https://a:b@t.example.org/announce?pk=abcdefgh&x=1") == "https://…@t.example.org/announce?pk=ab…&x=1")
        // Ordinary paths stay readable.
        #expect(TrackerURL.masked("udp://tracker.opentrackr.org:1337/announce") == "udp://tracker.opentrackr.org:1337/announce")
        #expect(!TrackerURL.masked(fileList()[0].url).contains(pk))
    }

    @Test func displayNames() {
        #expect(TrackerURL.displayName(host: "reactor.filelist.io") == "filelist.io")
        #expect(TrackerURL.displayName(host: "filelist.io") == "filelist.io")
        #expect(TrackerURL.displayName(host: "tracker.example.co.uk") == "example.co.uk")
        #expect(TrackerURL.displayName(host: "10.0.0.1") == "10.0.0.1")
    }

    @Test func unregisteredReasons() {
        #expect(TrackerFailure.isUnregistered("Unregistered torrent"))
        #expect(TrackerFailure.isUnregistered("unregistered torrent"))
        #expect(TrackerFailure.isUnregistered("Torrent not registered with this tracker"))
        #expect(!TrackerFailure.isUnregistered("tracker sent a failure message"))
        #expect(!TrackerFailure.isUnregistered("timed out"))
    }
}

struct TrackerGroupingTests {
    @Test func mirrorsInOneTierAreOneTracker() {
        let g = TrackerGrouping(["a": fileList(), "b": fileList(), "c": speedApp])
        #expect(g.identities.count == 2)
        let fl = g.key(forHost: "reactor.thefl.org")
        #expect(fl != nil && fl == g.key(forHost: "reactor.filelist.io"))
        #expect(g.identity(fl!)?.hosts.count == 2)
        let sa = g.key(forHost: "tracker.speedappbits.net")
        #expect(sa == g.key(forHost: "tracker.speedapp.io") && sa == g.key(forHost: "tracker.speedapp.org"))
        #expect(g.keys(of: "a") == [fl!])
        #expect(g.keys(of: "c") == [sa!])
        #expect(g.keys(of: "unknown") == nil)
    }

    @Test func primaryIsTheHostListedFirstMostOften() {
        let flipped = [fileList()[1], fileList()[0]]
        let g = TrackerGrouping(["a": fileList(), "b": fileList(), "c": flipped])
        #expect(g.key(forHost: "reactor.thefl.org") == "reactor.filelist.io")
        #expect(g.identity("reactor.filelist.io")?.hosts == ["reactor.filelist.io", "reactor.thefl.org"])
    }

    @Test func mirrorsMergeAcrossTorrentsListingOnlyOne() {
        // An older torrent with only one of the mirrors still belongs to the same tracker.
        let g = TrackerGrouping(["a": fileList(), "old": [fileList()[1]]])
        #expect(g.identities.count == 1)
        #expect(g.keys(of: "old") == g.keys(of: "a"))
    }

    @Test func separateTiersAndBigPublicTiersDontMerge() {
        let tiered = [TrackerEntry(url: "udp://tracker.opentrackr.org:1337/announce", tier: 0),
                      TrackerEntry(url: "udp://open.stealth.si:80/announce", tier: 1)]
        let dumped = (1...6).map { TrackerEntry(url: "udp://t\($0).example.org/announce", tier: 0) }
        let g = TrackerGrouping(["a": tiered, "b": dumped, "none": []])
        #expect(g.identities.count == 8)
        #expect(g.keys(of: "a")?.count == 2)
        #expect(g.keys(of: "b")?.count == 6)
        #expect(g.keys(of: "none") == [])
    }
}

struct TrackerRewriteTests {
    @Test func replacesPasskeysAndDomains() {
        let new = "fedcba9876543210fedcba9876543210"
        let plan = TrackerRewrite.plan(["a": fileList(), "b": speedApp, "c": fileList("ffff0000ffff0000ffff0000ffff0000")],
                                       find: pk, with: new, caseSensitive: true)
        #expect(plan.map(\.torrentID) == ["a", "b"])
        #expect(plan[0].after == fileList(new))
        #expect(plan[0].renames.count == 2 && plan[1].renames.count == 3)
        #expect(plan.allSatisfy { $0.invalidURLs.isEmpty })

        let domain = TrackerRewrite.apply(to: fileList(), find: "reactor.thefl.org", with: "reactor.flro.org", caseSensitive: true)
        #expect(domain.map(\.host) == ["reactor.filelist.io", "reactor.flro.org"])
    }

    @Test func caseSensitivity() {
        let list = [TrackerEntry(url: "http://Tracker.Example.org/announce", tier: 0)]
        #expect(TrackerRewrite.plan(["a": list], find: "tracker.example.org", with: "t.example.net", caseSensitive: true).isEmpty)
        let plan = TrackerRewrite.plan(["a": list], find: "tracker.example.org", with: "t.example.net", caseSensitive: false)
        #expect(plan.first?.after.first?.url == "http://t.example.net/announce")
    }

    @Test func renamingMirrorsToOneDomainDropsDuplicates() {
        let after = TrackerRewrite.apply(to: fileList(), find: "reactor.thefl.org", with: "reactor.filelist.io", caseSensitive: true)
        #expect(after == [fileList()[0]])
    }

    @Test func invalidResultsAreReported() {
        let plan = TrackerRewrite.plan(["a": fileList()], find: "http://", with: "", caseSensitive: true)
        #expect(plan.first?.invalidURLs.count == 2)
        #expect(TrackerRewrite.plan(["a": fileList()], find: "", with: "x", caseSensitive: true).isEmpty)
    }
}

struct TrackerListEditorTests {
    let extra = TrackerEntry(url: "udp://tracker.opentrackr.org:1337/announce", tier: 1)

    @Test func unionOfTrackersWithCounts() {
        let e = TrackerListEditor(["a": fileList(), "b": fileList() + [extra]])
        #expect(e.rows.map(\.url) == fileList().map(\.url) + [extra.url])
        #expect(e.rows.last?.torrents == ["b"])
        #expect(e.changes.isEmpty)
    }

    @Test func removeAndAddApplyToTheRightTorrents() {
        var e = TrackerListEditor(["a": fileList(), "b": fileList() + [extra]])
        e.remove([e.rows[1].id])                        // drop thefl.org everywhere
        e.add("https://new.example.org/announce", tier: 2)
        #expect(e.changes["a"] == [fileList()[0], TrackerEntry(url: "https://new.example.org/announce", tier: 2)])
        #expect(e.changes["b"] == [fileList()[0], extra, TrackerEntry(url: "https://new.example.org/announce", tier: 2)])
    }

    @Test func addingAnExistingTrackerExtendsItToAll() {
        var e = TrackerListEditor(["a": fileList(), "b": fileList() + [extra]])
        e.add(extra.url, tier: 5)
        #expect(e.rows.count == 3)
        #expect(e.changes["a"] == fileList() + [extra])
        #expect(e.changes["b"] == nil)
    }

    @Test func untouchedTrackersKeepEachTorrentsTier() {
        // The same URL in different tiers in two torrents: editing something else must not flatten that.
        let other = TrackerEntry(url: extra.url, tier: 3)
        var e = TrackerListEditor(["a": fileList() + [extra], "b": fileList() + [other]])
        e.remove([e.rows[1].id])
        #expect(e.changes["b"] == [fileList()[0], other])
        // An edited tier applies to every torrent that has the tracker.
        let row = e.rows.first { $0.url == extra.url }!
        e.setTier(row.id, 2)
        #expect(e.changes["a"]?.last == TrackerEntry(url: extra.url, tier: 2))
        #expect(e.changes["b"]?.last == TrackerEntry(url: extra.url, tier: 2))
    }

    @Test func draggingReordersAndJoinsTheNeighboursTier() {
        var e = TrackerListEditor(["a": fileList() + [extra]])
        e.move(fromOffsets: [2], toOffset: 0)            // opentrackr to the top → tier 0, first
        #expect(e.changes["a"] == [TrackerEntry(url: extra.url, tier: 0)] + fileList())
        e.move(fromOffsets: [0], toOffset: 3)            // back to the end → joins thefl.org's tier 0, last
        #expect(e.rows.map(\.url) == fileList().map(\.url) + [extra.url])
        #expect(e.result(for: "a").last == TrackerEntry(url: extra.url, tier: 0))
    }

    @Test func findReplaceMergesRowsAndKeepsOtherTorrentsIntact() {
        let new = "fedcba9876543210fedcba9876543210"
        var e = TrackerListEditor(["a": fileList(), "b": fileList() + [extra]])
        #expect(e.previewReplace(find: pk, with: new, caseSensitive: true).count == 2)
        #expect(e.replace(find: pk, with: new, caseSensitive: true) == 2)
        #expect(e.changes["a"] == fileList(new))
        #expect(e.changes["b"] == fileList(new) + [extra])
        // Renaming one mirror to the other merges the rows; each torrent ends up with one entry.
        e.replace(find: "reactor.thefl.org", with: "reactor.filelist.io", caseSensitive: true)
        #expect(e.rows.count == 2)
        #expect(e.result(for: "a") == [fileList(new)[0]])
        #expect(e.invalidRows.isEmpty)
        e.replace(find: "http://", with: "", caseSensitive: true)
        #expect(e.invalidRows.count == 1)
    }
}

struct SeedGoalTests {
    let hours: Int64 = 3600

    @Test func timeOrRatio() {
        let rule = SeedGoalRule(tracker: "reactor.filelist.io", minSeedingHours: 72, minRatio: 1, requirement: .either)
        let pending = SeedGoalProgress(rule: rule, seedingSeconds: 41 * hours, ratio: 0.4)
        #expect(!pending.isMet)
        #expect(pending.summary == "41 h of 72 h or ratio 0.40 of 1.00")
        #expect(pending.remainingSeconds == 31 * hours)
        #expect(pending.remainingSummary == "31 h or ratio 0.60 to go")
        #expect(SeedGoalProgress(rule: rule, seedingSeconds: 72 * hours, ratio: 0.1).isMet)
        #expect(SeedGoalProgress(rule: rule, seedingSeconds: 1, ratio: 1.0).isMet)
        #expect(SeedGoalProgress(rule: rule, seedingSeconds: 1, ratio: 0.996).isMet, "shown as 1.00")
    }

    @Test func timeAndRatio() {
        let rule = SeedGoalRule(tracker: "x", minSeedingHours: 72, minRatio: 1, requirement: .both)
        let p = SeedGoalProgress(rule: rule, seedingSeconds: 80 * hours, ratio: 0.5)
        #expect(!p.isMet)
        #expect(p.summary == "80 h of 72 h and ratio 0.50 of 1.00")
        #expect(p.remainingSummary == "ratio 0.50 to go")
        #expect(SeedGoalProgress(rule: rule, seedingSeconds: 80 * hours, ratio: 1.2).isMet)
    }

    @Test func singleRequirementsAndEdgeCases() {
        let time = SeedGoalRule(tracker: "x", minSeedingHours: 0.5, minRatio: nil)
        let t = SeedGoalProgress(rule: time, seedingSeconds: 600, ratio: 9)
        #expect(!t.isMet)
        #expect(t.summary == "0.1 h of 0.5 h")
        #expect(t.remainingSummary == "0.4 h to go")
        #expect(SeedGoalProgress(rule: SeedGoalRule(tracker: "x", minSeedingHours: 3), seedingSeconds: 3 * hours, ratio: 0).summary == "3 h of 3 h")

        let ratio = SeedGoalRule(tracker: "x", minSeedingHours: nil, minRatio: 1)
        #expect(SeedGoalProgress(rule: ratio, seedingSeconds: 0, ratio: .infinity).isMet)
        #expect(SeedGoalProgress(rule: ratio, seedingSeconds: 0, ratio: .infinity).summary == "ratio ∞ of 1.00")
        #expect(abs((SeedGoalProgress(rule: ratio, seedingSeconds: 999 * hours, ratio: 0.2).remainingRatio ?? 0) - 0.8) < 1e-9)

        #expect(!SeedGoalRule(tracker: "x", minSeedingHours: nil, minRatio: nil).isActive)
        #expect(!SeedGoalRule(tracker: "", minSeedingHours: 72).isActive)
        #expect(!SeedGoalRule(tracker: "x", minSeedingHours: 72, enabled: false).isActive)
    }

    @Test func strictestMatchingRuleDecides() {
        let met = SeedGoalRule(tracker: "a", minSeedingHours: 1)
        let unmet = SeedGoalRule(tracker: "b", minSeedingHours: 100)
        let off = SeedGoalRule(tracker: "c", minSeedingHours: 1000, enabled: false)
        let r = SeedGoalEvaluator.evaluate([met, unmet, off], seedingSeconds: 10 * hours, ratio: 0)
        #expect(r?.rule.id == unmet.id && r?.progress.isMet == false)
        #expect(SeedGoalEvaluator.evaluate([met, off], seedingSeconds: 10 * hours, ratio: 0)?.rule.id == met.id)
        #expect(SeedGoalEvaluator.evaluate([off], seedingSeconds: 0, ratio: 0) == nil)
    }

    @Test func rulesSurviveJSONAndTolerateMissingKeys() throws {
        let rule = SeedGoalRule(tracker: "reactor.filelist.io", minSeedingHours: 48, minRatio: 1, requirement: .both)
        let decoded = try JSONDecoder().decode(SeedGoalRule.self, from: JSONEncoder().encode(rule))
        #expect(decoded == rule)
        let sparse = try JSONDecoder().decode(SeedGoalRule.self, from: Data(#"{"tracker":"x","minRatio":2}"#.utf8))
        #expect(sparse.tracker == "x" && sparse.minRatio == 2 && sparse.minSeedingHours == nil)
        #expect(sparse.requirement == .either && sparse.enabled)
    }
}
