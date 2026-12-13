import AppKit
import LocalAuthentication

@MainActor
final class DurationComponent: NSStackView, NSTextFieldDelegate {
    let field = NSTextField()
    let stepper = NSStepper()
    var onChange: (() -> Void)?

    init(label: String, maximum: Int, initial: Int) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 7

        let caption = NSTextField(labelWithString: label)
        caption.font = .systemFont(ofSize: 12)
        caption.textColor = .secondaryLabelColor
        addArrangedSubview(caption)

        field.font = .monospacedDigitSystemFont(ofSize: 24, weight: .regular)
        field.alignment = .center
        field.bezelStyle = .roundedBezel
        field.intValue = Int32(initial)
        field.delegate = self
        field.setAccessibilityLabel(label)
        field.widthAnchor.constraint(equalToConstant: 88).isActive = true
        field.heightAnchor.constraint(equalToConstant: 40).isActive = true

        stepper.minValue = 0
        stepper.maxValue = Double(maximum)
        stepper.increment = 1
        stepper.integerValue = initial
        stepper.valueWraps = false
        stepper.autorepeat = true
        stepper.target = self
        stepper.action = #selector(stepped)
        stepper.setAccessibilityLabel(label)

        let row = NSStackView(views: [field, stepper])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        addArrangedSubview(row)
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    var value: Int? {
        guard let number = Int(field.stringValue), number >= 0,
              number <= Int(stepper.maxValue) else { return nil }
        return number
    }

    func setValue(_ value: Int) {
        field.integerValue = value
        stepper.integerValue = value
    }

    @objc private func stepped() {
        field.integerValue = stepper.integerValue
        onChange?()
    }

    func controlTextDidChange(_ notification: Notification) {
        if let value { stepper.integerValue = value }
        onChange?()
    }

    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        let change: Int
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)): change = 1
        case #selector(NSResponder.moveDown(_:)): change = -1
        default: return false
        }
        setValue(min(Int(stepper.maxValue), max(0, (value ?? 0) + change)))
        onChange?()
        return true
    }
}

// The daemon's installed deadline is the source of truth, including after relaunch.
struct TimerSession: Equatable {
    let deadline: Date
    let sameBoot: Bool

    func remaining(at now: Date) -> Int {
        guard sameBoot else { return 0 }
        return Int(max(0, ceil(deadline.timeIntervalSince(now))))
    }

