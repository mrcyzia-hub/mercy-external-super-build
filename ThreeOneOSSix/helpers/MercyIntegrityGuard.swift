import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(MachO)
import MachO
#endif

/// Lightweight, non-destructive integrity checks for the licensing layer.
/// Deliberately does not block jailbreak environments (the core app itself
/// relies on sandbox/kernel access) and does not use `ptrace(PT_DENY_ATTACH)`
/// or `fork()` tricks that could destabilize the existing backend.
enum MercyIntegrityGuard {
    static var isDebuggerAttached: Bool {
        #if DEBUG
        return false
        #else
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let result = mib.withUnsafeMutableBufferPointer { buffer in
            sysctl(buffer.baseAddress, UInt32(buffer.count), &info, &size, nil, 0)
        }
        guard result == 0 else { return false }
        return (info.kp_proc.p_flag & P_TRACED) != 0
        #endif
    }

    /// Detects dynamic instrumentation frameworks (not jailbreak tweaks).
    static var isInstrumented: Bool {
        let indicators = ["FridaGadget", "frida-agent", "frida-repl", "cycript", "libcycript"]
        return loadedImagePaths().contains { path in
            indicators.contains { path.localizedCaseInsensitiveContains($0) }
        }
    }

    static var isLicenseEnvironmentTrusted: Bool {
        guard !isDebuggerAttached else { return false }
        if MercyLicenseConfiguration.enforceAntiHook, isInstrumented {
            return false
        }
        return true
    }

    private static func loadedImagePaths() -> [String] {
        var paths: [String] = []
        let count = _dyld_image_count()
        for index in 0..<count {
            if let name = _dyld_get_image_name(index) {
                paths.append(String(cString: name))
            }
        }
        return paths
    }
}
