import AppKit
import Foundation

/// Resolves visual icons for MCP servers from local macOS apps/executables or GitHub org avatars for npm packages.
@MainActor
final class ServerIconService {
    private static let runnerExecutables: Set<String> = [
        "npx", "npm", "pnpx", "pnpm", "bunx", "bun", "yarn", "uvx", "uv", "pipx", "node", "deno", "python", "python3",
    ]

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

    private var cache: [String: NSImage] = [:]
    private var missedKeys: Set<String> = []
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Resolves the best available icon for `server`, returning `nil` if no custom app or org icon applies.
    func icon(for server: MCPServerConfig) async -> NSImage? {
        let key = cacheKey(for: server)
        if let cached = cache[key] {
            return cached
        }
        if missedKeys.contains(key) {
            return nil
        }

        // 1. Local macOS app / executable icon (e.g. safaridriver -> Safari, or binaries inside a .app bundle).
        if let localIcon = resolveLocalMacAppIcon(for: server) {
            cache[key] = localIcon
            return localIcon
        }

        // 2. GitHub org avatar for npm / uvx packages.
        if let org = resolveGitHubOrg(for: server),
           let avatar = await fetchGitHubAvatar(org: org) {
            cache[key] = avatar
            return avatar
        }

        missedKeys.insert(key)
        return nil
    }

    // MARK: - Resolution Helpers

    private func cacheKey(for server: MCPServerConfig) -> String {
        "\(server.command)|\(server.args.prefix(3).joined(separator: " "))"
    }

    private func resolveLocalMacAppIcon(for server: MCPServerConfig) -> NSImage? {
        let trimmed = server.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let executableName = URL(fileURLWithPath: expanded).lastPathComponent.lowercased()

        // Explicit mapping for system CLI helpers tied to a macOS app (e.g., /usr/bin/safaridriver).
        if let appPath = Self.knownMacAppExecutables[executableName],
           FileManager.default.fileExists(atPath: appPath) {
            return NSWorkspace.shared.icon(forFile: appPath)
        }

        // Skip generic package runners (`npx`, `uvx`, `node`, etc.) so they fall through to org avatars.
        if Self.runnerExecutables.contains(executableName) {
            return nil
        }

        // If the binary lives inside a `.app` bundle, use that `.app`'s icon.
        if let appBundlePath = enclosingAppBundlePath(for: expanded),
           FileManager.default.fileExists(atPath: appBundlePath) {
            return NSWorkspace.shared.icon(forFile: appBundlePath)
        }

        // Check if any argument references a `.app` bundle.
        for arg in server.args {
            let expandedArg = (arg as NSString).expandingTildeInPath
            if let appBundlePath = enclosingAppBundlePath(for: expandedArg),
               FileManager.default.fileExists(atPath: appBundlePath) {
                return NSWorkspace.shared.icon(forFile: appBundlePath)
            }
        }

        return nil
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
        let packageArg = extractPackageArgument(from: server)
        if let packageArg {
            // Scoped npm package: `@scope/pkg[@version]`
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
            for (keyword, org) in Self.packageKeywordToGitHubOrg {
                if loweredPkg.contains(keyword) {
                    return org
                }
            }
        }

        let loweredName = "\(server.name) \(server.slug)".lowercased()
        for (keyword, org) in Self.packageKeywordToGitHubOrg {
            if loweredName.contains(keyword) {
                return org
            }
        }

        return nil
    }

    private func extractPackageArgument(from server: MCPServerConfig) -> String? {
        let baseExecutable = URL(fileURLWithPath: server.command).lastPathComponent.lowercased()
        guard Self.runnerExecutables.contains(baseExecutable) else { return nil }

        let flagsTakingValue: Set<String> = ["-p", "--package", "--from", "--with", "--python", "--directory", "-C"]
        let subcommands: Set<String> = ["dlx", "exec", "run", "x", "tool"]

        var index = 0
        while index < server.args.count {
            let arg = server.args[index]
            if arg == "--" {
                return index + 1 < server.args.count ? server.args[index + 1] : nil
            }
            if flagsTakingValue.contains(arg) {
                index += 2
                continue
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            if subcommands.contains(arg.lowercased()) {
                index += 1
                continue
            }
            return arg
        }
        return nil
    }

    private func fetchGitHubAvatar(org: String) async -> NSImage? {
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
                  let image = NSImage(data: data) else {
                return nil
            }
            return image
        } catch {
            return nil
        }
    }
}
