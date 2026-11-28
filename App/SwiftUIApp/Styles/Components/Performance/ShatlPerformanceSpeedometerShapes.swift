// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

enum ShatlPerformanceSpeedometerLevel {
    case oneOfThree
    case twoOfThree
    case threeOfThree
}

nonisolated struct ShatlPerformanceSpeedometerTrackShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(24.0001, 0))
        path.addCurve(to: p.point(37.3341, 4.04492), control1: p.point(28.7469, 0.0000000566044), control2: p.point(33.3873, 1.40777))
        path.addCurve(to: p.point(46.173, 14.8154), control1: p.point(41.2807, 6.68202), control2: p.point(44.3565, 10.4302))
        path.addCurve(to: p.point(47.5392, 28.6826), control1: p.point(47.9895, 19.2009), control2: p.point(48.4652, 24.0271))
        path.addCurve(to: p.point(40.9708, 40.9707), control1: p.point(46.6131, 33.338), control2: p.point(44.3272, 37.6143))
        path.addLine(to: p.point(40.8214, 41.1123))
        path.addCurve(to: p.point(35.3136, 40.9707), control1: p.point(39.2512, 42.531), control2: p.point(36.8269, 42.484))
        path.addCurve(to: p.point(35.3136, 35.3135), control1: p.point(33.7516, 39.4086), control2: p.point(33.7516, 36.8756))
        path.addCurve(to: p.point(35.4454, 35.1875), control1: p.point(35.3568, 35.2703), control2: p.point(35.4008, 35.2283))
        path.addCurve(to: p.point(39.7003, 27.123), control1: p.point(37.6142, 32.9688), control2: p.point(39.0945, 30.1686))
        path.addCurve(to: p.point(38.7892, 17.874), control1: p.point(40.318, 24.0178), control2: p.point(40.0008, 20.7991))
        path.addCurve(to: p.point(32.8937, 10.6895), control1: p.point(37.5776, 14.949), control2: p.point(35.5261, 12.4484))
        path.addCurve(to: p.point(24.0001, 7.99219), control1: p.point(30.2612, 8.93055), control2: p.point(27.1661, 7.99219))
        path.addCurve(to: p.point(15.1065, 10.6895), control1: p.point(20.8341, 7.99219), control2: p.point(17.739, 8.93055))
        path.addCurve(to: p.point(9.21104, 17.874), control1: p.point(12.4741, 12.4484), control2: p.point(10.4227, 14.949))
        path.addCurve(to: p.point(8.29991, 27.123), control1: p.point(7.99943, 20.7991), control2: p.point(7.68224, 24.0178))
        path.addCurve(to: p.point(12.5646, 35.1982), control1: p.point(8.90667, 30.1734), control2: p.point(10.3903, 32.9779))
        path.addCurve(to: p.point(12.6857, 35.3135), control1: p.point(12.6054, 35.2358), control2: p.point(12.6461, 35.2739))
        path.addCurve(to: p.point(12.6857, 40.9707), control1: p.point(14.2477, 36.8756), control2: p.point(14.2477, 39.4086))
        path.addCurve(to: p.point(7.17882, 41.1123), control1: p.point(11.1724, 42.4836), control2: p.point(8.74893, 42.5307))
        path.addLine(to: p.point(7.0294, 40.9707))
        path.addLine(to: p.point(6.71788, 40.6533))
        path.addCurve(to: p.point(0.461042, 28.6826), control1: p.point(3.53151, 37.3467), control2: p.point(1.35819, 33.1925))
        path.addCurve(to: p.point(1.82725, 14.8154), control1: p.point(-0.465003, 24.0271), control2: p.point(0.0107495, 19.2009))
        path.addCurve(to: p.point(10.6661, 4.04492), control1: p.point(3.64372, 10.4302), control2: p.point(6.71955, 6.68202))
        path.addCurve(to: p.point(24.0001, 0), control1: p.point(14.6129, 1.40777), control2: p.point(19.2534, 0))
        path.closeSubpath()

        return path
    }
}

