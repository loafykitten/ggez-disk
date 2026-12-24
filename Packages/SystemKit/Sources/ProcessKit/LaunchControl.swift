import Foundation

/// Loads or unloads a startup item, and says whether that really happened.
public enum LaunchControl {
    /// Nil if the item is now in the wanted state.
    public static func apply(isOn: Bool, domain: String, label: String, file: String) -> String? {
        let target = domain + "/" + label
        func isLoaded() -> Bool {
            Command.runBlocking("/bin/launchctl", ["print", target], timeout: 10).isSuccess
        }
        if isLoaded() == isOn { return nil }
        _ = Command.runBlocking("/bin/launchctl", isOn ? ["bootstrap", domain, file] : ["bootout", target], timeout: 30)
        // Programs get a few seconds to put their things away.
        for _ in 0 ..< 20 where isLoaded() != isOn {
            Thread.sleep(forTimeInterval: 0.25)
        }
        if isLoaded() == isOn { return nil }
        return isOn
            ? "It's turned on again, but macOS couldn't start it now. It will try the next time you log in or restart."
            : "It won't start by itself any more, but it's still running until you log out or restart."
    }
}
