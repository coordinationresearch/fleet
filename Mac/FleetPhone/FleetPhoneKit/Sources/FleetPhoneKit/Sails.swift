import CoreGraphics
import Foundation

public enum Sails {
    public static let outlines: [(file: String, path: String)] = [
        ("line", "M343.4 592.8C348.8 565.5 351.9 538 353.5 510.2C355.8 469.1 340 458.5 304.6 433.8C296.4 428 274.3 407.9 260 414.2C242.5 422 254.2 448.8 255.8 460.8C258.7 481.5 260.1 502.3 260 523.2C259.8 557.8 255.3 592.3 246.9 625.8C245.1 632.6 243.2 639.5 241.2 646.2C237.7 657.9 227.8 681.4 250.2 682.7C262.4 683.4 282.1 679.9 294.2 679.5C322.9 678.6 321.1 678.2 330.1 647.2C335.5 628.8 339.8 611.6 343.4 592.8Z"),
        ("dot", "M512.1 593.2C519.1 556 523.2 518.6 525.2 480.8C527.5 438.4 515.2 425.2 486.9 392.8C475.5 379.7 458.8 365.4 445.2 354.7C437.4 348.5 429.4 342.7 421.2 337C411.4 330.1 395.1 314.2 381.8 324.6C378.5 327.1 376.4 331.1 375.9 335.2C375.3 340.7 388.4 408.7 389.8 423.2C394.6 472.3 393.4 521.9 386.3 570.8C382 600.3 375.4 629.6 367 658.2C364.1 668.1 347.6 695.7 361.1 707.8C371.4 716.9 395.8 708.7 403.8 708C413.2 707.1 422.7 706.6 432.2 706.3C483.8 704.8 479.9 717.9 494.4 667.2C501.5 642.3 507.2 618.7 512.1 593.2Z"),
        ("sun", "M539.2 243.8C565.6 363.5 573 479.1 549.9 600.2C544.9 626.7 538.7 652.4 531.3 678.2C527.5 691.3 523.2 704.3 519 717.2C515.1 729.2 507.6 751.8 530.2 750.9C555.8 749.9 581.4 743.5 607.2 742.6C629.9 741.9 652.7 742.7 675.2 744.9C686.6 746 698 747.6 709.2 749.4C716.4 750.5 728.9 755.8 737.5 752.2C750.2 747 751.2 725.6 753.1 716.2C755.9 703.1 758.8 690 760.5 676.8C775.8 556.2 764.4 450 692.4 349.2C672.2 321.1 648.3 293.8 621.6 271.8C612.4 264.1 603.3 256.1 593.8 248.8C586.1 242.8 558.8 213.3 543.4 229.2C539.8 233.1 538.1 238.6 539.2 243.8Z"),
    ]

    public nonisolated(unsafe) static let paths: [CGPath] = outlines.map { trace($0.path) }

    public static let bounds: CGRect = paths.reduce(CGRect.null) { $0.union($1.boundingBoxOfPath) }

    public static func paths(in rect: CGRect) -> [CGPath] {
        let scale = min(rect.width / bounds.width, rect.height / bounds.height)
        var place = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -bounds.midX, y: -bounds.midY)
        return paths.compactMap { $0.copy(using: &place) }
    }

    static func trace(_ d: String) -> CGPath {
        let path = CGMutablePath()
        let scanner = Scanner(string: d)
        scanner.charactersToBeSkipped = CharacterSet(charactersIn: " ,\n")
        func point() -> CGPoint { CGPoint(x: scanner.scanDouble() ?? .nan, y: scanner.scanDouble() ?? .nan) }
        while let command = scanner.scanCharacter() {
            switch command {
            case "M": path.move(to: point())
            case "L": path.addLine(to: point())
            case "C":
                let (a, b, end) = (point(), point(), point())
                path.addCurve(to: end, control1: a, control2: b)
            default: path.closeSubpath()
            }
        }
        return path
    }
}