nonisolated struct ShatlPerformanceSpeedometerProgressShape: Shape {
    let level: ShatlPerformanceSpeedometerLevel

    func path(in rect: CGRect) -> Path {
        switch level {
        case .oneOfThree:
            return oneOfThreePath(in: rect)
        case .twoOfThree:
            return twoOfThreePath(in: rect)
        case .threeOfThree:
            return ShatlPerformanceSpeedometerTrackShape().path(in: rect)
        }
    }

    private func oneOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(7.17871, 6.88811))
        path.addCurve(to: p.point(12.6865, 7.02971), control1: p.point(8.74891, 5.46916), control2: p.point(11.1732, 5.51635))
        path.addCurve(to: p.point(12.6865, 12.686), control1: p.point(14.2484, 8.59173), control2: p.point(14.2483, 11.1239))
        path.addCurve(to: p.point(12.5312, 12.8324), control1: p.point(12.636, 12.7365), control2: p.point(12.5838, 12.7852))
        path.addCurve(to: p.point(9.21094, 17.8744), control1: p.point(11.1151, 14.2868), control2: p.point(9.98825, 15.9979))
        path.addCurve(to: p.point(7.99219, 24.0004), control1: p.point(8.4065, 19.8166), control2: p.point(7.99219, 21.8983))
        path.addCurve(to: p.point(9.21094, 30.1264), control1: p.point(7.99223, 26.1025), control2: p.point(8.4065, 28.1843))
        path.addCurve(to: p.point(12.5342, 35.1694), control1: p.point(9.98865, 32.0038), control2: p.point(11.1171, 33.7146))
        path.addCurve(to: p.point(12.6855, 35.3139), control1: p.point(12.5857, 35.2158), control2: p.point(12.6359, 35.2643))
        path.addCurve(to: p.point(12.6855, 40.9701), control1: p.point(14.2476, 36.876), control2: p.point(14.2476, 39.408))
        path.addCurve(to: p.point(7.0293, 40.9701), control1: p.point(11.1235, 42.5322), control2: p.point(8.59139, 42.5322))
        path.addCurve(to: p.point(1.82715, 33.184), control1: p.point(4.80084, 38.7416), control2: p.point(3.0332, 36.0957))
        path.addCurve(to: p.point(0, 24.0004), control1: p.point(0.621164, 30.2724), control2: p.point(0.0000434508, 27.1519))
        path.addCurve(to: p.point(1.82715, 14.8158), control1: p.point(0.000000275531, 20.8487), control2: p.point(0.621049, 17.7276))
        path.addCurve(to: p.point(7.0293, 7.02971), control1: p.point(3.03323, 11.9041), control2: p.point(4.80077, 9.25829))
        path.addLine(to: p.point(7.17871, 6.88811))
        path.closeSubpath()

        return path
    }

    private func twoOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(24, 0))
        path.addCurve(to: p.point(40.9707, 7.0293), control1: p.point(30.3652, -0.000000000987952), control2: p.point(36.4698, 2.52843))
        path.addCurve(to: p.point(40.9707, 12.6865), control1: p.point(42.5328, 8.59139), control2: p.point(42.5328, 11.1244))
        path.addCurve(to: p.point(35.3145, 12.6865), control1: p.point(39.4087, 14.2483), control2: p.point(36.8765, 14.2483))
        path.addCurve(to: p.point(35.1699, 12.5342), control1: p.point(35.2647, 12.6368), control2: p.point(35.2165, 12.5858))
        path.addCurve(to: p.point(24, 7.99219), control1: p.point(32.1828, 9.62409), control2: p.point(28.1758, 7.99219))
        path.addCurve(to: p.point(12.6807, 12.6807), control1: p.point(19.7544, 7.99219), control2: p.point(15.6827, 9.67858))
        path.addCurve(to: p.point(7.99219, 24), control1: p.point(9.67858, 15.6827), control2: p.point(7.99219, 19.7544))
        path.addCurve(to: p.point(12.5439, 35.1787), control1: p.point(7.99219, 28.1802), control2: p.point(9.62813, 32.1906))
        path.addCurve(to: p.point(12.6855, 35.3135), control1: p.point(12.5919, 35.2223), control2: p.point(12.6392, 35.2671))
        path.addCurve(to: p.point(12.6855, 40.9707), control1: p.point(14.2476, 36.8756), control2: p.point(14.2476, 39.4086))
        path.addCurve(to: p.point(7.17871, 41.1123), control1: p.point(11.1723, 42.4836), control2: p.point(8.74882, 42.5307))
        path.addLine(to: p.point(7.0293, 40.9707))
        path.addLine(to: p.point(6.61328, 40.5439))
        path.addCurve(to: p.point(0, 24), control1: p.point(2.373, 36.0879), control2: p.point(0.000000196005, 30.1663))
        path.addCurve(to: p.point(7.0293, 7.0293), control1: p.point(-0.000000000292708, 17.6348), control2: p.point(2.52842, 11.5302))
        path.addCurve(to: p.point(24, 0), control1: p.point(11.5302, 2.52842), control2: p.point(17.6348, 0.000000682886))
        path.closeSubpath()

        return path
    }
}

