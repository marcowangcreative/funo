import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Canon CR3 reads sized for slow media.
///
/// ImageIO opens a CR3 with dozens of small reads spread over ~2 MB, even
/// for a 512 px thumbnail or a capture date. On an SSD that is noise. On an
/// SD card each read is a separate card command, so the same thumbnail costs
/// ~50 round trips. Everything a grid cell needs (the 1620×1080 PRVW JPEG,
/// orientation, capture time) sits in the first ~350 KB of the file, so read
/// that span once with one `pread` and parse it here. The full-size JPEG
/// for the loupe is one contiguous range in `mdat`, also read with one call
/// instead of paging it in through a memory map.
///
/// Every function returns nil when the file is not laid out as expected;
/// callers then fall back to ImageIO, so nothing is lost on odd files.
enum CR3FastRead {

    /// First read: ftyp + moov (34–60 KB on R1/R3/R5/R6 bodies) in one call.
    static let firstRead = 64 * 1024
    /// Never chase a box past this; such a file goes to ImageIO.
    private static let maxSpan = 24 * 1024 * 1024

    struct Preview {
        var jpeg: Data
        var width: Int
        var height: Int
        /// EXIF orientation from the container (CMT1). The JPEG has none.
        var orientation: Int
    }

    struct Capture {
        var dateTimeOriginal: String
        var subsecTimeOriginal: String?
    }

    private static let prvwUUID: [UInt8] = [0xea, 0xf4, 0x2b, 0x5e, 0x1c, 0x98, 0x4b, 0x88,
                                            0xb9, 0xfb, 0xb7, 0xdc, 0x40, 0x6e, 0x4d, 0x16]
    private static let canonUUID: [UInt8] = [0x85, 0xc0, 0xb6, 0x87, 0x82, 0x0f, 0x11, 0xe0,
                                             0x81, 0x11, 0xf4, 0xce, 0x46, 0x2b, 0x6a, 0x48]

    static func isCR3(_ url: URL) -> Bool { url.pathExtension.lowercased() == "cr3" }

    // MARK: - Reads

    /// The start of the file, grown only by exact, contiguous reads.
    final class Head {
        private let fd: Int32
        let fileSize: Int
        private(set) var data = Data()
        private(set) var reads = 0

        init?(_ url: URL) {
            fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return nil }
            // We ask for exactly the span we parse. Kernel read-ahead would
            // pull the next stretch of sensor data off the card for nothing.
            _ = fcntl(fd, F_RDAHEAD, 0)
            var st = stat()
            guard fstat(fd, &st) == 0 else { close(fd); return nil }
            fileSize = Int(st.st_size)
            guard ensure(min(firstRead, fileSize)), data.count >= 16,
                  CR3FastRead.boxType(data, 4) == "ftyp" else { return nil }
        }

        deinit { close(fd) }

        /// Make sure bytes [0, end) are loaded. One `pread` for the gap.
        @discardableResult
        func ensure(_ end: Int) -> Bool {
            let target = min(end, fileSize)
            guard target > data.count else { return true }
            guard target <= maxSpan, let more = CR3FastRead.pread(fd: fd, offset: data.count, length: target - data.count),
                  more.count == target - data.count else { return false }
            reads += 1
            data.append(more)
            return true
        }

        func range(_ offset: Int, _ length: Int) -> Data? {
            guard offset >= 0, length > 0, offset + length <= fileSize else { return nil }
            reads += 1
            return CR3FastRead.pread(fd: fd, offset: offset, length: length)
        }

