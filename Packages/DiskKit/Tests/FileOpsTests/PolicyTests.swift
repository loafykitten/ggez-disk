import DiskKit
@testable import FileOps
import Foundation
import Testing

struct PolicyTests {
    private let policy = SafetyPolicy(ownApp: "/Applications/GGEZ System.app")
    private static let home = NSHomeDirectory()

    /// "~" stands for the home folder.
    private static let forbidden: [String] = [
        "/", "/Users", "/Applications", "/Library", "/System", "/System/Library/Fonts", "/usr", "/usr/bin",
        "/usr/local",
        "/bin", "/sbin/mount", "/opt", "/opt/homebrew", "/private", "/private/var", "/private/var/db",
        "/private/var/db/anything", "/private/etc/hosts", "/private/var/vm", "/Library/Keychains/x", "/Volumes",
        "/Volumes/Anything", "~", "~/Library", "~/Documents", "~/Desktop", "~/.Trash",
        "~/Library/Application Support", "~/Library/Keychains/login.keychain-db",
        "~/Library/Mobile Documents", "~/.Trash/old.zip", "/Users/Shared", "/Users/someone-else",
        "/Users/someone-else/Documents", "/Applications/GGEZ System.app",
        "/Applications/GGEZ System.app/Contents/Info.plist",
        // The same places by other spellings.
        "/System/Volumes/Data", "/System/Volumes/Data/Users", "/System/Volumes/Data~",
        "/System/Volumes/Data/private/var/db", "/system/library", "/USERS", "/users/someone-else/documents",
        "/System/Volumes/Data/.Spotlight-V100", "/System/Volumes/Data/usr/local", "/.fseventsd",
    ].map(expand)

    private static let permitted: [String] = [
        "~/Documents/report.pdf", "~/Library/Caches/com.example", "~/Movies/holiday.mov",
        "/System/Volumes/Data~/Documents/report.pdf", "/Applications/Example.app", "/usr/local/bin/tool",
        "/opt/homebrew/Cellar", "/Library/Caches/com.example", "/Users/Shared/big.iso", "/private/tmp/x",
    ].map(expand)

    private static func expand(_ path: String) -> String {
        path.replacing("~", with: home)
    }

    @Test(arguments: forbidden)
    func refuses(path: String) {
        #expect(policy.refusal(for: path) != nil)
    }

    @Test(arguments: ["", "relative/path", "/Users/../System", "/tmp/./x", "/a//b", "/a/b/", "/a\0b"])
    func refusesUnclearPaths(path: String) {
        #expect(policy.refusal(for: path) == .notAbsolute)
    }

    @Test(arguments: permitted)
    func allows(path: String) {
        #expect(policy.refusal(for: path) == nil)
    }

    @Test func displayFilterMatchesLiveRefusal() {
        let filter = policy.makeDisplayFilter(forRoot: "/")
        for path in Self.forbidden {
            #expect(!filter.allows(path), "\(path)")
        }
        for path in Self.permitted {
            #expect(filter.allows(path), "\(path)")
        }
    }

    @Test func refusesFoldersHoldingThisApp() {
        let policy = SafetyPolicy(ownApp: "/Users/someone/Apps/Tools/GGEZ System.app")
        #expect(policy.refusal(for: "/Users/someone/Apps") == .thisApp)
        #expect(policy.refusal(for: "/Users/someone/Apps/Other.app") == nil)
    }

    @Test(arguments: [[""], ["/"], ["/nope/missing"], [], ["/private/tmp", "/nope/missing"]])
    func brokenConfinementAllowsNothing(confinement: [String]) {
        let policy = SafetyPolicy(confinement: confinement)
        #expect(policy.refusal(for: Self.home + "/Documents/report.pdf") == .outsideTestArea)
        #expect(policy.refusal(for: "/private/tmp/x") == .outsideTestArea)
        #expect(policy.refusal(forDestination: "/private/tmp") == .outsideTestArea)
    }

