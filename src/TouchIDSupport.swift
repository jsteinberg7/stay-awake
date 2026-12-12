import Foundation
import LocalAuthentication

enum ApprovalMethod { case touchID, password, cancel }

enum TouchIDResult: Equatable {
    case success
    case notAuthorized
    case controllerFailed(String)
}

enum TouchIDSupport {
    static let authorizedMarker = "STAY_AWAKE_AUTHORIZED"

    static var isAvailable: Bool {
        let context = LAContext()
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
            && context.biometryType == .touchID
    }

    static func hasRule(_ contents: String, fields expected: [String]) -> Bool {
        contents.components(separatedBy: .newlines).contains { line in
            let rule = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
            return rule.split(whereSeparator: { $0.isWhitespace }).map(String.init) == expected
        }
    }

    static var isConfigured: Bool {
        guard let sudo = try? String(contentsOfFile: "/etc/pam.d/sudo", encoding: .utf8),
              let local = try? String(contentsOfFile: "/etc/pam.d/sudo_local", encoding: .utf8) else { return false }
        return hasRule(sudo, fields: ["auth", "include", "sudo_local"])
            && hasRule(local, fields: ["auth", "sufficient", "pam_tid.so"])
    }

    static func sudoArguments(path: String, arguments: [String]) -> [String] {
        // Positional arguments keep the app path and duration out of shell code.
        // The marker distinguishes a controller error from failed authorization.
        let wrapper = "printf '%s\\n' '\(authorizedMarker)'; exec /bin/sh \"$@\""
        return ["-k", "-S", "-p", "", "--", "/bin/sh", "-c", wrapper, "stay-awake", path] + arguments
    }

    static func result(status: Int32, output: String) -> TouchIDResult {
        let lines = output.components(separatedBy: .newlines)
        guard lines.contains(authorizedMarker) else { return .notAuthorized }
        guard status != 0 else { return .success }
        let message = lines.filter { $0 != authorizedMarker }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return .controllerFailed(message.isEmpty ? "Could not change the sleep setting." : message)
    }

    @MainActor
    static func run(path: String, arguments: [String], completion: @escaping (TouchIDResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = sudoArguments(path: path, arguments: arguments)
            // PAM presents the biometric dialog. If it requests a password,
            // EOF ends the attempt; passwords are never collected by the app.
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = output
            let result: TouchIDResult
            do {
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                result = Self.result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
            } catch {
                result = .notAuthorized
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}
