import Foundation

struct HTTPResponse: Sendable {
    let statusCode: Int
    let data: Data
    /// The server's `ETag`, when it sent one: what a later request for the
    /// same list sends back as `If-None-Match` (`sendReadSnapshot`).
    var etag: String? = nil
}
