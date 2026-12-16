import Testing
@testable import TorrentKit

@Suite struct SearchTests {
    let himym = "How.I.Met.Your.Mother.S01.1080p.BluRay.x264-GROUP"
    let truman = "The.Truman.Show.1998.2160p.UHD.BluRay.HDR.x265"
    let severance = "Severance.S02E03.2160p.ATVP.WEB-DL"
    let spiderman = "Spider-Man.No.Way.Home.2021.1080p"

    private func match(_ query: String, _ name: String) -> SearchQuery.Match? { SearchQuery(query).match(name) }

    @Test func separatorsCountAsSpaces() {
        for q in ["how i met", "how", "How.I", "how.i.met", "HOW I MET", "met how", "your_mother", "s01 1080p"] {
            #expect(match(q, himym) == .exact, "\(q)")
        }
    }

    @Test func shortWordsMatchOnlyWordStarts() {
        #expect(match("how", truman) == nil)
        #expect(match("show", truman) == .exact)
        #expect(match("show", himym) == nil)
    }

    @Test func longerWordsMatchInside() {
        #expect(match("ruman", truman) == .exact)
        #expect(match("e03", severance) == .exact)
        #expect(match("265", truman) == .exact)
        #expect(match("2160p hdr", truman) == .exact)
        #expect(match("2160p hdr", himym) == nil)
    }

    @Test func wordsMayRunTogetherOrSplit() {
        #expect(match("spiderman", spiderman) == .exact)
        #expect(match("spiderman 2021", spiderman) == .exact)
        #expect(match("spider man", "Spiderman.Homecoming.2017") == .exact)
        #expect(match("home spider man", "Spiderman.Homecoming.2017") == .exact)
        #expect(match("howimet", himym) == .exact)
    }

    @Test func smallTyposAreForgiven() {
        #expect(match("truaman", truman) == .fuzzy)
        #expect(match("severence", severance) == .fuzzy)
        #expect(match("avengrs", "Avengers.Endgame.2019") == .fuzzy)
        #expect(match("mothr", himym) == .fuzzy)
        #expect(match("hwo i met mohter", himym) == nil)  // "hwo" is too short to guess
        #expect(match("how i met mohter", himym) == .fuzzy)
        #expect(match("turman show", truman) == .fuzzy)
    }

    @Test func numbersNeverMatchFuzzily() {
        #expect(match("s02e04", severance) == nil)
        #expect(match("1080p", truman) == nil)
        #expect(match("2022", spiderman) == nil)
    }

    @Test func caseAndAccentsAreIgnored() {
        #expect(match("amelie", "Amélie.2001.1080p") == .exact)
        #expect(match("AMÉLIE", "Amelie.2001") == .exact)
    }

    @Test func unrelatedTextDoesNotMatch() {
        #expect(match("xyzzy", truman) == nil)
        #expect(match("the matrix", truman) == nil)
    }

    @Test func emptyQueryMatchesEverything() {
        #expect(SearchQuery("").isEmpty)
        #expect(SearchQuery(" ... - ").isEmpty)
        #expect(SearchQuery("").filter([himym, truman]) { $0 } == [himym, truman])
    }

    @Test func fuzzyMatchesOnlyWhenNothingMatchesExactly() {
        let names = ["Homeland.S01", "Hope.Springs.2012"]
        #expect(SearchQuery("home").filter(names) { $0 } == ["Homeland.S01"])  // "hope" is one edit away
        #expect(SearchQuery("hoem").filter(names) { $0 } == ["Homeland.S01"])
        #expect(SearchQuery("hopr").filter(names) { $0 } == ["Hope.Springs.2012"])
        #expect(SearchQuery("hom").filter(names) { $0 } == ["Homeland.S01"])
    }

    @Test func cachedSearchUsesFreshRowsAndReevaluatesTheCurrentView() {
        var cache = SearchQuery.Cache()
        func search(_ names: [String], _ query: String = "home", _ tick: Int = 0) -> [String] {
            let rows = names.map { (name: $0, value: "\($0)@\(tick)") }
            return cache.filter(rows, query: SearchQuery(query)) { $0.name }.map(\.value)
        }
        #expect(search(["Hope", "Homeland"]) == ["Homeland@0"])
        #expect(search(["Hope", "Homeland"], "home", 1) == ["Homeland@1"])
        #expect(search(["Homeland", "Hope"]) == ["Homeland@0"])
        #expect(search(["Hope"]) == ["Hope@0"]) // only the fuzzy match remains
        #expect(search(["Unrelated"]) == []) // metadata replaced the name at the same position
        #expect(search(["Unrelated"], "unrel") == ["Unrelated@0"])
        #expect(search(["Hope", "Homeland"], "") == ["Hope@0", "Homeland@0"])
        #expect(search(["Hope", "Homeland"]) == ["Homeland@0"])
    }

    @Test func joiningLettersMayChangeTheNumberOfGraphemes() {
        #expect(match("sample", "ᄀ.ᅡ.sample") == .exact)
    }

    @Test func prefixDistance() {
        #expect(SearchQuery.prefixDistance(Array("mothr"), Array("mother"), limit: 1) == 1)
        #expect(SearchQuery.prefixDistance(Array("hoem"), Array("homeland"), limit: 1) == 1)
        #expect(SearchQuery.prefixDistance(Array("matrix"), Array("truman"), limit: 1) > 1)
    }
}
