import Foundation
import os

/// "Operator, power" (2026-12-07): the phone's battery, as Voice Operator's phone app reports it,
/// and the AirPods', as macOS knows them — `system_profiler SPBluetoothDataType` lists their left,
/// right and case levels whether or not they are connected to this Mac, at the last the Mac heard.
enum DeviceBattery {
    struct Phone: Equatable, Sendable {
        /// 0…100.
        var percent: Int
        var charging: Bool
        var at: Date
    }

    struct AirPods: Equatable, Sendable {
        var left: Int?
        var right: Int?
        var `case`: Int?
        /// Known to this Mac but with no levels: connected to another device — the phone, whose
        /// AirPods battery no app can read (December 8: "I can't see the AirPods" while they played).
        var elsewhere: Bool { left == nil && right == nil && `case` == nil }
    }

    private static let phone = OSAllocatedUnfairLock<Phone?>(initialState: nil)

    /// The phone app's `{"type":"battery","level":0.67,"charging":true}`.
    static func phoneReported(level: Double, charging: Bool) {
        guard (0...1).contains(level) else { return }
        phone.withLock { $0 = Phone(percent: Int((level * 100).rounded()), charging: charging, at: Date()) }
    }

    static var phoneNow: Phone? { phone.withLock { $0 } }

    /// The AirPods' levels from `system_profiler`'s JSON, if any AirPods are listed with a level.
    static func airPods(fromProfiler json: Data) -> AirPods? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let controllers = root["SPBluetoothDataType"] as? [[String: Any]] else { return nil }
        func percent(_ value: Any?) -> Int? {
            (value as? String).flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "% "))) }
        }
        var elsewhere: AirPods?
        for controller in controllers {
            for key in ["device_connected", "device_not_connected"] {
                for entry in controller[key] as? [[String: Any]] ?? [] {
                    for (name, value) in entry where name.localizedCaseInsensitiveContains("airpods") {
                        guard let device = value as? [String: Any] else { continue }
                        let found = AirPods(left: percent(device["device_batteryLevelLeft"]),
                                            right: percent(device["device_batteryLevelRight"]),
                                            case: percent(device["device_batteryLevelCase"]))
                        if !found.elsewhere { return found }
                        elsewhere = found
                    }
                }
            }
        }
        return elsewhere
    }

    static func airPodsNow() -> AirPods? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPBluetoothDataType", "-json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return airPods(fromProfiler: data)
    }

    /// What Operator says: "Phone is 67%. AirPods are 37%. Case is 17%." The two AirPods as one, at
    /// the lower, when within ten points of each other; otherwise each.
    static func report(phone: Phone?, airPods: AirPods?) -> String {
        var parts: [String] = []
        if let phone {
            parts.append("Phone is \(phone.percent)%.")
        } else {
            parts.append("I don't know the phone's battery.")
        }
        if let airPods, airPods.elsewhere {
            parts.append("Your AirPods are on the phone, and the phone doesn't let apps read their battery.")
        } else if let airPods {
            switch (airPods.left, airPods.right) {
            case let (left?, right?) where abs(left - right) <= 10:
                parts.append("AirPods are \(min(left, right))%.")
            case let (left?, right?):
                parts.append("Left AirPod is \(left)%, right AirPod is \(right)%.")
            case let (one?, nil), let (nil, one?):
                parts.append("AirPod is \(one)%.")
            case (nil, nil):
                break
            }
            if let level = airPods.case { parts.append("Case is \(level)%.") }
        } else {
            parts.append("I can't see the AirPods.")
        }
        return parts.joined(separator: " ")
    }

    /// Whether Operator's words ask for it outright: "power", "battery", "batteries".
    static func isAsked(_ body: String) -> Bool {
        let said = HandsFreePhrases.withoutLeadIn(HandsFreePhrases.phraseWords(body))
        return [["power"], ["battery"], ["batteries"], ["battery", "level"], ["battery", "levels"]].contains(said)
    }
}
