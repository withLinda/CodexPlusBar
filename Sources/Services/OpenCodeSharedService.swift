import CryptoKit
import Darwin
import Foundation

/// OpenCode publishes service.json for local clients. Only use it when the
/// running OpenChamber desktop confirms it selected that same service.
enum OpenCodeSharedService {
    private struct Settings: Decodable {
        let useGlobalOpenCodeService: Bool?
        let desktopLocalPort: Int?
    }

    private struct Health: Decodable {
        let status: String
        let runtime: String
        let openCodeAuthSource: String?
        let opencodeBinarySource: String?
        let isOpenCodeReady: Bool
        let openCodeRunning: Bool
        let openCodePort: Int?
    }

    struct DesktopPaths {
        let settings: URL
        let registration: URL
        let controlSocket: URL

        init(home: URL, environment: [String: String]) throws {
            struct Launch: Decodable {
                let settingsPath: String
                let userDataDir: String
                let env: [String: String]
            }
            let support = home.appendingPathComponent("Library/Application Support")
            let file = support.appendingPathComponent("dev.openchamber.desktop/server-agent.json")
            let launch = try OpenCodeSharedService.read(file, limit: 64 * 1024, requirePrivate: false).map {
                guard let launch = try? JSONDecoder().decode(Launch.self, from: $0) else {
                    throw OpenCodeOpenAIAuthError.sharedServiceUnavailable
                }
                return launch
            }
            let settingsRoot = environment["OPENCHAMBER_DATA_DIR"] ?? home.appendingPathComponent(".config/openchamber").path
            let settingsPath = launch?.settingsPath ?? settingsRoot + "/settings.json"
            let profile = launch?.userDataDir ?? support.appendingPathComponent("OpenChamber").path
            let state = (launch?.env ?? environment)["XDG_STATE_HOME"] ?? home.appendingPathComponent(".local/state").path
            guard [settingsPath, profile, state].allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else {
                throw OpenCodeOpenAIAuthError.sharedServiceUnavailable
            }
            settings = URL(fileURLWithPath: settingsPath)
            registration = URL(fileURLWithPath: state).appendingPathComponent("opencode/service.json")
            let userData = URL(fileURLWithPath: profile).standardized
            let socket = userData.appendingPathComponent("run/server.sock")
            if socket.path.utf8.count <= 100 {
                controlSocket = socket
            } else {
                // OpenChamber's service protocol hashes the absolute profile path, not the socket path.
                let hash = SHA256.hash(data: Data(userData.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
                controlSocket = URL(fileURLWithPath: "/tmp/openchamber-\(getuid())/\(hash).sock")
            }
        }
    }

    struct Registration: Decodable {
        let pid: Int32
        let version: String
        let url: String
        let password: String

        func endpoint(health data: Data) throws -> URL {
            guard let health = try? JSONDecoder().decode(Health.self, from: data),
                  health.status == "ok", health.runtime == "desktop", health.isOpenCodeReady, health.openCodeRunning,
                  health.opencodeBinarySource == "shared-service",
                  health.openCodeAuthSource == "shared-service", let port = health.openCodePort,
                  (1...65535).contains(port), pid > 1, version.hasPrefix("2."), !password.isEmpty else {
                throw OpenCodeOpenAIAuthError.sharedServiceUnavailable
            }
            // Compare literal origins. Do not resolve a host name from the file,
            // or carry userinfo, a path or a query into authenticated requests.
            for host in ["127.0.0.1", "[::1]", "localhost"] {
                let origin = "http://\(host):\(port)"
                if url == origin || url == origin + "/" {
                    let numericHost = host == "localhost" ? "127.0.0.1" : host
                    if let endpoint = URL(string: "http://\(numericHost):\(port)") { return endpoint }
                }
            }
            throw OpenCodeOpenAIAuthError.sharedServiceUnavailable
        }
    }

    static func desktopPort(settings file: URL) throws -> Int? {
        guard let data = try read(file, limit: 16 * 1024 * 1024, requirePrivate: false) else { return nil }
        guard let settings = try? JSONDecoder().decode(Settings.self, from: data) else {
            throw OpenCodeOpenAIAuthError.sharedServiceUnavailable
        }
        guard settings.useGlobalOpenCodeService == true else { return nil }
        let port = settings.desktopLocalPort ?? 57123
        guard (1...65535).contains(port) else { throw OpenCodeOpenAIAuthError.sharedServiceUnavailable }
        return port
    }

    static func readRegistration(at file: URL) throws -> Registration {
        guard let data = try read(file, limit: 16 * 1024, requirePrivate: true),
              let registration = try? JSONDecoder().decode(Registration.self, from: data) else {
            throw OpenCodeOpenAIAuthError.sharedServiceUnavailable
        }
        return registration
    }

    private static func read(_ file: URL, limit: Int, requirePrivate: Bool) throws -> Data? {
        let path = file.path.hasPrefix("/var/") ? "/private" + file.path : file.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw OpenCodeOpenAIAuthError.sharedServiceUnavailable }
        defer { close(fd) }
        do { return try CloudPrivateFiles.read(descriptor: fd, limit: limit, requirePrivate: requirePrivate) }
        catch { throw OpenCodeOpenAIAuthError.sharedServiceUnavailable }
    }

