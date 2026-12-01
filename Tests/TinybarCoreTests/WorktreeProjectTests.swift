import Foundation
@testable import TinybarCore
import Testing

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Test func deletedAgentWorktreesResolveToTheirRepo() throws {
    let home = try tempDir()
    defer { try? FileManager.default.removeItem(at: home) }
    let resolver = ProjectResolver(home: home)
    let t3 = home.path + "/.t3/worktrees/shop/t3-4d558998-acfce8ebd1d91371"
    #expect(resolver.project(for: t3) == "shop")
    #expect(resolver.project(for: t3 + "/apps/ios") == "shop")
    #expect(resolver.project(for: home.path + "/.codex/worktrees/a1b2/shop/src") == "shop")
    #expect(resolver.project(for: home.path + "/.t3/scratch/2026-11-13-a-question-8fae4292") == ProjectResolver.noProject)
    #expect(resolver.project(for: home.path + "/missing/src") == "src")
}

@Test func deletedAgentWorktreeIgnoresUnrelatedGitAncestor() throws {
    let home = try tempDir()
    defer { try? FileManager.default.removeItem(at: home) }
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".git"), withIntermediateDirectories: false)
    let resolver = ProjectResolver(home: home)
    #expect(resolver.project(for: home.path) == home.path)
    #expect(resolver.project(for: home.path + "/.t3/worktrees/shop/w1") == "shop")
    #expect(resolver.project(for: home.path + "/.codex/worktrees/w1/shop/src") == "shop")
    #expect(resolver.project(for: home.path + "/.t3/scratch/question") == ProjectResolver.noProject)
}

@Test func similarlyNamedFoldersInsideAnOrdinaryRepoKeepItsProject() throws {
    let home = try tempDir()
    defer { try? FileManager.default.removeItem(at: home) }
    let repo = home.appendingPathComponent("code/shop")
    let scratch = repo.appendingPathComponent(".t3/scratch/example")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: false)
    let resolver = ProjectResolver(home: home)
    #expect(resolver.project(for: scratch.path) == repo.path)
    #expect(resolver.project(for: repo.appendingPathComponent(".codex/worktrees/1234/other/src").path) == repo.path)
}

@Test(arguments: ["alias", ".t3/alias", ".codex/alias", "home/.t3/worktrees/outer/link"])
func deletedAgentWorktreeRecognizesAnAliasOfTheHomeDirectory(aliasPath: String) throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let home = dir.appendingPathComponent("home")
    let alias = dir.appendingPathComponent(aliasPath)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: home)
    let resolver = ProjectResolver(home: home)
    #expect(resolver.project(for: alias.appendingPathComponent(".t3/worktrees/shop/gone").path) == "shop")
    #expect(resolver.project(for: alias.appendingPathComponent(".codex/worktrees/a1b2/shop/src").path) == "shop")
    #expect(resolver.project(for: alias.appendingPathComponent(".t3/scratch/question").path) == ProjectResolver.noProject)
}

@Test func liveAgentWorktreeResolvesToMainRepo() throws {
    let home = try tempDir()
    defer { try? FileManager.default.removeItem(at: home) }
    let repo = home.appendingPathComponent("code/shop")
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees/w1"), withIntermediateDirectories: true)
    let wt = home.appendingPathComponent(".t3/worktrees/shop/w1")
    try FileManager.default.createDirectory(at: wt.appendingPathComponent("app"), withIntermediateDirectories: true)
    try "gitdir: \(repo.path)/.git/worktrees/w1\n".write(to: wt.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    let alias = home.appendingPathComponent(".t3/worktrees/alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: wt)
    let resolver = ProjectResolver(home: home)
    let live = resolver.project(for: wt.appendingPathComponent("app").path)
    let deleted = resolver.project(for: home.path + "/.codex/worktrees/w2/shop/src")
    #expect(live == repo.path)
    #expect(resolver.project(for: alias.appendingPathComponent("app").path) == repo.path)
    #expect(resolver.project(for: alias.appendingPathComponent("app/deleted").path) == repo.path)
    let today = DayKey.daysAgo(0)
    let rows = [live, deleted].map {
        DailyUsage(day: today, provider: .codex, model: "gpt-test", project: $0, tokens: TokenCounts(output: 5))
    }
    let summary = UsageSummary.build(rows: rows, range: .today, prices: PriceTable(prices: [:], fetchedAt: nil))
    #expect(summary.projects.map(\.id) == [repo.path])
    #expect(summary.projects.map(\.tokens) == [10])
}

@Test func deletedRepoLocalWorktreesKeepTheirContainingProject() throws {
    let home = try tempDir()
    defer { try? FileManager.default.removeItem(at: home) }
    let repo = home.appendingPathComponent("code/shop")
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
    let resolver = ProjectResolver(home: home)
    #expect(resolver.project(for: repo.appendingPathComponent(".claude/worktrees/agent-1/src").path) == repo.path)
    #expect(resolver.project(for: repo.appendingPathComponent("worktrees/topic").path) == repo.path)
}