nonisolated struct ShatlPerformanceSpeedometerArrowShape: Shape {
    let level: ShatlPerformanceSpeedometerLevel

    func path(in rect: CGRect) -> Path {
        switch level {
        case .oneOfThree:
            return oneOfThreePath(in: rect)
        case .twoOfThree:
            return twoOfThreePath(in: rect)
        case .threeOfThree:
            return threeOfThreePath(in: rect)
        }
    }

    private func oneOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(5.61515, 5.6154))
        path.addCurve(to: p.point(7.02922, 5.6154), control1: p.point(6.00568, 5.22488), control2: p.point(6.63869, 5.22488))
        path.addLine(to: p.point(21.9667, 20.5529))
        path.addCurve(to: p.point(26.828, 21.172), control1: p.point(23.5006, 19.6469), control2: p.point(25.5101, 19.8541))
        path.addCurve(to: p.point(27.4452, 26.0314), control1: p.point(28.1456, 22.4899), control2: p.point(28.3509, 24.4977))
        path.addLine(to: p.point(28.9491, 27.5353))
        path.addCurve(to: p.point(28.9491, 28.9494), control1: p.point(29.3396, 27.9258), control2: p.point(29.3394, 28.5588))
        path.addCurve(to: p.point(27.5351, 28.9494), control1: p.point(28.5586, 29.3399), control2: p.point(27.9256, 29.3399))
        path.addLine(to: p.point(26.0321, 27.4465))
        path.addCurve(to: p.point(21.1708, 26.8283), control1: p.point(24.4982, 28.3527), control2: p.point(22.4889, 28.1463))
        path.addCurve(to: p.point(20.5536, 21.9679), control1: p.point(19.853, 25.5103), control2: p.point(19.6476, 23.5018))
        path.addLine(to: p.point(5.61515, 7.02947))
        path.addCurve(to: p.point(5.61515, 5.6154), control1: p.point(5.22463, 6.63894), control2: p.point(5.22464, 6.00593))
        path.closeSubpath()

        path.move(to: p.point(25.414, 22.5861))
        path.addCurve(to: p.point(22.5849, 22.5861), control1: p.point(24.6329, 21.8051), control2: p.point(23.3659, 21.8051))
        path.addCurve(to: p.point(22.5849, 25.4142), control1: p.point(21.8042, 23.3671), control2: p.point(21.8041, 24.6333))
        path.addCurve(to: p.point(25.414, 25.4142), control1: p.point(23.3659, 26.1953), control2: p.point(24.6329, 26.1953))
        path.addCurve(to: p.point(25.414, 22.5861), control1: p.point(26.1947, 24.6333), control2: p.point(26.1946, 23.3671))
        path.closeSubpath()

        return path
    }

    private func twoOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(40.9706, 5.61536))
        path.addCurve(to: p.point(42.3847, 5.61536), control1: p.point(41.3611, 5.22492), control2: p.point(41.9942, 5.22487))
        path.addCurve(to: p.point(42.3847, 7.02943), control1: p.point(42.7751, 6.00587), control2: p.point(42.7751, 6.63892))
        path.addLine(to: p.point(27.4462, 21.9669))
        path.addCurve(to: p.point(26.828, 26.8283), control1: p.point(28.3523, 23.5009), control2: p.point(28.146, 25.5102))
        path.addCurve(to: p.point(21.9677, 27.4454), control1: p.point(25.51, 28.1461), control2: p.point(23.5015, 28.3514))
        path.addLine(to: p.point(20.4647, 28.9493))
        path.addCurve(to: p.point(19.0507, 28.9493), control1: p.point(20.0742, 29.3398), control2: p.point(19.4412, 29.3398))
        path.addCurve(to: p.point(19.0507, 27.5353), control1: p.point(18.6602, 28.5588), control2: p.point(18.6602, 27.9258))
        path.addLine(to: p.point(20.5536, 26.0324))
        path.addCurve(to: p.point(21.1718, 21.171), control1: p.point(19.6473, 24.4984), control2: p.point(19.8537, 22.4891))
        path.addCurve(to: p.point(26.0321, 20.5538), control1: p.point(22.4898, 19.8532), control2: p.point(24.4983, 19.6477))
        path.addLine(to: p.point(40.9706, 5.61536))
        path.closeSubpath()

        path.move(to: p.point(25.4139, 22.5851))
        path.addCurve(to: p.point(22.5858, 22.5851), control1: p.point(24.633, 21.8043), control2: p.point(23.3668, 21.8044))
        path.addCurve(to: p.point(22.5858, 25.4142), control1: p.point(21.8048, 23.3661), control2: p.point(21.8048, 24.6331))
        path.addCurve(to: p.point(25.4139, 25.4142), control1: p.point(23.3668, 26.1948), control2: p.point(24.633, 26.1949))
        path.addCurve(to: p.point(25.4139, 22.5851), control1: p.point(26.195, 24.6331), control2: p.point(26.195, 23.3661))
        path.closeSubpath()

        return path
    }

    private func threeOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(19.0507, 19.0509))
        path.addCurve(to: p.point(20.4648, 19.0509), control1: p.point(19.4412, 18.6605), control2: p.point(20.0743, 18.6604))
        path.addLine(to: p.point(21.9677, 20.5539))
        path.addCurve(to: p.point(26.829, 21.172), control1: p.point(23.5016, 19.6477), control2: p.point(25.511, 19.854))
        path.addCurve(to: p.point(27.4462, 26.0324), control1: p.point(28.1467, 22.49), control2: p.point(28.3523, 24.4986))
        path.addLine(to: p.point(42.3847, 40.9708))
        path.addCurve(to: p.point(42.3847, 42.3849), control1: p.point(42.775, 41.3614), control2: p.point(42.7751, 41.9944))
        path.addCurve(to: p.point(40.9706, 42.3849), control1: p.point(41.9942, 42.7754), control2: p.point(41.3612, 42.7752))
        path.addLine(to: p.point(26.0322, 27.4464))
        path.addCurve(to: p.point(21.1718, 26.8283), control1: p.point(24.4983, 28.3522), control2: p.point(22.4897, 28.1461))
        path.addCurve(to: p.point(20.5536, 21.9679), control1: p.point(19.854, 25.5104), control2: p.point(19.6478, 23.5018))
        path.addLine(to: p.point(19.0507, 20.465))
        path.addCurve(to: p.point(19.0507, 19.0509), control1: p.point(18.6602, 20.0745), control2: p.point(18.6602, 19.4414))
        path.closeSubpath()

        path.move(to: p.point(25.414, 22.5861))
        path.addCurve(to: p.point(22.5859, 22.5861), control1: p.point(24.6329, 21.8051), control2: p.point(23.3669, 21.805))
        path.addCurve(to: p.point(22.5859, 25.4142), control1: p.point(21.805, 23.3671), control2: p.point(21.8049, 24.6332))
        path.addCurve(to: p.point(25.414, 25.4142), control1: p.point(23.3668, 26.1952), control2: p.point(24.6329, 26.195))
        path.addCurve(to: p.point(25.414, 22.5861), control1: p.point(26.195, 24.6332), control2: p.point(26.195, 23.3671))
        path.closeSubpath()

        return path
    }
}

