import AppKit

@MainActor
func runUISmokeTests(_ app: AppDelegate) {
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }
    func step(_ component: DurationComponent, to value: Int) {
        component.stepper.integerValue = value
        component.stepper.sendAction(component.stepper.action, to: component.stepper.target)
    }

    app.refreshTimer?.invalidate()
    var savedSession: TimerSession?
    var controllerCalls: [String] = []
    var approveController = false
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    app.sessionReader = { savedSession }
    app.controllerRunner = { arguments in
        controllerCalls.append(arguments)
        guard approveController else { return false }
        if arguments == "stop" {
            savedSession = nil
        } else {
            // Deliberately differ from the requested duration: the UI must use
            // the installed deadline, including time spent starting the daemon.
            savedSession = TimerSession(deadline: now.addingTimeInterval(7195), sameBoot: true)
        }
        return true
    }
    app.refreshSession(now: now)

    check(app.durationSeconds == 7200, "Default must be two hours")
    step(app.hours, to: 0)
    check(!app.startButton.isEnabled, "Zero duration must disable Start")
    step(app.minutes, to: 30)
    check(app.durationSeconds == 1800 && app.startButton.isEnabled, "Minute stepper must update duration")
    let editor = NSTextView()
    check(app.minutes.control(app.minutes.field, textView: editor,
                              doCommandBy: #selector(NSResponder.moveUp(_:))), "Up arrow must be handled")
    check(app.durationSeconds == 1860, "Up arrow must add a minute")
    _ = app.minutes.control(app.minutes.field, textView: editor,
                            doCommandBy: #selector(NSResponder.moveDown(_:)))
    check(app.durationSeconds == 1800, "Down arrow must remove a minute")
    step(app.hours, to: 1)
    check(app.durationSeconds == 5400, "Hour and minute values must combine")
    app.hours.field.stringValue = "abc"
    app.hours.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    check(!app.startButton.isEnabled, "Invalid numeric edits must disable Start")
    app.hours.field.stringValue = "1.5"
    app.hours.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    check(!app.startButton.isEnabled, "Fractional hours must not be accepted as whole hours")
    step(app.hours, to: 168)
    check(app.durationSeconds == 604800, "Maximum duration must be seven days")
    check(!app.minutes.stepper.isEnabled && app.minutes.value == 0, "Maximum hours must clamp minutes")
    step(app.hours, to: 0)
    check(app.minutes.stepper.isEnabled, "Minutes must re-enable below maximum")
    step(app.minutes, to: 1)
    check(app.durationSeconds == 60, "Minimum duration must be one minute")

    step(app.hours, to: 2)
    step(app.minutes, to: 0)
    app.start()
    check(controllerCalls == ["start 7200"], "Start must submit the selected duration")
    check(app.session == nil && app.countdownView.isHidden, "Canceled authorization must not start a countdown")
    approveController = true
    app.start()
    app.refreshSession(now: now)
    check(app.countdown.stringValue == "01:59:55", "Countdown must use the installed deadline")
    check(app.durationView.isHidden && !app.countdownView.isHidden, "Confirmed Start must replace duration controls")
    check(app.titleLabel.stringValue == "Stay Awake is on", "Active mode must be explicit")
    check(app.startButton.title == "Change Duration…" && app.cancelButton.title == "Close", "Active actions must describe their behavior")
    app.refreshSession(now: now.addingTimeInterval(1))
    check(app.countdown.stringValue == "01:59:54", "Countdown must advance from elapsed time")

    let callsBeforeEditing = controllerCalls.count
    app.start()
    check(app.editingDuration && !app.durationView.isHidden, "Change Duration must show the controls")
    check(controllerCalls.count == callsBeforeEditing && savedSession != nil, "Editing must preserve the running session")
    step(app.hours, to: 1)
    app.cancel()
    app.refreshSession(now: now)
    check(!app.editingDuration && app.countdown.stringValue == "01:59:55", "Cancel must return to the existing countdown")
    app.start()
    approveController = false
    app.start()
    check(app.editingDuration && app.session == savedSession, "Canceled replacement must preserve the running session")
    app.cancel()
    app.start()
    approveController = true
    app.start()
    app.refreshSession(now: now)
    check(!app.editingDuration && !app.countdownView.isHidden && controllerCalls.last == "start 3600",
          "Confirmed replacement must return to the running countdown")
    approveController = false
    app.stop()
    check(app.session == savedSession && !app.countdownView.isHidden, "Canceled Stop must preserve the countdown")
    approveController = true
    app.stop()
    check(app.session == nil && !app.durationView.isHidden && app.countdownView.isHidden, "Successful Stop must return to duration controls")
    check(controllerCalls.last == "stop", "Stop must call the timer controller")

    app.start()
    app.start()
    check(app.editingDuration && !app.status.stringValue.contains("Normal sleep is back on"),
          "Editing a restarted session must not display the previous Stop message")
    app.cancel()

    for (seconds, expected) in [(0, "00:00:00"), (59, "00:00:59"), (60, "00:01:00"),
                                (3599, "00:59:59"), (3600, "01:00:00"),
                                (86400, "24:00:00"), (604800, "168:00:00")] {
        savedSession = TimerSession(deadline: now.addingTimeInterval(Double(seconds)), sameBoot: true)
        app.refreshSession(now: now)
        check(app.countdown.stringValue == expected, "Countdown formatting failed for \(seconds) seconds")
    }
    check(TimerSession(deadline: now.addingTimeInterval(0.1), sameBoot: true).remaining(at: now) == 1,
          "A partial final second must not finish early")
    savedSession = TimerSession(deadline: now.addingTimeInterval(-10), sameBoot: true)
    app.refreshSession(now: now)
    check(app.countdown.stringValue == "00:00:00", "Expired countdown must not go negative")
    check(app.titleLabel.stringValue == "Finishing Stay Awake" && app.status.stringValue.contains("Restoring"),
          "Expiry must wait for restoration before claiming sleep is restored")
    savedSession = TimerSession(deadline: now.addingTimeInterval(7200), sameBoot: false)
    app.refreshSession(now: now)
    check(app.countdown.stringValue == "00:00:00", "Sessions from a previous boot must not show remaining time")
    savedSession = nil
    app.refreshSession(now: now)
    check(app.session == nil && app.countdownView.isHidden && app.status.stringValue.contains("Session ended"),
          "Removed timer must leave the countdown without claiming verified power state")

    savedSession = TimerSession(deadline: now.addingTimeInterval(3600), sameBoot: true)
    app.refreshSession(now: now)
    check(app.session == savedSession && !app.countdownView.isHidden, "Reopening must recover an existing timer")
    app.sessionReader = { throw NSError(domain: "SmokeTest", code: 1) }
    app.refreshSession(now: now.addingTimeInterval(1))
    check(app.session == savedSession && app.countdown.stringValue == "00:59:59", "Read failures must preserve the last known deadline")
    check(app.status.stringValue.contains("Could not read"), "Read failures must be visible")
    app.sessionReader = { savedSession }

    func plistData(arguments: [String], label: String = "io.github.stay-awake.timer") -> Data {
        try! PropertyListSerialization.data(fromPropertyList: ["Label": label, "ProgramArguments": arguments],
                                            format: .xml, options: 0)
    }
    let arguments = ["/bin/sh", "-c", "timer script", "stay-awake-timer", "2000003600", "TEST-BOOT"]
    let decoded = try! TimerSession.decode(plistData(arguments: arguments), currentBoot: "TEST-BOOT")
    check(decoded.remaining(at: now) == 3600, "Installed plist must supply the exact deadline")
    let previousBoot = try! TimerSession.decode(plistData(arguments: arguments), currentBoot: "NEW-BOOT")
    check(previousBoot.remaining(at: now) == 0, "Decoded boot mismatch must expire the session")
    var invalidData = [Data("invalid plist".utf8), plistData(arguments: []),
                       plistData(arguments: arguments, label: "another.timer")]
    for epoch in ["NaN", "inf", "-1", "0", "253402300800", "not-a-number"] {
        var invalidArguments = arguments
        invalidArguments[4] = epoch
        invalidData.append(plistData(arguments: invalidArguments))
    }
    for data in invalidData {
        do {
            _ = try TimerSession.decode(data, currentBoot: "TEST-BOOT")
            fatalError("Malformed session data must be rejected")
        } catch {}
    }
    do {
        _ = try TimerSession.decode(plistData(arguments: arguments), currentBoot: "")
        fatalError("Unknown current boot must not be accepted")
    } catch {}

    // Keep the preview stable even while its capture runs.
    let previewNow = Date()
    savedSession = TimerSession(deadline: previewNow.addingTimeInterval(6138), sameBoot: true)
    app.refreshSession(now: previewNow)
    app.window.makeFirstResponder(nil)
    NSApp.updateWindows()
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    let view = app.window.contentView!
    view.layoutSubtreeIfNeeded()
    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: bitmap)
    if let path = ProcessInfo.processInfo.environment["STAY_AWAKE_PREVIEW"] {
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(app.window.windowNumber), path]
        try! capture.run()
        capture.waitUntilExit()
        if capture.terminationStatus != 0 {
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
        }
    }
    print("Native duration controls and countdown: all checks passed; no power settings changed.")
}
