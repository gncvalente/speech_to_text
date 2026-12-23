import Foundation
import Testing

import DictationAdapters
import DictationKit

@Suite("AdapterLog")
struct AdapterLogTests {

    @Test("The logging subsystem matches the bundle identifier")
    func subsystemMatchesBundleIdentifier() throws {
        let testDirectory = URL(filePath: #filePath).deletingLastPathComponent()
        let plistURL = testDirectory
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Resources/Info.plist")
        let data = try Data(contentsOf: plistURL)
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        #expect(AdapterLog.subsystem == plist["CFBundleIdentifier"] as? String)
    }

    @Test("Operational metrics correlate lifecycle and bounded counters by dictation ID")
    func operationalMetrics() {
        let before = AdapterMetrics.snapshot()
        let id = DictationID()
        AdapterMetrics.mark(.stop, id: id)
        AdapterMetrics.mark(.request, id: id)
        AdapterMetrics.mark(.response, id: id)
        AdapterMetrics.mark(.delivery, id: id)
        AdapterMetrics.fallback(id: id)
        AdapterMetrics.error(id: id)
        let after = AdapterMetrics.snapshot()
        #expect(after.trackedDictations == before.trackedDictations)
        #expect(after.fallbackCount == before.fallbackCount + 1)
        #expect(after.errorCount == before.errorCount + 1)
    }
}
