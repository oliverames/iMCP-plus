import Foundation
import Logging
import MCP

/// The few files that the public endpoint serves to anyone, without a token:
/// the app icon, so that a connector list such as claude.ai's shows iMCP's icon for the domain,
/// and a short page at `/` that names the icon for crawlers that read the page first.
///
/// Nothing here reveals anything about the Mac or its data.
enum PublicSite {
    /// Public paths and the bundled file that answers each one.
    static let iconFiles: [String: (resource: String, ext: String, contentType: String)] = [
        "/favicon.ico": ("imcp-favicon", "ico", "image/x-icon"),
        "/apple-touch-icon.png": ("imcp-apple-touch-icon", "png", "image/png"),
        "/apple-touch-icon-precomposed.png": ("imcp-apple-touch-icon", "png", "image/png"),
        "/icon-192.png": ("imcp-icon-192", "png", "image/png"),
        "/icon-512.png": ("imcp-icon-512", "png", "image/png"),
    ]

    static func handles(path: String) -> Bool {
        path == "/" || iconFiles[path] != nil
    }

    /// The response for a public site path, or `nil` when the path isn't one.
    static func response(
        for message: HTTPRequestMessage,
        bundle: Bundle = .main
    ) -> ServedResponse? {
        guard handles(path: message.path) else { return nil }
        guard message.method == "GET" || message.method == "HEAD" else {
            return .raw(status: 405, headers: ["Allow": "GET, HEAD"], body: Data())
        }
        let isHead = message.method == "HEAD"
        if message.path == "/" {
            let body = Data(homePage.utf8)
            return .raw(
                status: 200,
                headers: [
                    "Content-Type": "text/html; charset=utf-8",
                    "Cache-Control": "public, max-age=3600",
                    "X-Content-Type-Options": "nosniff",
                ],
                body: isHead ? Data() : body
            )
        }
        guard let file = iconFiles[message.path],
            let url = bundle.url(forResource: file.resource, withExtension: file.ext),
            let data = try? Data(contentsOf: url)
        else {
            return .raw(status: 404, headers: [:], body: Data())
        }
        return .raw(
            status: 200,
            headers: [
                "Content-Type": file.contentType,
                "Cache-Control": "public, max-age=86400",
                "X-Content-Type-Options": "nosniff",
            ],
            body: isHead ? Data() : data
        )
    }

    static let homePage = """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>iMCP+</title>
        <link rel="icon" href="/favicon.ico" sizes="any">
        <link rel="icon" type="image/png" sizes="192x192" href="/icon-192.png">
        <link rel="icon" type="image/png" sizes="512x512" href="/icon-512.png">
        <link rel="apple-touch-icon" href="/apple-touch-icon.png">
        </head>
        <body><p>iMCP+</p></body>
        </html>
        """
}

/// How iMCP names and draws itself in the `serverInfo` of an `initialize` result.
///
/// The host that a client reached is known only per connection,
/// so ``IdentityTransport`` adds the site and the icons to the result as it leaves.
/// The icon URLs name the public host that the client reached,
/// so that they resolve for whoever fetches them.
enum ServerIdentity {
    static let title = "iMCP+"

    /// The icons that the public site serves, largest first.
    static let iconPaths: [(path: String, size: Int)] = [("/icon-512.png", 512), ("/icon-192.png", 192)]

    /// The `https://host` that serves iMCP's public site, or `nil` for a host that isn't a plain name.
    static func origin(forHost host: String?) -> String? {
        guard let host = host?.trimmingCharacters(in: .whitespaces).lowercased(), !host.isEmpty,
            host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }),
            let components = URLComponents(string: "https://\(host)"), components.host == host
        else { return nil }
        return "https://\(host)"
    }

    private static let cachedMainBundleIconDataURI: String? = loadBundledIconDataURI(bundle: .main)
    /// What the `initialize` and `server/discover` results have and other messages rarely do.
    private static let markers = [Data("\"serverInfo\"".utf8), Data("\"supportedVersions\"".utf8)]
    /// Where a `server/discover` result names the server, in its `_meta`.
    private static let discoveryKey = "io.modelcontextprotocol/serverInfo"

    /// The bundled 192px icon as a `data:image/png;base64,...` URI for clients without an HTTPS host
    /// (such as local stdio or plain-HTTP tailnet sessions).
    static func bundledIconDataURI(bundle: Bundle = .main) -> String? {
        if bundle === Bundle.main { return cachedMainBundleIconDataURI }
        return loadBundledIconDataURI(bundle: bundle)
    }

    private static func loadBundledIconDataURI(bundle: Bundle) -> String? {
        guard let url = bundle.url(forResource: "imcp-icon-192", withExtension: "png"),
            let data = try? Data(contentsOf: url)
        else { return nil }
        return "data:image/png;base64,\(data.base64EncodedString())"
    }

    /// The identity fields for `serverInfo`.
    static func fields(origin: String?, fallbackIconDataURI: String? = nil) -> [String: Any] {
        var fields: [String: Any] = ["title": title]
        if let origin {
            fields["websiteUrl"] = origin
            fields["icons"] = iconPaths.map { icon -> [String: Any] in
                [
                    "src": origin + icon.path,
                    "mimeType": "image/png",
                    "sizes": ["\(icon.size)x\(icon.size)"],
                ]
            }
        } else if let fallbackIconDataURI {
            fields["icons"] = [
                [
                    "src": fallbackIconDataURI,
                    "mimeType": "image/png",
                    "sizes": ["192x192"],
                ]
            ]
        }
        return fields
    }

    /// `data` with the identity added where a response to `initialize` or `server/discover` names the server,
    /// and otherwise `data` unchanged. Fields that the server already set stay.
    static func decorate(_ data: Data, origin: String?, fallbackIconDataURI: String? = nil) -> Data {
        // Every message passes through, so skip the parse for all but those two results.
        guard markers.contains(where: { data.range(of: $0) != nil }),
            var message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            var result = message["result"] as? [String: Any]
        else { return data }
        func identified(_ info: [String: Any]) -> [String: Any] {
            info.merging(fields(origin: origin, fallbackIconDataURI: fallbackIconDataURI)) { own, _ in own }
        }
        if let info = result["serverInfo"] as? [String: Any] {
            result["serverInfo"] = identified(info)
        } else if result["supportedVersions"] is [String], var meta = result["_meta"] as? [String: Any],
            let info = meta[discoveryKey] as? [String: Any]
        {
            meta[discoveryKey] = identified(info)
            result["_meta"] = meta
        } else {
            return data
        }
        message["result"] = result
        return (try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])) ?? data
    }
}

/// Passes everything to `wrapped`, except that it adds iMCP's identity where the server names itself.
actor IdentityTransport: TransportWrapper {
    nonisolated let wrapped: any Transport
    private let origin: String?
    private let fallbackIconDataURI: String?
    private let gate: ConnectionApprovalGate?

    /// While `gate` waits for approval, the client doesn't get `origin`, which can be the person's own address.
    init(
        _ wrapped: any Transport,
        origin: String?,
        fallbackIconDataURI: String? = nil,
        gate: ConnectionApprovalGate? = nil
    ) {
        self.wrapped = wrapped
        self.origin = origin
        self.fallbackIconDataURI = fallbackIconDataURI
        self.gate = gate
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        let origin = await gate?.isApproved ?? true ? origin : nil
        try await wrapped.send(
            ServerIdentity.decorate(data, origin: origin, fallbackIconDataURI: fallbackIconDataURI),
            options: options
        )
    }
}
