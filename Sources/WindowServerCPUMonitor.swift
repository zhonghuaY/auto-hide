import Darwin
import Foundation

// WindowServer runs as the _windowserver user, and the kernel refuses per-process
// accounting for it (proc_pid_rusage fails at every version, proc_pidinfo returns
// 0 bytes — verified on macOS 27). `ps` reads the same cumulative CPU time fine,
// so sample it as a small subprocess and differentiate the total.
struct WindowServerCPUMonitor {
    private let pid: pid_t
    private var last: (cpuSeconds: Double, wall: Double)?
    private(set) var percent: Double = 0

    init?() {
        guard let pid = Self.findWindowServerPID() else { return nil }
        self.pid = pid
    }

    static func findWindowServerPID() -> pid_t? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return nil }
        for index in 0..<(size / MemoryLayout<kinfo_proc>.stride) {
            let name = withUnsafePointer(to: procs[index].kp_proc.p_comm) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: procs[index].kp_proc.p_comm)) {
                    String(cString: $0)
                }
            }
            if name == "WindowServer" { return procs[index].kp_proc.p_pid }
        }
        return nil
    }

    // Wall-clock seconds between samples matter, not the scan cadence.
    mutating func sample(now: Double) {
        guard let cpu = readCPUTime() else { return }
        if let previous = last, now > previous.wall {
            let delta = cpu - previous.cpuSeconds
            if delta >= 0 {
                percent = (delta / (now - previous.wall)) * 100
            }
        }
        last = (cpu, now)
    }

    private func readCPUTime() -> Double? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-o", "time=", "-p", String(pid)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return Self.parseCPUTime(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return nil
        }
    }

    // ps prints cumulative CPU as [[DD-]HH:]MM:SS.ss.
    static func parseCPUTime(_ text: String) -> Double? {
        var parts = text.split(separator: "-", maxSplits: 1).map(String.init)
        var days = 0.0
        if parts.count == 2, let value = Double(parts[0]) {
            days = value
            parts = [parts[1]]
        }
        let fields = parts[0].split(separator: ":").compactMap { Double($0) }
        guard !fields.isEmpty, fields.count <= 3, fields.count == parts[0].split(separator: ":").count else { return nil }
        var seconds = 0.0
        for field in fields { seconds = seconds * 60 + field }
        return days * 86400 + seconds
    }
}
