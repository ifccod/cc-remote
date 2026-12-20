import Darwin
import Foundation

// bash viewer-macos/build.sh --test-native
@main struct UDPProxyOrder {
    static func main() throws {
        let (sender, _) = try UDPImpairmentProxy.makeLoopbackUDPSocket()
        defer { close(sender) }
        let (receiver, port) = try UDPImpairmentProxy.makeLoopbackUDPSocket()
        defer { close(receiver) }
        let proxy = try UDPImpairmentProxy(profile: .init(oneWayDelayMs: 100, forwardBandwidthMbps: 60))
        defer { proxy.stop() }
        _ = proxy.rewriteOfferForSender("a=candidate:1 1 udp 1 127.0.0.1 \(port) typ host\r\n")
        var address = UDPImpairmentProxy.makeLoopbackAddr(port: proxy.senderFacingPort)
        func sendByte(_ value: UInt8) {
            var byte = value
            let sent = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(sender, &byte, 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            precondition(sent == 1)
        }
        for i in 0..<64 { sendByte(UInt8(i)) }
        let deadline = DispatchTime.now() + .seconds(1)
        while proxy.snapshotMetrics().shapedPacketCount < 64 {
            precondition(DispatchTime.now() < deadline, "代理没有收到第一批包")
            usleep(500)
        }
        // 切回零延迟时，后发的包也不能越过尚在等待的队首。
        proxy.updateProfile(.cleanLAN)
        sendByte(64)
        var fd = pollfd(fd: receiver, events: Int16(POLLIN), revents: 0)
        for i in 0...64 {
            var byte: UInt8 = 0
            precondition(poll(&fd, 1, 1000) == 1 && recv(receiver, &byte, 1, 0) == 1, "代理漏发")
            precondition(byte == UInt8(i), "代理乱序：预期 \(i)，实际 \(byte)")
        }
        print("UDP 代理切换延迟前后 65 个包按序送达")
    }
}
