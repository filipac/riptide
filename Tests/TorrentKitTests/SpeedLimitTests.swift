import Foundation
import Testing
@testable import TorrentKit

struct SpeedLimitTests {
    @Test func existingSavedLimitsRoundTripWithBytePrecision() throws {
        let saved = Data(#"{"torrent":{"download":31001,"upload":0}}"#.utf8)
        let limits = try JSONDecoder().decode([String: SpeedLimits].self, from: saved)
        #expect(limits["torrent"] == SpeedLimits(download: 31001))
        let encoded = try JSONEncoder().encode(limits)
        #expect(try JSONDecoder().decode([String: [String: Int]].self, from: encoded) ==
            ["torrent": ["download": 31001, "upload": 0]])
    }

    @Test func mixedSelectionsPreserveUntouchedDirections() {
        var down = SpeedLimitDraft([4000, 9000])
        var up = SpeedLimitDraft([0, 0])
        #expect(down.mode == .unchanged && down.change == nil)
        #expect(up.mode == .unlimited && up.change == nil)
        up.mode = .limited
        up.text = "125,5"
        #expect(up.change == 128512)
        for previous in [4000, 9000] {
            let limits = SpeedLimits(download: previous).updating(download: down.change, upload: up.change)
            #expect(limits == SpeedLimits(download: previous, upload: 128512))
        }
        down.mode = .unlimited
        #expect(down.change == 0)
        up.mode = .unchanged
        #expect(up.change == nil)
    }

    @Test func byteValuesSurviveDisplayAndUnrelatedEdits() {
        for bytes in [1, 1000, 1024, 31001, 1_000_001, SpeedLimits.maximum] {
            let draft = SpeedLimitDraft([bytes])
            #expect(draft.isValid && draft.change == nil)
            var other = SpeedLimitDraft([0])
            other.mode = .limited
            other.text = draft.text
            #expect(other.change == bytes)
        }
    }

    @Test func invalidRatesCannotSilentlyDisableLimits() {
        var draft = SpeedLimitDraft([1024])
        for bad in ["", " ", "0", "-1", "nan", "inf", "1.5.0", "12foo", "0.00001", "2097152", String(Int.max)] {
            draft.text = bad
            #expect(!draft.isValid && draft.change == nil, "\(bad)")
        }
        draft.mode = .unlimited
        #expect(draft.isValid && draft.change == 0)
        #expect(SpeedLimits(download: Int.min, upload: Int.max) == SpeedLimits(upload: SpeedLimits.maximum))
    }

    @Test func editingWhilePriorityIsActiveKeepsTheCapWithoutSavingIt() {
        let saved = SpeedLimits(download: 321, upload: 512)
        let edited = saved.updating(download: nil, upload: 50_000)
        #expect(edited.applying(uploadCap: 1024) == SpeedLimits(download: 321, upload: 1024))
        #expect(edited.applying(uploadCap: nil) == SpeedLimits(download: 321, upload: 50_000))
        #expect(saved.applying(uploadCap: 1024) == saved)
        #expect(saved.updating(download: 4096, upload: 0).applying(uploadCap: 1024) ==
            SpeedLimits(download: 4096, upload: 1024))
    }

    @Test func globalRatesAlwaysFitLibtorrentAndAgreeWithAPI() {
        var settings = EngineSettings()
        settings.uploadLimitEnabled = true
        settings.uploadLimitKBps = Int.max
        settings.downloadLimitEnabled = true
        settings.downloadLimitKBps = Int.min
        let config = settings.libtorrentSettings(listenInterfaces: "", openFileLimit: 1024)
        let rates = WebAPIMapping.globalLimits(settings)
        #expect(rates.down == 0 && rates.up == 2_097_151 * 1024)
        #expect(config["upload_rate_limit"] == String(rates.up))
        #expect(config["download_rate_limit"] == String(rates.down))
    }
}
