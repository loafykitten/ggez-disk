import Foundation
import HelperKit
@testable import SystemActions
import Testing

/// Writes the script that "Set Up Helper" runs to a file, to try it by hand. Does nothing otherwise.
struct InstallScriptPrinter {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GGEZ_SCRIPT_OUT"] != nil))
    func `writes the install script`() throws {
        let environment = ProcessInfo.processInfo.environment
        let source = try #require(environment["GGEZ_HELPER"]), team = try #require(environment["GGEZ_TEAM"])
        let requirement = try #require(CodeIdentity.requirement(identifier: Helper.label, team: team))
        try HelperInstaller.installScript(source: source, requirement: requirement)
            .write(toFile: #require(environment["GGEZ_SCRIPT_OUT"]), atomically: true, encoding: .utf8)
    }
}
