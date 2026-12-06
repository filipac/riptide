import Testing
@testable import TorrentKit

@Suite struct MediaCatalogTests {
    private func kind(_ name: String) -> ReleaseInfo.Kind? { ReleaseInfo.parse(name)?.kind }
    private func title(_ name: String) -> String? { ReleaseInfo.parse(name)?.title }

    @Test func showsFromSeasonMarkers() {
        #expect(title("Ed,.Edd.n.Eddy.S01.1080p.HMAX.WEB-DL.DD.2.0.H.264-ViSiON") == "Ed Edd n Eddy")
        #expect(kind("Ed,.Edd.n.Eddy.S04.1080p.HMAX.WEB-DL.DD.2.0.H.264-ViSiON") == .show(seasons: [4], episode: nil))
        #expect(title("How.I.Met.Your.Mother.S02.1080p.DSNP.WEB-DL.DDP5.1.H.264-FLUX") == "How I Met Your Mother")
        #expect(title("MobLand.S01.2160p.PMTP.WEB-DL.DD+5.1.DoVi.HDR.H.265-playWEB") == "MobLand")
        #expect(kind("Severance.S02E03.2160p.ATVP.WEB-DL") == .show(seasons: [2], episode: 3))
        #expect(kind("Show.S01E01E02.720p") == .show(seasons: [1], episode: 1))
        #expect(kind("Show.1x02.HDTV") == .show(seasons: [1], episode: 2))
    }

    @Test func seasonRangesAndPacks() {
        #expect(kind("Superstore.S01-S03.1080p.WEB") == .show(seasons: [1, 2, 3], episode: nil))
        #expect(kind("Superstore.S01-03.1080p.WEB") == .show(seasons: [1, 2, 3], episode: nil))
        #expect(kind("The.Office.US.Season.2.Complete.1080p") == .show(seasons: [2], episode: nil))
        #expect(title("The.Office.US.Season.2.Complete.1080p") == "The Office US")
        #expect(kind("Friends.The.Complete.Series.1080p.BluRay") == .show(seasons: [], episode: nil))
        #expect(title("Friends.The.Complete.Series.1080p.BluRay") == "Friends")
        #expect(title("Show.Complete.Season.2.720p") == "Show")
        #expect(title("Doctor.Who.2005.S01.1080p") == "Doctor Who")
    }

    @Test func moviesEndAtTheYearOrTheFirstTag() {
        #expect(title("Police.Academy.2.Their.First.Assignment.1985.1080p.BluRay.FLAC2.0.x264-VD") == "Police Academy 2 Their First Assignment")
        #expect(kind("Police.Academy.1984.1080p.BluRay.FLAC2.0.x264-VD") == .movie(year: 1984))
        #expect(title("Heart.of.the.Beast.2026.1080p.AMZN.WEB-DL.DDP5.1.H.264-KyoGo.mkv") == "Heart of the Beast")
        #expect(title("Minions and Monsters 2026 1080p WEB-DL DDP7.1 Atmos DV HDR x265-HiDt") == "Minions and Monsters")
        #expect(title("Blade.Runner.2049.2017.2160p.UHD") == "Blade Runner 2049")
        #expect(title("1917.2019.1080p.BluRay") == "1917")
        #expect(title("Mickey's.Once.Upon.a.Christmas.1999.1080p") == "Mickey's Once Upon a Christmas")
        #expect(title("Some.Movie.1080p.WEB") == "Some Movie")  // no year
    }

    @Test func nonMediaIsIgnored() {
        #expect(ReleaseInfo.parse("Final Cut Pro CS v13.0 macOS SIP OFF.dmg") == nil)
        #expect(ReleaseInfo.parse("ubuntu-24.04-desktop-amd64.iso") == nil)
    }

    @Test func catalogGroupsShowsAndSeasons() {
        let catalog = MediaCatalog(names: [
            "a": "Ed,.Edd.n.Eddy.S01.1080p.HMAX.WEB-DL.DD.2.0.H.264-ViSiON",
            "b": "Ed,.Edd.n.Eddy.S02.1080p.HMAX.WEB-DL.DD.2.0.H.264-ViSiON",
            "c": "Ed.Edd.n.Eddy.S02E05.720p.WEB",
            "d": "Severance.S01.2160p.ATVP.WEB-DL.DDP5.1.Atmos.HEVC-TEPES",
            "e": "Police.Academy.1984.1080p.BluRay",
        ])
        #expect(catalog.shows.map(\.name) == ["Ed Edd n Eddy", "Severance"])
        let ed = catalog.shows[0]
        #expect(ed.torrentIDs == ["a", "b", "c"])
        #expect(ed.seasons.map(\.number) == [1, 2])
        #expect(ed.seasons[1].torrentIDs == ["b", "c"])
        #expect(catalog.collections.isEmpty)  // one movie is not a collection
    }

    @Test func movieCollections() {
        let names = [
            "Police.Academy.1984.1080p.BluRay.FLAC2.0.x264-VD",
            "Police.Academy.2.Their.First.Assignment.1985.1080p.BluRay",
            "Police.Academy.Mission.to.Moscow.1994.1080p.BluRay",
            "Avengers.Age.of.Ultron.2015.2160p.UHD",
            "Avengers.Endgame.2019.2160p.WEB-DL",
            "The.Avengers.2012.1080p.BluRay",
            "Iron.Man.2008.2160p.WEB",
            "Captain.America.The.First.Avenger.2011.1080p.BluRay",
            "Diary.of.a.Wimpy.Kid.The.Last.Straw.2025.2160p",
            "Diary.of.a.Wimpy.Kid.Rodrick.Rules.2011.1080p",
            "Lord.of.War.2005.1080p",
            "The.Lord.of.the.Rings.The.Fellowship.of.the.Ring.2001.2160p",
            "The.Lord.of.the.Rings.The.Two.Towers.2002.2160p",
            "Star.Wars.1977.1080p",
            "Star.Trek.2009.1080p",
            "Monsters.University.2013.1080p",
            "Monsters.Inc.2001.1080p",
            "Jumanji.1995.720p.BluRay",
            "Jumanji.Welcome.to.the.Jungle.2017.1080p",
            "Heart.of.the.Beast.2026.1080p.AMZN.WEB-DL.mkv",
            "Heart.of.the.Beast.2026.2160p.AMZN.WEB-DL.mkv",
        ]
        let catalog = MediaCatalog(names: Dictionary(uniqueKeysWithValues: names.enumerated().map { ("\($0.offset)", $0.element) }))
        let byName = Dictionary(uniqueKeysWithValues: catalog.collections.map { ($0.name, $0.torrentIDs.count) })
        #expect(byName == [
            "Police Academy": 3,
            "Avengers": 3,
            "Diary of a Wimpy Kid": 2,
            "Lord of the Rings": 2,
            "Jumanji": 2,
            "Heart of the Beast": 2,
        ])
    }

    @Test func singleWordFranchisesNeedThreeMembers() {
        let three = MediaCatalog(names: ["1": "Avengers.Endgame.2019.1080p", "2": "Avengers.Infinity.War.2018.1080p",
                                         "3": "Avengers.Age.of.Ultron.2015.1080p"])
        #expect(three.collections.map(\.name) == ["Avengers"])
        let two = MediaCatalog(names: ["1": "Avengers.Endgame.2019.1080p", "2": "Avengers.Infinity.War.2018.1080p"])
        #expect(two.collections.isEmpty)
    }
}
