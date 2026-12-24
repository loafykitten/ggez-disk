import Foundation
import HelperKit
import HelperServer

// The part of GGEZ System that runs as root. launchd starts it when the app connects.
guard let team = CodeIdentity.team(),
      let requirement = CodeIdentity.requirement(identifier: Helper.appIdentifier, team: team)
else {
    // Without a team there's no telling the app from anything else, so nobody gets in.
    FileHandle.standardError.write(Data("not signed by a team\n".utf8))
    exit(1)
}

let listener = HelperListener(requirement: requirement) { exit(0) }
listener.start(NSXPCListener(machServiceName: Helper.label))
dispatchMain()
