import Foundation
import Testing

/// The TLS test helper must not depend on the machine's umask: SwiftTLSKit refuses a private key in a directory that group or
/// others can write to, so a helper that made its directory with the default mode failed on any host with `umask 002` (found on
/// Linux, 2026-11-30, where five TLS tests failed for that reason alone).
@Suite("TestTLS helper", .serialized)
struct TestTLSHelperTests {
    @Test("Its directory is private to the owner whatever the umask is")
    func directoryIsPrivateUnderAPermissiveUmask() throws {
        let previous = umask(0o002)
        defer { umask(previous) }
        let tls = try TestTLS()
        defer { tls.cleanUp() }
        let attributes = try FileManager.default.attributesOfItem(atPath: tls.directory.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o700)
    }
}
