import Foundation
import Darwin

enum FileLockProbe {
    private typealias FlockFunc = @convention(c) (Int32, Int32) -> Int32

    private static let flockCall: FlockFunc? = {
        guard let sym = Darwin.dlsym(UnsafeMutableRawPointer(bitPattern: -2), "flock") else {
            return nil
        }
        return unsafeBitCast(sym, to: FlockFunc.self)
    }()

    /// 非阻塞检测文件是否正在被其他进程持有 flock 排他/共享锁
    static func isLockedByAnotherProcess(atPath path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path),
              let flockFn = flockCall else {
            return false
        }
        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK)
        if fd < 0 {
            return false
        }
        defer {
            Darwin.close(fd)
        }

        let res = flockFn(fd, LOCK_EX | LOCK_NB)
        if res == 0 {
            _ = flockFn(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    static func modificationDate(of path: String) -> Date? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let date = attrs[.modificationDate] as? Date else {
            return nil
        }
        return date
    }

    /// 仅读取文件尾部指定字节数，适合大体积 jsonl 实时检测
    static func readTail(path: String, maxBytes: Int = 16_384) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        do {
            let fileSize = try handle.seekToEnd()
            let offset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
            try handle.seek(toOffset: offset)
            let data = handle.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
