import Foundation
import IcliSystem

func machOInfo(at path: String) throws -> [String: Any] {
    let s = try machOSigning(at: path) // entitlements plist may hold data, dates, or non-finite reals
    return ["encrypted": s.encrypted, "entitlements": jsonSafe(s.entitlements)]
}

func machOSigning(at path: String) throws -> (encrypted: Bool, entitlements: [String: Any]) {
    let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    func u32(_ offset: Int, be: Bool = false) throws -> UInt32 {
        try ensure(offset >= 0 && offset <= data.count - 4, "truncated Mach-O metadata")
        let raw = (0 ..< 4).reduce(UInt32(0)) { $0 | UInt32(data[offset + $1]) << ($1 * 8) }
        return be ? raw.byteSwapped : raw
    }
    func be32(_ offset: Int) throws -> UInt32 { try u32(offset, be: true) }
    var base = 0
    if try u32(0) == 0xBEBA_FECA {
        let count = try Int(be32(4))
        try ensure(count > 0 && count <= 128, "invalid universal Mach-O")
        guard let idx = try (0 ..< count).first(where: { try be32(8 + $0 * 20) == 0x0100_000C }) else { throw IcliError.failed("Mach-O has no arm64 slice") }
        base = try Int(be32(16 + idx * 20))
    }
    try ensure(u32(base) == 0xFEED_FACF, "expected a 64-bit Mach-O")
    let count = try Int(u32(base + 16)), bytes = try Int(u32(base + 20))
    var offset = base + 32, encrypted = false, entitlements: [String: Any] = [:]
    try ensure(bytes <= data.count - offset && count <= bytes / 8, "invalid Mach-O load commands")
    let end = offset + bytes
    for _ in 0 ..< count {
        try ensure(offset <= end - 8, "truncated load command")
        let command = try u32(offset), size = try Int(u32(offset + 4))
        try ensure(size >= 8 && size <= end - offset, "invalid load command size")
        if command == 0x2C || command == 0x21 { try ensure(size >= 20, "invalid encryption command"); encrypted = try u32(offset + 16) != 0 }
        else if command == 0x1D {
            try ensure(size >= 16, "invalid signature command")
            let sig = try base + Int(u32(offset + 8)), length = try Int(u32(offset + 12))
            try ensure(length >= 12 && sig <= data.count - length, "invalid signature bounds")
            if try be32(sig) == 0xFADE_0CC0 {
                let blobLen = try Int(be32(sig + 4)), slots = try Int(be32(sig + 8))
                try ensure(blobLen <= length && blobLen >= 12 && slots <= (blobLen - 12) / 8, "invalid signature index")
                for i in 0 ..< slots {
                    guard try be32(sig + 12 + i * 8) == 5 else { continue }
                    let rel = try Int(be32(sig + 16 + i * 8))
                    try ensure(rel <= blobLen - 8, "invalid entitlement offset")
                    let blob = sig + rel
                    guard try be32(blob) == 0xFADE_7171 else { continue }
                    let blobSize = try Int(be32(blob + 4))
                    try ensure(blobSize >= 8 && blobSize <= blobLen - rel, "invalid entitlement size")
                    entitlements = try PropertyListSerialization.propertyList(from: data.subdata(in: blob + 8 ..< blob + blobSize), format: nil) as? [String: Any] ?? [:]
                }
            }
        }
        offset += size
    }
    return (encrypted, entitlements)
}
