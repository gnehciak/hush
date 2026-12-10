import Cocoa
import WebKit

// MARK: WebKit process options
// JIT on or off (Use Less Memory), and no spare web processes or back/forward page cache.

enum Lab {
    static let flags = Set((ProcessInfo.processInfo.environment["HUSH_LAB"] ?? "").split(separator: ",").map(String.init))

    // Tests can force either way with HUSH_LAB=jit or nojit; otherwise the Use Less Memory setting decides.
    // WebKit's spare (prewarmed and cached) web processes are always off: Hush only ever has one page.
    static func processPool(jit: Bool = flags.contains("jit") || (!flags.contains("nojit") && !Prefs.lowMemory),
                            lean: Bool = true) -> WKProcessPool? {
        guard !jit || lean, let cls = NSClassFromString("_WKProcessPoolConfiguration") as? NSObject.Type else { return nil }
        let cfg = cls.init()
        if !jit { cfg.setValue(false, forKey: "JITEnabled") }
        if lean {
            cfg.setValue(false, forKey: "prewarmsProcessesAutomatically")
            cfg.setValue(false, forKey: "usesWebProcessCache")
            cfg.setValue(false, forKey: "pageCacheEnabled")
        }
        let initSel = NSSelectorFromString("_initWithConfiguration:")
        guard let raw = (WKProcessPool.self as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
              raw.responds(to: initSel),
              let pool = raw.perform(initSel, with: cfg)?.takeRetainedValue() as? WKProcessPool else { return nil }
        return pool
    }
}
