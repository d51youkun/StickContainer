//
//  CrashRecorder.swift
//  StickContainer — in-app crash record (9.6.3)
//
//  Device finding (9.6.2): after a refresh / self-reinstall
//  the app still died on next launch, but NO crash log
//  appeared in Settings → Privacy → Analytics — the
//  termination never produced an .ips. That pattern points
//  at a code-signature rejection at launch (amfid /
//  SpringBoard kills the process before any Swift runs),
//  but without a record there was no way to tell that from
//  an in-process launch crash, and the user could not even
//  identify which .ips file was relevant.
//
//  User instruction (2026-12-06): "次からクラッシュしたら
//  アプリのフォルダに入れて。最新1件だけ" — when it
//  crashes, put the record in the app's own folder, latest
//  one only.
//
//  This file implements exactly that. ONE file
//  (Library/CrashRecord.txt inside the store home, which
//  lives in the host's Documents/Store, so it survives a
//  self-reinstall — data is preserved across an overwrite
//  install — and can be read later from the host settings,
//  the diagnostics share, or the Files app) holding:
//    - the latest crash only (NSException via
//      NSSetUncaughtExceptionHandler with call stack
//      symbols; fatal signals via handlers that write a
//      raw block synchronously with open/write/close and
//      a backtrace's addresses),
//    - launch markers per role (host / StickStore):
//      "起動開始" written at image load (C constructor,
//      see CrashRecorderBootstrap.c) or at the earliest
//      Swift point, "起動完了" when the UI is up,
//    - the signing snapshot taken right before a
//      self-reinstall (certificate serial used, profile
//      application-identifier / team / expiry, and the
//      signed entitlements of the host + every appex).
//  Reading the sequence after the fact tells the cases
//  apart: snapshot present but no launch-start after it
//  (in the reinstalled build) means no code ever ran —
//  a signature rejection; launch-start without
//  launch-complete plus a crash section means it died
//  during launch, in process.
//
//  Compiled into BOTH the host (LiveContainerSwiftUI,
//  copied by CI like the other shared account sources)
//  and the store app, so both roles record into the same
//  file. Each image keeps its own statics; the file is
//  the shared channel, updated read-modify-write under a
//  lock, synchronously (FileHandle.synchronize / atomic
//  write), like the existing diagnostics logs.
//

import Foundation
import Darwin

/// C entry called from CrashRecorderBootstrap.c's
/// constructor — runs at image load, before main(), in
/// both the host app process (LiveContainerSwiftUI
/// framework) and the store (StoreApp image, loaded when
/// the guest launches or when the host dlopens it for
/// recovery). Kept minimal: install handlers and write
/// the launch-start marker for this image's role.
@_cdecl("ACPCrashRecorderBootstrap")
public func _acpCrashRecorderBootstrapEntry() {
    CrashRecorder.bootstrap()
}

private func acpCrashSignalHandler(_ sig: Int32) {
    CrashRecorder.handleSignal(sig)
}

private func acpUncaughtExceptionHandler(_ exception: NSException) {
    CrashRecorder.recordException(exception)
}

enum CrashRecorder {
    // MARK: - Location / role

    static var fileURL: URL {
        SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("CrashRecord.txt")
    }

