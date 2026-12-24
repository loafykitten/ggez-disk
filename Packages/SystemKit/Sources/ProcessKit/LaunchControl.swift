import Foundation

/// Loads or unloads a startup item, and says whether that really happened.
public enum LaunchControl {
    /// Nil if launchd didn't give a clear answer. That's not the same as "no".
    static func isLoaded(_ target: String) -> Bool? {
        let output = Command.runBlocking("/bin/launchctl", ["print", target], timeout: 5)
        if output.isSuccess { return true }
        // "Could not find service"
        return !output.didTimeOut && output.status == 113 ? false : nil
    }

    /// Nil if the item is now in the wanted state.
    public static func apply(isOn: Bool, domain: String, label: String, file: String) -> String? {
        let target = domain + "/" + label
        if isLoaded(target) == isOn { return nil }
        _ = Command.runBlocking(
            "/bin/launchctl", isOn ? ["bootstrap", domain, file] : ["bootout", target], timeout: 30
        )
        // Programs get a few seconds to put their things away.
        let deadline = ContinuousClock.now + .seconds(6)
        var state = isLoaded(target)
        while state != isOn, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            state = isLoaded(target)
        }
        if state == isOn { return nil }
        if state == nil { return "The change is saved, but macOS doesn't say whether it's running now." }
        return isOn
            ? "It's turned on again, but macOS couldn't start it now. It will try the next time you log in or restart."
            : "It won't start by itself any more, but it's still running until you log out or restart."
    }
}
