// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint contributors

import CoreGraphics
import Foundation

enum DisplayWindowMemoryTests {
    static func run(_ suite: TestSuite) {
        interactionTests(suite)
        manualClaimTests(suite)
        normalWindowTests(suite)
        openingGeometryTests(suite)
        DisplayWindowMemoryScanTests.run(suite)
        DisplayWindowEventSchedulingTests.run(suite)
        suite.expect(Defaults.registeredDefaults[DefaultsKey.windowRememberSizes] as? Bool == false
            && Defaults.registeredDefaults[DefaultsKey.windowRestoreDisplayLayout] as? Bool == false,
            "display memory starts off until explicitly enabled")
        let exportKeys = SettingsBackupSupport.exportKeys()
        suite.expect(exportKeys.contains(DefaultsKey.windowRememberSizes)
            && exportKeys.contains(DefaultsKey.windowRestoreDisplayLayout)
            && !exportKeys.contains(DefaultsKey.windowDisplayMemory)
            && !exportKeys.contains(DefaultsKey.windowDisplayMemorySalt),
            "backups carry display-memory choices but no machine geometry or private title digest salt")
        for key in [DefaultsKey.windowRememberSizes, DefaultsKey.windowRestoreDisplayLayout] {
            suite.expect(AppFeature.windowMemory.monitorsPermissionChanges(
                edgeSnapDisabledZones: "",
                boolFor: { $0 == key }),
                "an enabled display-memory option keeps Accessibility permission monitoring active")
        }
        suite.expect(!AppFeature.windowMemory.monitorsPermissionChanges(
            edgeSnapDisabledZones: "", boolFor: { _ in false }),
            "inactive window memory does not request permission polling")
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let visible = CGRect(x: 0, y: 24, width: 1920, height: 1000)
        let display = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        let usable = DisplayWindowMemorySupport.usableBounds(
            screenFrame: screen, visibleFrame: visible, displayBounds: display)
        suite.expect(usable == CGRect(x: 1920, y: 56, width: 1920, height: 1000),
                     "display memory converts AppKit visible frame to CG coordinates")

        func ready(_ size: CGSize = CGSize(width: 1920, height: 1080),
                   bounds: CGRect = CGRect(x: 1920, y: 0, width: 1920, height: 1080),
                   work: CGRect = CGRect(x: 1920, y: 56, width: 1920, height: 1000),
                   online: Bool = true, active: Bool = true) -> Bool {
            DisplayWindowMemorySupport.readyForOpening(screenSize: size, displayBounds: bounds,
                usableBounds: work, online: online, active: active)
        }
        suite.expect(ready(), "coherent online geometry permits early opening")
        suite.expect(!ready(CGSize(width: 1512, height: 982)) && !ready(online: false) && !ready(active: false),
                     "stale AppKit sizes and unavailable displays cannot permit early opening")
        suite.expect(!ready(work: CGRect(x: 4000, y: 0, width: 500, height: 400))
            && !ready(work: .zero) && !ready(CGSize(width: CGFloat.nan, height: 1080)),
                     "offscreen, empty and nonfinite work areas retain the safe wait")
        let restored = DisplayWindowMemorySupport.fittedFrame(
            CGRect(x: 3000, y: 850, width: 1300, height: 1000), within: usable)
        suite.expect(restored == CGRect(x: 2540, y: 56, width: 1300, height: 1000),
                     "restoration adjusts both axes to fit around the Dock and menu bar")
        suite.expect(DisplayWindowMemorySupport.newlyConnected(
            previous: ["builtin"], current: ["builtin", "external:1"]) == ["external:1"],
            "only newly connected displays receive layout restoration")
        let saved = RememberedWindow(bundleID: "com.example.app", titleDigest: "abc",
                                     relativeFrame: CGRect(x: 10, y: 10, width: 300, height: 400))
        suite.expect(DisplayWindowMemorySupport.matches(saved, bundleID: "com.example.app", titleDigest: "abc")
            && !DisplayWindowMemorySupport.matches(saved, bundleID: "com.example.other", titleDigest: "abc")
            && !DisplayWindowMemorySupport.matches(saved, bundleID: "com.example.app", titleDigest: "different"),
            "layout restoration never assigns a saved window to the wrong app or known title")
    }