    private static var isStore: Bool { SharedAccountStorage.isStoreGuest }
    private static var roleName: String { isStore ? "StickStore" : "本体" }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "不明"
    }

    // MARK: - State (the file's sections)

    private struct State {
        var updated = "-"
        var version = "-"
        var lastEvent = "未記録"
        var hostStart = "-"
        var hostComplete = "-"
        var storeStart = "-"
        var storeComplete = "-"
        var loggerStatus = "未記録"
        var snapshot = "未記録"
        var crash = "未記録"
    }

    private static let stateLock = NSLock()
    private static var installed = false
    private static var didMarkLaunchStart = false
    private static var didMarkLaunchComplete = false
    private static var activeObserver: NSObjectProtocol?
    private static var previousExceptionHandler: (@convention(c) (NSException) -> Void)?

    // MARK: - C buffers for the signal handlers
    //
    // Pre-allocated at install() (normal context) and only
    // READ by the signal handlers, which must not allocate:
    // they format into the scratch buffer with pointer
    // arithmetic and write() it out synchronously.

    private static let pathBuffer: UnsafeMutablePointer<CChar> = .allocate(capacity: 1024)
    private static let roleBuffer: UnsafeMutablePointer<CChar> = .allocate(capacity: 64)
    private static let stepBuffer: UnsafeMutablePointer<CChar> = .allocate(capacity: 512)
    private static let scratchBuffer: UnsafeMutablePointer<UInt8> = .allocate(capacity: 16384)
    private static let backtraceBuffer: UnsafeMutablePointer<UnsafeMutableRawPointer?> = .allocate(capacity: 128)

    private static func fillBuffer(_ buffer: UnsafeMutablePointer<CChar>, capacity: Int, with string: String) {
        let utf8 = Array(string.utf8)
        let count = min(utf8.count, capacity - 1)
        for i in 0..<count {
            buffer[i] = CChar(bitPattern: utf8[i])
        }
        buffer[count] = 0
    }

    // MARK: - Install / bootstrap

    /// Installs the exception + signal handlers and
    /// prepares the C buffers. Idempotent per image.
    static func install() {
        stateLock.lock()
        guard !installed else {
            stateLock.unlock()
            return
        }
        installed = true
        stateLock.unlock()

        // Force the lazy buffer allocations now, in a
        // normal context, and fill in path / role.
        fillBuffer(pathBuffer, capacity: 1024, with: fileURL.path)
        fillBuffer(roleBuffer, capacity: 64, with: roleName)
        fillBuffer(stepBuffer, capacity: 512, with: "")
        scratchBuffer[0] = 0
        backtraceBuffer[0] = nil

        for sig in [SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
            signal(sig, acpCrashSignalHandler)
        }
        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(acpUncaughtExceptionHandler)

        // Host role: the first didBecomeActive after
        // process start means the UI is up. (Store role
        // marks completion from its root view instead —
        // when the guest runs, the app is already active
        // and this notification does not fire again.)
        if !isStore {
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSNotification.Name("UIApplicationDidBecomeActiveNotification"),
                object: nil,
                queue: nil
            ) { _ in
                CrashRecorder.markLaunchCompleted()
                if let observer = CrashRecorder.activeObserver {
                    NotificationCenter.default.removeObserver(observer)
                    CrashRecorder.activeObserver = nil
                }
            }
            // Fallback (9.6.5): when bootstrap first runs
            // AFTER the app already became active — e.g.
            // first called from AccountStore.init when the
            // user opens the Apple ID settings screen —
            // didBecomeActive has already fired and the
            // observer above never triggers. On 9.6.4 the
            // host marker stayed at 開始 with 完了 unset
            // even though the UI was up and usable. If the
            // process is still alive on the main run loop
            // a few seconds after bootstrap, the launch
            // effectively completed; record it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                CrashRecorder.markLaunchCompleted()
            }
        }
    }

    /// Earliest-point entry: install handlers and record
    /// the launch start for this image's role. Called from
    /// the C constructor (image load), AccountStore.init
    /// and the store App's init — the first caller wins,
    /// later calls are no-ops. Extensions (appex) never
    /// record: their processes are not the app.
    static func bootstrap() {
        if Bundle.main.bundlePath.contains(".appex") { return }
        install()
        markLaunchStart()
    }

    // MARK: - Launch markers

    static func markLaunchStart() {
        guard !didMarkLaunchStart else { return }
        didMarkLaunchStart = true
        update { state in
            let now = format(Date())
            if isStore {
                state.storeStart = now
                state.storeComplete = "-"
            } else {
                state.hostStart = now
                state.hostComplete = "-"
            }
            state.lastEvent = "起動開始（\(roleName)）"
        }
    }

    static func markLaunchCompleted() {
        guard !didMarkLaunchComplete else { return }
        didMarkLaunchComplete = true
        update { state in
            let now = format(Date())
            if isStore {
                state.storeComplete = now
            } else {
                state.hostComplete = now
            }
            state.lastEvent = "起動完了（\(roleName)）"
        }
    }

    // MARK: - Breadcrumb link

    /// Keeps the signal handlers' "current step" current.
    /// Called from the existing breadcrumb steps
    /// (RefreshDiagnostics / LaunchDiagnostics /
    /// RecoveryDiagnosticsLog). No file I/O.
    static func noteStep(_ step: String) {
        fillBuffer(stepBuffer, capacity: 512, with: step)
    }

    static var currentStep: String {
        String(cString: stepBuffer)
    }

    // MARK: - idevice logger status

    /// Records the idevice logger initialization
    /// outcome (9.6.5), written by DeviceLink when it
    /// initializes the Rust logger. That logger can only
    /// be initialized once per process; if another image
    /// (the StikDebug guest's JIT context) claimed it
    /// first, our idevice_log.txt is never created, and
    /// this line is what lets the diagnostics bundle
    /// explain the missing log instead of a bare
    /// "file missing".
    static func noteLoggerStatus(_ text: String) {
        update { state in
            state.loggerStatus = text
        }
    }

    static var currentLoggerStatus: String {
        load().loggerStatus
    }

    // MARK: - Signing snapshot

    /// Records the signing snapshot taken just before a
    /// self-reinstall (see SigningPipeline). Overwrites
    /// the previous snapshot: the record keeps the latest
    /// only, like everything else in the file.
    static func recordSigningSnapshot(_ body: String) {
        update { state in
            state.snapshot = "日時: \(format(Date()))\n\(body)"
            state.lastEvent = "自己再インストール直前の署名スナップショット"
        }
    }

    // MARK: - Crash recording (normal context)

    static func recordException(_ exception: NSException) {
        let symbols = exception.callStackSymbols.joined(separator: "\n")
        let text = """
        日時: \(format(Date()))
        種別: NSException（\(exception.name.rawValue)）
        理由: \(exception.reason ?? "なし")
        役割: \(roleName)
        実行中ステップ: \(currentStep.isEmpty ? "不明" : currentStep)
        スタック:
        \(symbols)
        """
        update { state in
            state.crash = text
            state.lastEvent = "クラッシュ（NSException）"
        }
        previousExceptionHandler?(exception)
    }

    // MARK: - Signal handling (async-signal context)
    //
    // Writes a [RAWCRASH] block with open/write/close
    // only, then re-raises with the default handler so
    // the process still terminates normally (and any
    // system reporting still happens). The raw block is
    // promoted into the crash section on the next load().

    static func handleSignal(_ sig: Int32) {
        let fd = open(pathBuffer, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            var len = 0
            appendLiteral(&len, "\n[RAWCRASH]\nsignal=")
            appendDecimal(&len, Int(sig))
            appendLiteral(&len, "\ntime=")
            var now: time_t = 0
            time(&now)
            appendDecimal(&len, now)
            appendLiteral(&len, "\nrole=")
            appendBuffer(&len, roleBuffer)
            appendLiteral(&len, "\nstep=")
            appendBuffer(&len, stepBuffer)
            appendLiteral(&len, "\nbt=")
            let count = Int(backtrace(backtraceBuffer, 128))
            var i = 0
            while i < count && len < 15000 {
                if i > 0 { appendLiteral(&len, ",") }
                appendHex(&len, UInt(bitPattern: backtraceBuffer[i]))
                i += 1
            }
            appendLiteral(&len, "\n[/RAWCRASH]\n")
            _ = write(fd, scratchBuffer, len)
            close(fd)
        }
        signal(sig, SIG_DFL)
        raise(sig)
    }

    private static func appendLiteral(_ len: inout Int, _ literal: StaticString) {
        literal.withUTF8Buffer { bytes in
            for byte in bytes {
                scratchBuffer[len] = byte
                len += 1
            }
        }
    }

    private static func appendBuffer(_ len: inout Int, _ buffer: UnsafeMutablePointer<CChar>) {
        var i = 0
        while buffer[i] != 0 {
            scratchBuffer[len] = UInt8(bitPattern: buffer[i])
            len += 1
            i += 1
        }
    }

    private static func appendDecimal(_ len: inout Int, _ value: Int) {
        // No allocation: count digits first, then fill
        // the scratch buffer back to front.
        var v = value
        if v < 0 {
            scratchBuffer[len] = UInt8(ascii: "-")
            len += 1
            v = -v
        }
        var digits = 1
        var t = v
        while t >= 10 {
            t /= 10
            digits += 1
        }
        var pos = len + digits - 1
        var u = v
        while u >= 10 {
            scratchBuffer[pos] = UInt8(ascii: "0") + UInt8(u % 10)
            u /= 10
            pos -= 1
        }
        scratchBuffer[pos] = UInt8(ascii: "0") + UInt8(u)
        len += digits
    }

    private static func appendHex(_ len: inout Int, _ value: UInt) {
        appendLiteral(&len, "0x")
        var shift = UInt.bitWidth - 4
        var started = false
        while shift >= 0 {
            let nibble = Int((value >> UInt(shift)) & 0xF)
            if nibble != 0 || started || shift == 0 {
                scratchBuffer[len] = nibble < 10
                    ? UInt8(ascii: "0") + UInt8(nibble)
                    : UInt8(ascii: "a") + UInt8(nibble - 10)
                len += 1
                started = true
            }
            shift -= 4
        }
    }

    private static func signalName(_ sig: Int) -> String {
        switch sig {
        case Int(SIGSEGV): return "SIGSEGV"
        case Int(SIGABRT): return "SIGABRT"
        case Int(SIGBUS): return "SIGBUS"
        case Int(SIGILL): return "SIGILL"
        case Int(SIGFPE): return "SIGFPE"
        case Int(SIGTRAP): return "SIGTRAP"
        default: return "SIGNAL"
        }
    }

    // MARK: - UI / share accessors

    /// One-line summary of the most recent event, for the
    /// settings screens.
    static var latestEventSummary: String {
        let state = load()
        return "\(state.lastEvent)（最終更新 \(state.updated)）"
    }

    /// The first lines of the latest crash record, or nil
    /// when no crash has been recorded.
    static var crashHeadline: String? {
        let state = load()
        guard state.crash != "未記録" else { return nil }
        return state.crash
            .split(separator: "\n")
            .prefix(3)
            .joined(separator: "\n")
    }

    /// The whole record as formatted text (what the file
    /// holds), for display.
    static var recordText: String {
        render(load())
    }

    // MARK: - Diagnostics bundle (9.6.4)
    //
    // User report on 9.6.3: after the self-reinstall the
    // new copy black-screened, and the diagnostics the
    // user could retrieve afterwards did not include a
    // usable log — the pieces lived in separate files
    // that are only copied together by the share action,
    // and nothing was (re)generated at the moment that
    // mattered. The bundle fixes that: ONE text file,
    // regenerated at the moments that matter (right
    // before a self-reinstall's final install, and when
    // the user shares diagnostics), combining the crash
    // record above with the tails of the other logs.
    // It is written to the store Library AND to the
    // Documents root, so it sits in the app folder where
    // the user can find it (Files app / share sheet)
    // even if the reinstalled copy never launches.

    static let diagnosticsFileName = "DiagnosticsLog.txt"

    static var diagnosticsFileURL: URL {
        SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent(diagnosticsFileName)
    }

    @discardableResult
    static func writeDiagnosticsBundle(reason: String) -> URL? {
        let library = SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
        var text = """
        StickContainer 診断ログ（最新1件）
        作成: \(format(Date()))
        バージョン: \(appVersion)
        きっかけ: \(reason)

        ===== クラッシュ記録（署名スナップショット・起動マーカーを含む） =====
        \(recordText)
        """
        let tails: [(title: String, name: String, maxBytes: Int)] = [
            ("復旧／リフレッシュ記録（実行中）", "RefreshDiagnostics.log", 32768),
            ("復旧／リフレッシュ記録（前回）", "RefreshDiagnostics-last.log", 32768),
            ("StickStore起動記録", "LaunchDiagnostics.log", 16384),
            ("ideviceログ（末尾）", "idevice_log.txt", 65536),
        ]
        for tail in tails {
            text += "\n\n===== \(tail.title) =====\n"
            let url = library.appendingPathComponent(tail.name)
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                let slice = data.count > tail.maxBytes ? data.suffix(tail.maxBytes) : data
                text += String(decoding: slice, as: UTF8.self)
            } else if tail.name == "idevice_log.txt" {
                // Distinguish "never created" from
                // "created but empty" and attach the
                // recorded initialization outcome (9.6.5):
                // on 9.6.4 this section just said the file
                // was missing, hiding that the Rust logger
                // can only be initialized once per process
                // and may have been claimed by another
                // image with a different path.
                if FileManager.default.fileExists(atPath: url.path) {
                    text += "（ファイルはありますが空です）\n初期化状態: \(load().loggerStatus)"
                } else {
                    text += "（ファイルがありません）\n初期化状態: \(load().loggerStatus)"
                }
            } else {
                text += "（ファイルがありません）"
            }
        }
        text += "\n"
        try? FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        do {
            try text.write(to: diagnosticsFileURL, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        // A second copy at the Documents root, where the
        // user looks for "the log in the app folder".
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let visible = documents.appendingPathComponent("StickContainer診断ログ.txt")
            try? text.write(to: visible, atomically: true, encoding: .utf8)
        }
        return diagnosticsFileURL
    }

    // MARK: - Load / save

    private static func update(_ mutate: (inout State) -> Void) {
        stateLock.lock()
        defer { stateLock.unlock() }
        var state = loadLocked()
        mutate(&state)
        state.updated = format(Date())
        state.version = appVersion
        saveLocked(state)
    }

    private static func load() -> State {
        stateLock.lock()
        defer { stateLock.unlock() }
        return loadLocked()
    }

    private static func loadLocked() -> State {
        var state = State()
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return state
        }
        var body = text
        var promotedRawCrash = false
        // Promote a raw signal-crash block (appended by
        // the signal handler after the last formatted
        // save) into the crash section.
        if let rawRange = body.range(of: "[RAWCRASH]"),
           let endRange = body.range(of: "[/RAWCRASH]", range: rawRange.upperBound..<body.endIndex) {
            let block = String(body[rawRange.lowerBound..<endRange.upperBound])
            var fields: [String: String] = [:]
            for line in block.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    fields[String(parts[0])] = String(parts[1])
                }
            }
            let sig = Int(fields["signal"] ?? "") ?? 0
            let epoch = TimeInterval(fields["time"] ?? "") ?? 0
            let date = epoch > 0 ? format(Date(timeIntervalSince1970: epoch)) : "不明"
            state.crash = """
            日時: \(date)
            種別: シグナル \(sig)（\(signalName(sig))）
            役割: \(fields["role"] ?? "不明")
            実行中ステップ: \(fields["step"]?.isEmpty == false ? fields["step"]! : "不明")
            スタック（アドレス）: \(fields["bt"] ?? "なし")
            ※ システムの解析データに残らない種類の終了の可能性があります。この記録が手がかりです。
            """
            state.lastEvent = "クラッシュ（シグナル \(sig)）"
            promotedRawCrash = true
            body.removeSubrange(rawRange.lowerBound..<endRange.upperBound)
        }
        var section = ""
        var launchLines: [String] = []
        func flushLaunch() {
            guard section == "起動：本体" || section == "起動：StickStore" else { return }
            for line in launchLines {
                if line.hasPrefix("開始: ") {
                    if section == "起動：本体" { state.hostStart = String(line.dropFirst(4)) }
                    else { state.storeStart = String(line.dropFirst(4)) }
                } else if line.hasPrefix("完了: ") {
                    if section == "起動：本体" { state.hostComplete = String(line.dropFirst(4)) }
                    else { state.storeComplete = String(line.dropFirst(4)) }
                }
            }
            launchLines = []
        }
        var snapshotLines: [String] = []
        var crashLines: [String] = []
        var loggerLines: [String] = []
        for rawLine in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                flushLaunch()
                section = String(line.dropFirst().dropLast())
                continue
            }
            switch section {
            case "最終更新":
                break
            case "最終イベント":
                if !line.isEmpty && !promotedRawCrash { state.lastEvent = line }
            case "起動：本体", "起動：StickStore":
                launchLines.append(line)
            case "ideviceログ初期化":
                loggerLines.append(line)
            case "署名スナップショット":
                snapshotLines.append(line)
            case "クラッシュ":
                crashLines.append(line)
            default:
                if line.hasPrefix("最終更新: ") {
                    state.updated = String(line.dropFirst("最終更新: ".count))
                }
            }
        }
        flushLaunch()
        let loggerStatus = loggerLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !loggerStatus.isEmpty { state.loggerStatus = loggerStatus }
        let snapshot = snapshotLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !snapshot.isEmpty { state.snapshot = snapshot }
        let crash = crashLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !crash.isEmpty && state.crash == "未記録" { state.crash = crash }
        return state
    }

    private static func render(_ state: State) -> String {
        """
        StickContainer クラッシュ記録（最新1件のみ）
        最終更新: \(state.updated)
        バージョン: \(state.version)

        [最終イベント]
        \(state.lastEvent)

        [起動：本体]
        開始: \(state.hostStart)
        完了: \(state.hostComplete)

        [起動：StickStore]
        開始: \(state.storeStart)
        完了: \(state.storeComplete)

        [ideviceログ初期化]
        \(state.loggerStatus)

        [署名スナップショット]
        \(state.snapshot)

        [クラッシュ]
        \(state.crash)
        """
    }

    private static func saveLocked(_ state: State) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? render(state).write(to: fileURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Dates

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static func format(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }
}