    static let plistURL = URL(fileURLWithPath: "/Library/LaunchDaemons/io.github.stay-awake.timer.plist")
    static let currentBoot: String = {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
        process.arguments = ["-n", "kern.bootsessionuuid"]
        process.standardOutput = output
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return "" }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch { return "" }
    }()

    static func decode(_ data: Data, currentBoot: String) throws -> TimerSession {
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dictionary = plist as? [String: Any],
              dictionary["Label"] as? String == "io.github.stay-awake.timer",
              let arguments = dictionary["ProgramArguments"] as? [String], arguments.count == 6,
              arguments[0] == "/bin/sh", arguments[1] == "-c", arguments[3] == "stay-awake-timer",
              let epoch = Double(arguments[4]), epoch.isFinite, epoch > 0, epoch < 253402300800,
              !currentBoot.isEmpty, !arguments[5].isEmpty else {
            throw NSError(domain: "StayAwake", code: 1)
        }
        return TimerSession(deadline: Date(timeIntervalSince1970: epoch), sameBoot: arguments[5] == currentBoot)
    }

    static func read() throws -> TimerSession? {
        do {
            return try decode(Data(contentsOf: plistURL), currentBoot: currentBoot)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return nil
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    let hours = DurationComponent(label: "Hours", maximum: 168, initial: 2)
    let minutes = DurationComponent(label: "Minutes", maximum: 59, initial: 0)
    let startButton = NSButton(title: "Start", target: nil, action: nil)
    let status = NSTextField(wrappingLabelWithString: "Sleep will turn back on automatically.")

    let titleLabel = NSTextField(labelWithString: "Keep your Mac awake for")
    let subtitle = NSTextField(labelWithString: "Keep working, even with the lid closed.")
    let countdown = NSTextField(labelWithString: "00:00:00")
    let countdownCaption = NSTextField(labelWithString: "remaining")
    let durationView = NSStackView()
    let countdownView = NSStackView()
    let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let approvalLabel = NSTextField(labelWithString: "")
    let approvalButton = NSButton(title: "", target: nil, action: nil)
    var refreshTimer: Timer?
    var session: TimerSession?
    var editingDuration = false
    var idleStatus = "Sleep will turn back on automatically."
    var sessionReader: () throws -> TimerSession? = { try TimerSession.read() }
    var controllerRunner: ((String) -> Bool)?
    var operationInProgress = false
    var awaitingTouchIDSetup = false
    var authorizationChoice: (() -> ApprovalMethod)?
    var touchIDRunner: ((String, [String], @escaping (TouchIDResult) -> Void) -> Void)?
    var passwordRunner: ((String) -> Bool)?
    var fallbackChoice: (() -> Bool)?

    var durationSeconds: Int? {
        guard let h = hours.value, let m = minutes.value else { return nil }
        let seconds = h * 3600 + m * 60
        return (60...604800).contains(seconds) ? seconds : nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appMenu = NSMenu()
        let touchIDItem = appMenu.addItem(withTitle: "Use Touch ID for Approval…", action: #selector(enableTouchID), keyEquivalent: "")
        touchIDItem.target = self
        let passwordItem = appMenu.addItem(withTitle: "Use Password for Approval", action: #selector(usePassword), keyEquivalent: "")
        passwordItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Stay Awake", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        menu.addItem(appItem)
        let editMenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                                     ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        let editItem = NSMenuItem()
        editItem.submenu = editMenu
        menu.addItem(editItem)
        NSApp.mainMenu = menu

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 316),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "Stay Awake"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let content = window.contentView!

        let title = titleLabel
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        subtitle.textColor = .secondaryLabelColor
        let duration = durationView
        duration.addArrangedSubview(hours)
        duration.addArrangedSubview(minutes)
        duration.orientation = .horizontal
        duration.spacing = 24
        duration.alignment = .top
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.preferredMaxLayoutWidth = 352
        approvalButton.target = self
        approvalButton.bezelStyle = .rounded
        updateApprovalControls()

        countdown.font = .monospacedDigitSystemFont(ofSize: 44, weight: .medium)
        countdown.setAccessibilityLabel("Time remaining")
        countdownCaption.font = .systemFont(ofSize: 12)
        countdownCaption.textColor = .secondaryLabelColor
        countdownView.orientation = .vertical
        countdownView.alignment = .leading
        countdownView.spacing = 2
        countdownView.addArrangedSubview(countdown)
        countdownView.addArrangedSubview(countdownCaption)
        countdownView.isHidden = true

        stopButton.target = self
        stopButton.action = #selector(stop)
        stopButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        startButton.bezelStyle = .rounded
        startButton.target = self
        startButton.action = #selector(start)
        startButton.keyEquivalent = "\r"
        startButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [stopButton, spacer, cancelButton, startButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        for view in [title, subtitle, duration, countdownView, status, approvalLabel, approvalButton, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            duration.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            duration.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 24),
            countdownView.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            countdownView.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 18),
            status.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            status.topAnchor.constraint(equalTo: duration.bottomAnchor, constant: 18),
            approvalLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            approvalLabel.centerYAnchor.constraint(equalTo: approvalButton.centerYAnchor),
            approvalButton.trailingAnchor.constraint(equalTo: buttons.trailingAnchor),
            approvalButton.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -19),
            buttons.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
        hours.onChange = { [weak self] in self?.durationChanged() }
        minutes.onChange = { [weak self] in self?.durationChanged() }
        durationChanged()
        refreshSession()
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(timerFired(_:)),
                          userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        window.center()
        window.makeKeyAndOrderFront(nil)
        if session == nil { window.makeFirstResponder(hours.field) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func durationChanged() {
        let atMaximum = hours.value == 168
        minutes.stepper.maxValue = atMaximum ? 0 : 59
        if atMaximum { minutes.setValue(0) }
        minutes.field.isEnabled = !atMaximum
        minutes.stepper.isEnabled = !atMaximum
        startButton.isEnabled = durationSeconds != nil
        guard session == nil || editingDuration else { return }
        status.stringValue = durationSeconds == nil
            ? "Choose a duration between 1 minute and 7 days."
            : idleStatus
    }

    @objc func start() {
        guard !operationInProgress else { return }
        if session != nil && !editingDuration {
            editingDuration = true
            renderSession()
            window.makeFirstResponder(hours.field)
            return
        }
        guard window.makeFirstResponder(nil), let seconds = durationSeconds else { return }
        runController("start \(seconds)") { success in
            if success {
                self.editingDuration = false
                self.idleStatus = "Sleep will turn back on automatically."
            }
            self.refreshSession()
        }
    }

    @objc func stop() {
        runController("stop") { success in
            if success { self.editingDuration = false }
            self.refreshSession()
            if success {
                self.idleStatus = "Normal sleep is back on."
                self.status.stringValue = self.idleStatus
            }
        }
    }

    @objc func cancel() {
        guard !operationInProgress else { return }
        if editingDuration && session != nil {
            editingDuration = false
            renderSession()
        } else {
            NSApp.terminate(nil)
        }
    }

    @objc private func timerFired(_ timer: Timer) {
        if awaitingTouchIDSetup {
            checkTouchIDSetup(configured: TouchIDSupport.isConfigured)
        }
        refreshSession()
    }

    func checkTouchIDSetup(configured: Bool, defaults: UserDefaults = .standard) {
        guard awaitingTouchIDSetup && configured else { return }
        awaitingTouchIDSetup = false
        defaults.set(true, forKey: "useTouchID")
        updateApprovalControls(preferred: true, configured: true)
    }

    func refreshSession(now: Date = Date()) {
        do {
            let previous = session
            session = try sessionReader()
            if session == nil { editingDuration = false }
            if previous != nil && session == nil {
                idleStatus = "Session ended. Choose a duration to start again."
            }
            renderSession(now: now)
        } catch {
            // Preserve the last known session if its file cannot be read.
            renderSession(now: now)
            status.stringValue = "Could not read timer status. Reopen the app to try again."
        }
    }

    func renderSession(now: Date = Date()) {
        defer {
            stopButton.isEnabled = !operationInProgress
            approvalButton.isEnabled = !operationInProgress
            cancelButton.isEnabled = !operationInProgress
            hours.field.isEnabled = !operationInProgress
            hours.stepper.isEnabled = !operationInProgress
            if operationInProgress {
                startButton.isEnabled = false
                minutes.field.isEnabled = false
                minutes.stepper.isEnabled = false
                status.stringValue = "Waiting for approval…"
            }
        }
        let showingCountdown = session != nil && !editingDuration
        durationView.isHidden = showingCountdown
        countdownView.isHidden = !showingCountdown
        titleLabel.stringValue = session == nil ? "Keep your Mac awake for" : "Stay Awake is on"
        titleLabel.textColor = session == nil ? .labelColor : .systemGreen
        subtitle.stringValue = session == nil
            ? "Keep working, even with the lid closed."
            : (editingDuration ? "Choose a new duration. Your timer stays on." : "Your Mac is staying awake.")
        startButton.title = showingCountdown ? "Change Duration…" : "Start"
        startButton.keyEquivalent = showingCountdown ? "" : "\r"
        cancelButton.title = showingCountdown ? "Close" : "Cancel"
        durationChanged()
        if showingCountdown { startButton.isEnabled = true }
        guard let session else {
            window.title = "Stay Awake"
            return
        }
        let remaining = session.remaining(at: now)
        let time = String(format: "%02d:%02d:%02d", remaining / 3600, remaining / 60 % 60, remaining % 60)
        countdown.stringValue = time
        window.title = "Stay Awake · \(time)"
        if remaining == 0 {
            titleLabel.stringValue = "Finishing Stay Awake"
            titleLabel.textColor = .labelColor
            subtitle.stringValue = "Waiting for normal sleep to return."
            countdownCaption.stringValue = "time remaining"
            if !editingDuration { status.stringValue = "Restoring sleep settings. You can also press Stop." }
        } else {
            countdownCaption.stringValue = "remaining"
            if !editingDuration {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .short
                status.stringValue = "Until \(formatter.string(from: session.deadline)). Closing this window keeps the timer running."
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { refreshTimer?.invalidate() }

    func updateApprovalControls(preferred: Bool = UserDefaults.standard.bool(forKey: "useTouchID"),
                                configured: Bool = TouchIDSupport.isConfigured) {
        if awaitingTouchIDSetup {
            approvalLabel.stringValue = "Finish setup in Terminal"
            approvalButton.title = "Use Password"
            approvalButton.action = #selector(usePassword)
            return
        }
        let enabled = preferred && configured
        approvalLabel.stringValue = enabled ? "Approve with Touch ID" : "Approve with password"
        approvalButton.title = enabled ? "Use Password" : (configured ? "Use Touch ID" : "Set Up Touch ID…")
        approvalButton.action = enabled ? #selector(usePassword) : #selector(enableTouchID)
    }

    @objc private func enableTouchID() {
        guard !operationInProgress else { return }
        operationInProgress = true
        renderSession()
        defer {
            operationInProgress = false
            updateApprovalControls()
            renderSession()
        }
        _ = configureTouchID()
    }

    @objc private func usePassword() {
        guard !operationInProgress else { return }
        awaitingTouchIDSetup = false
        UserDefaults.standard.set(false, forKey: "useTouchID")
        updateApprovalControls()
    }

    private func configureTouchID() -> ApprovalMethod {
        guard TouchIDSupport.isAvailable else {
            showError("Try again after unlocking your Mac with your password, or check your fingerprints in System Settings.", title: "Touch ID is unavailable")
            return .cancel
        }
        let configured = TouchIDSupport.isConfigured
        let alert = NSAlert()
        alert.messageText = "Use Touch ID for Stay Awake?"
        alert.informativeText = configured
            ? "Approve Start and Stop with your fingerprint. You can switch back to password approval from the Stay Awake menu."
            : "This enables Touch ID for Stay Awake and other sudo commands on this Mac. In Terminal, type y, press Return, and enter your Mac password. Allow the administration request if prompted, then return here."
        alert.addButton(withTitle: configured ? "Use Touch ID" : "Open Terminal")
        alert.addButton(withTitle: "Use Password")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if !configured {
                guard let setup = Bundle.main.url(forResource: "Set Up Touch ID", withExtension: "command") else {
                    showError("Please reinstall Stay Awake.", title: "Touch ID setup is missing")
                    return .cancel
                }
                awaitingTouchIDSetup = true
                let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
                NSWorkspace.shared.open([setup], withApplicationAt: terminal, configuration: .init()) { _, error in
                    guard let error else { return }
                    DispatchQueue.main.async {
                        self.awaitingTouchIDSetup = false
                        self.updateApprovalControls()
                        self.showError(error.localizedDescription, title: "Couldn’t open Terminal")
                    }
                }
                // Waiting for setup must never queue a later Start or Stop.
                return .cancel
            }
            awaitingTouchIDSetup = false
            UserDefaults.standard.set(true, forKey: "useTouchID")
            return .touchID
        case .alertSecondButtonReturn:
            awaitingTouchIDSetup = false
            UserDefaults.standard.set(false, forKey: "useTouchID")
            return .password
        default: return .cancel
        }
    }

    private func chooseApproval() -> ApprovalMethod {
        if let authorizationChoice { return authorizationChoice() }
        if awaitingTouchIDSetup {
            checkTouchIDSetup(configured: TouchIDSupport.isConfigured)
            if awaitingTouchIDSetup {
                let alert = NSAlert()
                alert.messageText = "Touch ID setup is still pending"
                alert.informativeText = "Finish setup in Terminal, or use your password for this request."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Use Password Once")
                return alert.runModal() == .alertSecondButtonReturn ? .password : .cancel
            }
        }
        let preference = UserDefaults.standard.object(forKey: "useTouchID") as? Bool
        if (preference == nil && TouchIDSupport.isAvailable) ||
            (preference == true && !TouchIDSupport.isConfigured) {
            defer { updateApprovalControls() }
            return configureTouchID()
        }
        return preference == true ? .touchID : .password
    }

    func runController(_ arguments: String, completion: @escaping (Bool) -> Void) {
        guard !operationInProgress else { return }
        if let controllerRunner { completion(controllerRunner(arguments)); return }
        guard let path = Bundle.main.path(forResource: "controller", ofType: "sh") ??
                (touchIDRunner != nil ? "/mock/controller.sh" : nil) else {
            showError("The app is missing its timer controller. Please reinstall Stay Awake.")
            completion(false)
            return
        }
        operationInProgress = true
        renderSession()
        let command = "/bin/sh \(shellQuote(path)) \(arguments)"
        let finish: (Bool) -> Void = { success in
            self.operationInProgress = false
            completion(success)
            self.renderSession()
        }
        switch chooseApproval() {
        case .cancel: finish(false)
        case .password: finish(runPasswordCommand(command))
        case .touchID:
            let runner = touchIDRunner ?? TouchIDSupport.run
            runner(path, arguments.split(separator: " ").map(String.init)) { result in
                switch result {
                case .success: finish(true)
                case .controllerFailed(let message):
                    finish(false)
                    self.showError(message)
                case .notAuthorized:
                    // No automatic retry: canceling biometrics must not start a
                    // password prompt or silently repeat a privileged operation.
                    let usePassword: Bool
                    if let fallbackChoice = self.fallbackChoice {
                        usePassword = fallbackChoice()
                    } else {
                        let alert = NSAlert()
                        alert.messageText = "Touch ID approval wasn’t completed"
                        alert.informativeText = "You can use your administrator password instead, or cancel and try again."
                        alert.addButton(withTitle: "Cancel")
                        alert.addButton(withTitle: "Use Password")
                        usePassword = alert.runModal() == .alertSecondButtonReturn
                    }
                    finish(usePassword ? self.runPasswordCommand(command) : false)
                }
            }
        }
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func runPasswordCommand(_ command: String) -> Bool {
        if let passwordRunner { return passwordRunner(command) }
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        guard let script = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges") else {
            showError("Could not request administrator access.")
            return false
        }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) != -128 {
                showError(error[NSAppleScript.errorMessage] as? String ?? "Could not complete the request.")
            }
            return false
        }
        return true
    }

    private func showError(_ message: String, title: String = "Couldn’t update sleep settings") {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.beginSheetModal(for: window)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        refreshSession()
        window.makeKeyAndOrderFront(nil)
        return true
    }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    application.setActivationPolicy(.regular)
    let delegate = AppDelegate()
    application.delegate = delegate
#if UI_SMOKE_TEST
    delegate.sessionReader = { nil }
    delegate.controllerRunner = { _ in false }
    application.finishLaunching()
    if delegate.window == nil {
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    }
    runUISmokeTests(delegate)
    runTouchIDSmokeTests(delegate)
#else
    withExtendedLifetime(delegate) { application.run() }
#endif
}
