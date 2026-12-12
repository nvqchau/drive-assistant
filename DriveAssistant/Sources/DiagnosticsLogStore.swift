import Foundation
import UIKit
import os
import Combine

struct DiagnosticEvent: Codable {
    let timestamp: Date
    let type: String
    let speedKMPH: Double?
    let distanceMeters: Double?
    let isDangerous: Bool?
    let orientation: String?
    let details: String?
}

struct DailyLogFileInfo: Identifiable, Sendable {
    let id: UUID
    let url: URL
    let dateString: String
    let eventCount: Int
    let fileSizeBytes: Int64
}

final actor DiagnosticsLogStore {
    private var events: [DiagnosticEvent] = []
    private let encoder: JSONEncoder
    private let maxEvents = 5000
    private let logger = Logger(subsystem: "vn.ai.driveassistant", category: "Diagnostics")

    // Publisher for real-time event observation (nonisolated for Combine access)
    nonisolated let eventPublisher = PassthroughSubject<DiagnosticEvent, Never>()

    // Daily file logging state
    private var currentDailyLogDate: Date?
    private var currentDailyLogHandle: FileHandle?

    init() {
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [] // compact JSON Lines
    }

    // MARK: - Daily Log File Browser API

    func listDailyLogFiles() async -> [DailyLogFileInfo] {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let logsDir = documentsURL.appendingPathComponent("DriveAssistantLogs", isDirectory: true)

        guard FileManager.default.fileExists(atPath: logsDir.path) else { return [] }

        do {
            let files = try FileManager.default.contentsOfDirectory(at: logsDir, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey], options: [.skipsHiddenFiles])
            let jsonlFiles = files.filter { $0.pathExtension == "jsonl" }

            var infos: [DailyLogFileInfo] = []
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            for fileURL in jsonlFiles {
                let attrs = try fileURL.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
                let fileSize = Int64(attrs.fileSize ?? 0)

                // Parse date from filename: DriveAssistant-yyyy-MM-dd.jsonl
                let fileName = fileURL.lastPathComponent
                let dateString: String
                if fileName.hasPrefix("DriveAssistant-"), fileName.hasSuffix(".jsonl") {
                    let start = fileName.index(fileName.startIndex, offsetBy: "DriveAssistant-".count)
                    let end = fileName.index(fileName.endIndex, offsetBy: -".jsonl".count)
                    dateString = String(fileName[start..<end])
                } else {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyy-MM-dd"
                    dateString = formatter.string(from: attrs.creationDate ?? Date())
                }

                // Count events in file
                var eventCount = 0
                if let data = try? Data(contentsOf: fileURL),
                   let lines = String(data: data, encoding: .utf8)?.split(separator: "\n") {
                    for line in lines {
                        if let lineData = line.data(using: .utf8),
                           let _ = try? decoder.decode(DiagnosticEvent.self, from: lineData) {
                            eventCount += 1
                        }
                    }
                }

                infos.append(DailyLogFileInfo(
                    id: UUID(),
                    url: fileURL,
                    dateString: dateString,
                    eventCount: eventCount,
                    fileSizeBytes: fileSize
                ))
            }

            // Sort by date descending (newest first)
            infos.sort { $0.dateString > $1.dateString }
            return infos
        } catch {
            logger.error("Failed to list daily log files: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    func exportDailyLogURL(for url: URL) async -> URL {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var events: [DiagnosticEvent] = []
        do {
            let data = try Data(contentsOf: url)
            let lines = String(data: data, encoding: .utf8)?.split(separator: "\n") ?? []
            for line in lines {
                if let lineData = line.data(using: .utf8),
                   let event = try? decoder.decode(DiagnosticEvent.self, from: lineData) {
                    events.append(event)
                }
            }
        } catch {
            logger.error("Failed to read daily log for export: \(error.localizedDescription, privacy: .public)")
        }

        let deviceInfo = await MainActor.run {
            (UIDevice.current.systemVersion, UIDevice.current.model)
        }

        let payload: [String: AnyEncodable] = [
            "app": AnyEncodable("DriveAssistant"),
            "bundleID": AnyEncodable(Bundle.main.bundleIdentifier ?? "unknown"),
            "systemVersion": AnyEncodable(deviceInfo.0),
            "deviceModel": AnyEncodable(deviceInfo.1),
            "events": AnyEncodable(events)
        ]

        let exportEncoder = JSONEncoder()
        exportEncoder.dateEncodingStrategy = .iso8601
        exportEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let data: Data
        do {
            data = try exportEncoder.encode(payload)
        } catch {
            logger.error("Failed to encode daily log export: \(error.localizedDescription, privacy: .public)")
            data = Data("{\"error\":\"Unable to encode daily log\"}".utf8)
        }

        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let exportURL = documentsURL.appendingPathComponent("DriveAssistant-Export-\(formatter.string(from: Date())).json")
        try? data.write(to: exportURL, options: .atomic)
        return exportURL
    }

    func record(type: String, speedKMPH: Double? = nil, distanceMeters: Double? = nil, isDangerous: Bool? = nil, orientation: String? = nil, details: String? = nil) {
        let event = DiagnosticEvent(timestamp: Date(), type: type, speedKMPH: speedKMPH, distanceMeters: distanceMeters, isDangerous: isDangerous, orientation: orientation, details: details)

        events.append(event)
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }

        // Persist to daily JSONL file (async, non-blocking)
        Task { await writeEventToDailyLog(event) }

        // Emit event for real-time observers
        eventPublisher.send(event)
    }

    private func writeEventToDailyLog(_ event: DiagnosticEvent) async {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())

        // Check if we need to rotate to a new day's file
        if currentDailyLogDate != today {
            closeCurrentDailyLog()
            await openDailyLogForDate(today)
        }

        guard let handle = currentDailyLogHandle else { return }

        do {
            let data = try encoder.encode(event)
            var jsonString = String(data: data, encoding: .utf8) ?? ""
            jsonString += "\n"
            if let lineData = jsonString.data(using: .utf8) {
                try handle.seekToEnd()
                try handle.write(contentsOf: lineData)
            }
        } catch {
            logger.error("Failed to write daily log event: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func openDailyLogForDate(_ date: Date) async {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let fileName = "DriveAssistant-\(formatter.string(from: date)).jsonl"

        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let logsDir = documentsURL.appendingPathComponent("DriveAssistantLogs", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true, attributes: nil)
            let fileURL = logsDir.appendingPathComponent(fileName)

            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
            }

            currentDailyLogHandle = try FileHandle(forWritingTo: fileURL)
            currentDailyLogDate = date
        } catch {
            logger.error("Failed to open daily log file: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func closeCurrentDailyLog() {
        try? currentDailyLogHandle?.close()
        currentDailyLogHandle = nil
        currentDailyLogDate = nil
    }

    func clear() async {
        events.removeAll()
        closeCurrentDailyLog()
        await deleteAllDailyLogs()
    }

    private func deleteAllDailyLogs() async {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let logsDir = documentsURL.appendingPathComponent("DriveAssistantLogs", isDirectory: true)

        guard FileManager.default.fileExists(atPath: logsDir.path) else { return }

        do {
            let files = try FileManager.default.contentsOfDirectory(at: logsDir, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "jsonl" {
                try FileManager.default.removeItem(at: file)
            }
        } catch {
            logger.error("Failed to delete daily logs: \(error.localizedDescription, privacy: .public)")
        }
    }

    func exportURL() async -> URL {
        let exportedEvents = events

        // If no in-memory events, try to read today's daily log file
        let eventsToExport: [DiagnosticEvent]
        if exportedEvents.isEmpty {
            eventsToExport = await readTodaysDailyLog()
        } else {
            eventsToExport = exportedEvents
        }

        let deviceInfo = await MainActor.run {
            (UIDevice.current.systemVersion, UIDevice.current.model)
        }

        let payload: [String: AnyEncodable] = [
            "app": AnyEncodable("DriveAssistant"),
            "bundleID": AnyEncodable(Bundle.main.bundleIdentifier ?? "unknown"),
            "systemVersion": AnyEncodable(deviceInfo.0),
            "deviceModel": AnyEncodable(deviceInfo.1),
            "events": AnyEncodable(eventsToExport)
        ]

        let exportEncoder = JSONEncoder()
        exportEncoder.dateEncodingStrategy = .iso8601
        exportEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let data: Data
        do {
            data = try exportEncoder.encode(payload)
        } catch {
            logger.error("Failed to encode diagnostics: \(error.localizedDescription, privacy: .public)")
            data = Data("{\"error\":\"Unable to encode diagnostics\"}".utf8)
        }

        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = documentsURL.appendingPathComponent("DriveAssistant-Export-\(formatter.string(from: Date())).json")
        try? data.write(to: url, options: .atomic)
        return url
    }

    private func readTodaysDailyLog() async -> [DiagnosticEvent] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let fileName = "DriveAssistant-\(formatter.string(from: today)).jsonl"

        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let logsDir = documentsURL.appendingPathComponent("DriveAssistantLogs", isDirectory: true)
        let fileURL = logsDir.appendingPathComponent(fileName)

        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let lines = String(data: data, encoding: .utf8)?.split(separator: "\n") ?? []
            var events: [DiagnosticEvent] = []
            for line in lines {
                if let lineData = line.data(using: .utf8),
                   let event = try? decoder.decode(DiagnosticEvent.self, from: lineData) {
                    events.append(event)
                }
            }
            return events
        } catch {
            logger.error("Failed to read today's daily log: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    func close() {
        closeCurrentDailyLog()
    }
}

private struct AnyEncodable: Encodable {
    private let encodeValue: (Encoder) throws -> Void

    init<T: Encodable>(_ value: T) {
        encodeValue = value.encode
    }

    func encode(to encoder: Encoder) throws {
        try encodeValue(encoder)
    }
}