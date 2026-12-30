import Foundation
import XCTest
@testable import AppUpdaterCore

let testSha = String(repeating: "a1", count: 32)

/// 拼一个 appcast.json（测试用）
func feedJSON(version: String = "1.0.1",
              zipURL: String = "https://example.com/TestApp-1.0.1.zip",
              sha: String = testSha,
              minOS: String? = "14.0",
              notes: String? = "修复问题",
              history: String? = nil,
              zipMirrors: [String]? = nil,
              signature: String? = nil) -> Data {
    var fields: [String] = [
        "\"version\":\"\(version)\"",
        "\"zipURL\":\"\(zipURL)\"",
        "\"sha256\":\"\(sha)\""
    ]
    if let minOS { fields.append("\"minOS\":\"\(minOS)\"") }
    if let notes { fields.append("\"notes\":\"\(notes)\"") }
    if let history { fields.append("\"history\":\(history)") }
    if let zipMirrors {
        fields.append("\"zipMirrors\":[\(zipMirrors.map { "\"\($0)\"" }.joined(separator: ","))]")
    }
    if let signature { fields.append("\"signature\":\"\(signature)\"") }
    return Data("{\n\(fields.joined(separator: ",\n"))\n}".utf8)
}

/// 临时目录（每个测试独立；测试结束自己删）
func makeTempDir(_ tag: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("AppUpdaterTests-\(tag)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// 造一个假 App bundle（Info.plist 带 CFBundleIdentifier / 可选版本号 + Contents/MacOS/marker.txt 存标记）
func makeTestBundle(at app: URL, bundleID: String, marker: String, version: String? = nil) {
    let contents = app.appendingPathComponent("Contents", isDirectory: true)
    let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
    try? FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    var versionEntry = ""
    if let version {
        versionEntry = "\n<key>CFBundleShortVersionString</key><string>\(version)</string>"
    }
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>\(bundleID)</string>
    <key>CFBundleName</key><string>TestApp</string>
    <key>CFBundlePackageType</key><string>APPL</string>\(versionEntry)
    </dict></plist>
    """
    try? plist.write(to: contents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
    try? marker.write(to: macOS.appendingPathComponent("marker.txt"), atomically: true, encoding: .utf8)
}

func marker(in app: URL) -> String {
    (try? String(contentsOf: app.appendingPathComponent("Contents/MacOS/marker.txt"), encoding: .utf8)) ?? ""
}

/// 让指定目标路径的 moveItem 失败（模拟安装第 4 步 / 回滚失败）
final class FailingMoveFileManager: FileManager {
    var failingDestinationPath: String?

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if let failingDestinationPath, dstURL.standardizedFileURL.path == failingDestinationPath {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: nil)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

/// 竞速测试结果收纳（跨线程读写，锁保护）
final class RaceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _returned: UpdateSourceOutcome?
    private var _returnedAt: TimeInterval = .infinity
    private var _late: [UpdateSourceOutcome] = []

    func setReturned(_ outcome: UpdateSourceOutcome, at elapsed: TimeInterval) {
        lock.lock(); _returned = outcome; _returnedAt = elapsed; lock.unlock()
    }

    var returned: UpdateSourceOutcome? { lock.lock(); defer { lock.unlock() }; return _returned }
    var returnedAt: TimeInterval { lock.lock(); defer { lock.unlock() }; return _returnedAt }

    func addLate(_ outcome: UpdateSourceOutcome) {
        lock.lock(); _late.append(outcome); lock.unlock()
    }

    var late: [UpdateSourceOutcome] { lock.lock(); defer { lock.unlock() }; return _late }
}