    static func location(desktops: [Int32: String], desktopPort: Int, paths: DesktopPaths,
                         home: URL, session: URLSession) async throws -> OpenCodeLocalRuntime.ProcessLocation {
        guard !desktops.isEmpty else { throw OpenCodeOpenAIAuthError.localInstanceRequired }
        guard desktops.count == 1, let desktop = desktops.first else { throw OpenCodeOpenAIAuthError.ambiguousInstance }
        let owner = try listener(port: desktopPort, address: "127.0.0.1")
        let helper = desktop.value + "/Contents/Frameworks/OpenChamber Helper.app/Contents/MacOS/OpenChamber Helper"
        if owner != desktop.key {
            guard executablePath(pid: owner) == helper,
                  try isConnected(desktop: desktop.key, helper: owner, socket: paths.controlSocket.path) else {
                throw OpenCodeOpenAIAuthError.sharedServiceUnavailable
            }
        }
        let url = URL(string: "http://127.0.0.1:\(desktopPort)/health")!
        let health: Data
        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw OpenCodeOpenAIAuthError.sharedServiceUnavailable }
            health = data
        } catch {
            try Task.checkCancellation()
            throw OpenCodeOpenAIAuthError.sharedServiceUnavailable
        }
        let record = try readRegistration(at: paths.registration)
        let endpoint = try record.endpoint(health: health)
        guard let port = endpoint.port, let host = endpoint.host,
              try listener(port: port, address: host) == record.pid else { throw OpenCodeOpenAIAuthError.sharedServiceUnavailable }
        let authorization = "Basic " + Data("opencode:\(record.password)".utf8).base64EncodedString()
        return .init(pid: record.pid, authURL: home.appendingPathComponent(".local/share/opencode/auth.json"),
                     baseURL: endpoint, authorization: authorization, allowsLegacyHealth: false,
                     registeredVersion: record.version)
    }

    private static func executablePath(pid: Int32) -> String? {
        var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = proc_pidpath(pid, &bytes, UInt32(bytes.count))
        return count > 0 ? String(decoding: bytes.prefix(Int(count)), as: UTF8.self) : nil
    }

    private static func listener(port: Int, address: String) throws -> Int32 {
        let host = address == "::1" ? "[::1]" : address
        var pid: Int32?
        var matches = Set<Int32>()
        for field in try openFiles(["-a", "-u", String(geteuid()), "-iTCP:\(port)", "-sTCP:LISTEN"]) {
            if field.first == "p" { pid = Int32(field.dropFirst()) }
            if field == "n\(host):\(port)", let pid { matches.insert(pid) }
        }
        guard matches.count == 1, let owner = matches.first else {
            throw OpenCodeOpenAIAuthError.sharedServiceUnavailable
        }
        return owner
    }

    /// On macOS lsof reports an unnamed client's peer as `n->0x…`. The accepted
    /// socket in the helper has that same device ID and the bound profile path.
    private static func isConnected(desktop: Int32, helper: Int32, socket: String) throws -> Bool {
        var processID: Int32?
        var device: Substring?
        var peers = Set<Substring>()
        var serverSockets = Set<Substring>()
        for field in try openFiles(["-a", "-p", "\(desktop),\(helper)", "-U"]) {
            switch field.first {
            case "p": processID = Int32(field.dropFirst()); device = nil
            case "f": device = nil
            case "d": device = field.dropFirst()
            case "n" where processID == desktop && field.hasPrefix("n->0x"):
                peers.insert(field.dropFirst(3))
            case "n" where processID == helper && field.dropFirst() == socket:
                if let device, device.hasPrefix("0x"), let id = UInt64(device.dropFirst(2), radix: 16), id != 0 {
                    serverSockets.insert(device)
                }
            default: break
            }
        }
        return !serverSockets.isDisjoint(with: peers)
    }

    private static func openFiles(_ selectors: [String]) throws -> [Substring] {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-Fpfdn"] + selectors
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw OpenCodeOpenAIAuthError.sharedServiceUnavailable }
        let result = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw OpenCodeOpenAIAuthError.sharedServiceUnavailable }
        return String(decoding: result, as: UTF8.self).split(separator: "\n")
    }
}