        /// Top-level boxes in file order: (type, payloadStart, boxEnd, boxStart).
        /// Loads each header as it goes; stops when `body` returns false.
        func walkTop(_ body: (String, Int, Int, Int) -> Bool) {
            var offset = 0
            while offset + 16 <= fileSize {
                guard ensure(offset + 32), let size32 = be32(data, offset),
                      let type = CR3FastRead.boxType(data, offset + 4) else { return }
                var size = size32
                var header = 8
                if size == 1 {
                    guard let large = be64(data, offset + 8) else { return }
                    size = large
                    header = 16
                }
                guard size >= header, offset + size <= fileSize else { return }
                if !body(type, offset + header, offset + size, offset) { return }
                if type == "mdat" { return } // nothing we read lives past the sensor data
                offset += size
            }
        }
    }

    private static func pread(fd: Int32, offset: Int, length: Int) -> Data? {
        guard length > 0 else { return Data() }
        var data = Data(count: length)
        var done = 0
        let ok: Bool = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while done < length {
                let n = Darwin.pread(fd, base + done, length - done, off_t(offset + done))
                if n < 0 { if errno == EINTR { continue }; return false }
                if n == 0 { break }
                done += n
            }
            return true
        }
        guard ok else { return nil }
        if done < length { data.count = done }
        return data
    }

    /// Load moov and run `body` on it. Usually costs the first read only.
    private static func withMoov(_ head: Head, _ body: (Data, Int, Int) -> Void) {
        head.walkTop { type, start, end, _ in
            guard type == "moov" else { return true }
            if head.ensure(end) { body(head.data, start, end) }
            return false
        }
    }

    // MARK: - Grid thumbnail source

    /// The camera's 1620×1080 preview JPEG plus the container orientation.
    /// Two reads: the first 64 KB, then up to the end of the PRVW box.
    static func preview(_ url: URL) -> Preview? {
        guard let head = Head(url) else { return nil }
        var orientation = 1
        var span: (start: Int, end: Int)?
        head.walkTop { type, start, end, boxStart in
            if type == "moov" {
                guard head.ensure(end) else { return false }
                orientation = moovOrientation(head.data, start, end) ?? 1
            } else if type == "uuid" {
                guard head.ensure(start + 16) else { return false }
                if Array(head.data[start..<(start + 16)]) == prvwUUID {
                    span = (boxStart, end)
                    return false
                }
            }
            return true
        }
        guard let span, head.ensure(span.end) else { return nil }
        let d = head.data
        // uuid(16) + 8 bytes, then the PRVW box:
        // size(4) 'PRVW' 0(4) 1(2) width(2) height(2) 1(2) jpegSize(4) JPEG…
        guard let marker = find(d, "PRVW", from: span.start, to: min(span.end, span.start + 64)) else { return nil }
        let w = be16(d, marker + 10) ?? 0
        let h = be16(d, marker + 12) ?? 0
        guard let jpegSize = be32(d, marker + 16) else { return nil }
        let jpegStart = marker + 20
        let jpegEnd = jpegStart + jpegSize
        guard jpegSize > 1024, jpegEnd <= span.end, jpegEnd <= d.count,
              d[jpegStart] == 0xFF, d[jpegStart + 1] == 0xD8 else { return nil }
        return Preview(jpeg: d.subdata(in: jpegStart..<jpegEnd), width: w, height: h, orientation: orientation)
    }

    // MARK: - Capture time and orientation

    /// DateTimeOriginal / SubSecTimeOriginal from CMT2. One 64 KB read.
    static func capture(_ url: URL) -> Capture? {
        guard let head = Head(url) else { return nil }
        var result: Capture?
        withMoov(head) { d, start, end in
            canonBox(d, start, end) { t, s, e in
                guard t == "CMT2", let exif = TIFF(data: d, start: s, end: e),
                      let date = exif.ascii(0x9003) else { return }
                result = Capture(dateTimeOriginal: date, subsecTimeOriginal: exif.ascii(0x9291))
            }
        }
        return result
    }

    static func orientation(_ url: URL) -> Int? {
        guard let head = Head(url) else { return nil }
        var result: Int?
        withMoov(head) { d, start, end in result = moovOrientation(d, start, end) }
        return result
    }

    // MARK: - Full-size JPEG (loupe and 100%)

    /// Track 1's full-resolution JPEG with one read, instead of paging it in
    /// through a memory map (each page fault is another card command).
    static func fullSizeJPEG(_ url: URL) -> (jpeg: Data, orientation: Int)? {
        guard let head = Head(url) else { return nil }
        var candidates: [(offset: Int, size: Int)] = []
        var orientation = 1
        withMoov(head) { d, start, end in
            orientation = moovOrientation(d, start, end) ?? 1
            forEachBox(in: d, from: start, to: end) { t2, s2, e2 in
                guard t2 == "trak", let sample = sampleLocation(d, s2, e2) else { return }
                candidates.append(sample)
            }
        }
        for (offset, size) in candidates where size > 200_000 && size < 64 * 1024 * 1024 {
            guard let jpeg = head.range(offset, size), jpeg.count == size,
                  jpeg[0] == 0xFF, jpeg[1] == 0xD8 else { continue }
            return (jpeg, orientation)
        }
        return nil
    }

    // MARK: - Parsing

    private static func moovOrientation(_ d: Data, _ start: Int, _ end: Int) -> Int? {
        var value: Int?
        canonBox(d, start, end) { t, s, e in
            guard t == "CMT1", let ifd0 = TIFF(data: d, start: s, end: e),
                  let o = ifd0.short(0x0112), (1...8).contains(o) else { return }
            value = o
        }
        return value
    }

    /// Children of moov's Canon uuid box (CNCV, CCTP, CTBO, CMT1…CMT4, THMB).
    private static func canonBox(_ d: Data, _ start: Int, _ end: Int, _ body: (String, Int, Int) -> Void) {
        forEachBox(in: d, from: start, to: end) { type, s, e in
            guard type == "uuid", s + 16 <= e, Array(d[s..<(s + 16)]) == canonUUID else { return }
            forEachBox(in: d, from: s + 16, to: e) { t, cs, ce in body(t, cs, ce) }
        }
    }

    private static func sampleLocation(_ d: Data, _ trakStart: Int, _ trakEnd: Int) -> (offset: Int, size: Int)? {
        var offset: Int?
        var size: Int?
        func walk(_ from: Int, _ to: Int) {
            forEachBox(in: d, from: from, to: to) { type, start, end in
                switch type {
                case "mdia", "minf", "stbl": walk(start, end)
                case "stsz":
                    if let fixed = be32(d, start + 4), fixed > 0 { size = fixed } else { size = be32(d, start + 12) }
                case "stco": offset = be32(d, start + 8)
                case "co64": offset = be64(d, start + 8)
                default: break
                }
            }
        }
        walk(trakStart, trakEnd)
        guard let o = offset, let s = size, o > 0, s > 0 else { return nil }
        return (o, s)
    }

    /// Sibling boxes in [from, to). body(type, payloadStart, boxEnd).
    private static func forEachBox(in d: Data, from: Int, to: Int, _ body: (String, Int, Int) -> Void) {
        var offset = from
        while offset + 8 <= to {
            guard var size = be32(d, offset), let type = boxType(d, offset + 4) else { return }
            var header = 8
            if size == 1 {
                guard let large = be64(d, offset + 8) else { return }
                size = large
                header = 16
            }
            guard size >= header, offset + size <= to else { return }
            body(type, offset + header, offset + size)
            offset += size
        }
    }

    private static func find(_ d: Data, _ tag: String, from: Int, to: Int) -> Int? {
        let bytes = Array(tag.utf8)
        var i = from
        while i + bytes.count <= min(to, d.count) {
            if d[i] == bytes[0], Array(d[i..<(i + bytes.count)]) == bytes { return i }
            i += 1
        }
        return nil
    }

    fileprivate static func boxType(_ d: Data, _ o: Int) -> String? {
        guard o >= 0, o + 4 <= d.count else { return nil }
        return String(bytes: d[o..<(o + 4)], encoding: .isoLatin1)
    }

    static func be16(_ d: Data, _ o: Int) -> Int? {
        guard o >= 0, o + 2 <= d.count else { return nil }
        return Int(d[o]) << 8 | Int(d[o + 1])
    }

    static func be32(_ d: Data, _ o: Int) -> Int? {
        guard o >= 0, o + 4 <= d.count else { return nil }
        return Int(d[o]) << 24 | Int(d[o + 1]) << 16 | Int(d[o + 2]) << 8 | Int(d[o + 3])
    }

    static func be64(_ d: Data, _ o: Int) -> Int? {
        guard let hi = be32(d, o), let lo = be32(d, o + 4) else { return nil }
        return (hi << 32) | lo
    }

    /// Minimal TIFF IFD0 reader for Canon's CMT blocks.
    struct TIFF {
        let d: Data
        let base: Int
        let end: Int
        let little: Bool
        let ifd: Int

        init?(data: Data, start: Int, end: Int) {
            guard start + 8 <= end, end <= data.count else { return nil }
            let little: Bool
            if data[start] == 0x49, data[start + 1] == 0x49 { little = true }
            else if data[start] == 0x4D, data[start + 1] == 0x4D { little = false }
            else { return nil }
            let probe = TIFF(d: data, base: start, end: end, little: little, ifd: 0)
            guard let off = probe.u32(4), off >= 8, start + off + 2 <= end else { return nil }
            self.init(d: data, base: start, end: end, little: little, ifd: off)
        }

        private init(d: Data, base: Int, end: Int, little: Bool, ifd: Int) {
            self.d = d; self.base = base; self.end = end; self.little = little; self.ifd = ifd
        }

        func u16(_ rel: Int) -> Int? {
            let o = base + rel
            guard rel >= 0, o + 2 <= end else { return nil }
            return little ? Int(d[o]) | Int(d[o + 1]) << 8 : Int(d[o]) << 8 | Int(d[o + 1])
        }

        func u32(_ rel: Int) -> Int? {
            guard let a = u16(rel), let b = u16(rel + 2) else { return nil }
            return little ? a | b << 16 : a << 16 | b
        }

        private func entry(_ tag: Int) -> (type: Int, count: Int, valueRel: Int)? {
            guard let n = u16(ifd), n < 512 else { return nil }
            for i in 0..<n {
                let e = ifd + 2 + i * 12
                guard let t = u16(e) else { return nil }
                guard t == tag, let type = u16(e + 2), let count = u32(e + 4) else { continue }
                let width = [1: 1, 2: 1, 3: 2, 4: 4, 7: 1][type] ?? 4
                let rel = count * width <= 4 ? e + 8 : (u32(e + 8) ?? -1)
                return (type, count, rel)
            }
            return nil
        }

        func short(_ tag: Int) -> Int? {
            guard let e = entry(tag) else { return nil }
            return e.type == 3 ? u16(e.valueRel) : u32(e.valueRel)
        }

        func ascii(_ tag: Int) -> String? {
            guard let e = entry(tag), e.type == 2, e.count > 0, e.count < 256 else { return nil }
            let o = base + e.valueRel
            guard e.valueRel >= 0, o + e.count <= end else { return nil }
            var bytes = Array(d[o..<(o + e.count)])
            while let last = bytes.last, last == 0 || last == 0x20 { bytes.removeLast() }
            let s = String(bytes: bytes, encoding: .ascii)
            return (s?.isEmpty ?? true) ? nil : s
        }
    }
}