    @Test func protectsHomesAnywhere() {
        let policy = SafetyPolicy(ownApp: "/x.app", homes: ["/Volumes/Storage 2/Homes/ember"])
        for path in ["", "/Homes", "/Homes/ember", "/Homes/ember/Documents", "/Homes/ember/Library/Keychains/x"] {
            #expect(policy.refusal(for: "/Volumes/Storage 2" + path) != nil, "\(path)")
        }
        #expect(policy.refusal(for: "/Volumes/Storage 2/Homes/ember/Documents/a.txt") == nil)
        #expect(policy.refusal(for: "/Volumes/Storage 2/Homes/other") == nil)

        // Unicode Prepend characters (e.g. U+0600) merge with "/" in Swift grapheme clusters.
        let prepend = SafetyPolicy(ownApp: "/x.app", homes: ["/Volumes/Storage/Homes\u{0600}/ember"])
        #expect(prepend.refusal(for: "/Volumes/Storage/Homes\u{0600}") == .containsProtected)
        #expect(prepend.refusal(for: "/Volumes/Storage/Homes\u{0600}/ember") == .standardFolder)
        #expect(prepend.refusal(for: "/Volumes/Drive\u{0600}") == .driveItself)
        #expect(prepend.refusal(for: "/Volumes/Drive\u{0600}/ordinary.txt") == nil)

        // Uppercase sequences that only compose after lowercasing (e.g. J+caron -> U+01F0).
        let composed = SafetyPolicy(ownApp: "/x.app", homes: ["/Volumes/Storage/J\u{030C}/ember"])
        #expect(composed.refusal(for: "/Volumes/Storage/\u{01F0}") == .containsProtected)
        #expect(composed.refusal(for: "/Volumes/Storage/\u{01F0}/ember") == .standardFolder)
    }

    @Test func namesStartingWithACombiningMarkKeepTheirFolder() {
        // Swift sees "/" and a following accent as one character, but the file system doesn't.
        for path in ["/usr/\u{0301}x", "/System/\u{0301}x", "/Library/Keychains/\u{0301}x"] {
            #expect(policy.refusal(for: path) != nil, "\(path.debugDescription)")
            #expect(policy.refusal(forDestination: path) == .systemItem, "\(path.debugDescription)")
        }
        #expect(policy.refusal(for: "/usr/local/\u{0301}x") == nil)
        #expect(policy.refusal(for: "/Volumes/Drive/\u{0301}x") == nil)
        #expect(policy.refusal(for: "/Volumes/\u{0301}x") == .driveItself)
    }

    @Test(.enabled(if: TestDrives.areMounted)) func confinementStaysOnTheTestDrives() {
        let policy = TestDrives.policy
        #expect(policy.refusal(for: "/Volumes/GGEZTest/Movies") == nil)
        #expect(policy.refusal(for: "/Volumes/GGEZTest/Movies/Wedding.mp4") == nil)
        #expect(policy.refusal(for: "/Volumes/GGEZTest") == .driveItself)
        #expect(policy.refusal(for: "/Volumes/GGEZTest/.fseventsd") == .systemItem)
        #expect(policy.refusal(for: "/Volumes/GGEZTest/Mounted drive") == .driveItself)
        #expect(policy.refusal(for: Self.home + "/Documents/report.pdf") == .outsideTestArea)
        // "link outside" points at /Users.
        #expect(policy.refusal(for: "/Volumes/GGEZTest/Odd/link outside/Shared/x") != nil)
        #expect(policy.refusal(forDestination: "/Volumes/GGEZTest") == nil)
        #expect(policy.refusal(forDestination: "/Volumes/GGEZTest/Odd/link outside") != nil)
        let single = SafetyPolicy(confinement: ["/Volumes/GGEZTest/Movies"])
        #expect(single.refusal(for: "/Volumes/GGEZTest/Pictures/2025") == .outsideTestArea)
        #expect(single.refusal(for: "/Volumes/GGEZTest/Movies") == .outsideTestArea)
    }
}
