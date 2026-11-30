import Foundation

extension String {
    /// Header bytes are ISO-8859-1 on the wire, matching the Android proxy.
    var latin1Data: Data {
        Data(unicodeScalars.compactMap { scalar -> UInt8? in
            scalar.value <= 255 ? UInt8(scalar.value) : nil
        })
    }
}
