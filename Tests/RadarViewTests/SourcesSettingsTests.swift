import Foundation
import RadarData
import Testing
@testable import RadarView

/// Settings ▸ Sources: the form keeps every value of a definition, and reports what it cannot turn into one.
@MainActor @Suite struct SourcesSettingsTests {
    @Test func draftRoundTrips() throws {
        var s3 = CustomSourceDefinition(id: "archive", name: "Archive", kind: .s3, directory: "{yyyy}/{MM}/{dd}/{site}/",
                                        file: "{yyyy}{MM}{dd}{HH}{mm}_{site}.h5")
        s3.shortName = "ARC"
        s3.attribution = "Example"
        s3.endpoint = "https://objects.example.org"
        s3.bucket = "radar-{yyyy}"
        s3.addressing = .virtual
        s3.region = "eu-north-1"
        s3.credential = "archive-key"
        s3.environmentCredentials = true
        s3.earliest = "2015-01-01"
        s3.cadenceMinutes = 5
        s3.sites = [.init(code: "abc", name: "Example", latitude: 60.25, longitude: 24.5, height: 41), .init(code: "def")]
        var sftp = CustomSourceDefinition(id: "raw", name: "Raw", kind: .sftp, directory: "/data/radar/{yyyy}/{MM}/{dd}/{site:upper}/",
                                          file: "{yyyy}{MM}{dd}{HH}{mm}_{site:upper}.{task}.raw")
        sftp.host = "archive.example.org"
        sftp.port = 2222
        sftp.group = .family
        sftp.keepDays = 30
        for definition in [s3, sftp] {
            let (back, problems) = SourceDraft(definition).definition()
            #expect(problems.isEmpty)
            #expect(back == definition)
        }
    }

    @Test func draftReportsWhatIsNotANumber() {
        var draft = SourceDraft()
        draft.kind = .sftp
        draft.port = "twenty-two"
        draft.sites = "ABC, Example, north, 24\nDEF, x, 60"
        let problems = draft.definition().1
        #expect(problems.contains("\"port\" must be a whole number"))
        #expect(problems.contains { $0.hasPrefix("site line 1") } && problems.contains { $0.hasPrefix("site line 2") })
    }

    /// The form's kind decides which location fields are written: a source switched from S3 to SFTP keeps no bucket.
    @Test func onlyTheKindsFieldsAreKept() {
        var draft = SourceDraft()
        draft.id = "x1"
        draft.name = "X"
        draft.endpoint = "https://objects.example.org"
        draft.bucket = "b"
        draft.credential = "k"
        draft.kind = .sftp
        draft.host = "archive.example.org"
        let d = draft.definition().0
        #expect(d.endpoint == nil && d.bucket == nil && d.credential == nil && d.host == "archive.example.org")
    }
}
