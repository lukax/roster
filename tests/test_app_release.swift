import Foundation

@main enum AppReleaseChecks {
    static func main() async throws {
        let installed = AppVersion(installed: "1.0")!
        precondition(installed.description == "1.0.0" && installed == AppVersion(tag: "v1.0.0"))
        for invalid in ["", "1.", "1..0", ".2.3", "1.2.", "1.02.3", "1.2.03", "1.2.3.4", "v1.2.3", "+1.2.3", "1.2.-1", "1.２.3"] {
            precondition(AppVersion(installed: invalid) == nil, invalid)
        }
        let ascending = ["0.0.0", "1.0.0", "1.2.9", "1.2.10", "1.9.100", "1.10.0", "2.0.0", "10.0.0"].map { AppVersion(installed: $0)! }
        precondition(ascending.reversed().sorted() == ascending)
        let persisted = try PropertyListEncoder().encode(ascending)
        let restored = try PropertyListDecoder().decode([AppVersion].self, from: persisted)
        precondition(restored == ascending)

        func fixture(_ json: String) -> Data { Data(json.utf8) }
        func rejected(_ data: Data) {
            do { _ = try AppRelease.decode(data); fatalError("Accepted invalid release") }
            catch { precondition(error as? RuntimeRelease.Failure == .malformed) }
        }
        let latest = try AppRelease.decode(fixture(#"{"draft":false,"prerelease":false,"tag_name":"v1.2.0","assets":[{"name":"Roster.zip"}]}"#))
        precondition(latest == AppVersion(installed: "1.2") && latest.description == "1.2.0")
        for tag in ["", "1.2.0", "V1.2.0", "v1.2", "v1.2.0-rc.1", "v1.2.0+build", " v1.2.0", "v1.2.0 ", "v01.2.0", "v1.2.18446744073709551616"] {
            rejected(fixture(#"{"draft":false,"prerelease":false,"tag_name":"\#(tag)"}"#))
        }
        for invalid in [#"{"draft":true,"prerelease":false,"tag_name":"v1.2.0"}"#,
                        #"{"draft":false,"prerelease":true,"tag_name":"v1.2.0"}"#,
                        #"{"prerelease":false,"tag_name":"v1.2.0"}"#,
                        #"{"draft":false,"tag_name":"v1.2.0"}"#,
                        #"{"draft":"false","prerelease":false,"tag_name":"v1.2.0"}"#,
                        #"{"draft":false,"prerelease":false}"#, #"{"message":"Not Found"}"#, "[]", "<html>"] {
            rejected(fixture(invalid))
        }
        let large = #"{"draft":false,"prerelease":false,"tag_name":"v1.2.0","body":""# + String(repeating: "a", count: 256 * 1024) + #""}"#
        rejected(fixture(large))

        if CommandLine.arguments.contains("--live") {
            print("Official stable Roster release: \(try await AppRelease.fetch())")
        }
        print("Verified app version ordering and stable-release metadata validation.")
    }
}
