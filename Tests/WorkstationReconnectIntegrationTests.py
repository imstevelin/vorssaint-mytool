# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the production reconnect scheduling against a native main queue."""
import pathlib
import re
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main():
    service = (ROOT / "Sources/Vorssaint/Services/Display/WorkstationSwitchService.swift").read_text()
    methods = []
    for name in ("refreshWorkstationNetwork", "stopWatchingWorkstationNetwork", "setScreenLocked", "updateWiredAvailability"):
        match = re.search(r"    private func " + name + r"\([^\n]*\) \{.*?\n    \}", service, re.S)
        assert match, name
        methods.append(match.group().replace("private func", "func", 1))
    fixture = r'''
import AppKit
import Network
import SystemConfiguration
enum DisplayControlText {
    static func text(_ chinese: String, _ english: String) -> String { english }
}
final class Fixture {
    var networkMonitor: NWPathMonitor? = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
    var addressMonitor: SCDynamicStore?
    var wiredInterfaces: Set<String>?
    var boundIPv4Address: String? = "192.0.2.10"
    static var addresses: [(interface: String, address: String)] = []
    static func availableIPv4Addresses() -> [(interface: String, address: String)] { addresses }
    var workspaceObservers: [NSObjectProtocol] = []
    var lockObservers: [NSObjectProtocol] = []
    var networkRestart: DispatchWorkItem?
    var wakeInputCheck: DispatchWorkItem?
    var wiredReady = false
    var sleeping = false
    var screenLocked = false
    var reclaimMacInput = false
    var reclaimingDisplay = false
    var deskflow: Process?
    var restartDeskflow = false
    var status = ""
    var starts = 0
    var stopped = 0
    var didStart: (() -> Void)?
    func stopDeskflow(reclaimDisplay: Bool) { stopped += 1; restartDeskflow = false }
    func checkInputAfterWake() {}
    func syncWithPreferences() { starts += 1; didStart?() }
PRODUCTION_METHODS
}
let subject = Fixture()
subject.refreshWorkstationNetwork()
precondition(subject.stopped == 1 && subject.networkRestart == nil)
subject.wiredInterfaces = ["en5"]
Fixture.addresses = [("en0", "192.0.2.10"), ("en5", "192.0.2.11")]
subject.updateWiredAvailability()
precondition(!subject.wiredReady && subject.networkRestart == nil)
Fixture.addresses = [("en5", "192.0.2.10")]
subject.updateWiredAvailability()
precondition(subject.wiredReady && subject.networkRestart != nil)
Fixture.addresses = []
subject.updateWiredAvailability()
precondition(!subject.wiredReady && subject.networkRestart == nil)
Fixture.addresses = [("en5", "192.0.2.10")]
subject.updateWiredAvailability()
precondition(subject.networkRestart != nil)
subject.sleeping = true
subject.refreshWorkstationNetwork()
precondition(subject.networkRestart == nil)
subject.sleeping = false
subject.refreshWorkstationNetwork()
precondition(subject.networkRestart != nil)
subject.setScreenLocked(true)
precondition(subject.reclaimMacInput && subject.networkRestart == nil && subject.starts == 0)
subject.didStart = {
    precondition(subject.starts == 1 && subject.networkRestart == nil)
    // Disabling while a reconnect is queued must cancel that reconnect.
    subject.refreshWorkstationNetwork()
    subject.stopWatchingWorkstationNetwork()
    precondition(subject.networkMonitor == nil && !subject.wiredReady && !subject.reclaimMacInput)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        precondition(subject.starts == 1)
        print("WORKSTATION RECONNECT INTEGRATION TESTS OK")
        exit(0)
    }
}
subject.setScreenLocked(false)
DispatchQueue.main.asyncAfter(deadline: .now() + 8) { exit(1) }
dispatchMain()
'''.replace("PRODUCTION_METHODS", "\n".join(methods))
    with tempfile.TemporaryDirectory() as directory:
        source = pathlib.Path(directory) / "main.swift"
        source.write_text(fixture)
        executable = source.with_name("reconnect")
        subprocess.run(["swiftc", str(source), "-o", str(executable)], check=True, timeout=90)
        subprocess.run([str(executable)], check=True, timeout=15)


if __name__ == "__main__":
    main()
