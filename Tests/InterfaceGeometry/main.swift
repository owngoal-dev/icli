import Dispatch
import IcliPrivate

// Stub matching the two cases InterfaceGeometry.swift throws (keeps harness Linux-safe).
enum IcliError: Error { case failed(String), unavailable(String) }
enum ExpectedError: Error { case thrown }

func close(_ a: Double, _ b: Double) { precondition(abs(a - b) < 1e-9, "expected \(b), got \(a)") }
func absent() { precondition(!icli_interface_geometry_current(nil), "geometry leaked beyond its scope") }
func current() -> IcliInterfaceGeometry { var g = IcliInterfaceGeometry(); precondition(icli_interface_geometry_current(&g), "missing geometry"); return g }
func geo(_ o: Int = 90, _ rw: Double = 669, _ rh: Double = 951) throws -> InterfaceGeometry {
    let s = o == 90 || o == 270
    return try InterfaceGeometry(width: s ? rh : rw, height: s ? rw : rh, referenceWidth: rw, referenceHeight: rh, scale: 3, orientation: o)
}
func mapPt(_ fn: (IcliInterfaceGeometry, Double, Double, UnsafeMutablePointer<Double>?, UnsafeMutablePointer<Double>?) -> Void,
           _ g: IcliInterfaceGeometry, _ x: Double, _ y: Double) -> (Double, Double) {
    var rx = 0.0, ry = 0.0; fn(g, x, y, &rx, &ry); return (rx, ry)
}
func closePt(_ p: (Double, Double), _ x: Double, _ y: Double) { close(p.0, x); close(p.1, y) }
func expectThrow(_ msg: String, _ ok: (Error) -> Bool, _ body: () throws -> Void) {
    do { try body(); preconditionFailure(msg) } catch { precondition(ok(error), "unexpected error: \(error)") }
}
func isFailed(_ e: Error) -> Bool { if case IcliError.failed = e { return true }; return false }
func isUnavailable(_ e: Error) -> Bool { if case IcliError.unavailable = e { return true }; return false }
func isExpected(_ e: Error) -> Bool { if case ExpectedError.thrown = e { return true }; return false }

func rotations() throws {
    for (o, ex, ey) in [(0, 0.25, 0.75), (90, 0.75, 0.75), (180, 0.75, 0.25), (270, 0.25, 0.25)] {
        let snap = try geo(o)
        withInterfaceGeometry(snap) {
            let g = current(), m = icli_interface_geometry_metrics(g)
            close(m.width, snap.width); close(m.height, snap.height); close(m.scale, 3); precondition(m.orientation == Int32(o))
            closePt(mapPt(icli_interface_geometry_point_to_digitizer, g, snap.width * 0.25, snap.height * 0.75), ex, ey)
            for (x, y) in [(0.0, 0.0), (snap.width, 0), (0, snap.height), (snap.width, snap.height), (220.833, 419.333)] {
                let f = mapPt(icli_interface_geometry_point_to_fixed, g, x, y)
                closePt(mapPt(icli_interface_geometry_fixed_to_point, g, f.0, f.1), x, y)
            }
        }
        absent()
    }
    withInterfaceGeometry(try geo()) {
        closePt(mapPt(icli_interface_geometry_point_to_digitizer, current(), 220.833, 419.333), 419.333 / 669, (951 - 220.833) / 951)
    }
}

func invalid() throws {
    for v in [0.0, -1, Double.nan, Double.infinity, -Double.infinity] {
        for i in 0 ..< 5 {
            var d = [951.0, 669, 669, 951, 3]; d[i] = v
            expectThrow("invalid geometry", isFailed) { _ = try InterfaceGeometry(width: d[0], height: d[1], referenceWidth: d[2], referenceHeight: d[3], scale: d[4], orientation: 90) }
        }
    }
    for o in [-90, 1, 360, Int.max, Int.min] {
        expectThrow("noncardinal orientation", isFailed) { _ = try InterfaceGeometry(width: 951, height: 669, referenceWidth: 669, referenceHeight: 951, scale: 3, orientation: o) }
    }
    expectThrow("mismatched bounds", isFailed) { _ = try InterfaceGeometry(width: 678, height: 466, referenceWidth: 669, referenceHeight: 951, scale: 3, orientation: 90) }
    withInterfaceGeometry(try geo()) {
        var bad = current(); bad.width = 678
        precondition(!icli_interface_geometry_set(&bad)); close(current().width, 951)
    }
}

func nestedAndThrowing() throws {
    absent()
    let outer = try geo(), inner = try geo(0, 320, 480)
    let value = withInterfaceGeometry(outer) {
        close(current().width, 951)
        expectThrow("swallowed", isExpected) { try withInterfaceGeometry(inner) { close(current().width, 320); throw ExpectedError.thrown } }
        close(current().width, 951); return 42
    }
    precondition(value == 42); absent()
    expectThrow("swallowed", isExpected) { try withInterfaceGeometry(outer) { throw ExpectedError.thrown } }
    absent()
    var saved = IcliInterfaceGeometry(width: 320, height: 480, reference_width: 320, reference_height: 480, scale: 2, orientation: 0)
    precondition(icli_interface_geometry_set(&saved)); saved.width = 1 // Override owns a value copy.
    close(current().width, 320); withInterfaceGeometry(outer) { close(current().width, 951) }; close(current().width, 320)
    precondition(icli_interface_geometry_set(nil)); absent()
}

func concurrentIsolation() throws {
    let ready = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0), group = DispatchGroup()
    withInterfaceGeometry(try geo()) {
        for i in 0 ..< 8 {
            DispatchQueue.global().async(group: group) {
                absent() // Scope must not propagate across queues.
                let w = Double(320 + i)
                withInterfaceGeometry(try! geo(0, w, 480)) {
                    ready.signal(); precondition(proceed.wait(timeout: .now() + 10) == .success)
                    for _ in 0 ..< 1000 { close(current().width, w) }
                }
                absent()
            }
        }
        for _ in 0 ..< 8 { precondition(ready.wait(timeout: .now() + 10) == .success) }
        close(current().width, 951)
        for _ in 0 ..< 8 { proceed.signal() }
        precondition(group.wait(timeout: .now() + 10) == .success); close(current().width, 951)
    }
    absent()
}

func captureGuard() throws {
    try requireCaptureCoordinateSpace()
    for g in [try geo(), try geo(0, 320, 480)] {
        withInterfaceGeometry(g) { expectThrow("unbound capture space", isUnavailable) { try requireCaptureCoordinateSpace() } }
        try requireCaptureCoordinateSpace()
    }
}

try rotations(); try invalid(); try nestedAndThrowing(); try concurrentIsolation(); try captureGuard()
print("interface geometry: rotations, normalization, validation, scope unwind, concurrent isolation and unbound capture guard passed")
