import Foundation

/// Maps a working directory to its Project: the git repository containing it (CONTEXT.md).
///
/// - Worktrees (a `.git` *file* pointing at `<repo>/.git/worktrees/<name>`) resolve to the main repo.
/// - A coding agent's worktree folder (`AgentWorktree`) that no longer exists is named by its repo.
/// - T3 scratch folders have no Project.
/// - A directory that no longer exists, with no repository above it, is named by its last path component.
/// - Anything else outside a repository has no Project.
public final class ProjectResolver: @unchecked Sendable {
    public static let noProject = ""

    private var cache: [String: String] = [:]
    private let lock = NSLock()
    private let fm = FileManager.default
    private let home: String

    public convenience init() { self.init(home: Paths.home) }

    init(home: URL) {
        self.home = (home.resolvingSymlinksInPath().path as NSString).standardizingPath
    }

    /// Returns the Project key (repo root path), a bare name for deleted paths, or `noProject`.
    public func project(for cwd: String?) -> String {
        guard let cwd, cwd.hasPrefix("/") else { return Self.noProject }
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[cwd] { return hit }
        let resolved = resolve(cwd)
        cache[cwd] = resolved
        return resolved
    }

    public static func displayName(_ project: String) -> String {
        project.isEmpty ? "No project" : (project as NSString).lastPathComponent
    }

    private func resolve(_ cwd: String) -> String {
        let standardized = (cwd as NSString).standardizingPath
        let worktree = agentWorktree(at: standardized)
        if let worktree, worktree.repo == nil { return Self.noProject }
        // An agent's worktree is never inside the repo it checks out, so stop at its parent.
        if let repo = repository(containing: standardized, stoppingAt: worktree?.parent) { return repo }
        if !fm.fileExists(atPath: standardized) {
            return worktree?.repo ?? (standardized as NSString).lastPathComponent
        }
        return Self.noProject
    }

    private func agentWorktree(at path: String) -> AgentWorktree? {
        // A log can spell the home path through a symlink. Canonicalizing a deleted
        // checkout cannot resolve that alias, but the home directory still exists.
        // Check the deepest candidate first, since an alias can sit inside another worktree.
        for component in path.split(separator: "/").reversed() where component == ".t3" || component == ".codex" {
            let prefix = String(path[..<component.startIndex].dropLast())
            let candidateHome = prefix.isEmpty ? "/" : prefix
            guard let worktree = AgentWorktree(path, home: candidateHome) else { continue }
            if candidateHome == home { return worktree }
            let canonical = URL(fileURLWithPath: candidateHome).resolvingSymlinksInPath().path
            if (canonical as NSString).standardizingPath == home { return worktree }
        }
        return nil
    }

    private func repository(containing path: String, stoppingAt parent: String?) -> String? {
        var dir = path
        while dir != "/" && !dir.isEmpty {
            // A symlink at the boundary may point directly at a live checkout.
            let atBoundary = dir == parent
            if atBoundary, (try? fm.destinationOfSymbolicLink(atPath: dir)) == nil { break }
            if !atBoundary, let cached = cache[dir], cached.hasPrefix("/") { return cached }
            let git = (dir as NSString).appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: git, isDirectory: &isDir) {
                let root = isDir.boolValue ? dir : (mainRepo(fromGitFile: git) ?? dir)
                cache[dir] = root
                return root
            }
            if atBoundary { break }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// `gitdir: /repo/.git/worktrees/name` → `/repo`. Submodules (`.git/modules/…`) keep their own dir.
    private func mainRepo(fromGitFile path: String) -> String? {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8),
              let line = contents.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") })
        else { return nil }
        var gitdir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if !gitdir.hasPrefix("/") {
            gitdir = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(gitdir)
        }
        gitdir = (gitdir as NSString).standardizingPath
        guard let range = gitdir.range(of: "/.git/worktrees/") else { return nil }
        return String(gitdir[..<range.lowerBound])
    }
}

/// Where coding agents put the throwaway checkouts they work in, which they delete when done. The
/// folder of a deleted one names the repo it checked out, while its own name is an id.
private struct AgentWorktree {
    /// The folder holding the checkout, where looking for its repository stops.
    let parent: String
    /// The repository's folder name; nil for a scratch folder with no repository.
    let repo: String?

    init?(_ path: String, home: String) {
        let prefix = home.hasSuffix("/") ? home : home + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/")
        guard parts.count >= 3 else { return nil }
        if parts[0] == ".t3", parts[1] == "worktrees", parts.count >= 4 {
            // T3 Code: ~/.t3/worktrees/<repo>/<id>
            parent = prefix + parts.prefix(3).joined(separator: "/")
            repo = String(parts[2])
        } else if parts[0] == ".codex", parts[1] == "worktrees", parts.count >= 4 {
            // Codex: ~/.codex/worktrees/<id>/<repo>
            parent = prefix + parts.prefix(3).joined(separator: "/")
            repo = String(parts[3])
        } else if parts[0] == ".t3", parts[1] == "scratch" {
            parent = prefix + ".t3/scratch"
            repo = nil
        } else {
            return nil
        }
    }
}
