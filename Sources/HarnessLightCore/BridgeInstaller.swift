import AppKit
import Foundation

/// The DeepSeek Harness half of this product is a Host plugin: it is the only
/// thing that can see Harness's live agent and move its model selection. This
/// type stages the copy shipped inside the app and reports whether the desktop
/// profile already loads it.
///
/// Installation itself goes through DeepSeek Harness's own **Plugins → Add
/// plugin** flow. It deliberately does not rewrite the profile: Harness's CLI
/// refuses to manage the `desktop` profile while the Electron app owns it, and
/// hand-editing `package.json`/`node_modules` behind a live Host is exactly the
/// kind of change that breaks other plugins.
public struct BridgeInstallStatus: Equatable, Sendable {
    /// A staged copy exists under Application Support.
    public var staged: Bool
    /// The installed Harness profile lists the bundle.
    public var inProfile: Bool
    /// Harness wrote a heartbeat recently, so the plugin is live.
    public var online: Bool
    public var heartbeatVersion: String?
    public var profileDirectory: URL
    public var pluginURL: URL

    public init(
        staged: Bool, inProfile: Bool, online: Bool, heartbeatVersion: String?,
        profileDirectory: URL, pluginURL: URL
    ) {
        self.staged = staged
        self.inProfile = inProfile
        self.online = online
        self.heartbeatVersion = heartbeatVersion
        self.profileDirectory = profileDirectory
        self.pluginURL = pluginURL
    }
}

public enum BridgeInstallError: Error, Equatable {
    case pluginMissing
    case copyFailed(String)
}

extension BridgeInstallError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .pluginMissing:
            return "应用内没有找到桥接插件（HarnessLightBridge）。请重新安装 迈从滑祖器。"
        case .copyFailed(let reason):
            return "复制桥接插件失败：\(reason)"
        }
    }
}

public final class BridgeInstaller {
    public static let bundleName = "harness-light-bridge"
    public static let resourceName = "HarnessLightBridge"

    private let fileManager = FileManager.default

    public init() {}

    /// Copy shipped inside `HarnessLight.app/Contents/Resources/`.
    public var bundledPluginURL: URL? {
        if let resources = Bundle.main.resourceURL {
            let candidate = resources.appendingPathComponent(Self.resourceName, isDirectory: true)
            if fileManager.fileExists(atPath: candidate.path) { return candidate }
        }
        // Development fallback: next to the executable's package root.
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        var root = executable.deletingLastPathComponent()
        for _ in 0..<4 {
            let candidate = root.appendingPathComponent("bridge-plugin", isDirectory: true)
            if fileManager.fileExists(atPath: candidate.path) { return candidate }
            root = root.deletingLastPathComponent()
        }
        return nil
    }

    /// Stable, user-visible copy. DeepSeek Harness's plugin page needs one
    /// directory that survives app updates, and the user needs one folder to
    /// pick in Finder.
    public var stagedPluginURL: URL {
        SupportPaths.applicationSupport.appendingPathComponent("bridge-plugin", isDirectory: true)
    }

    /// DSH profiles live under `~/.dsh/profiles/<name>`; the desktop app uses
    /// `desktop`, which is the only profile this app targets.
    public var profileDirectory: URL {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let preferred = home.appendingPathComponent(".dsh/profiles/desktop", isDirectory: true)
        if fileManager.fileExists(atPath: preferred.path) { return preferred }
        return home.appendingPathComponent(".dsh/profiles", isDirectory: true)
    }

    public func status(bridge: BridgeClient = BridgeClient()) -> BridgeInstallStatus {
        let health = bridge.health()
        return BridgeInstallStatus(
            staged: fileManager.fileExists(atPath: stagedPluginURL.path),
            inProfile: profileListsBundle(),
            online: health.isOnline,
            heartbeatVersion: health.heartbeat?.version,
            profileDirectory: profileDirectory,
            pluginURL: stagedPluginURL
        )
    }

    /// Copies the bundled plugin to Application Support. Returns the staged URL.
    /// Safe to call repeatedly; the previous copy is replaced.
    @discardableResult
    public func stage() throws -> URL {
        guard let source = bundledPluginURL else { throw BridgeInstallError.pluginMissing }
        do {
            if fileManager.fileExists(atPath: stagedPluginURL.path) {
                try fileManager.removeItem(at: stagedPluginURL)
            }
            try fileManager.createDirectory(
                at: stagedPluginURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: source, to: stagedPluginURL)
            return stagedPluginURL
        } catch {
            throw BridgeInstallError.copyFailed(error.localizedDescription)
        }
    }

    /// Stages, then shows the folder in Finder so the user can pick it in
    /// DeepSeek Harness's plugin page.
    @discardableResult
    public func stageAndReveal() -> URL? {
        guard let url = try? stage() else { return nil }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return url
    }

    // MARK: - Profile inspection (read-only)

    public var profileManifestURL: URL {
        profileDirectory.appendingPathComponent("package.json")
    }

    /// One-click install used by the distribution package's postinstall.
    /// Copies the bundled plugin into the desktop profile and adds it to the
    /// profile manifest (dependency + bundle list), so the user does not have
    /// to pick the folder in Harness's plugin page.
    @discardableResult
    public func installForUser(home: URL) throws -> String {
        guard let source = bundledPluginURL else { throw BridgeInstallError.pluginMissing }
        let profile = home.appendingPathComponent(".dsh/profiles/desktop", isDirectory: true)
        let manifest = profile.appendingPathComponent("package.json")
        guard fileManager.fileExists(atPath: profile.path),
              fileManager.fileExists(atPath: manifest.path) else {
            throw BridgeInstallError.copyFailed("没有找到 DSH 的 desktop profile，请先打开一次 DeepSeek Harness")
        }
        let destination = profile
            .appendingPathComponent("node_modules", isDirectory: true)
            .appendingPathComponent(Self.bundleName, isDirectory: true)
        do {
            try? fileManager.removeItem(at: destination)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: source, to: destination)

            let data = try Data(contentsOf: manifest)
            guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw BridgeInstallError.copyFailed("profile 的 package.json 不是对象")
            }
            var dependencies = root["dependencies"] as? [String: Any] ?? [:]
            dependencies[Self.bundleName] = "file:./node_modules/\(Self.bundleName)"
            root["dependencies"] = dependencies

            var dsh = root["dsh"] as? [String: Any] ?? [:]
            var profileSection = dsh["profile"] as? [String: Any] ?? [:]
            var bundles = profileSection["bundles"] as? [String] ?? []
            if !bundles.contains(Self.bundleName) { bundles.append(Self.bundleName) }
            profileSection["bundles"] = bundles
            dsh["profile"] = profileSection
            root["dsh"] = dsh

            let next = try JSONSerialization.data(
                withJSONObject: root, options: [.prettyPrinted, .sortedKeys]
            )
            try next.write(to: manifest, options: .atomic)
            return destination.path
        } catch let error as BridgeInstallError {
            throw error
        } catch {
            throw BridgeInstallError.copyFailed(error.localizedDescription)
        }
    }

    public func profileListsBundle() -> Bool {
        guard let data = try? Data(contentsOf: profileManifestURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dsh = object["dsh"] as? [String: Any],
              let profile = dsh["profile"] as? [String: Any],
              let bundles = profile["bundles"] as? [String]
        else { return false }
        return bundles.contains(Self.bundleName)
    }
}