/// The short arrows of the monochrome appearance, after the owner's SVGs one
/// to one, on the same 48 × 48 grid. They stop short of the scale: a long
/// arrow lay black on the black filled scale and was lost in it.
nonisolated struct ShatlPerformanceSpeedometerCompactArrowShape: Shape {
    let level: ShatlPerformanceSpeedometerLevel

    func path(in rect: CGRect) -> Path {
        switch level {
        case .oneOfThree:
            return oneOfThreePath(in: rect)
        case .twoOfThree:
            return twoOfThreePath(in: rect)
        case .threeOfThree:
            return threeOfThreePath(in: rect)
        }
    }

    private func oneOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(14.1015, 14.1007))
        path.addCurve(to: p.point(15.5155, 14.1007), control1: p.point(14.492, 13.7102), control2: p.point(15.125, 13.7102))
        path.addLine(to: p.point(22.7089, 21.2941))
        path.addCurve(to: p.point(26.122, 21.8791), control1: p.point(23.8238, 20.7621), control2: p.point(25.1987, 20.9557))
        path.addCurve(to: p.point(26.704, 25.2912), control1: p.point(27.0452, 22.8026), control2: p.point(27.2364, 24.1763))
        path.addLine(to: p.point(27.1816, 25.7687))
        path.addCurve(to: p.point(27.1816, 27.1828), control1: p.point(27.5721, 26.1592), control2: p.point(27.572, 26.7922))
        path.addCurve(to: p.point(25.7675, 27.1828), control1: p.point(26.791, 27.5733), control2: p.point(26.158, 27.5733))
        path.addLine(to: p.point(25.29, 26.7052))
        path.addCurve(to: p.point(21.8788, 26.1213), control1: p.point(24.1752, 27.2367), control2: p.point(22.8019, 27.0443))
        path.addCurve(to: p.point(21.2948, 22.7082), control1: p.point(20.9554, 25.1977), control2: p.point(20.7624, 23.8232))
        path.addLine(to: p.point(14.1015, 15.5148))
        path.addCurve(to: p.point(14.1015, 14.1007), control1: p.point(13.711, 15.1243), control2: p.point(13.711, 14.4913))
        path.closeSubpath()
        path.move(to: p.point(24.707, 23.2931))
        path.addCurve(to: p.point(23.2929, 23.2931), control1: p.point(24.3164, 22.9028), control2: p.point(23.6834, 22.9027))
        path.addCurve(to: p.point(23.2929, 24.7072), control1: p.point(22.9026, 23.6836), control2: p.point(22.9026, 24.3167))
        path.addCurve(to: p.point(24.707, 24.7072), control1: p.point(23.6834, 25.0977), control2: p.point(24.3164, 25.0976))
        path.addCurve(to: p.point(24.707, 23.2931), control1: p.point(25.0975, 24.3167), control2: p.point(25.0975, 23.6837))
        path.closeSubpath()
        return path
    }

    private func twoOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(32.4862, 14.1007))
        path.addCurve(to: p.point(33.9003, 14.1007), control1: p.point(32.8768, 13.7103), control2: p.point(33.5098, 13.7102))
        path.addCurve(to: p.point(33.9003, 15.5148), control1: p.point(34.2907, 14.4912), control2: p.point(34.2908, 15.1243))
        path.addLine(to: p.point(26.705, 22.7091))
        path.addCurve(to: p.point(26.122, 26.1212), control1: p.point(27.2373, 23.8241), control2: p.point(27.0454, 25.1978))
        path.addCurve(to: p.point(22.7079, 26.7042), control1: p.point(25.1981, 27.0451), control2: p.point(23.8232, 27.2374))
        path.addLine(to: p.point(22.2323, 27.1808))
        path.addCurve(to: p.point(20.8183, 27.1808), control1: p.point(21.8418, 27.5713), control2: p.point(21.2088, 27.5713))
        path.addCurve(to: p.point(20.8183, 25.7667), control1: p.point(20.4278, 26.7903), control2: p.point(20.4278, 26.1573))
        path.addLine(to: p.point(21.2948, 25.2892))
        path.addCurve(to: p.point(21.8798, 21.879), control1: p.point(20.7639, 24.1746), control2: p.point(20.957, 22.8019))
        path.addCurve(to: p.point(25.2919, 21.2941), control1: p.point(22.8031, 20.9558), control2: p.point(24.177, 20.7621))
        path.addLine(to: p.point(32.4862, 14.1007))
        path.closeSubpath()
        path.move(to: p.point(24.7079, 23.2931))
        path.addCurve(to: p.point(23.2939, 23.2931), control1: p.point(24.3174, 22.9026), control2: p.point(23.6844, 22.9026))
        path.addCurve(to: p.point(23.2939, 24.7072), control1: p.point(22.9033, 23.6836), control2: p.point(22.9033, 24.3166))
        path.addCurve(to: p.point(24.7079, 24.7072), control1: p.point(23.6844, 25.0976), control2: p.point(24.3174, 25.0977))
        path.addCurve(to: p.point(24.7079, 23.2931), control1: p.point(25.0984, 24.3167), control2: p.point(25.0983, 23.6836))
        path.closeSubpath()
        return path
    }

    private func threeOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(20.8183, 20.8187))
        path.addCurve(to: p.point(22.2323, 20.8187), control1: p.point(21.2088, 20.4284), control2: p.point(21.8419, 20.4283))
        path.addLine(to: p.point(22.7089, 21.2953))
        path.addCurve(to: p.point(26.122, 21.8792), control1: p.point(23.8239, 20.763), control2: p.point(25.1986, 20.9558))
        path.addCurve(to: p.point(26.705, 25.2923), control1: p.point(27.0455, 22.8028), control2: p.point(27.2375, 24.1773))
        path.addLine(to: p.point(33.8993, 32.4857))
        path.addCurve(to: p.point(33.8993, 33.9007), control1: p.point(34.2899, 32.8762), control2: p.point(34.2899, 33.5102))
        path.addCurve(to: p.point(32.4853, 33.9007), control1: p.point(33.5089, 34.291), control2: p.point(32.8758, 34.2909))
        path.addLine(to: p.point(25.29, 26.7054))
        path.addCurve(to: p.point(21.8788, 26.1224), control1: p.point(24.1752, 27.2369), control2: p.point(22.8019, 27.0455))
        path.addCurve(to: p.point(21.2948, 22.7093), control1: p.point(20.9554, 25.199), control2: p.point(20.7626, 23.8243))
        path.addLine(to: p.point(20.8183, 22.2328))
        path.addCurve(to: p.point(20.8183, 20.8187), control1: p.point(20.4278, 21.8422), control2: p.point(20.4278, 21.2092))
        path.closeSubpath()
        path.move(to: p.point(24.7079, 23.2933))
        path.addCurve(to: p.point(23.2929, 23.2933), control1: p.point(24.3174, 22.9028), control2: p.point(23.6834, 22.9028))
        path.addCurve(to: p.point(23.2929, 24.7083), control1: p.point(22.9024, 23.6838), control2: p.point(22.9024, 24.3178))
        path.addCurve(to: p.point(24.7079, 24.7083), control1: p.point(23.6834, 25.0988), control2: p.point(24.3174, 25.0989))
        path.addCurve(to: p.point(24.7079, 23.2933), control1: p.point(25.0984, 24.3178), control2: p.point(25.0984, 23.6838))
        path.closeSubpath()
        return path
    }
}

private nonisolated struct PerformanceSpeedometerPointMapper {
    let rect: CGRect

    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(
            x: rect.minX + x * rect.width / 48,
            y: rect.minY + y * rect.height / 48
        )
    }
}
