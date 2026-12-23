import Compression
import Foundation

/// 解开数据流。只管看结构用得到的：没压缩的和 FlateDecode（带不带 PNG 预测都行）。页面内容、图片用的别种压缩不解，也用不着解。
enum PDFStreamDecoder {
    /// 解出来最多这么大。几 KB 能炸成几 GB 的坏文件在这里停下。
    static let limit = 64 * 1024 * 1024

    static func decode(_ raw: Data, _ dictionary: PDFSyntax.Dictionary, budget: PDFReadBudget, resolve: (Data) -> Data?) -> Data? {
        func only(_ key: String) -> Data?? {
            guard let value = dictionary[key].flatMap(resolve) else { return .some(nil) }
            guard let items = PDFSyntax.items(value, budget: budget) else { return .some(value) }
            return items.count > 1 ? nil : .some(items.first.flatMap(resolve))
        }
        guard let filter = only("Filter"), let parameters = only("DecodeParms") else { return nil }
        guard let filter else { return raw.count <= limit ? raw : nil }
        guard PDFSyntax.name(filter) == "FlateDecode", let plain = inflate(raw, budget) else { return nil }
        var scanner = PDFSyntax.Scanner(parameters ?? Data())
        guard let settings = scanner.dictionary() else { return plain }
        func number(_ key: String, _ fallback: Int) -> Int { settings[key].flatMap(resolve).flatMap(PDFSyntax.integer) ?? fallback }
        switch number("Predictor", 1) {
        case 1: return plain
        case 10...15: return unpredicted(plain, columns: number("Columns", 1), colors: number("Colors", 1), bits: number("BitsPerComponent", 8), budget)
        default: return nil
        }
    }

    /// 前面两个字节是 zlib 的头，系统的 COMPRESSION_ZLIB 指的是去了头的那种。
    private static func inflate(_ raw: Data, _ budget: PDFReadBudget) -> Data? {
        let bytes = Data(raw)
        guard bytes.count > 2, bytes[0] & 0x0F == 8, bytes[1] & 0x20 == 0, (Int(bytes[0]) << 8 | Int(bytes[1])) % 31 == 0 else { return nil }
        let size = 64 * 1024, buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        return bytes.withUnsafeBytes { source -> Data? in
            guard let start = source.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var stream = compression_stream(dst_ptr: buffer, dst_size: size, src_ptr: start + 2, src_size: bytes.count - 2, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
            defer { compression_stream_destroy(&stream) }
            stream.src_ptr = start + 2
            stream.src_size = bytes.count - 2
            var output = Data()
            while true {
                stream.dst_ptr = buffer
                stream.dst_size = size
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let written = size - stream.dst_size
                output.append(buffer, count: written)
                guard output.count <= limit, budget.spend(written) else { return nil }
                if status == COMPRESSION_STATUS_END { return output }
                // 数据断在半路：没有新东西出来就是到头了。
                guard status == COMPRESSION_STATUS_OK, written > 0 else { return nil }
            }
        }
    }

    /// 还原 PNG 预测：每行第一个字节说这一行怎么预测的。
    private static func unpredicted(_ data: Data, columns: Int, colors: Int, bits: Int, _ budget: PDFReadBudget) -> Data? {
        guard (1...1_000_000).contains(columns), (1...32).contains(colors), [1, 2, 4, 8, 16].contains(bits) else { return nil }
        let width = (columns * colors * bits + 7) / 8, step = max(1, colors * bits / 8), source = [UInt8](data)
        guard source.count % (width + 1) == 0 else { return nil }
        var output = [UInt8](), previous = [UInt8](repeating: 0, count: width)
        output.reserveCapacity(source.count)
        var waiting = 0
        for start in stride(from: 0, to: source.count, by: width + 1) {
            waiting += width + 1
            if waiting >= 1 << 16 {
                guard budget.spend(waiting) else { return nil }
                waiting = 0
            }
            var row = Array(source[(start + 1)..<(start + 1 + width)])
            for index in 0..<width {
                let left = index >= step ? Int(row[index - step]) : 0, up = Int(previous[index])
                let guess: Int
                switch source[start] {
                case 0: guess = 0
                case 1: guess = left
                case 2: guess = up
                case 3: guess = (left + up) / 2
                case 4:
                    let corner = index >= step ? Int(previous[index - step]) : 0, estimate = left + up - corner
                    let (a, b, c) = (abs(estimate - left), abs(estimate - up), abs(estimate - corner))
                    guess = a <= b && a <= c ? left : b <= c ? up : corner
                default: return nil
                }
                row[index] = UInt8(truncatingIfNeeded: Int(row[index]) + guess)
            }
            output += row
            previous = row
        }
        return Data(output)
    }
}
