import Foundation
import Testing
@testable import TinybarCore

@Test(arguments: [".bun/bin", ".volta/bin", "bin", ".nix-profile/bin", ".local/state/nix/profile/bin"])
func locateCLIFindsAdditionalInstallFolders(folder: String) throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let name = "tinybar-test-\(UUID().uuidString)"
    let executable = try makeExecutable(name, in: folder, home: home)
    #expect(Paths.locateCLI(name, home: home) == executable)

    let local = try makeExecutable(name, in: ".local/bin", home: home)
    #expect(Paths.locateCLI(name, home: home) == local)
}

@Test func cliDirectoriesKeepExistingLookupOrder() {
    let home = URL(fileURLWithPath: "/test-home", isDirectory: true)
    let local = home.appendingPathComponent(".local/bin").path
    let system = ["/opt/homebrew/bin", "/usr/local/bin"]
    let additional = ["/test-home/.bun/bin", "/test-home/.volta/bin", "/test-home/bin", "/test-home/.nix-profile/bin", "/test-home/.local/state/nix/profile/bin"]
    let nix = ["/etc/profiles/per-user/\(NSUserName())/bin", "/run/current-system/sw/bin", "/nix/var/nix/profiles/default/bin"]
    #expect(Paths.cliDirectories(home: home) == [local] + system + additional + nix)
    #expect(Paths.cliDirectories(home: home, systemFirst: true) == system + [local] + additional + nix)
}

@Test func cliPATHIncludesVoltaBeforeSystemFallbacksAndKeepsInheritedPATH() {
    let home = URL(fileURLWithPath: "/test-home", isDirectory: true)
    let inherited = "/test/custom:/other/bin"
    let nix = [
        "/test-home/.nix-profile/bin", "/test-home/.local/state/nix/profile/bin",
        "/etc/profiles/per-user/\(NSUserName())/bin", "/run/current-system/sw/bin", "/nix/var/nix/profiles/default/bin",
    ]
    let path = Paths.cliPATH(inherited: inherited, home: home)
    let directories = path.components(separatedBy: ":")
    #expect(directories == [
        "/opt/homebrew/bin", "/usr/local/bin", "/test-home/.local/bin",
        "/test-home/.bun/bin", "/test-home/.volta/bin", "/test-home/bin",
        "/usr/bin", "/bin", "/test/custom", "/other/bin",
    ] + nix)
    // Nix's coreutils never shadow the system's for a launched CLI.
    #expect(Paths.cliPATH(inherited: nil, home: home).hasSuffix(":/usr/bin:/bin:" + nix.joined(separator: ":")))
}

private func makeExecutable(_ name: String, in folder: String, home: URL) throws -> String {
    let directory = home.appendingPathComponent(folder, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let executable = directory.appendingPathComponent(name)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    return executable.path
}
