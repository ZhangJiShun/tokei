import Foundation

@main struct LedgerBackupCheck {
    static func check(_ value: @autoclosure () throws -> Bool) throws {
        let result = try value(); precondition(result)
    }
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tokei-backup-check-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home"), output = root.appendingPathComponent("output")
        let dataDir = home.appendingPathComponent(".tokei")
        try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        let ledger = dataDir.appendingPathComponent("ledger.json")
        let old = Data("{\"v\":1,\"tools\":{\"claude\":{\"2026-10-01\":{\"in\":100}}}}".utf8)
        try old.write(to: ledger)
        let historyURL = dataDir.appendingPathComponent("quota_history.json")
        let history = QuotaHistoryStore(fileURL: historyURL)
        history.record(.init(claudeFiveHourRemaining: 80), at: Date(timeIntervalSince1970: 1_790_000_000))
        history.flushNow()
        var service = LedgerBackupService(home: home)
        let backup = try service.backup(to: output)
        try check(try LedgerBackupService.read(backup.appendingPathComponent("ledger.json")) == old)
        try check(fm.fileExists(atPath: backup.appendingPathComponent("quota_history.json").path))
        let permissions = try fm.attributesOfItem(atPath: backup.path)[.posixPermissions] as! NSNumber
        try check(permissions.intValue == 0o700)
        try check((try fm.attributesOfItem(atPath: backup.appendingPathComponent("ledger.json").path)[.posixPermissions] as! NSNumber).intValue == 0o600)
        try check(try service.check().days == 1)
        let validHistory = try Data(contentsOf: historyURL)
        let validObject = try JSONSerialization.jsonObject(with: validHistory) as! [String: Any]
        var invalidHistories: [[String: Any]] = []
        var missingBaseline = validObject; missingBaseline.removeValue(forKey: "lastClaudeModelTotals"); invalidHistories.append(missingBaseline)
        var badTotal = validObject; badTotal["lastClaudeModelTotals"] = ["m": -1]; invalidHistories.append(badTotal)
        var boolVersion = validObject; boolVersion["version"] = true; invalidHistories.append(boolVersion)
        var point = (validObject["points"] as! [[String: Any]])[0]
        point["claudeFiveHourRemaining"] = true
        var boolRemaining = validObject; boolRemaining["points"] = [point]; invalidHistories.append(boolRemaining)
        point = (validObject["points"] as! [[String: Any]])[0]
        point["claudeActivity"] = [["model": "m", "tokenDelta": 1], ["model": "m", "tokenDelta": 2]]
        var duplicateModel = validObject; duplicateModel["points"] = [point]; invalidHistories.append(duplicateModel)
        for object in invalidHistories {
            let malformed = try JSONSerialization.data(withJSONObject: object)
            do { _ = try LedgerBackupService.validate(["ledger.json": old, "quota_history.json": malformed]); fatalError("unreadable history accepted") } catch {}
        }
        try Data("{\"v\":1,\"tools\":{}}".utf8).write(to: ledger)
        let before = try Data(contentsOf: ledger)
        let preview = try service.preview(backup)
        try check(preview.backup.days == 1 && preview.current?.days == 0)
        try check(try Data(contentsOf: ledger) == before)
        let safety = try service.restore(preview)
        try check(try LedgerBackupService.read(safety.appendingPathComponent("ledger.json")) == before)
        try check(try service.check().days == 1)
        try check(!fm.fileExists(atPath: dataDir.appendingPathComponent("restore-pending.json").path))

        let changed = try service.preview(backup)
        try before.write(to: ledger)
        do { _ = try service.restore(changed); fatalError("stale preview accepted") }
        catch LedgerBackupError.changed {}

        let quotaBefore = try Data(contentsOf: historyURL)
        let failurePreview = try service.preview(backup)
        service.installFile = { data, url in
            if url.lastPathComponent == "quota_history.json" { throw LedgerBackupError.unavailable }
            try LedgerBackupService.write(data, to: url)
        }
        do { _ = try service.restore(failurePreview); fatalError("partial restore reported success") }
        catch LedgerBackupError.unavailable {}
        try check(fm.fileExists(atPath: dataDir.appendingPathComponent("restore-pending.json").path))
        history.record(.init(claudeFiveHourRemaining: 30), at: Date(timeIntervalSince1970: 1_790_000_060))
        try check(try Data(contentsOf: historyURL) == quotaBefore)
        service.installFile = LedgerBackupService.write
        _ = try service.restore(service.preview(backup))
        history.reloadFromDisk()
        history.record(.init(claudeFiveHourRemaining: 70), at: Date(timeIntervalSince1970: 1_790_000_060))
        try check(history.points.count == 2)

        try Data("{".utf8).write(to: historyURL)
        history.record(.init(claudeFiveHourRemaining: 20))
        try check(try Data(contentsOf: historyURL) == Data("{".utf8))
        try before.write(to: ledger)
        do { _ = try service.backup(to: output); fatalError("bad history accepted") } catch {}
        try fm.removeItem(at: historyURL)
        for raw in ["{", "{\"v\":2,\"tools\":{}}", "{\"v\":1,\"tools\":[]}", "{\"v\":1,\"tools\":{},\"tools\":{}}", "{\"v\":1,\"tools\":{},\"t\\u006fols\":{}}", "{\"v\":1,\"tools\":{},\"qodercli_schema\":\"broken\"}", "{\"v\":1,\"tools\":{\"codex\":{\"2026-10-03\":{\"hours\":[\"broken\"]}}}}"] {
            try Data(raw.utf8).write(to: ledger)
            do { _ = try service.check(); fatalError("bad ledger accepted") } catch {}
            try check(try String(contentsOf: ledger, encoding: .utf8) == raw)
        }
        try old.write(to: ledger)
        try Data("tampered".utf8).write(to: backup.appendingPathComponent("ledger.json"))
        do { _ = try service.preview(backup); fatalError("hash mismatch accepted") } catch {}
        try old.write(to: backup.appendingPathComponent("ledger.json"))
        try fm.removeItem(at: backup.appendingPathComponent("ledger.json"))
        try fm.createSymbolicLink(at: backup.appendingPathComponent("ledger.json"), withDestinationURL: ledger)
        do { _ = try service.preview(backup); fatalError("symlink accepted") } catch {}
        print("ledger backup checks passed")
    }
}
