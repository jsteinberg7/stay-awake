import AppKit

@MainActor
func runTouchIDSmokeTests(_ app: AppDelegate) {
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    app.updateApprovalControls(preferred: false, configured: false)
    check(!app.approvalButton.isHidden && app.approvalButton.title == "Set Up Touch ID…",
          "A saved password choice must leave Touch ID setup visible")
    let setupAction = app.approvalButton.action
    app.updateApprovalControls(preferred: true, configured: false)
    check(app.approvalButton.action == setupAction && app.approvalLabel.stringValue.contains("password"),
          "Missing system configuration must offer setup even with a saved Touch ID preference")
    app.updateApprovalControls(preferred: true, configured: true)
    check(app.approvalButton.action != setupAction && app.approvalLabel.stringValue.contains("Touch ID"),
          "Successful setup must show the active approval method and offer password switching")
    let suite = "StayAwakeTests." + UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    defer { preferences.removePersistentDomain(forName: suite) }
    preferences.set(false, forKey: "useTouchID")
    app.awaitingTouchIDSetup = true
    app.updateApprovalControls(preferred: false, configured: false)
    app.checkTouchIDSetup(configured: false, defaults: preferences)
    check(app.awaitingTouchIDSetup && !preferences.bool(forKey: "useTouchID")
          && app.approvalLabel.stringValue.contains("Terminal"),
          "Launching Terminal alone must not enable fingerprint approval")
    let previousSession = app.session
    app.checkTouchIDSetup(configured: true, defaults: preferences)
    check(!app.awaitingTouchIDSetup && preferences.bool(forKey: "useTouchID")
          && app.approvalLabel.stringValue.contains("Touch ID") && app.session == previousSession,
          "Verified setup must switch approval without changing the timer")
    preferences.set(false, forKey: "useTouchID")
    app.checkTouchIDSetup(configured: true, defaults: preferences)
    check(!preferences.bool(forKey: "useTouchID"), "Existing system rules must respect password preference")
    app.updateApprovalControls()
    let rule = ["auth", "sufficient", "pam_tid.so"]
    check(TouchIDSupport.hasRule("\n auth\tsufficient pam_tid.so # enabled\n", fields: rule),
          "Active Touch ID rules must support whitespace and trailing comments")
    for contents in ["#auth sufficient pam_tid.so", "auth required pam_tid.so",
                     "auth sufficient pam_tid.so.backup", "auth sufficient pam_tid.so extra", ""] {
        check(!TouchIDSupport.hasRule(contents, fields: rule), "Comments and other rules must not enable Touch ID")
    }
    check(TouchIDSupport.hasRule("auth include sudo_local\n", fields: ["auth", "include", "sudo_local"]),
          "The sudo_local include must be recognized")

    let marker = TouchIDSupport.authorizedMarker
    check(TouchIDSupport.result(status: 0, output: marker + "\n") == .success,
          "A successful authorized command must succeed")
    check(TouchIDSupport.result(status: 0, output: "") == .notAuthorized,
          "Exit status alone must not prove authorization")
    check(TouchIDSupport.result(status: 1, output: "sudo: no password was provided\n") == .notAuthorized,
          "A canceled biometric attempt must remain unauthorized")
    check(TouchIDSupport.result(status: 1, output: "prefix" + marker) == .notAuthorized,
          "Only a complete marker line must establish controller execution")
    check(TouchIDSupport.result(status: 7, output: marker + "\nTimer failed\n") == .controllerFailed("Timer failed"),
          "Controller errors must not be mistaken for failed authentication")
    check(TouchIDSupport.result(status: 1, output: marker + "\n") == .controllerFailed("Could not change the sleep setting."),
          "Empty controller errors must have a useful message")

    // Exercise the real wrapper with a harmless controller. No sudo or PAM runs.
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stay-awake-touch-id-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let controller = directory.appendingPathComponent("controller '$(touch INJECTED)' ;.sh")
    try! """
    printf 'command=%s seconds=%s\\n' "$1" "${2:-}"
    if [ "$1" = fail ]; then
        printf 'example controller error\\n' >&2
        exit 7
    fi
    """.write(to: controller, atomically: true, encoding: .utf8)
    for action in ["start", "fail"] {
        let arguments = TouchIDSupport.sudoArguments(path: controller.path, arguments: [action, "60"])
        check(Array(arguments.prefix(6)) == ["-k", "-S", "-p", "", "--", "/bin/sh"],
              "Sudo must require fresh approval and read no password from a terminal")
        check(Array(arguments.suffix(3)) == [controller.path, action, "60"],
              "Controller paths and arguments must remain separate positional arguments")
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = Array(arguments.dropFirst(6))
        process.currentDirectoryURL = directory
        process.standardOutput = output
        process.standardError = output
        try! process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        check(text.contains("command=\(action) seconds=60"), "Wrapper must forward controller arguments literally")
        if action == "start" {
            check(TouchIDSupport.result(status: process.terminationStatus, output: text) == .success,
                  "The real wrapper must mark authorized successful execution")
        } else {
            check(TouchIDSupport.result(status: process.terminationStatus, output: text)
                    == .controllerFailed("command=fail seconds=60\nexample controller error"),
                  "The real wrapper must preserve the controller exit code and message")
        }
        check(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("INJECTED").path),
              "Shell punctuation in the controller path must not execute")
    }

    let originalController = app.controllerRunner
    let originalReader = app.sessionReader
    let originalChoice = app.authorizationChoice
    let originalTouchID = app.touchIDRunner
    let originalPassword = app.passwordRunner
    let originalFallback = app.fallbackChoice
    let originalHours = app.hours.value ?? 2
    let originalMinutes = app.minutes.value ?? 0
    defer {
        app.controllerRunner = originalController
        app.sessionReader = originalReader
        app.authorizationChoice = originalChoice
        app.touchIDRunner = originalTouchID
        app.passwordRunner = originalPassword
        app.fallbackChoice = originalFallback
        app.operationInProgress = false
        app.hours.setValue(originalHours)
        app.minutes.setValue(originalMinutes)
        app.refreshSession()
    }
    app.controllerRunner = nil
    app.sessionReader = { nil }
    app.refreshSession()
    app.hours.setValue(2)
    app.minutes.setValue(0)
    app.durationChanged()

    var choice: ApprovalMethod = .touchID
    var fallback = false
    var passwordCalls: [String] = []
    var touchIDCalls: [[String]] = []
    var pending: ((TouchIDResult) -> Void)?
    app.authorizationChoice = { choice }
    app.passwordRunner = { command in passwordCalls.append(command); return true }
    app.fallbackChoice = { fallback }
    app.touchIDRunner = { path, arguments, completion in
        check(path.hasSuffix("controller.sh"), "The app must pass its controller path")
        touchIDCalls.append(arguments)
        pending = completion
    }

    var completions: [Bool] = []
    app.runController("start 7200") { completions.append($0) }
    check(app.operationInProgress && completions.isEmpty, "Approval must remain pending until the runner completes")
    check(!app.startButton.isEnabled && !app.stopButton.isEnabled && !app.cancelButton.isEnabled && !app.approvalButton.isEnabled,
          "Pending approval must disable action buttons")
    check(!app.hours.field.isEnabled && !app.minutes.field.isEnabled, "Pending approval must disable duration edits")
    app.refreshSession()
    check(!app.startButton.isEnabled, "Periodic rendering must not re-enable actions during approval")
    app.runController("stop") { _ in fatalError("A duplicate operation must not start") }
    app.start()
    app.stop()
    check(touchIDCalls == [["start", "7200"]], "Pending approval must prevent duplicate controller requests")
    pending?(.success)
    pending = nil
    check(completions == [true] && passwordCalls.isEmpty, "Successful Touch ID must never request a password")
    check(!app.operationInProgress && app.startButton.isEnabled && app.stopButton.isEnabled && app.cancelButton.isEnabled,
          "Finishing approval must restore action buttons")
    check(app.hours.field.isEnabled && app.minutes.field.isEnabled, "Finishing approval must restore valid duration controls")

    app.runController("stop") { completions.append($0) }
    pending?(.notAuthorized)
    pending = nil
    check(completions.last == false && passwordCalls.isEmpty && !app.operationInProgress,
          "Canceling Touch ID must not silently request a password")
    fallback = true
    app.runController("stop") { completions.append($0) }
    pending?(.notAuthorized)
    pending = nil
    check(completions.last == true && passwordCalls.count == 1 && passwordCalls[0].hasSuffix(" stop"),
          "Explicit password fallback must invoke the requested operation once")

    choice = .cancel
    let callsBeforeCancel = touchIDCalls.count
    app.runController("start 60") { completions.append($0) }
    check(completions.last == false && touchIDCalls.count == callsBeforeCancel && passwordCalls.count == 1,
          "Canceling approval selection must not call either authorization path")
    choice = .password
    app.runController("start 60") { completions.append($0) }
    check(completions.last == true && passwordCalls.count == 2 && touchIDCalls.count == callsBeforeCancel,
          "Password selection must bypass Touch ID")
    check(!app.operationInProgress && app.startButton.isEnabled, "All terminal paths must clear pending approval")
    print("Touch ID approval: all checks passed; no authentication settings changed.")
}
