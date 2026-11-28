import Foundation

// Contract test for the fetch_url sandbox gate (FetchGate.swift). The address
// checks run on literals and local names only, so this stays offline; the live
// https path is exercised separately by the app.
@main struct FetchGateCheck {
    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }

    static func main() throws {
        func expectSyntax(_ text: String) throws {
            if (try? FetchGate.syntaxOnly(text)) == nil { throw Failure(message:"syntax denied: \(text)") }
        }
        func expectDenied(_ text: String, _ reason: String) throws {
            if (try? FetchGate.validate(text)) != nil { throw Failure(message:"\(reason) was allowed: \(text)") }
        }
        func expectPublic(_ literal: String) throws {
            if FetchGate.addressesArePublic(literal) != true { throw Failure(message:"public literal denied: \(literal)") }
        }

        // Syntax layer: https-only, no credentials/fragments, length.
        for good in ["https://example.com", "https://example.com/a?b=1&c=2", "https://example.com:443/path"] {
            try expectSyntax(good)
        }
        for bad in ["", "https://", "http://example.com", "ftp://example.com/x", "https://user:pw@example.com/",
                    "https://example.com/#frag"] {
            if (try? FetchGate.syntaxOnly(bad)) != nil { throw Failure(message:"bad syntax allowed: \(bad)") }
        }

        // Address layer: private, loopback, link-local (incl. metadata), ULA,
        // CGNAT and local names denied; a public literal allowed.
        for denied in ["localhost", "127.0.0.1", "10.0.0.1", "192.168.1.1", "172.16.0.1", "172.31.255.255",
                       "169.254.169.254", "100.64.0.1", "224.0.0.1", "255.255.255.255", "::1", "fc00::1", "fe80::1"] {
            try expectDenied("https://\(denied)/x", "private/local")
        }
        try expectPublic("8.8.8.8")

        print("fetch gate: public https allowed; private/loopback/link-local/credentials denied")
    }
}