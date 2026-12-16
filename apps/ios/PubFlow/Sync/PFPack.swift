import Foundation
import zlib

/// Binary `.pfpack` thumbnail bundle encoder/decoder: packs up to 32 JPEG thumbnails (~600 KB total)
/// into a single HTTP transfer, eliminating 32x per-image WAN round-trips.
///
/// Format (big-endian):
///   [4 bytes magic "PFTH"][2 bytes version=1][2 bytes count]
///   repeated count times:
///     [2 bytes idLen][idLen bytes UTF-8 itemId][4 bytes dataLen][dataLen bytes JPEG]
enum PFPack {
    static let magic: [UInt8] = [0x50, 0x46, 0x54, 0x48] // "PFTH"
    static let version: UInt16 = 1
    static let bundleSize = 32

    static func encode(_ entries: [(id: String, jpeg: Data)]) -> Data {
        var total = 8
        for e in entries { total += 2 + e.id.utf8.count + 4 + e.jpeg.count }
        var out = Data(capacity: total)
        out.append(contentsOf: magic)
        appendU16(&out, version)
        appendU16(&out, UInt16(min(entries.count, Int(UInt16.max))))
        for e in entries.prefix(Int(UInt16.max)) {
            let idData = Data(e.id.utf8)
            guard idData.count <= Int(UInt16.max), e.jpeg.count <= Int(UInt32.max) else { continue }
            appendU16(&out, UInt16(idData.count))
            out.append(idData)
            appendU32(&out, UInt32(e.jpeg.count))
            out.append(e.jpeg)
        }
        return out
    }

    static func decode(_ data: Data) -> [(id: String, jpeg: Data)]? {
        guard data.count >= 8 else { return nil }
        return data.withUnsafeBytes { raw -> [(id: String, jpeg: Data)]? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            guard base[0] == magic[0], base[1] == magic[1], base[2] == magic[2], base[3] == magic[3] else { return nil }
            let ver = UInt16(base[4]) << 8 | UInt16(base[5])
            guard ver == version else { return nil }
            let count = Int(UInt16(base[6]) << 8 | UInt16(base[7]))
            var pos = 8
            var result: [(id: String, jpeg: Data)] = []
            result.reserveCapacity(count)
            for _ in 0..<count {
                guard pos + 2 <= data.count else { return nil }
                let idLen = Int(UInt16(base[pos]) << 8 | UInt16(base[pos + 1]))
                pos += 2
                guard idLen > 0, pos + idLen + 4 <= data.count else { return nil }
                let idData = Data(bytes: base + pos, count: idLen)
                guard let id = String(data: idData, encoding: .utf8) else { return nil }
                pos += idLen
                let dataLen = Int(UInt32(base[pos]) << 24 | UInt32(base[pos + 1]) << 16 | UInt32(base[pos + 2]) << 8 | UInt32(base[pos + 3]))
                pos += 4
                guard dataLen > 0, pos + dataLen <= data.count else { return nil }
                let jpeg = Data(bytes: base + pos, count: dataLen)
                pos += dataLen
                result.append((id, jpeg))
            }
            return result
        }
    }

    private static func appendU16(_ out: inout Data, _ v: UInt16) {
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    }

    private static func appendU32(_ out: inout Data, _ v: UInt32) {
        out.append(UInt8((v >> 24) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    }
}

/// Lightweight gzip compressor for project catalog JSON uploads (compresses 500-photo catalogs ~10x).
enum Gzip {
    static func compress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16, // gzip header + CRC32 trailer
            MAX_MEM_LEVEL,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        var out = Data()
        let chunkSize = 65536
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        return data.withUnsafeBytes { srcRaw -> Data? in
            guard let srcBase = srcRaw.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return nil }
            stream.next_in = UnsafeMutablePointer(mutating: srcBase)
            stream.avail_in = uInt(data.count)
            var status: Int32 = Z_OK
            while status == Z_OK {
                let produced: Int = buffer.withUnsafeMutableBytes { dstRaw in
                    stream.next_out = dstRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                    stream.avail_out = uInt(chunkSize)
                    status = deflate(&stream, Z_FINISH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 { out.append(contentsOf: buffer[0..<produced]) }
            }
            return status == Z_STREAM_END ? out : nil
        }
    }
}
