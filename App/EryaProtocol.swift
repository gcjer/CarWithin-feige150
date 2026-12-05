import Foundation

/// Erya wire format observed in KOVE Android 1.1.7 and 南方智行.
/// 飞戈的 OK 包比凯越多出竖屏宽高和码率，帧编码也分 JPEG / H.264。
enum EryaProtocol {
    static let maximumPayload = 2 * 1024 * 1024
    struct Parameters: Equatable {
        let width: Int
        let height: Int
        let portraitWidth: Int
        let portraitHeight: Int
        let fps: Int
        let bitrateBPS: Int
        let encoding: Int
        let isJPEG: Bool
        /// 车机 OK 包的原始 11 字节，飞戈的字段布局和凯越不一样，留着排查。
        let raw: [UInt8]
    }
    enum Reply { case parameters(Parameters), event([String: Any]) }
    static func packet(_ function: UInt8, payload: Data = Data()) -> Data {
        precondition(payload.count <= maximumPayload)
        var data = Data([0xaa, 0xbb, 0xcc, function, 0, 0, 0, 0])
        appendLE(UInt32(payload.count), to: &data)
        data.append(payload)
        return data
    }
    static func appendLE(_ value: UInt32, to data: inout Data) {
        for i in 0..<4 { data.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
    }
    static func appendLE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }
    static func start(width: Int = 640, height: Int = 480) -> Data {
        let short = min(width, height), long = max(width, height)
        return packet(4, payload: Data([UInt8(truncatingIfNeeded: short), UInt8(truncatingIfNeeded: short >> 8),
                                       UInt8(truncatingIfNeeded: long), UInt8(truncatingIfNeeded: long >> 8)]))
    }
    /// 飞戈 H.264 帧：func 0 + u32 毫秒 + u16 帧序号 + u16 校验和 + Annex-B。
    static func h264(_ h264: Data, milliseconds: UInt32, index: UInt16) throws -> Data {
        guard !h264.isEmpty, h264.count <= maximumPayload - 8 else { throw TailingError.protocolFailure("Erya H.264 长度异常") }
        var body = Data()
        appendLE(milliseconds, to: &body)
        appendLE(index, to: &body)
        appendLE(checksum16(h264), to: &body)
        body.append(h264)
        return packet(0, payload: body)
    }
    /// 飞戈宽高包：func 6 + u16 宽 + u16 高。
    static func widthHeight(width: Int, height: Int) -> Data {
        var body = Data()
        appendLE(UInt16(truncatingIfNeeded: width), to: &body)
        appendLE(UInt16(truncatingIfNeeded: height), to: &body)
        return packet(6, payload: body)
    }
    /// 16 位字节和；飞戈固件不校验时也不影响。
    static func checksum16(_ data: Data) -> UInt16 {
        var sum: UInt16 = 0
        for byte in data { sum = sum &+ UInt16(byte) }
        return sum
    }
    static func jpeg(_ jpeg: Data, milliseconds: UInt32) throws -> Data {
        guard !jpeg.isEmpty, jpeg.count <= maximumPayload - 4 else { throw TailingError.protocolFailure("Erya JPEG 长度异常") }
        var body = Data(); appendLE(milliseconds, to: &body); body.append(jpeg)
        return packet(7, payload: body)
    }
    static func read(_ read: (Int) throws -> Data) throws -> Reply {
        let prefix = [UInt8](try read(2))
        if prefix == [0x4f, 0x4b] {
            let b = [UInt8](try read(11))
            func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
            func even(_ value: Int) -> Int { (value + 1) & ~1 }
            let w = even(u16(0)), h = even(u16(2))
            let pw = even(u16(4)), ph = even(u16(6))
            let fps = Int(b[8])
            let raw9 = u16(9)
            // 凯越 offset 9 = 420（JPEG）；飞戈 = 3000（H.264 码率 kbps）。
            let isJPEG = raw9 == 420 || raw9 == 0
            let bitrate = raw9 >= 1000 ? raw9 * 1000 : 0
            guard (16...2560).contains(w), (16...2560).contains(h), w * h <= 4_194_304 else {
                throw TailingError.protocolFailure("Erya 仪表尺寸异常")
            }
            return .parameters(Parameters(width: w, height: h, portraitWidth: pw, portraitHeight: ph,
                                          fps: fps, bitrateBPS: bitrate, encoding: raw9,
                                          isJPEG: isJPEG, raw: b))
        }
        guard prefix == [0xaa, 0xbb] else { throw TailingError.protocolFailure("Erya 响应帧头不匹配（需要 OK 或 AA BB CC）") }
        let header = [UInt8](try read(10))
        guard header[0] == 0xcc, header[1] == 0x0f else { throw TailingError.protocolFailure("Erya 响应功能不匹配") }
        let length = (0..<4).reduce(UInt32(0)) { $0 | UInt32(header[6 + $1]) << (8 * $1) }
        guard length > 0, length <= 4096 else { throw TailingError.protocolFailure("Erya 响应长度异常") }
        let data = try read(Int(length))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TailingError.protocolFailure("Erya 响应 JSON 异常")
        }
        return .event(json)
    }
    static func readControl(_ read: (Int) throws -> Data) throws -> [String: Any] {
        guard try read(2) == Data([0x45, 0x59]) else { throw TailingError.protocolFailure("Erya 控制帧头不匹配") }
        let h = [UInt8](try read(8))
        func be(_ offset: Int) -> Int { (0..<4).reduce(0) { ($0 << 8) | Int(h[offset + $1]) } }
        let jsonLength = be(0), extraLength = be(4)
        guard jsonLength > 0, jsonLength <= 65536, extraLength <= maximumPayload else {
            throw TailingError.protocolFailure("Erya 控制长度异常")
        }
        let body = try read(jsonLength)
        if extraLength > 0 { _ = try read(extraLength) }
        guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw TailingError.protocolFailure("Erya 控制 JSON 异常")
        }
        return json
    }
}
