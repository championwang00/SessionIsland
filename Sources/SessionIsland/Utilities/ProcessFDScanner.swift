import AppKit
import Darwin
import Foundation

/// 基于 libproc 的零侵入进程 / 文件描述符探测（R5：替代对客户端锁文件的 flock 抢占式探测）
/// - 只读取内核进程表与 FD 表，不打开、不加锁任何客户端文件
enum ProcessFDScanner {
    private static let lock = NSLock()
    private static var pidCache: [String: (pids: [pid_t], at: TimeInterval)] = [:]
    private static let pidCacheTTL: TimeInterval = 5.0
    private static var openFilesCache: [String: (paths: Set<String>, at: TimeInterval)] = [:]
    private static let openFilesCacheTTL: TimeInterval = 2.0

    // libproc 常量（Swift 中宏不一定可见，按 <sys/proc_info.h> 定义）
    private static let kPROC_PIDLISTFDS: Int32 = 1
    private static let kPROC_PIDTBSDINFO: Int32 = 3
    private static let kPROC_PIDFDVNODEPATHINFO: Int32 = 2
    private static let kPROX_FDTYPE_VNODE: UInt32 = 1
    private static let kPATH_MAX = 4 * 1024

    /// 列出全部进程 pid
    static func allPids() -> [pid_t] {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [] }
        var buf = [pid_t](repeating: 0, count: Int(estimated) + 64)
        let n = buf.withUnsafeMutableBytes { raw in
            proc_listallpids(raw.baseAddress, Int32(raw.count))
        }
        guard n > 0 else { return [] }
        return Array(buf.prefix(Int(n))).filter { $0 > 0 }
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: kPATH_MAX)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    /// 可执行文件路径以任一前缀开头的进程（5s 缓存，App 内子进程如 language_server 也会命中）
    static func pids(executablePathPrefixes prefixes: [String]) -> [pid_t] {
        let cacheKey = prefixes.joined(separator: "|")
        let now = Date().timeIntervalSince1970
        lock.lock()
        if let hit = pidCache[cacheKey], now - hit.at < pidCacheTTL {
            lock.unlock()
            return hit.pids
        }
        lock.unlock()

        let me = getpid()
        let result = allPids().filter { pid in
            guard pid != me, let path = executablePath(of: pid) else { return false }
            return prefixes.contains { path.hasPrefix($0) }
        }
        lock.lock()
        pidCache[cacheKey] = (result, now)
        lock.unlock()
        return result
    }

    /// App 安装位置前缀（优先 LaunchServices 解析，退回 /Applications）
    static func appBundlePrefixes(bundleIdentifier: String, fallbackPath: String) -> [String] {
        var out: [String] = []
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            out.append(url.path.hasSuffix("/") ? url.path : url.path + "/")
        }
        let fb = fallbackPath.hasSuffix("/") ? fallbackPath : fallbackPath + "/"
        if !out.contains(fb) { out.append(fb) }
        return out
    }

    /// 给定进程集合当前打开的 vnode 路径中，满足 filter 的集合
    static func openVnodePaths(pids: [pid_t], filter: (String) -> Bool) -> Set<String> {
        var paths = Set<String>()
        for pid in pids {
            let bytes = proc_pidinfo(pid, kPROC_PIDLISTFDS, 0, nil, 0)
            guard bytes > 0 else { continue }
            let stride = MemoryLayout<proc_fdinfo>.stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
            let got = fds.withUnsafeMutableBytes { raw in
                proc_pidinfo(pid, kPROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
            }
            guard got > 0 else { continue }
            let count = Int(got) / stride
            for i in 0..<count {
                let info = fds[i]
                guard info.proc_fdtype == kPROX_FDTYPE_VNODE else { continue }
                var vinfo = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                let r = proc_pidfdinfo(pid, info.proc_fd, kPROC_PIDFDVNODEPATHINFO, &vinfo, size)
                guard r == size else { continue }
                let path = withUnsafeBytes(of: vinfo.pvip.vip_path) { raw -> String in
                    let p = raw.bindMemory(to: CChar.self)
                    return String(cString: p.baseAddress!)
                }
                if !path.isEmpty, filter(path) {
                    paths.insert(path)
                }
            }
        }
        return paths
    }

    /// 某 App（含其子进程）当前打开的、位于 directory 下且以 suffix 结尾的文件路径集合（2s 短缓存防高频重复扫 FD 表）
    static func openFiles(
        bundleIdentifier: String,
        fallbackAppPath: String,
        underDirectory directory: String,
        suffix: String
    ) -> Set<String> {
        let cacheKey = "\(bundleIdentifier)|\(directory)|\(suffix)"
        let now = Date().timeIntervalSince1970
        lock.lock()
        if let hit = openFilesCache[cacheKey], now - hit.at < openFilesCacheTTL {
            lock.unlock()
            return hit.paths
        }
        lock.unlock()

        let prefixes = appBundlePrefixes(bundleIdentifier: bundleIdentifier, fallbackPath: fallbackAppPath)
        let targets = pids(executablePathPrefixes: prefixes)
        guard !targets.isEmpty else {
            lock.lock()
            openFilesCache[cacheKey] = ([], now)
            lock.unlock()
            return []
        }
        let dirPrefix = directory.hasSuffix("/") ? directory : directory + "/"
        // 内核返回的路径可能带 /private 前缀或经过符号链接解析
        let realDir = (directory as NSString).resolvingSymlinksInPath
        let realPrefix = realDir.hasSuffix("/") ? realDir : realDir + "/"
        let found = openVnodePaths(pids: targets) { path in
            path.hasSuffix(suffix) && (path.hasPrefix(dirPrefix) || path.hasPrefix(realPrefix))
        }
        lock.lock()
        openFilesCache[cacheKey] = (found, now)
        lock.unlock()
        return found
    }

    // MARK: - BSD 进程信息（PID 复用防护 / ppid 链）

    /// 进程短名（pbi_name / p_comm）等于任一给定名字的进程（5s 缓存）
    static func pids(named names: Set<String>) -> [pid_t] {
        let cacheKey = "name:" + names.sorted().joined(separator: "|")
        let now = Date().timeIntervalSince1970
        lock.lock()
        if let hit = pidCache[cacheKey], now - hit.at < pidCacheTTL {
            lock.unlock()
            return hit.pids
        }
        lock.unlock()
        let me = getpid()
        let result = allPids().filter { pid in
            guard pid != me, let info = bsdInfo(pid: pid) else { return false }
            return names.contains(info.name)
        }
        lock.lock()
        pidCache[cacheKey] = (result, now)
        lock.unlock()
        return result
    }

    struct BSDInfo {
        let pid: pid_t
        let ppid: pid_t
        let startSeconds: UInt64
        let name: String
    }

    static func bsdInfo(pid: pid_t) -> BSDInfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let r = proc_pidinfo(pid, kPROC_PIDTBSDINFO, 0, &info, size)
        guard r == size else { return nil }
        let name = withUnsafeBytes(of: info.pbi_name) { raw -> String in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        return BSDInfo(pid: pid, ppid: pid_t(info.pbi_ppid), startSeconds: info.pbi_start_tvsec, name: name)
    }

    /// kill(pid, 0) 存活校验（EPERM 也视为存活）
    static func isAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}