    private static func openingGeometryTests(_ suite: TestSuite) {
        let display = CGRect(x: 1920, y: -300, width: 2560, height: 1440)
        let usable = CGRect(x: 1920, y: -275, width: 2560, height: 1340)
        let original = CGRect(x: 2110, y: -185, width: 1800, height: 1100)
        let app = "com.example.browser"
        var stored = RememberedDisplay()
        func remember(_ frame: CGRect) {
            DisplayWindowMemorySupport.rememberOpeningFrame(frame, in: &stored,
                bundleID: app, titleDigest: "tab-one", displayBounds: display, usableBounds: usable)
        }
        func restore(_ current: CGRect, title: String? = "tab-one",
                     bounds: CGRect? = nil, workArea: CGRect? = nil) -> CGRect? {
            DisplayWindowMemorySupport.openingFrame(in: stored, bundleID: app,
                titleDigest: title, currentFrame: current, displayBounds: bounds ?? display,
                usableBounds: workArea ?? usable)
        }
        remember(original)
        let opened = CGRect(x: 2200, y: 100, width: 1800, height: 1100)
        suite.expect(restore(opened) == original,
                     "reopening restores position even when the size already matches, preserving the Dock gap")
        suite.expect(restore(opened, title: "tab-two") == original,
                     "browser title changes use the last app frame on the same display")
        let relocatedDisplay = display.offsetBy(dx: -3000, dy: 500)
        suite.expect(restore(opened, bounds: relocatedDisplay,
                             workArea: usable.offsetBy(dx: -3000, dy: 500)) == original.offsetBy(dx: -3000, dy: 500),
                     "saved positions follow the physical display when its desktop origin changes")
        suite.expect(DisplayWindowMemorySupport.openingFrame(in: stored, bundleID: "other.app",
            titleDigest: "tab-one", currentFrame: opened, displayBounds: display, usableBounds: usable) == nil,
            "opening geometry cannot leak to another application")
        // Model a persisted/cold folder-specific maximum from an older choice.
        stored.openingFrames?[app + ":old-folder"] = RememberedWindowGeometry(
            relativeFrame: usable, maximized: true)
        suite.expect(restore(opened, title: "old-folder") == original,
                     "the latest app geometry supersedes an older folder maximum even after a cold profile lookup")
        let beforeTile = stored
        remember(CGRect(x: usable.minX, y: usable.minY, width: usable.width / 2, height: usable.height))
        suite.expect(stored == beforeTile, "temporary tiling retains the last normal opening frame")
        remember(usable)
        suite.expect(restore(opened) == usable,
                     "windowed maximum replaces a stale smaller profile and reopens without right or bottom gaps")
        let smallerDisplay = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let smallerUsable = CGRect(x: 0, y: 38, width: 1512, height: 900)
        suite.expect(restore(opened, bounds: smallerDisplay, workArea: smallerUsable) == smallerUsable,
                     "maximized windows follow the current work area after resolution or Dock changes")
        let insetMaximum = usable.insetBy(dx: 8, dy: 8)
        remember(insetMaximum)
        suite.expect(restore(opened) == insetMaximum,
                     "near-maximum manual frames retain their exact insets instead of being discarded as tiles")
        remember(original)
        let smaller = restore(opened, bounds: smallerDisplay, workArea: smallerUsable)
        suite.expect(smaller.map { smallerUsable.contains($0) } == true,
                     "frames learned at a larger resolution still fit the current work area")
        let legacyJSON = #"{"windows":[],"sizes":{"com.example.browser:":[900,600]}}"#
        let legacy = try? JSONDecoder().decode(RememberedDisplay.self, from: Data(legacyJSON.utf8))
        suite.expect(legacy != nil && legacy?.openingFrames == nil,
                     "size-only preferences decode without losing saved layouts")
        suite.expect(DisplayWindowMemorySupport.openingFrame(in: legacy, bundleID: app,
            titleDigest: nil, currentFrame: usable, displayBounds: display, usableBounds: usable) == nil,
            "a legacy smaller size never shrinks a window opened maximized")
        suite.expect(DisplayWindowMemorySupport.openingFrame(in: legacy, bundleID: app,
            titleDigest: nil, currentFrame: opened, displayBounds: display, usableBounds: usable)?.size
                == CGSize(width: 900, height: 600),
            "ordinary legacy sizes remain usable until a full frame is learned")
        let encoded = try? JSONEncoder().encode(stored)
        let decoded = encoded.flatMap { try? JSONDecoder().decode(RememberedDisplay.self, from: $0) }
        suite.expect(decoded == stored, "opening position, size and zoom state survive preference round trips")
    }

