import Foundation
import UIKit
import Compression

/// Just enough zip for .cbz: stored + deflate entries, no zip64, no encryption.
struct ZipEntry {
    let name: String
    let method: UInt16
    let compSize: Int
    let size: Int
    let offset: Int
}

private extension Data {
    func u16(_ o: Int) -> UInt16 {
        UInt16(self[startIndex + o]) | (UInt16(self[startIndex + o + 1]) << 8)
    }
    func u32(_ o: Int) -> UInt32 {
        var v: UInt32 = 0
        for k in 0..<4 { v |= UInt32(self[startIndex + o + k]) << UInt32(8 * k) }
        return v
    }
}

final class ZipArchive {
    private let data: Data
    let entries: [ZipEntry]

    init?(url: URL) {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe), d.count >= 22 else { return nil }

        // end-of-central-directory record, scanned backwards (a comment may follow it)
        var eocd = -1
        var i = d.count - 22
        let lowest = max(0, d.count - 22 - 65535)
        while i >= lowest {
            if d.u32(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return nil }

        let count = Int(d.u16(eocd + 10))
        var p = Int(d.u32(eocd + 16))
        var list: [ZipEntry] = []
        for _ in 0..<count {
            guard p + 46 <= d.count, d.u32(p) == 0x02014b50 else { break }
            let method = d.u16(p + 10)
            let csize = Int(d.u32(p + 20))
            let usize = Int(d.u32(p + 24))
            let nlen = Int(d.u16(p + 28)), elen = Int(d.u16(p + 30)), clen = Int(d.u16(p + 32))
            let off = Int(d.u32(p + 42))
            guard p + 46 + nlen <= d.count else { break }
            let nameData = d.subdata(in: (d.startIndex + p + 46)..<(d.startIndex + p + 46 + nlen))
            list.append(ZipEntry(name: String(decoding: nameData, as: UTF8.self),
                                 method: method, compSize: csize, size: usize, offset: off))
            p += 46 + nlen + elen + clen
        }
        self.data = d
        self.entries = list
    }

    func read(_ e: ZipEntry) -> Data? {
        let p = e.offset
        guard p + 30 <= data.count, data.u32(p) == 0x04034b50 else { return nil }
        let start = p + 30 + Int(data.u16(p + 26)) + Int(data.u16(p + 28))
        guard e.compSize > 0, start + e.compSize <= data.count else { return nil }
        let raw = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + e.compSize))
        if e.method == 0 { return raw }
        guard e.method == 8, e.size > 0 else { return nil }

        var out = Data(count: e.size)
        let size = e.size
        let n: Int = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
            raw.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                      let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                // COMPRESSION_ZLIB on Apple platforms is raw deflate, which is what zip stores
                return compression_decode_buffer(d, size, s, raw.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n == size ? out : nil
    }
}

final class ComicBook {
    private let zip: ZipArchive
    let pages: [ZipEntry]

    init?(url: URL) {
        guard let z = ZipArchive(url: url) else { return nil }
        let exts: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "bmp"]
        let found = z.entries
            .filter { e in
                let ns = e.name as NSString
                return exts.contains(ns.pathExtension.lowercased())
                    && !e.name.hasPrefix("__MACOSX")
                    && !ns.lastPathComponent.hasPrefix(".")
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !found.isEmpty else { return nil }
        self.zip = z
        self.pages = found
    }

    func image(_ i: Int) -> UIImage? {
        guard pages.indices.contains(i), let d = zip.read(pages[i]) else { return nil }
        return UIImage(data: d)
    }
}
