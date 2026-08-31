import Foundation
import Testing
@testable import DWMBCore

@Suite struct BPFAccessTests {
    @Test func checkReturnsAStatusWithoutCrashing() {
        switch BPFAccess.check() {
        case .available: break
        case .denied(let detail): #expect(detail.contains("/dev/bpf"))
        }
    }

    @Test func missingAccessMessageExplainsAndAppendsDetail() {
        let m = BPFAccess.missingAccessMessage(detail: "Permission denied")
        #expect(m.hasPrefix("DWMB could not open a packet capture device (/dev/bpf*) on this Mac."))
        #expect(m.contains("Grant Access"))
        #expect(m.hasSuffix("\n\nDetails: Permission denied"))
        #expect(!BPFAccess.missingAccessMessage(detail: nil).contains("Details:"))
    }

    @Test func installerScriptTargetsTheGivenUserAndDaemon() {
        let s = BPFAccess.installerScript
        #expect(s.contains("access_bpf"))
        #expect(s.contains("/Library/LaunchDaemons/\(BPFAccess.daemonLabel).plist"))
        #expect(s.contains("chmod g+rw /dev/bpf*"))
        #expect(s.contains("chown \"$TARGET_USER\" /dev/bpf*"))
        #expect(BPFAccess.launchDaemonPlist.contains("<string>\(BPFAccess.daemonLabel)</string>"))
    }

    @Test func grantAccessRejectsUnsafeUsernamesBeforeAnyPrivilegedWork() {
        for bad in ["o'malley", "x'; touch /tmp/pwned; '", "a b", "", "tab\tname", "new\nline"] {
            #expect(BPFAccess.grantAccess(username: bad) == .failed("Invalid username for BPF access grant: \(bad)"))
        }
    }
}