    private static func normalWindowTests(_ suite: TestSuite) {
        let eligible = DisplayWindowMemorySupport.eligibleWindow
        suite.expect(eligible("AXWindow", "AXStandardWindow", false, true, true),
                     "resizable document windows support display memory")
        for subrole in ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXUnknown", nil] {
            suite.expect(!eligible("AXWindow", subrole, false, true, true),
                         "auxiliary windows cannot receive or overwrite main-window sizes")
        }
        suite.expect(!eligible("AXSheet", "AXStandardWindow", false, true, true)
            && !eligible("AXWindow", "AXStandardWindow", true, true, true)
            && !eligible("AXWindow", "AXStandardWindow", false, false, true)
            && !eligible("AXWindow", "AXStandardWindow", false, true, false),
            "sheets, modal dialogs, fixed windows and panels are excluded")
        let bounds = CGRect(x: 1920, y: 25, width: 1920, height: 1000)
        for size in [CGSize(width: 960, height: 1000), CGSize(width: 940, height: 980),
                     CGSize(width: 1920, height: 1000), CGSize(width: 960, height: 500),
                     CGSize(width: 640, height: 1000)] {
            suite.expect(DisplayWindowMemorySupport.arrangedSize(size, within: bounds),
                         "tile and maximized geometry cannot overwrite normal opening sizes")
        }
        suite.expect(!DisplayWindowMemorySupport.arrangedSize(CGSize(width: 850, height: 650), within: bounds),
                     "ordinary manual sizes are still learned")
        let now = Date(timeIntervalSince1970: 100)
        let frame = CGRect(x: 50, y: 50, width: 800, height: 600)
        let previous = DisplayWindowObservation(display: "builtin", frame: frame, stableSince: now)
        suite.expect(DisplayWindowMemorySupport.action(previous: previous, display: "builtin", frame: frame,
            now: now, interacting: false, generation: 1) == .restore,
            "open windows restore on topology or resolution changes even on the same display")
        suite.expect(DisplayWindowMemorySupport.action(previous: previous, display: "builtin", frame: frame,
            now: now, interacting: true, generation: 1) == .wait,
            "topology changes still wait for manual interaction to finish")
        var consumed = previous
        consumed.generation = 1
        suite.expect(DisplayWindowMemorySupport.action(previous: consumed, display: "builtin", frame: frame,
            now: now, interacting: false, generation: 1) == .observe,
            "topology restore is consumed once instead of fighting later manual changes")
    }

    private static func manualClaimTests(_ suite: TestSuite) {
        let maximum = CGRect(x: 0, y: 38, width: 1512, height: 900)
        let normal = CGRect(x: 100, y: 100, width: 900, height: 650)
        func identity(_ frame: CGRect, pid: pid_t = 123) -> DisplayWindowMemorySupport.SnapshotIdentity {
            .init(pid: pid, bundleID: "com.apple.finder", frame: frame)
        }
        var input = DisplayWindowMemorySupport.Interaction()
        input.update(current: [1: identity(normal)], previous: [1: identity(maximum)], pressed: true)
        suite.expect(input.claimed[1] != nil, "a known window resized before a drag poll belongs to the user")
        input.update(current: [1: identity(normal), 2: identity(maximum)], previous: [:], pressed: true)
        suite.expect(input.claimed[2] == nil, "merely opening a window with a mouse click retains automatic restore")
        input.update(current: [1: identity(normal), 2: identity(normal)], previous: [:], pressed: false)
        suite.expect(input.claimed[2] != nil && !input.tracking,
                     "a new window resized before the first eligible AX snapshot cancels stale restoration on release")
        input.update(current: [2: identity(normal, pid: 456)], previous: [:], pressed: false)
        suite.expect(input.claimed.isEmpty, "closed and recycled window identities cannot inherit a manual claim")
    }

    private static func interactionTests(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 100)
        let original = CGRect(x: 10, y: 50, width: 800, height: 600)
        let observation = DisplayWindowObservation(display: "builtin", frame: original,
                                                   stableSince: now)
        suite.expect(DisplayWindowMemorySupport.action(previous: nil, display: "builtin",
            frame: original, now: now, interacting: false) == .restore,
            "a newly opened window gets one immediate restore opportunity")
        for previous in [nil, observation] {
            suite.expect(DisplayWindowMemorySupport.action(previous: previous, display: "external",
                frame: original, now: now, interacting: true) == .wait,
                "new windows and display transitions wait while the user drags")
        }
        suite.expect(DisplayWindowMemorySupport.action(previous: observation, display: "external",
            frame: original, now: now, interacting: false) == .restore,
            "a display transition restores after the drag ends")
        let moved = original.offsetBy(dx: 200, dy: 100)
        let resized = CGRect(origin: original.origin, size: CGSize(width: 500, height: 400))
        for frame in [original, moved, resized] {
            for seconds in [0.5, 3.0, 6.0, 9.0, 60.0] {
                suite.expect(DisplayWindowMemorySupport.action(previous: observation, display: "builtin",
                    frame: frame, now: now.addingTimeInterval(seconds), interacting: false) != .restore,
                    "same-display polling never reapplies a stale frame, including rejected sizes")
            }
        }
        suite.expect(DisplayWindowMemorySupport.action(previous: observation, display: "builtin",
            frame: original, now: now.addingTimeInterval(1), interacting: false) == .observe,
            "learning waits for geometry to settle rather than overwriting a profile immediately")
        suite.expect(DisplayWindowMemorySupport.action(previous: observation, display: "builtin",
            frame: original, now: now.addingTimeInterval(1.5), interacting: false) == .learn,
            "stable accepted geometry is learned after 1.5 seconds")
        suite.expect(DisplayWindowMemorySupport.action(previous: observation, display: "builtin",
            frame: resized, now: now.addingTimeInterval(3), interacting: false) == .observe,
            "manual resizing resets the quiet period before the new size is learned")
        suite.expect(DisplayWindowMemorySupport.action(previous: observation, display: "builtin",
            frame: original, now: now.addingTimeInterval(3), interacting: true) == .observe,
            "mouse interaction suppresses profile learning even with stable geometry")
        var learned = observation
        learned.learned = true
        suite.expect(DisplayWindowMemorySupport.action(previous: learned, display: "builtin",
            frame: original, now: now.addingTimeInterval(60), interacting: false) == .observe,
            "unchanged windows do not rewrite preferences on every fast scan")
    }
}

