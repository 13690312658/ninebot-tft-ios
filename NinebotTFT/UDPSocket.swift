import Foundation
import Darwin

/// 16869 端口的 UDP 通道：一次请求一个数据报，回包无长度前缀
final class UDPSocket {
    private var fd: Int32 = -1
    private var addr = sockaddr_in()
    private var addrLen: socklen_t = 0

    init(host: String, port: Int) throws {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &res)
        guard rc == 0, let ai = res else {
            throw NBError("无法解析车机地址 \(host)")
        }
        defer { freeaddrinfo(res) }

        var sa = sockaddr_in()
        memcpy(&sa, UnsafeRawPointer(ai.pointee.ai_addr), Int(ai.pointee.ai_addrlen))

        let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        if s < 0 {
            throw NBError("创建通道失败 (errno=\(errno))")
        }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var buf: Int32 = 512 * 1024
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))

        fd = s
        addr = sa
        addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    }

    deinit { closeFD() }

    var isOpen: Bool { fd >= 0 }

    func send(_ data: Data) throws {
        guard fd >= 0 else { throw SocketError.closed }
        guard !data.isEmpty else { return }
        var sa = addr
        let n = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return withUnsafePointer(to: &sa) { p -> Int in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    sendto(fd, base, raw.count, 0, saPtr, addrLen)
                }
            }
        }
        if n < 0 {
            throw NBError("发送失败 (errno=\(errno))")
        }
    }

    /// 等到一个回包；返回 nil 表示本次超时
    func recv(timeout: TimeInterval) throws -> Data? {
        guard fd >= 0 else { throw SocketError.closed }
        let ms = Int32(max(1.0, min(30.0, timeout) * 1000.0))
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let pr = poll(&pfd, 1, ms)
        if pr < 0 {
            if errno == EINTR { return nil }
            throw NBError("等待回包失败 (errno=\(errno))")
        }
        if pr == 0 { return nil }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = buf.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int in
            recvfrom(fd, raw.baseAddress, raw.count, 0, nil, nil)
        }
        if n < 0 {
            throw NBError("读取失败 (errno=\(errno))")
        }
        return Data(buf[0..<n])
    }

    func close() { closeFD() }

    private func closeFD() {
        if fd >= 0 {
            _ = Darwin.close(fd)
            fd = -1
        }
    }
}
