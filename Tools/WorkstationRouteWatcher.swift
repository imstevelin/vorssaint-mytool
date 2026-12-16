// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import SystemConfiguration

final class WorkstationRouteWatcher {
    private let repairArguments: [String]
    private var checks: [DispatchWorkItem] = []

    init(repairArguments: [String]) {
        self.repairArguments = repairArguments
    }

    func interfaceDidChange() {
        checks.forEach { $0.cancel() }
        // The link, DHCP address, and cloned routes can settle at different times.
        checks = [0.25, 2.0, 6.0].map { delay in
            let check = DispatchWorkItem { [weak self] in self?.checkRoute() }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: check)
            return check
        }
    }

    private func checkRoute() {
        let repair = Process()
        repair.executableURL = URL(fileURLWithPath: "/bin/sh")
        repair.arguments = ["/Library/PrivilegedHelperTools/com.imstevelin.workstation-route-recovery",
                            "repair"] + repairArguments
        do {
            try repair.run()
            repair.waitUntilExit()
        } catch {
            NSLog("Workstation route check failed to start: %@", error.localizedDescription)
        }
    }

    func run(interface: String) -> Never {
        var context = SCDynamicStoreContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        guard let store = SCDynamicStoreCreate(nil, "Workstation wired route recovery" as CFString,
                                               { _, _, info in
            guard let info else { return }
            Unmanaged<WorkstationRouteWatcher>.fromOpaque(info).takeUnretainedValue().interfaceDidChange()
        }, &context) else {
            NSLog("Could not open System Configuration for workstation route recovery")
            exit(1)
        }
        let keys = ["State:/Network/Interface/\(interface)/Link", "State:/Network/Interface/\(interface)/IPv4"]
        guard SCDynamicStoreSetNotificationKeys(store, keys as CFArray, nil),
              SCDynamicStoreSetDispatchQueue(store, .main) else {
            NSLog("Could not subscribe to workstation Ethernet changes")
            exit(1)
        }
        interfaceDidChange()
        withExtendedLifetime((self, store)) { dispatchMain() }
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 5, let interface = arguments.first,
      interface.range(of: #"^en[0-9]+$"#, options: .regularExpression) != nil else {
    exit(2)
}
WorkstationRouteWatcher(repairArguments: arguments).run(interface: interface)
