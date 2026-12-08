import Foundation

// MARK: - Logging (append + rotation)

nonisolated(unsafe) let logFormatter = ISO8601DateFormatter()   // used on logQueue only
let logQueue = DispatchQueue(label: "qldev.log")

func log(_ msg: String) {
    guard kDebugLog else { return }
    logQueue.async {
        let fm = FileManager.default
        if fileByteSize(kLogPath) > kLogMaxBytes { try? fm.removeItem(atPath: kLogPath) }
        if !fm.fileExists(atPath: kLogPath) {
            fm.createFile(atPath: kLogPath, contents: nil)
        }
        let line = "[\(logFormatter.string(from: Date()))] \(msg)\n"
        guard let data = line.data(using: .utf8),
              let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: kLogPath)) else { return }
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    }
}

