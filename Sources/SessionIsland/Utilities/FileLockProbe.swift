import Foundation
import Darwin

/// 文件元数据与尾部读取工具。
/// R5：已彻底移除对客户端锁文件的 flock 抢占式探测；「谁持有会话锁」改由 `ProcessFDScanner`（libproc）只读判定。
enum FileLockProbe {
    struct StatInfo: Equatable, Hashable {
        let inode: UInt64
        let size: Int64
        let mtimeNs: Int64

        var mtime: Date {
            Date(timeIntervalSince1970: TimeInterval(mtimeNs) / 1_000_000_000)
        }
    }

    /// 单次 stat() 取 inode/size/mtime（纳秒），避免 FileManager.attributesOfItem 构造整张属性字典
    static func statInfo(_ path: String) -> StatInfo? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        let ns = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return StatInfo(inode: UInt64(st.st_ino), size: Int64(st.st_size), mtimeNs: ns)
    }

    static func modificationDate(of path: String) -> Date? {
        statInfo(path)?.mtime
    }

    /// 仅读取文件尾部指定字节数，适合大体积 jsonl 实时检测（UTF-8 安全）
    static func readTail(path: String, maxBytes: Int = 16_384) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        do {
            let fileSize = try handle.seekToEnd()
            let offset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
            try handle.seek(toOffset: offset)
            var data = handle.readDataToEndOfFile()
            // 从中间截断时首行必是残行（可能落在多字节字符中间）：丢弃到首个 \n 为止
            if offset > 0, let nl = data.firstIndex(of: 0x0A) {
                data = data.subdata(in: data.index(after: nl)..<data.endIndex)
            }
            // 容错解码：即便仍有非法字节也不会整段返回 nil
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
    }
}
