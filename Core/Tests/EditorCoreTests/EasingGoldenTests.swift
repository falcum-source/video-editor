import XCTest
@testable import EditorCore

/// The exact numbers (as bit patterns) the curves give. Windows/core/src/easing.rs checks the very same table, so a
/// keyframe, an effect or a speed ramp eases identically on the iPad and on Windows, to the last bit.
final class EasingGoldenTests: XCTestCase {
    static let xs: [Double] = [0.001, 0.1, 0.25, 0.333, 0.5, 0.6180339887, 0.75, 0.9, 0.999]
    /// Each curve with `progress`, `rampShape` and `rampArea` at `xs`.
    static let table: [(Easing, [UInt64], [UInt64], [UInt64])] = [
        (.linear,
         [0x3f50624dd2f1a9fc, 0x3fb999999999999a, 0x3fd0000000000000, 0x3fd54fdf3b645a1d, 0x3fe0000000000000, 0x3fe3c6ef37290dcb, 0x3fe8000000000000, 0x3feccccccccccccd, 0x3feff7ced916872b],
         [0x3f50624dd2f1a9fc, 0x3fb999999999999a, 0x3fd0000000000000, 0x3fd54fdf3b645a1d, 0x3fe0000000000000, 0x3fe3c6ef37290dcb, 0x3fe8000000000000, 0x3feccccccccccccd, 0x3feff7ced916872b],
         [0x3ea0c6f7a0b5ed8d, 0x3f747ae147ae147c, 0x3fa0000000000000, 0x3fac6338b47c73f0, 0x3fc0000000000000, 0x3fc87221918f3980, 0x3fd2000000000000, 0x3fd9eb851eb851ec, 0x3fdfef9fcb0c026d]),
        (.hold,
         [0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0],
         [0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0],
         [0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0]),
        (.easeIn,
         [0x3ebfaac63239a3c3, 0x3f916f6c6e75fc70, 0x3fb7ed4ca22b5ed2, 0x3fc3f4284860e274, 0x3fd42ece5724788e, 0x3fdcdc22e1c45f27, 0x3fe3e64adcd76719, 0x3feadc97c91cd919, 0x3feff1f5783b7291],
         [0x3eb0c6f7a0b5ed8d, 0x3f847ae147ae147c, 0x3fb0000000000000, 0x3fbc6338b47c73f0, 0x3fd0000000000000, 0x3fd87221918f3980, 0x3fe2000000000000, 0x3fe9eb851eb851ec, 0x3fefef9fcb0c026d],
         [0x3df6e80fe033c8c7, 0x3f35d867c3ece2a7, 0x3f75555555555555, 0x3f89354aee187f88, 0x3fa5555555555555, 0x3fb424fbd0ea929b, 0x3fc2000000000000, 0x3fcf1a9fbe76c8b5, 0x3fd544f738e4ab99]),
        (.easeOut,
         [0x3f5c150f891adb9e, 0x3fc48da0db8c9b9b, 0x3fd8336a465131cd, 0x3fdf3a23a6eed3ab, 0x3fe5e898d46dc3ba, 0x3fe9a79eba89b171, 0x3fed02566bba9426, 0x3fef74849c8c501c, 0x3feffffc0aa739b9],
         [0x3f606034f3fd933f, 0x3fc851eb851eb852, 0x3fdc000000000000, 0x3fe1c37824d4cb9f, 0x3fe8000000000000, 0x3feb54cda58a7ed5, 0x3fee000000000000, 0x3fefae147ae147af, 0x3feffffde7210be8],
         [0x3eb0c5891fb7ea50, 0x3f83cc1e098ead67, 0x3fad555555555555, 0x3fb93c8f56b963ff, 0x3fcaaaaaaaaaaaab, 0x3fd368e29d5494d9, 0x3fdb000000000000, 0x3fe224dd2f1a9fbf, 0x3fe54d242e99aca0]),
        (.easeInOut,
         [0x3ec92627ee16da9e, 0x3f9cac083126e97a, 0x3fc4000000000000, 0x3fd0906c7ab8bf0b, 0x3fe0000000000000, 0x3fe58f757da6e84c, 0x3feb000000000000, 0x3fef1a9fbe76c8b4, 0x3feffff9b676047b],
         [0x3ec92627ee16da9e, 0x3f9cac083126e97a, 0x3fc4000000000000, 0x3fd0906c7ab8bf0b, 0x3fe0000000000000, 0x3fe58f757da6e84c, 0x3feb000000000000, 0x3fef1a9fbe76c8b4, 0x3feffff9b676047b],
         [0x3e112bd8f4f6b0d8, 0x3f4f212d77318fc7, 0x3f8c000000000000, 0x3f9f843aac5dfd24, 0x3fb8000000000000, 0x3fc4e115048c4724, 0x3fd0e00000000000, 0x3fd9a92a30553262, 0x3fdfef9db33fcbe5]),
        (.cubicBezier(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1.0),
         [0x3f3a878c5b784411, 0x3fb8449218d3f7ae, 0x3fda25099b7c3a16, 0x3fe26897f8c89488, 0x3fe9ad49de7c0ce3, 0x3fecb4803a395217, 0x3feebc1477a51250, 0x3fefd170ca157161, 0x3feffffee17e8c6f],
         [0x3f3a878c5b784411, 0x3fb8449218d3f7ae, 0x3fda25099b7c3a16, 0x3fe26897f8c89488, 0x3fe9ad49de7c0ce3, 0x3fecb4803a395217, 0x3feebc1477a51250, 0x3fefd170ca157161, 0x3feffffee17e8c6f],
         [0x3e8b0efd8decbfe1, 0x3f6ef5d8f167d1a2, 0x3fa49ca4b20919a3, 0x3fb4d2290196bd4d, 0x3fc95eeada9bb2d9, 0x3fd3219746b63e87, 0x3fdb0066c15d30f5, 0x3fe234ba1b4e3b6e, 0x3fe55e353f9566f8]),
        (.cubicBezier(x1: 0.5, y1: -0.6, x2: 0.5, y2: 1.6),
         [0xbf539cd9be7bc350, 0xbfb67c25ef13951b, 0xbfb1294c409916fc, 0x3fa84674212d82fe, 0x3fe0000000000000, 0x3feb15d41b828c40, 0x3ff11294c4099172, 0x3ff167c25ef13952, 0x3ff004e7366f9ef0],
         [0x3eb663b7b70de257, 0x3f8df2145025ec5e, 0x3fbb1bc6112ec701, 0x3fca020c5bd556d0, 0x3fe0000000000000, 0x3fe7195741dd5ee0, 0x3fec9c873dda271f, 0x3fef8837aebf684e, 0x3feffffd3389091e],
         [0x3dfe8ff71fc9026e, 0x3f3f341b153647af, 0x3f8102ad91e83e4b, 0x3f956040d6869603, 0x3fb4000000000000, 0x3fc3483987948fbf, 0x3fd088156c8f41f3, 0x3fd9a166a05f0cf8, 0x3fdfef9db2a74f7f]),
        (.cubicBezier(x1: 0.9, y1: -1.0, x2: 0.1, y2: 2.0),
         [0xbf5230b08f60d3b1, 0xbfb9ec2f1f9eeea2, 0xbfc97a97edbe476a, 0xbfc9b879a0608f5f, 0x3fe0000000000000, 0x3ff2a7f7bbb844c8, 0x3ff32f52fdb7c8ee, 0x3ff19ec2f1f9eeea, 0x3ff0048c2c23d838],
         [0x3e9ba61007bed017, 0x3f731cebb2080125, 0x3fa317b7b6cd5482, 0x3fb4801f5e5cd791, 0x3fe0000000000000, 0x3fec154da67355f1, 0x3feece8484932ab8, 0x3fefd9c6289beffe, 0x3fefffff22cf7fc3],
         [0x3de2de906482dbe3, 0x3f23baaacd1de846, 0x3f66e5fca40cb096, 0x3f7ea586c3a73786, 0x3fa4ccccccccccd8, 0x3fc0b0eff2c432eb, 0x3fd02dcbf9481b90, 0x3fd99c10eef33df3, 0x3fdfef9db252cb63]),
        (.cubicBezier(x1: 1.0, y1: 0.0, x2: 0.0, y2: 1.0),
         [0x3e9664fe95bacf92, 0x3f6ed0cddd8a2cc1, 0x3f9e7020823daa54, 0x3fb029752c88a194, 0x3fe0000000000000, 0x3fecf1bbcdc66e17, 0x3fef0c7efbee12ad, 0x3fefe12f322275d3, 0x3fefffff4cd80b51],
         [0x3e9664fe95bacf92, 0x3f6ed0cddd8a2cc1, 0x3f9e7020823daa54, 0x3fb029752c88a194, 0x3fe0000000000000, 0x3fecf1bbcdc66e17, 0x3fef0c7efbee12ad, 0x3fefe12f322275d3, 0x3fefffff4cd80b51],
         [0x3dde91459d99ade9, 0x3f1fd98f5f497648, 0x3f6257cf3ca38082, 0x3f7862fa4e30d32c, 0x3fa0000000000000, 0x3fc05c5582652253, 0x3fd024af9e7946fe, 0x3fd99b97328f94c9, 0x3fdfef9db24b9f9a]),
        (.cubicBezier(x1: 0.0, y1: 0.0, x2: 0.0, y2: 0.0),
         [0x3f50624dd2c08312, 0x3fb99999999941d6, 0x3fd0000000000000, 0x3fd54fdf3b645a1e, 0x3fdffffffffffffe, 0x3fe3c6ef37290dd0, 0x3fe8000000000000, 0x3feccccccccccccc, 0x3feff7ced9169c0b],
         [0x3f50624dd2c08312, 0x3fb99999999941d6, 0x3fd0000000000000, 0x3fd54fdf3b645a1e, 0x3fdffffffffffffe, 0x3fe3c6ef37290dd0, 0x3fe8000000000000, 0x3feccccccccccccc, 0x3feff7ced9169c0b],
         [0x3ea0c6f7a05143bf, 0x3f747ae147ad880f, 0x3fa0000000000000, 0x3fac6338b47c73f1, 0x3fbffffffffffffb, 0x3fc87221918f398e, 0x3fd2000000000000, 0x3fd9eb851eb851ea, 0x3fdfef9fcb0c2c22]),
        (.cubicBezier(x1: 0.7, y1: 1.8, x2: 0.3, y2: -0.4),
         [0x3f650f00d88ba8d9, 0x3fcfbf65e6d2a160, 0x3fe235350ab39b3e, 0x3fe64e7b189dfa98, 0x3fe4ccccccccccd0, 0x3fe023e0148470af, 0x3fe2ba274be286e9, 0x3fe9f1d75cac2cda, 0x3fefef9fb21011e1],
         [0x3f5766a37a0245e8, 0x3fc1dc89f138dadf, 0x3fd5290494f05c1d, 0x3fdad416cd7781ec, 0x3fe0000000000000, 0x3fe1422cd0d07aa1, 0x3fe56b7db587d1f3, 0x3feb88dd83b1c94d, 0x3feff44cae42feda],
         [0x3ea7f6d5003576e1, 0x3f7cd1ca5e5f5360, 0x3fa5d6e4e4df34a6, 0x3fb2eae01d54aa09, 0x3fc39999999999a0, 0x3fcb54771aff4e96, 0x3fd2badc9c9be6af, 0x3fda0ce0c3131736, 0x3fdfefa0b107d9aa]),
    ]

    func testSameBitsAsWindows() {
        for (curve, progress, shape, area) in Self.table {
            for (i, x) in Self.xs.enumerated() {
                XCTAssertEqual(curve.progress(x).bitPattern, progress[i], "progress \(curve) at \(x)")
                XCTAssertEqual(curve.rampShape(x).bitPattern, shape[i], "rampShape \(curve) at \(x)")
                XCTAssertEqual(curve.rampArea(x).bitPattern, area[i], "rampArea \(curve) at \(x)")
            }
        }
    }
}
