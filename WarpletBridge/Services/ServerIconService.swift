import AppKit
import Foundation

/// Resolves visual icon bytes for MCP servers from local macOS apps/executables or GitHub org avatars.
/// Returns encoded `Data` so stores remain free of `AppKit` image types.
@MainActor
final class ServerIconService {
    private static let knownMacAppExecutables: [String: String] = [
        "safaridriver": "/Applications/Safari.app",
        "xcrun": "/Applications/Xcode.app",
        "xcodebuild": "/Applications/Xcode.app",
        "osascript": "/System/Applications/Utilities/Script Editor.app",
        "shortcuts": "/System/Applications/Shortcuts.app",
    ]

    private static let npmScopeToGitHubOrg: [String: String] = [
        "playwright": "microsoft",
        "modelcontextprotocol": "modelcontextprotocol",
        "anthropic-ai": "anthropics",
        "openai": "openai",
        "google": "google",
        "supabase": "supabase",
        "linear": "linear",
        "stripe": "stripe",
        "figma": "figma",
        "cloudflare": "cloudflare",
        "vercel": "vercel",
        "sentry": "getsentry",
        "notionhq": "makenotion",
        "upstash": "upstash",
        "browserbasehq": "browserbase",
        "firecrawl": "mendableai",
        "github": "github",
        "gitlab": "gitlab",
        "slack": "slackapi",
        "atlassian": "atlassian",
        "aws": "aws",
        "azure": "Azure",
        "datadog": "DataDog",
        "neon": "neondatabase",
        "prisma": "prisma",
        "posthog": "PostHog",
        "raycast": "raycast",
        "obsidian": "obsidianmd",
    ]

    private static let packageKeywordToGitHubOrg: [String: String] = [
        "playwright": "microsoft",
        "notebooklm": "google",
        "github": "github",
        "gitlab": "gitlab",
        "supabase": "supabase",
        "linear": "linear",
        "stripe": "stripe",
        "figma": "figma",
        "cloudflare": "cloudflare",
        "vercel": "vercel",
        "sentry": "getsentry",
        "notion": "makenotion",
        "slack": "slackapi",
        "postgres": "postgres",
        "sqlite": "sqlite",
        "obsidian": "obsidianmd",
        "devonthink": "devon-technologies",
        "chrome": "ChromeDevTools",
        "puppeteer": "puppeteer",
    ]

    private var cache: [String: Data] = [:]
    private var missedKeys: Set<String> = []
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Resolves encoded icon image bytes (PNG/TIFF) for `server`, returning `nil` if no app or org icon applies.
    func iconData(for server: MCPServerConfig) async -> Data? {
        let key = cacheKey(for: server)
        if let cached = cache[key] {
            return cached
        }
        if missedKeys.contains(key) {
            return nil
        }

        if let localData = resolveLocalMacAppIconData(for: server) {
            cache[key] = localData
            return localData
        }

        if let org = resolveGitHubOrg(for: server),
           let avatarData = await fetchGitHubAvatarData(org: org) {
            cache[key] = avatarData
            return avatarData
        }

        missedKeys.insert(key)
        return nil
    }

    // MARK: - Resolution Helpers

    private func cacheKey(for server: MCPServerConfig) -> String {
        "\(server.command)|\(server.args.prefix(3).joined(separator: " "))"
    }

    private func resolveLocalMacAppIconData(for server: MCPServerConfig) -> Data? {
        let trimmed = server.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let executableName = URL(fileURLWithPath: expanded).lastPathComponent.lowercased()

        if let appPath = Self.knownMacAppExecutables[executableName],
           FileManager.default.fileExists(atPath: appPath) {
            return encodeIcon(NSWorkspace.shared.icon(forFile: appPath))
        }

        if ShellCommandTokenizer.runnerExecutables.contains(executableName) {
            return nil
        }

        if let appBundlePath = enclosingAppBundlePath(for: expanded),
           FileManager.default.fileExists(atPath: appBundlePath) {
            return encodeIcon(NSWorkspace.shared.icon(forFile: appBundlePath))
        }

        for arg in server.args {
            let expandedArg = (arg as NSString).expandingTildeInPath
            if let appBundlePath = enclosingAppBundlePath(for: expandedArg),
               FileManager.default.fileExists(atPath: appBundlePath) {
                return encodeIcon(NSWorkspace.shared.icon(forFile: appBundlePath))
            }
        }

        return nil
    }

    private func encodeIcon(_ image: NSImage) -> Data? {
        let size = NSSize(width: 64, height: 64)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep else { return image.tiffRepresentation }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    private func enclosingAppBundlePath(for path: String) -> String? {
        guard path.contains(".app") else { return nil }
        var url = URL(fileURLWithPath: path)
        while url.path != "/" && !url.path.isEmpty {
            if url.pathExtension.lowercased() == "app" {
                return url.path
            }
            let parent = url.deletingLastPathComponent()
            if parent == url { break }
            url = parent
        }
        return nil
    }

    private func resolveGitHubOrg(for server: MCPServerConfig) -> String? {
        let baseExecutable = URL(fileURLWithPath: server.command).lastPathComponent.lowercased()
        if ShellCommandTokenizer.runnerExecutables.contains(baseExecutable),
           let packageArg = ShellCommandTokenizer.extractTargetPackageOrScript(from: server.args) {
            if packageArg.hasPrefix("@"), let slash = packageArg.firstIndex(of: "/") {
                let scope = String(packageArg[packageArg.index(after: packageArg.startIndex)..<slash]).lowercased()
                if let mapped = Self.npmScopeToGitHubOrg[scope] {
                    return mapped
                }
                if !scope.isEmpty {
                    return scope
                }
            }

            let loweredPkg = packageArg.lowercased()
            for (keyword, org) in Self.packageKeywordToGitHubOrg where loweredPkg.contains(keyword) {
                return org
            }
        }

        let loweredName = "\(server.name) \(server.slug)".lowercased()
        for (keyword, org) in Self.packageKeywordToGitHubOrg where loweredName.contains(keyword) {
            return org
        }

        return nil
    }

    private func fetchGitHubAvatarData(org: String) async -> Data? {
        guard let encodedOrg = org.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://github.com/\(encodedOrg).png?size=64") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.cachePolicy = .returnCacheDataElseLoad

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  NSImage(data: data) != nil else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }
}
