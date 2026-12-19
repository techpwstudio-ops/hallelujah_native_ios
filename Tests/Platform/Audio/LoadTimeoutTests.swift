import Foundation
import Testing
@testable import Hallelujah

/// A stream that timed out (-1001) is retried one rung lighter; any other
/// failure keeps the fresh-link / proxy ladder.
struct LoadTimeoutTests {
    @Test func aPlainURLTimeoutIsATimeout() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        #expect(AudioEngine.isTimeout(error))
    }

    @Test func aTimeoutWrappedByAVFoundationIsATimeout() {
        let underlying = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        let wrapped = NSError(domain: "AVFoundationErrorDomain", code: -11800,
                              userInfo: [NSUnderlyingErrorKey: underlying])
        #expect(AudioEngine.isTimeout(wrapped))
    }

    @Test func otherFailuresAreNot() {
        #expect(!AudioEngine.isTimeout(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)))
        #expect(!AudioEngine.isTimeout(NSError(domain: "AVFoundationErrorDomain", code: -11800)))
    }
}