/// Run the production scan against deterministic window and input boundaries.
enum DisplayWindowMemoryScanTests {
    struct Screen {
        let key: String
        let bounds: CGRect
        let usable: CGRect
    }
    typealias NSScreen = Screen
    enum NSEvent { static var pressedMouseButtons = 0 }
    final class SessionActivity {
        static let shared = SessionActivity()
        var isActive = true
    }
    struct Preferences {
        var sizes = true
        var layouts = false
        func bool(forKey key: String) -> Bool {
            key == DefaultsKey.windowRememberSizes ? sizes : layouts
        }
    }
    class Fixture {
        var managedDisplayTransition = false
        var displaysReady = true
        func openingDisplaysReady() -> Bool { displaysReady }
        var scanResumeAt = Date.distantPast
        var captureResumeAt = Date.distantPast
        var interactionResumeAt = Date.distantPast
        var transitionGeneration = 0
        var pendingLayoutDisplays = Set<String>()
        var defaults = Preferences()
        var memory = DisplayWindowMemory()
        var observations: [CGWindowID: Observation] = [:]
        var windows: [VisibleWindow] = []
        var writes: [CGRect] = []
        var persists = 0
        var layoutCandidates: [CGWindowID] = []
        func AXIsProcessTrusted() -> Bool { true }
        func visibleWindows() -> [VisibleWindow] { windows }
        func displayKey(_ screen: Screen) -> String? { screen.key }
        func displayBounds(_ screen: Screen) -> CGRect { screen.bounds }
        func usableBounds(_ screen: Screen) -> CGRect { screen.usable }
        func setFrame(_ frame: CGRect, for window: VisibleWindow) -> Bool {
            writes.append(frame)
            windows = windows.map {
                $0.id == window.id ? VisibleWindow(id: $0.id, pid: $0.pid, bundleID: $0.bundleID,
                    titleDigest: $0.titleDigest, frame: frame, screen: $0.screen) : $0
            }
            return true
        }
        func restoreLayouts(on displays: Set<String>, available windows: [VisibleWindow]) -> Set<CGWindowID> {
            layoutCandidates = windows.map(\.id)
            return []
        }
        func persist() { persists += 1 }
    }
    static func run(_ suite: TestSuite) {
        NSEvent.pressedMouseButtons = 0
        let screen = Screen(key: "external", bounds: CGRect(x: 1600, y: 0, width: 2560, height: 1440),
                            usable: CGRect(x: 1600, y: 25, width: 2560, height: 1340))
        let app = "com.example.browser"
        func window(_ frame: CGRect, id: CGWindowID = 10) -> VisibleWindow {
            VisibleWindow(id: id, pid: 123, bundleID: app, titleDigest: nil, frame: frame, screen: screen)
        }
        let original = CGRect(x: 1800, y: 125, width: 1800, height: 1100)
        let service = Service()
        service.windows = [window(original)]
        service.scan() // Consume first appearance, then let the geometry settle.
        service.observations[10]?.state.stableSince = Date().addingTimeInterval(-2)
        service.scan()
        suite.expect(service.persists == 1 && service.memory.displays[screen.key]?.openingFrames != nil,
                     "production scan learns the complete stable opening frame")
        service.windows = [window(original.offsetBy(dx: 90, dy: 100), id: 11)]
        service.scan()
        suite.expect(service.writes == [original],
                     "production scan restores a reopened window's position even without a size change")
        let afterReconnect = Service()
        afterReconnect.memory = service.memory
        afterReconnect.defaults.layouts = true
        afterReconnect.pendingLayoutDisplays = [screen.key]
        afterReconnect.windows = [window(original.offsetBy(dx: 90, dy: 100), id: 98)]
        afterReconnect.scan()
        suite.expect(afterReconnect.writes == [original],
                     "an unmatched first window restores in the same pass as the reconnect layout instead of the next poll")
        let reconnectEvent = Service()
        reconnectEvent.memory = service.memory
        reconnectEvent.defaults.layouts = true
        reconnectEvent.pendingLayoutDisplays = [screen.key]
        reconnectEvent.processWindows([window(original.offsetBy(dx: 90, dy: 100), id: 97)], capturesLayout: false,
                                      openingPeers: [], restoresPendingLayout: false)
        suite.expect(reconnectEvent.writes == [original] && reconnectEvent.pendingLayoutDisplays == [screen.key],
                     "a fresh AX-created window restores immediately without consuming the pending full reconnect layout")
        reconnectEvent.windows = [window(original, id: 97)]
        reconnectEvent.scan()
        suite.expect(reconnectEvent.layoutCandidates.isEmpty && reconnectEvent.writes.count == 1,
                     "the later full reconnect layout cannot move a new window whose creation restore was already consumed")
        let early = Service()
        early.memory = service.memory
        early.scanResumeAt = Date().addingTimeInterval(0.6)
        let earlyWindow = window(original.offsetBy(dx: 90, dy: 100), id: 96)
        early.processWindows([earlyWindow], capturesLayout: false, openingPeers: [], restoresPendingLayout: false,
                             allowsEarlyOpening: true)
        suite.expect(early.writes == [original], "new AX windows can restore before the existing-window reflow timer when displays are ready")
        for managed in [false, true] {
            let blocked = Service()
            blocked.memory = service.memory
            blocked.scanResumeAt = Date().addingTimeInterval(0.6)
            blocked.displaysReady = managed
            blocked.managedDisplayTransition = managed
            blocked.processWindows([earlyWindow], capturesLayout: false, allowsEarlyOpening: true)
            suite.expect(blocked.writes.isEmpty && blocked.observations.isEmpty,
                         "incoherent geometry and managed HiDPI transitions retain the barrier")
        }
        early.scanResumeAt = Date().addingTimeInterval(0.6)
        early.transitionGeneration += 1
        early.processWindows([earlyWindow], capturesLayout: false, allowsEarlyOpening: true)
        suite.expect(early.writes.count == 1,
                     "duplicate creation events cannot opt existing windows out of the reflow barrier")
        let existing = Service()
        existing.memory = service.memory
        existing.scanResumeAt = Date().addingTimeInterval(0.6)
        existing.processWindows([earlyWindow])
        suite.expect(existing.writes.isEmpty, "ordinary scans and existing windows retain the reflow wait")
        let beforeVisibility = Service()
        beforeVisibility.memory = service.memory
        let created = window(original.offsetBy(dx: 90, dy: 100), id: 99)
        // The production restore accepts the created AX window before it is
        // present in the fixture's WindowServer on-screen list.
        beforeVisibility.processWindows([created], capturesLayout: false, openingPeers: [])
        suite.expect(beforeVisibility.writes == [original] && beforeVisibility.observations[99] != nil,
                     "a creation notification restores before WindowServer exposes the first visible window")
        beforeVisibility.windows = [window(original, id: 99)]
        beforeVisibility.scan()
        suite.expect(beforeVisibility.writes.count == 1,
                     "the first visible snapshot cannot repeat the early AX-created restore")
        let cascade = Service()
        cascade.memory = service.memory
        let newOrigin = original.origin.applying(CGAffineTransform(translationX: 32, y: 32))
        let newlyOpened = CGRect(origin: newOrigin, size: CGSize(width: 900, height: 700))
        cascade.windows = [window(original), window(newlyOpened, id: 13)]
        cascade.processWindows([cascade.windows[1]], capturesLayout: false, openingPeers: cascade.windows)
        suite.expect(cascade.writes == [CGRect(origin: newOrigin, size: original.size)],
                     "a targeted new-window restore keeps the system cascade while applying the remembered size")
        cascade.scan()
        suite.expect(cascade.writes.count == 1,
                     "a subsequent full scan does not undo the new window's cascade")
        let maximumCascade = Service()
        var maximumProfile = RememberedDisplay()
        DisplayWindowMemorySupport.rememberOpeningFrame(screen.usable, in: &maximumProfile,
            bundleID: app, titleDigest: nil, displayBounds: screen.bounds, usableBounds: screen.usable)
        maximumCascade.memory.displays[screen.key] = maximumProfile
        maximumCascade.windows = [window(screen.usable), window(newlyOpened, id: 13)]
        maximumCascade.scan()
        suite.expect(maximumCascade.writes.isEmpty,
                     "an additional window does not inherit a maximum that would cover the existing window")
        maximumCascade.observations[13]?.state.stableSince = Date().addingTimeInterval(-2)
        maximumCascade.scan()
        suite.expect(maximumCascade.persists == 0,
                     "preserving an additional window's natural size does not overwrite the saved maximum")
        cascade.transitionGeneration += 1
        cascade.scan()
        suite.expect(cascade.writes.last == original,
                     "topology restoration retains exact remembered positions for existing windows")
        let manual = original.offsetBy(dx: 30, dy: 20)
        service.windows = [window(manual, id: 11)]
        service.scan(); service.scan()
        suite.expect(service.writes == [original], "polling never snaps a manual move back after restoration")
        service.observations[11]?.state.stableSince = Date().addingTimeInterval(-2)
        service.scan()
        suite.expect(service.memory.displays[screen.key]?.openingFrames?[app + ":"]?.relativeFrame
            == manual.offsetBy(dx: -screen.bounds.minX, dy: -screen.bounds.minY),
            "a settled manual position replaces the last opening position")
        service.windows = [window(screen.usable, id: 11)]
        service.scan()
        service.observations[11]?.state.stableSince = Date().addingTimeInterval(-2)
        service.scan()
        suite.expect(service.memory.displays[screen.key]?.openingFrames?[app + ":"]?.maximized == true,
                     "production scan learns windowed maximum instead of retaining the older normal size")
        service.windows = [window(original, id: 12)]
        NSEvent.pressedMouseButtons = 1
        service.scan()
        suite.expect(service.writes.count == 1 && service.observations[12] == nil,
                     "reopening while dragging defers the restore and leaves its opportunity unconsumed")
        NSEvent.pressedMouseButtons = 0
        service.interactionResumeAt = .distantPast
        service.scan()
        suite.expect(service.writes.last == screen.usable && service.writes.count == 2,
                     "after interaction ends a reopened window returns to its saved maximum")
        service.scan()
        suite.expect(service.writes.count == 2, "a successful maximized restore is applied only once")
        let beforeAutomaticLearning = service.persists
        service.observations[12]?.state.stableSince = Date().addingTimeInterval(-2)
        service.scan()
        suite.expect(service.persists == beforeAutomaticLearning,
                     "an automatic maximum restore never republishes itself as a new user preference")
        // Internal-screen regression: a new Finder window is manually resized
        // before its first AX-eligible scan, while an old folder profile is max.
        let builtin = Screen(key: "builtin", bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
                             usable: CGRect(x: 0, y: 38, width: 1512, height: 900))
        let finder = "com.apple.finder"
        let smaller = CGRect(x: 110, y: 130, width: 940, height: 640)
        let manualService = Service()
        var remembered = RememberedDisplay()
        DisplayWindowMemorySupport.rememberOpeningFrame(builtin.usable, in: &remembered,
            bundleID: finder, titleDigest: "old-folder", displayBounds: builtin.bounds, usableBounds: builtin.usable)
        manualService.memory.displays[builtin.key] = remembered
        func finderWindow(_ frame: CGRect, id: CGWindowID, title: String) -> VisibleWindow {
            VisibleWindow(id: id, pid: 321, bundleID: finder, titleDigest: title, frame: frame, screen: builtin)
        }
        manualService.windows = [finderWindow(smaller, id: 40, title: "new-folder")]
        manualService.processWindows(manualService.windows, manualWindowIDs: [40])
        suite.expect(manualService.writes.isEmpty,
                     "a manually resized new Finder window is never forced back to the old built-in maximum")
        manualService.observations[40]?.state.stableSince = Date().addingTimeInterval(-2)
        manualService.scan()
        manualService.windows = [finderWindow(builtin.usable, id: 41, title: "old-folder")]
        manualService.scan()
        suite.expect(manualService.writes == [smaller],
                     "reopening the old Finder folder uses the later manual size rather than its stale maximum")
        let reconnect = Service()
        reconnect.defaults.layouts = true
        reconnect.pendingLayoutDisplays = [builtin.key]
        reconnect.transitionGeneration = 1
        reconnect.windows = [finderWindow(smaller, id: 42, title: "old-folder")]
        reconnect.memory = manualService.memory
        reconnect.processWindows(reconnect.windows, manualWindowIDs: [42])
        reconnect.scan()
        suite.expect(reconnect.layoutCandidates.isEmpty && reconnect.writes.isEmpty
            && reconnect.observations[42]?.state.generation == 1,
            "manual movement consumes both full-layout and opening restoration during reconnect")
        let matching = Service()
        matching.memory = manualService.memory
        matching.windows = [finderWindow(smaller, id: 43, title: "new-folder")]
        matching.scan()
        matching.observations[43]?.state.stableSince = Date().addingTimeInterval(-2)
        matching.scan()
        suite.expect(matching.writes.isEmpty && matching.persists == 0,
                     "opening at the saved frame does not renew an old preference merely by observing it")
        let deferred = Service()
        deferred.windows = [window(original, id: 30)]
        deferred.processWindows(deferred.windows, deferredOpeningWindows: [30])
        suite.expect(deferred.observations[30] == nil,
                     "a title changing during a cold lookup does not consume its document-specific restore")
        deferred.scan()
        suite.expect(deferred.observations[30] != nil,
                     "the next resolved title snapshot receives its original one-shot restore opportunity")
        let batch = Service()
        batch.defaults.layouts = true
        batch.windows = [window(original, id: 20), window(original.offsetBy(dx: 40, dy: 40), id: 21)]
        batch.scan()
        batch.observations[20]?.state.stableSince = Date().addingTimeInterval(-2)
        batch.observations[21]?.state.stableSince = Date().addingTimeInterval(-2)
        let beforeBatch = batch.persists
        batch.scan()
        suite.expect(batch.persists == beforeBatch + 1,
                     "learning several stable windows plus a layout persists only once per pass")
        let beforeFocus = batch.persists
        batch.windows.reverse()
        batch.scan()
        suite.expect(batch.persists == beforeFocus,
                     "the production scan does not persist geometry when only WindowServer Z-order changes")

    }
}

