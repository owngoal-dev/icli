import IcliPrivate

public struct InterfaceGeometry: Sendable {
    public let width: Double
    public let height: Double
    public let referenceWidth: Double
    public let referenceHeight: Double
    public let scale: Double
    public let orientation: Int

    public init(width: Double, height: Double, referenceWidth: Double, referenceHeight: Double, scale: Double, orientation: Int) throws {
        self.width = width; self.height = height; self.referenceWidth = referenceWidth
        self.referenceHeight = referenceHeight; self.scale = scale; self.orientation = orientation
        guard [0, 90, 180, 270].contains(orientation), icli_interface_geometry_valid(bridgeValue) else {
            throw IcliError.failed("interface geometry needs finite positive dimensions and scale, a cardinal orientation, and matching upright and reference dimensions")
        }
    }

    fileprivate var bridgeValue: IcliInterfaceGeometry { IcliInterfaceGeometry(width: width, height: height, reference_width: referenceWidth, reference_height: referenceHeight, scale: scale, orientation: Int32(orientation)) }
}

public func withInterfaceGeometry<T>(_ geometry: InterfaceGeometry, _ operation: () throws -> T) rethrows -> T {
    var previous = IcliInterfaceGeometry(), current = geometry.bridgeValue
    let hadPrevious = icli_interface_geometry_current(&previous)
    icli_interface_geometry_set(&current)
    defer { _ = hadPrevious ? icli_interface_geometry_set(&previous) : icli_interface_geometry_set(nil) }
    return try operation()
}

func requireCaptureCoordinateSpace() throws {
    guard !icli_interface_geometry_current(nil) else {
        throw IcliError.unavailable("Screen capture, OCR and screen descriptions are unavailable inside an interface geometry override because its display is not bound to the capture source.")
    }
}
