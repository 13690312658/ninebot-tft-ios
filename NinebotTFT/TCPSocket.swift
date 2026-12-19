import Foundation
import Darwin

enum SocketError: Error {
    case timeout
    case closed
    case failed(String)
}

final class TCPSocket {
    private var fd: Int32 = -1

    init(host: String, port: Int, timeout: TimeInterval) throws {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &res)
        guard rc == 0, let first = res else {
            throw NBError("无法解析地址 \(host)")
        }
        defer { freeaddrinfo(res) }

        var lastErr = "连接失败"
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            cursor = info.pointee.ai_next
            let s = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if s < 0 {
                lastErr = String(cString: strerror(errno))
                continue
            }

            var one: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            let flags = fcntl(s, F_GETFL, 0)
            _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)

            let connectRes = connect(s, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if connectRes != 0 && errno != EINPROGRESS {
                lastErr = String(cString: strerror(errno))
                Darwin.close(s)
                continue
            }

            var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            let pr = poll(&pfd, 1, Int32(timeout * 1000))
            if pr <= 0 {
                lastErr = "连接超时"
                Darwin.close(s)
                continue
            }

            var soerr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(s, SOL_SOCKET, SO_ERROR, &soerr, &soLen)
            if soerr != 0 {
                lastErr = String(cString: strerror(soerr))
                Darwin.close(s)
                continue
            }

            _ = fcntl(s, F_SETFL, flags)
            self.fd = s
            return
        }
        throw NBError("无法连接 \(host):\(port) (\(lastErr))")
    }

    deinit {
        close()
    }

    func setNoDelay() {
        guard fd >= 0 else { return }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    func setSendBuffer(_ size: Int) {
        guard fd >= 0 else { return }
        var v = Int32(size)
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &v, socklen_t(MemoryLayout<Int32>.size))
    }

    func sendAll(_ data: Data) throws {
        guard fd >= 0 else { throw SocketError.closed }
        let bytes = [UInt8](data)
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return Darwin.send(fd, base.advanced(by: sent), bytes.count - sent, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw SocketError.failed("发送失败: \(String(cString: strerror(errno)))")
            }
            if n == 0 { throw SocketError.closed }
            sent += n
        }
    }

    func recvSome(maxLen: Int, timeout: TimeInterval) throws -> Data {
        guard fd >= 0 else { throw SocketError.closed }
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let pr = poll(&pfd, 1, Int32(max(0.0, timeout) * 1000))
        if pr == 0 {
            throw SocketError.timeout
        }
        if pr < 0 {
            if errno == EINTR { throw SocketError.timeout }
            throw SocketError.failed("poll 失败: \(String(cString: strerror(errno)))")
        }
        var buf = [UInt8](repeating: 0, count: maxLen)
        let n = recv(fd, &buf, maxLen, 0)
        if n == 0 { throw SocketError.closed }
        if n < 0 {
            if errno == EAGAIN || errno == EINTR { throw SocketError.timeout }
            throw SocketError.failed("接收失败: \(String(cString: strerror(errno)))")
        }
        return Data(buf[0..<n])
    }

    func readExact(_ count: Int, timeout: TimeInterval) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        var out = Data()
        while out.count < count {
            let remain = deadline.timeIntervalSinceNow
            if remain <= 0 { throw SocketError.timeout }
            let chunk = try recvSome(maxLen: count - out.count, timeout: min(remain, 3.0))
            out.append(chunk)
        }
        return out
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}
