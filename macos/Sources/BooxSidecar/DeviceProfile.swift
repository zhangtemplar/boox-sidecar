import Foundation
import CoreGraphics

enum DeviceProfile: String, CaseIterable {
    case noteAir4C, noteMax
    var name: String { self == .noteMax ? "Note Max" : "Note Air4 C" }
    struct Geometry {
        let width: Int
        let height: Int
        let physicalSize: CGSize
        var pixelWidth: Int { width * 2 }
        var pixelHeight: Int { height * 2 }
    }
    func geometry(portrait: Bool) -> Geometry {
        if self == .noteMax {
            return Geometry(width: portrait ? 1200 : 1600, height: portrait ? 1600 : 1200,
                            physicalSize: portrait ? CGSize(width: 203.2, height: 270.9) : CGSize(width: 270.9, height: 203.2))
        }
        return Geometry(width: portrait ? 620 : 1240, height: portrait ? 827 : 930,
                        physicalSize: portrait ? CGSize(width: 157.5, height: 210) : CGSize(width: 210, height: 157.5))
    }
}
