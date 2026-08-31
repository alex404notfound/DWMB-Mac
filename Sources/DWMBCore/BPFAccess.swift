import Foundation

/// macOS replacement for the Windows "Npcap not found" flow. `/dev/bpf*` is root-only by
/// default; we install a Wireshark-style ChmodBPF LaunchDaemon (once, with an admin prompt).
public enum BPFAccess {
    public enum Status: Equatable, Sendable { case available; case denied(detail: String) }
    public enum GrantResult: Equatable, Sendable { case granted; case cancelled; case failed(String) }

    public static let daemonLabel = "com.dontwallopmebro.ChmodBPF"
    static let helperDir = "/Library/Application Support/DWMB"
    static let helperScriptPath = "\(helperDir)/ChmodBPF.sh"
    static let plistPath = "/Library/LaunchDaemons/\(daemonLabel).plist"

    public static func check() -> Status {
        var lastDetail = "No /dev/bpf device could be opened"
        for i in 0..<8 {
            let path = "/dev/bpf\(i)"
            let fd = open(path, O_RDWR)
            if fd >= 0 { close(fd); return .available }
            switch errno {
            case EBUSY: return .available            // in use by another capture — we do have permission
            case EACCES, EPERM: return .denied(detail: "Permission denied opening \(path)")
            default: lastDetail = "\(path): \(String(cString: strerror(errno)))"
            }
        }
        return .denied(detail: lastDetail)
    }

    public static var wiresharkChmodBPFInstalled: Bool {
        FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/org.wireshark.ChmodBPF.plist")
    }

    public static func missingAccessMessage(detail: String?) -> String {
        let tail = (detail?.isEmpty == false) ? "\n\nDetails: \(detail!)" : ""
        return """
        DWMB could not open a packet capture device (/dev/bpf*) on this Mac.

        DWMB needs read access to /dev/bpf* to read VATSIM network traffic — without it, packet capture cannot start.

        To fix this, click "Grant Access…". DWMB will install a small helper (the same approach Wireshark uses) that gives your user account capture access. You will be asked for an administrator password once.
        """ + tail
    }

    /// Runs the installer script with administrator privileges via osascript. Blocking —
    /// waits on an interactive admin prompt; never call on the main thread.
    public static func grantAccess(username: String = NSUserName()) -> GrantResult {
        // Conservative POSIX short-name charset. NSUserName() always satisfies this;
        // rejecting anything else keeps shell metacharacters out of the root command.
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !username.isEmpty, username.unicodeScalars.allSatisfy(allowed.contains) else {
            return .failed("Invalid username for BPF access grant: \(username)")
        }
        let b64 = Data(installerScript.utf8).base64EncodedString()
        let shell = "printf %s '\(b64)' | /usr/bin/base64 -D | /bin/bash -s -- '\(username)'"
        let apple = "do shell script \"\(shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", apple]
        let err = Pipe(); p.standardError = err; p.standardOutput = Pipe()
        do { try p.run() } catch { return .failed(error.localizedDescription) }
        p.waitUntilExit()
        let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if p.terminationStatus == 0 { return .granted }
        if stderr.contains("User canceled") || stderr.contains("(-128)") { return .cancelled }
        return .failed(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Scripts

    /// Runs at boot: force-create /dev/bpf* and hand group access to `access_bpf`.
    static let chmodBPFScript = """
    #!/bin/bash
    SYSCTL_MAX=$(sysctl -n debug.bpf_maxdevices 2>/dev/null || echo 256)
    MAX=256
    if [ "$MAX" -gt "$SYSCTL_MAX" ]; then MAX=$SYSCTL_MAX; fi
    CUR=0
    while [ "$CUR" -lt "$MAX" ]; do
      read -n 0 < /dev/bpf$CUR > /dev/null 2>&1
      CUR=$((CUR + 1))
    done
    chgrp access_bpf /dev/bpf*
    chmod g+rw /dev/bpf*
    """

    static let launchDaemonPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key><string>\(daemonLabel)</string>
        <key>RunAtLoad</key><true/>
        <key>ProgramArguments</key>
        <array><string>/bin/bash</string><string>\(helperScriptPath)</string></array>
    </dict>
    </plist>
    """

    /// One-time installer, run as root. `$1` is the user to grant access to.
    /// Besides the daemon it chowns the current devices to the user so capture works
    /// immediately (group membership only takes effect after the next login).
    static let installerScript = """
    #!/bin/bash
    set -euo pipefail
    TARGET_USER="$1"
    if ! dscl . -read /Groups/access_bpf >/dev/null 2>&1; then
      dseditgroup -o create -r "BPF access (DWMB)" access_bpf
    fi
    dseditgroup -o edit -a "$TARGET_USER" -t user access_bpf
    mkdir -p "\(helperDir)"
    cat > "\(helperScriptPath)" <<'CHMODBPF'
    \(chmodBPFScript)
    CHMODBPF
    chown root:wheel "\(helperScriptPath)"
    chmod 755 "\(helperScriptPath)"
    cat > "\(plistPath)" <<'PLIST'
    \(launchDaemonPlist)
    PLIST
    chown root:wheel "\(plistPath)"
    chmod 644 "\(plistPath)"
    launchctl bootout system "\(plistPath)" >/dev/null 2>&1 || true
    launchctl bootstrap system "\(plistPath)"
    /bin/bash "\(helperScriptPath)"
    chown "$TARGET_USER" /dev/bpf*
    """
}
