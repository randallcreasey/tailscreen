import Foundation
import Network

public struct TailscalePeer: Identifiable, Sendable, Equatable {
    public let id: String
    public let hostName: String
    public let dnsName: String
    public let os: String
    public let online: Bool
    public let ipv4: String?
    public let ipv6: String?
    public let active: Bool
    public var vncReachable: Bool?

    public var bestAddress: String {
        ipv4 ?? (dnsName.isEmpty ? hostName : dnsName)
    }

    public var displayName: String {
        if !hostName.isEmpty { return hostName }
        if !dnsName.isEmpty {
            return dnsName.split(separator: ".").first.map(String.init) ?? dnsName
        }
        return ipv4 ?? id
    }
}

public enum TailscaleError: LocalizedError {
    case cliNotFound
    case executionFailed(String)
    case invalidJSON

    public var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return "Tailscale CLI was not found. Make sure Tailscale.app is installed and running."
        case .executionFailed(let msg):
            return "Tailscale status failed: \(msg)"
        case .invalidJSON:
            return "Could not parse output from `tailscale status --json`. If it prints valid JSON in Terminal, install the Tailscale CLI wrapper at /usr/local/bin/tailscale (see README)."
        }
    }
}

public enum TailscaleService {
    private static let candidatePaths = [
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale"
    ]

    public static func findCLIBinary() -> String? {
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func fetchPeers() async throws -> [TailscalePeer] {
        guard let binary = findCLIBinary() else {
            throw TailscaleError.cliNotFound
        }

        do {
            let data = try await runStatusJSON(binary: binary, viaShell: false)
            return try parseStatusJSON(data)
        } catch {
            // Directly executing the Tailscale app bundle binary can fail to
            // return parseable JSON when launched from a GUI app (seen Dec 14,
            // 2026 on a MacBook Air: Tailscale 1.104.2, macOS 27, same command
            // prints valid JSON in Terminal, and works when run through the
            // /usr/local/bin/tailscale shell wrapper). Retry through /bin/sh,
            // which is exactly what that wrapper does.
            let data = try await runStatusJSON(binary: binary, viaShell: true)
            return try parseStatusJSON(data)
        }
    }

    /// Runs `<binary> status --json` and returns its stdout. When `viaShell`
    /// is true the command goes through `/bin/sh -c`, matching the
    /// /usr/local/bin/tailscale wrapper script.
    private static func runStatusJSON(binary: String, viaShell: Bool) async throws -> Data {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                if viaShell {
                    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                    proc.arguments = ["-c", "\"\(binary)\" status --json"]
                } else {
                    proc.executableURL = URL(fileURLWithPath: binary)
                    proc.arguments = ["status", "--json"]
                }
                let stdout = Pipe()
                let stderr = Pipe()
                proc.standardOutput = stdout
                proc.standardError = stderr
                do {
                    try proc.run()
                    let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    if proc.terminationStatus != 0 {
                        let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit \(proc.terminationStatus)"
                        continuation.resume(throwing: TailscaleError.executionFailed(msg))
                        return
                    }
                    continuation.resume(returning: outData)
                } catch {
                    continuation.resume(throwing: TailscaleError.executionFailed(error.localizedDescription))
                }
            }
        }
    }

    public static func parseStatusJSON(_ data: Data) throws -> [TailscalePeer] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let peerMap = root["Peer"] as? [String: [String: Any]] else {
            throw TailscaleError.invalidJSON
        }

        var peers: [TailscalePeer] = []
        for (key, obj) in peerMap {
            let id = (obj["ID"] as? String) ?? key
            let hostName = (obj["HostName"] as? String) ?? ""
            let rawDNS = (obj["DNSName"] as? String) ?? ""
            let dnsName = rawDNS.hasSuffix(".") ? String(rawDNS.dropLast()) : rawDNS
            let os = (obj["OS"] as? String) ?? ""
            let online = (obj["Online"] as? Bool) ?? false
            let active = (obj["Active"] as? Bool) ?? false
            let ips = (obj["TailscaleIPs"] as? [String]) ?? []
            let ipv4 = ips.first { $0.contains(".") }
            let ipv6 = ips.first { $0.contains(":") }

            peers.append(TailscalePeer(
                id: id,
                hostName: hostName,
                dnsName: dnsName,
                os: os,
                online: online,
                ipv4: ipv4,
                ipv6: ipv6,
                active: active,
                vncReachable: nil
            ))
        }

        return peers.sorted { lhs, rhs in
            if lhs.online != rhs.online { return lhs.online && !rhs.online }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    public static func probeTCP(host: String, port: UInt16, timeout: TimeInterval = 0.8) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        final class ProbeGate: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            private let conn: NWConnection
            private let continuation: CheckedContinuation<Bool, Never>

            init(conn: NWConnection, continuation: CheckedContinuation<Bool, Never>) {
                self.conn = conn
                self.continuation = continuation
            }

            func finish(_ value: Bool) {
                lock.lock()
                defer { lock.unlock() }
                guard !done else { return }
                done = true
                conn.cancel()
                continuation.resume(returning: value)
            }
        }

        return await withCheckedContinuation { continuation in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let gate = ProbeGate(conn: conn, continuation: continuation)

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.finish(true)
                case .failed, .cancelled:
                    gate.finish(false)
                default:
                    break
                }
            }

            conn.start(queue: DispatchQueue.global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                gate.finish(false)
            }
        }
    }
}