/// Exercise the production event scheduler with queue markers, without AX or a timer.
enum DisplayWindowEventSchedulingTests {
    enum NSEvent { static var pressedMouseButtons = 0 }
    class Fixture {
        var pendingEventPIDs = Set<pid_t>()
        var openingWindows: [pid_t: [Int]] = [:]
        var eventWork: DispatchWorkItem?
        var queryInFlight = false
        var activeQuery: DispatchWorkItem?
        var scans: [pid_t] = []
        func scan(targetPID: pid_t) { scans.append(targetPID) }
    }
    static func run(_ suite: TestSuite) {
        let service = Service()
        func drain() {
            var reached = false
            DispatchQueue.main.async { reached = true }
            let deadline = Date().addingTimeInterval(1)
            while !reached && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            }
            suite.expect(reached, "event scheduler reaches the main queue marker")
        }
        service.requestEventScan(123)
        service.requestEventScan(123)
        drain()
        suite.expect(service.scans == [123], "window events coalesce on the next queue turn without a debounce timer")
        service.queryInFlight = true
        let obsolete = DispatchWorkItem {}
        service.activeQuery = obsolete
        service.requestEventScan(456)
        suite.expect(obsolete.isCancelled, "a new window event cancels obsolete background AX work immediately")
        drain()
        suite.expect(service.scans == [123] && service.pendingEventPIDs.contains(456),
                     "events arriving during AX I/O remain pending instead of waiting for polling")
        service.queryInFlight = false
        service.activeQuery = nil
        service.requestEventScan(456)
        drain()
        suite.expect(service.scans == [123, 456], "pending events query only their affected app")
        service.openingWindows[900] = [1]
        service.requestEventScan(800)
        service.requestEventScan(900)
        drain()
        suite.expect(service.scans.last == 900,
                     "a first-window handle is prioritized over unrelated focus or move events")
        service.pendingEventPIDs.removeAll()
        service.openingWindows.removeAll()
        service.scans = [123, 456]
        NSEvent.pressedMouseButtons = 1
        service.requestEventScan(789)
        drain()
        suite.expect(service.scans.count == 2 && service.pendingEventPIDs.contains(789),
                     "mouse interaction retains the request without running AX or polling faster")
        NSEvent.pressedMouseButtons = 0
        service.requestEventScan(789)
        drain()
        suite.expect(service.scans == [123, 456, 789], "mouse release resumes the pending event immediately")
    }
}
