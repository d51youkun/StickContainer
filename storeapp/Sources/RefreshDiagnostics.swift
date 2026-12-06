//
//  RefreshDiagnostics.swift
//  StickContainer integrated store
//
//  Breadcrumb log for install / refresh runs. The 9.4.1 device
//  report was "the app just exits during App ID / profile
//  preparation" with no error UI — a crash leaves nothing to
//  show. Each run appends a BEGIN marker, one line per
//  sub-step (synchronously, before the step runs), and an END
//  marker on completion. If the process dies mid-run, the
//  next launch finds BEGIN without END and surfaces the last
//  step reached, so a crash report names the exact call that
//  was in flight instead of a whole phase.
//

import Foundation

enum RefreshDiagnostics {
    private static var fileURL: URL {
        SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("RefreshDiagnostics.log")
    }

    private static let lock = NSLock()

    /// Starts a fresh breadcrumb log for one run.
    static func begin(_ operation: String) {
        lock.lock()
        defer { lock.unlock() }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? "BEGIN \(operation)\n".write(to: fileURL, atomically: true, encoding: .utf8)
        // Active-run marker (9.5.6) for
        // RecoveryDiagnosticsLog.step (AccountStore's
        // certificate breadcrumbs).
        try? Data().write(to: RecoveryDiagnosticsLog.activeMarkerURL, options: .atomic)
    }

    /// Records that `step` is about to run. Written
    /// synchronously so the line survives a crash inside the
    /// step itself.
    static func step(_ step: String) {
        // Crash record (9.6.3): keep the signal handlers'
        // current-step buffer in sync so a crash record
        // names the step that was in flight.
        CrashRecorder.noteStep(step)
        lock.lock()
        defer { lock.unlock() }
        append("STEP \(step)\n")
    }

    /// Records that the run is about to reinstall
    /// StickContainer over itself (9.5.7). Written after
    /// the package transfer completed and the user
    /// confirmed the final install: iOS terminates the
    /// running app while its bundle is replaced, so the
    /// END marker can never be written and the next
    /// launch must treat the ending as expected, not as
    /// a crash in 「インストール実行（FFI）」.
    static func markExpectedSelfTermination(bundleID: String) {
        lock.lock()
        defer { lock.unlock() }
        append("EXPECTED_SELF_TERMINATION \(bundleID)\n")
    }

    /// Marks the run finished (success or handled error).
    /// The log is moved aside as the last completed
    /// run's log (9.5.6) for the diagnostics share
    /// button instead of being deleted: only an
    /// unhandled termination leaves the in-flight log
    /// (BEGIN without END) behind, which is what
    /// previousInterruptedStep reads.
    static func end() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: RecoveryDiagnosticsLog.activeMarkerURL)
        try? FileManager.default.removeItem(at: RecoveryDiagnosticsLog.lastFileURL)
        try? FileManager.default.moveItem(at: fileURL, to: RecoveryDiagnosticsLog.lastFileURL)
    }

    /// If the previous run terminated without finishing,
    /// returns how it ended (interrupted step, or the
    /// expected self-reinstall termination) and moves the
    /// log aside so the notice is shown once (9.5.7).
    static func consumePreviousRunState() -> RecoveryDiagnosticsLog.PreviousRunState? {
        RecoveryDiagnosticsLog.consumePreviousRunState()
    }

    private static func append(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.synchronize()
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

