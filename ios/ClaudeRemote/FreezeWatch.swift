#if targetEnvironment(macCatalyst)
import Foundation
import MachO

/// Notices when Omni for Mac stops answering (the spinning beach ball) and writes down where it's stuck: the main
/// thread's call stack, saved to Application Support/Omni/freezes.txt and sent to Omni Connect's log right then,
/// while it's still frozen, so a force quit loses nothing. Only function names, never anything typed or read.
final class FreezeWatch: @unchecked Sendable {
    static let shared = FreezeWatch()
    /// Sends a report (set once the app is paired).
    private let lock = NSLock()
    private var sender: (@Sendable (String) -> Void)?
    private var started = false
    private var main: thread_act_t = 0
    private var answered: UInt64 = 0

    static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Omni", isDirectory: true).appendingPathComponent("freezes.txt")

    @MainActor func start(send: @escaping @Sendable (String) -> Void) {
        lock.withLock { sender = send }
        guard !started else { return }
        started = true
        main = mach_thread_self()
        let t = Thread { [self] in watch() }
        t.name = "Omni freeze watch"
        t.qualityOfService = .userInitiated
        t.start()
    }

    /// Seconds the Mac has been awake, so sleep doesn't look like a freeze.
    private static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    private func watch() {
        var ping: UInt64 = 0
        while true {
            ping += 1
            let mine = ping, asked = Self.now()
            DispatchQueue.main.async { self.lock.withLock { self.answered = mine } }
            // Looked at after 2.5, 5 and 10 seconds: stuck on one thing, or going round in circles?
            var looks = [2.5, 5, 10]
            var report: [String] = []
            while lock.withLock({ answered }) < mine {
                Thread.sleep(forTimeInterval: 0.1)
                let stuck = Self.now() - asked
                guard let next = looks.first, stuck >= next else { continue }
                looks.removeFirst()
                let stack = Self.stack(of: main)
                // The last look can be the last thing it does, so each one goes out by itself.
                save("stuck for \(String(format: "%.1f", stuck)) s\n" + stack.joined(separator: "\n"))
                report.append("x")
            }
            if !report.isEmpty { save("answering again after \(String(format: "%.1f", Self.now() - asked)) s") }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    private func save(_ what: String) {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let text = "FREEZE \(ISO8601DateFormatter().string(from: Date())) build \(build) macOS \(ProcessInfo.processInfo.operatingSystemVersionString): \(what)\n"
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = (try? Data(contentsOf: Self.file)) ?? Data()
        try? (old.suffix(400_000) + Data(text.utf8)).write(to: Self.file)
        lock.withLock { sender }?(text)
    }

    /// The thread's call stack. While it's paused nothing here may take memory or a lock (the thread may be holding
    /// it), so the addresses are only copied then and named afterwards.
    private static func stack(of thread: thread_act_t) -> [String] {
        #if arch(arm64)
        let max = 90
        let found = UnsafeMutablePointer<UInt64>.allocate(capacity: max)
        defer { found.deallocate() }
        var n = 0
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let frame = UnsafeMutablePointer<UInt64>.allocate(capacity: 2)
        defer { frame.deallocate() }
        guard thread_suspend(thread) == KERN_SUCCESS else { return ["couldn't look"] }
        let ok = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) { thread_get_state(thread, 6 /* ARM_THREAD_STATE64 */, $0, &count) }
        }
        if ok == KERN_SUCCESS {
            let plain: UInt64 = 0x0000_7fff_ffff_ffff   // without the pointer's signature bits
            found[0] = state.__pc & plain
            found[1] = state.__lr & plain
            n = 2
            var fp = state.__fp & plain
            while n < max, fp != 0, fp & 7 == 0 {
                var got: vm_size_t = 0
                guard vm_read_overwrite(mach_task_self_, vm_address_t(fp), 16, vm_address_t(UInt(bitPattern: frame)), &got) == KERN_SUCCESS, got == 16 else { break }
                let next = frame[0] & plain
                found[n] = frame[1] & plain
                n += 1
                if next <= fp { break }
                fp = next
            }
        }
        thread_resume(thread)
        return (0..<n).map { i in
            var info = Dl_info()
            guard found[i] != 0, dladdr(UnsafeRawPointer(bitPattern: UInt(found[i])), &info) != 0 else { return "\(i) 0x\(String(found[i], radix: 16))" }
            let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
            let name = info.dli_sname.map { String(cString: $0) } ?? "?"
            let base = UInt64(UInt(bitPattern: info.dli_fbase))
            return "\(i) \(image) +0x\(String(found[i] - base, radix: 16)) \(name.prefix(150))"
        }
        #else
        return ["no call stack on this Mac"]
        #endif
    }
}
#endif
