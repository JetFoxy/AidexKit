import Foundation

/// Persists `SensorKitLog` output to a file under Documents, the same way ApexKit's own
/// `ApexLogger` does.
///
/// `os.Logger` alone is not enough for the bench: its entries cannot be pulled off a phone
/// after the fact without a mounted developer disk image, which a locked screen refuses.
/// `afcclient --container` reads a plain file through House Arrest instead, without that
/// requirement — that is what let every finding on the pump side get pulled from a locked
/// phone. The CGM side had no file counterpart at all, which is what made it impossible to
/// tell whether a CGM reading actually reached the app during a given pump outage, rather
/// than merely guessing from the pump's own log that it might have.
enum SensorKitFileLog {
    private static let fileManager = FileManager.default

    static func write(_ category: String, _ message: String) {
        if !fileManager.fileExists(atPath: logDir) {
            try? fileManager.createDirectory(atPath: logDir, withIntermediateDirectories: false, attributes: nil)
        }

        if !fileManager.fileExists(atPath: logFile) {
            createFile(at: startOfDay)
        } else if let attributes = try? fileManager.attributesOfItem(atPath: logFile),
                  let creationDate = attributes[.creationDate] as? Date, creationDate < startOfDay
        {
            // Same daily rotation as ApexKit: yesterday's file is kept once, not accumulated.
            try? fileManager.removeItem(atPath: logFilePrev)
            try? fileManager.moveItem(atPath: logFile, toPath: logFilePrev)
            createFile(at: startOfDay)
        }

        let entry = "[\(dateFormatter.string(from: Date())) \(category)] \(message)\n"
        guard let data = entry.data(using: .utf8) else { return }
        append(data, to: logFile)
    }

    private static var startOfDay: Date {
        Calendar.current.startOfDay(for: Date())
    }

    private static var logDir: String {
        documentsDirectory.appendingPathComponent("triosensorkit").path
    }

    private static var logFile: String {
        documentsDirectory.appendingPathComponent("triosensorkit/triosensorkit_log.txt").path
    }

    private static var logFilePrev: String {
        documentsDirectory.appendingPathComponent("triosensorkit/triosensorkit_log_prev.txt").path
    }

    private static var documentsDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static var dateFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return formatter
    }

    private static func createFile(at date: Date) {
        fileManager.createFile(atPath: logFile, contents: nil, attributes: [.creationDate: date])
    }

    private static func append(_ data: Data, to path: String) {
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { handle.closeFile() }
            handle.seekToEndOfFile()
            handle.write(data)
        } else {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}
