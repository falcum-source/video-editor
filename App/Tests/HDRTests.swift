import AVFoundation
import CoreImage
import EditorCore
import VideoToolbox
import XCTest
@testable import Editor

/// HDR in the engine: which compositor draws which pipeline, the export's and render cache's writer settings, and
/// the kernels against the core's reference maths (HDR.swift).
final class HDRTests: XCTestCase {
    func testEachPipelineHasItsCompositor() {
        XCTAssertTrue(Compositor.compositorClass(for: .sdr) == Compositor.self)
        XCTAssertTrue(Compositor.compositorClass(for: .sdrToneMapped) == ToneMappingCompositor.self)
        XCTAssertTrue(Compositor.compositorClass(for: .hdr(.hlg)) == HLGCompositor.self)
        XCTAssertTrue(Compositor.compositorClass(for: .hdr(.pq)) == PQCompositor.self)

        // SDR stays as it was: 8-bit sources in Rec. 709, BGRA out.
        let sdr = Compositor()
        XCTAssertFalse(sdr.supportsWideColorSourceFrames)
        XCTAssertFalse(sdr.supportsHDRSourceFrames)
        XCTAssertEqual(sdr.requiredPixelBufferAttributesForRenderContext[kCVPixelBufferPixelFormatTypeKey as String] as? OSType,
                       kCVPixelFormatType_32BGRA)
        // Tone mapped: HDR sources as recorded, still BGRA out.
        let mapped = ToneMappingCompositor()
        XCTAssertTrue(mapped.supportsHDRSourceFrames)
        XCTAssertEqual(mapped.requiredPixelBufferAttributesForRenderContext[kCVPixelBufferPixelFormatTypeKey as String] as? OSType,
                       kCVPixelFormatType_32BGRA)
        // HDR: 16-bit floating point out, 10-bit sources taken.
        let hlg = HLGCompositor()
        XCTAssertTrue(hlg.supportsWideColorSourceFrames)
        XCTAssertEqual(hlg.requiredPixelBufferAttributesForRenderContext[kCVPixelBufferPixelFormatTypeKey as String] as? OSType,
                       kCVPixelFormatType_64RGBAHalf)
        let formats = hlg.sourcePixelBufferAttributes?[kCVPixelBufferPixelFormatTypeKey as String] as? [OSType]
        XCTAssertEqual(formats?.contains(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange), true)
    }

    private func resolved(_ codec: ExportCodec, _ range: ExportDynamicRange, project hdr: ProjectDynamicRange) throws -> ResolvedExport {
        var p = Project(name: "HDR")
        let item = MediaItem(name: "a", kind: .video, fileName: "a.mov", duration: Time(seconds: 4), width: 1920,
                             height: 1080, frameRate: .fps30)
        p.media = [item]
        _ = try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: .zero)
        p.setDynamicRange(hdr)
        return try ExportSettings(codec: codec, dynamicRange: range).resolved(for: p)
    }

    func testHDRExportIsHEVCMain10TaggedBT2020() throws {
        let export = try resolved(.hevc, .project, project: .hlg)
        let settings = ExportFormats.videoSettings(export)
        let color = try XCTUnwrap(settings[AVVideoColorPropertiesKey] as? [String: Any])
        XCTAssertEqual(color[AVVideoColorPrimariesKey] as? String, AVVideoColorPrimaries_ITU_R_2020)
        XCTAssertEqual(color[AVVideoTransferFunctionKey] as? String, AVVideoTransferFunction_ITU_R_2100_HLG)
        XCTAssertEqual(color[AVVideoYCbCrMatrixKey] as? String, AVVideoYCbCrMatrix_ITU_R_2020)
        let compression = try XCTUnwrap(settings[AVVideoCompressionPropertiesKey] as? [String: Any])
        XCTAssertEqual(compression[AVVideoProfileLevelKey] as? String, kVTProfileLevel_HEVC_Main10_AutoLevel as String)
        XCTAssertEqual(ExportFormats.readerPixelFormat(export), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)

        let pq = try resolved(.hevc, .pq, project: .hlg)
        let pqColor = try XCTUnwrap(ExportFormats.videoSettings(pq)[AVVideoColorPropertiesKey] as? [String: Any])
        XCTAssertEqual(pqColor[AVVideoTransferFunctionKey] as? String, AVVideoTransferFunction_SMPTE_ST_2084_PQ)

        // A writer takes them (where the device has an HEVC encoder).
        if ExportCapabilities.supports(.hevc) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("hdr-\(UUID().uuidString).mov")
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            XCTAssertTrue(writer.canApply(outputSettings: ExportFormats.videoSettings(export), forMediaType: .video))
        }
    }

    func testSDRExportsStayAsTheyWere() throws {
        for export in [try resolved(.h264, .project, project: .hlg), try resolved(.hevc, .sdr, project: .hlg),
                       try resolved(.hevc, .project, project: .sdr)] {
            XCTAssertEqual(export.dynamicRange, .sdr)
            let settings = ExportFormats.videoSettings(export)
            let color = try XCTUnwrap(settings[AVVideoColorPropertiesKey] as? [String: Any])
            XCTAssertEqual(color[AVVideoTransferFunctionKey] as? String, AVVideoTransferFunction_ITU_R_709_2)
            XCTAssertEqual(ExportFormats.readerPixelFormat(export), kCVPixelFormatType_32BGRA)
        }
    }

    func testRenderCacheUnitsOfAnHDRProjectAreHDR() throws {
        for transfer in [TransferFunction.hlg, .pq] {
            XCTAssertNil(RenderUnitJob.videoSettings(width: 640, height: 360, frameRate: .fps30,
                                                      hevc: false, color: .hdr(transfer)))
        }
        let settings = try XCTUnwrap(RenderUnitJob.videoSettings(width: 640, height: 360, frameRate: .fps30,
                                                                  hevc: true, color: .hdr(.hlg)))
        let color = try XCTUnwrap(settings[AVVideoColorPropertiesKey] as? [String: Any])
        XCTAssertEqual(color[AVVideoTransferFunctionKey] as? String, AVVideoTransferFunction_ITU_R_2100_HLG)
        let fallback = try XCTUnwrap(RenderUnitJob.videoSettings(width: 640, height: 360, frameRate: .fps30,
                                                                  hevc: false, color: .sdrToneMapped))
        XCTAssertEqual(fallback[AVVideoCodecKey] as? AVVideoCodecType, AVVideoCodecType.h264)
        let sdr = try XCTUnwrap(RenderUnitJob.videoSettings(width: 640, height: 360, frameRate: .fps30, hevc: true))
        let sdrColor = try XCTUnwrap(sdr[AVVideoColorPropertiesKey] as? [String: Any])
        XCTAssertEqual(sdrColor[AVVideoTransferFunctionKey] as? String, AVVideoTransferFunction_ITU_R_709_2)
    }

    func testOnlyMissingVideoEncoderBlocksFurtherPreviewWrites() {
        func av(_ code: AVError.Code) -> NSError {
            NSError(domain: AVFoundationErrorDomain, code: code.rawValue)
        }
        typealias Failure = ExportRenderer.Failure
        XCTAssertTrue(RenderUnitJob.missingEncoder(Failure.writing(av(.encoderNotFound))))
        XCTAssertFalse(RenderUnitJob.missingEncoder(Failure.reading(av(.encoderNotFound))))
        XCTAssertFalse(RenderUnitJob.missingEncoder(Failure.cannotAdd(.video)))
        XCTAssertFalse(RenderUnitJob.missingEncoder(Failure.writing(av(.encoderTemporarilyUnavailable))))
        XCTAssertFalse(RenderUnitJob.missingEncoder(Failure.writing(av(.diskFull))))
        XCTAssertFalse(RenderUnitJob.missingEncoder(CancellationError()))
    }

    /// The kernels give what the core's reference maths gives (one pixel through Core Image, in floating point).
    func testKernelsMatchTheReference() throws {
        let context = CIContext(options: [.workingColorSpace: HDRRenderer.linear2020,
                                          .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue)])
        func pixel(_ image: CIImage) -> [Float] {
            var out = [Float](repeating: 0, count: 4)
            context.render(image, toBitmap: &out, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBAf, colorSpace: nil)
            return out
        }
        func linear(_ r: Double, _ g: Double, _ b: Double) -> CIImage {
            CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1, colorSpace: HDRRenderer.linear2020)!)
                .cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        // Reference white encodes to 75% HLG.
        let white = pixel(HDRRenderer.encode(linear(1, 1, 1), .hlg))
        XCTAssertEqual(Double(white[0]), 0.75, accuracy: 0.005)
        let pqWhite = pixel(HDRRenderer.encode(linear(1, 1, 1), .pq))
        XCTAssertEqual(Double(pqWhite[1]), HDRMath.pqEncode(nits: 203), accuracy: 0.005)
        // Tone mapping: as the reference curve.
        let mapped = pixel(HDRRenderer.toneMap(linear(2, 1, 0.5), .natural))
        let expected = HDRToneMapping.natural.map((2, 1, 0.5))
        XCTAssertEqual(Double(mapped[0]), expected.0, accuracy: 0.01)
        XCTAssertEqual(Double(mapped[1]), expected.1, accuracy: 0.01)
        // Grading keeps highlights: an inverting grade leaves 3.0 as 0 + 2.
        let graded = pixel(HDRRenderer.gradeKeepingHighlights(linear(3, 0.25, 0.25)) {
            $0.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0)])
        })
        XCTAssertEqual(Double(graded[0]), 2, accuracy: 0.02)
        XCTAssertEqual(Double(graded[1]), 0.25, accuracy: 0.01)

        var selection = HSLSecondary(hue: 120)
        selection.showMask = true
        selection.maskPreview = .whiteOnBlack
        var adjustment = ColorAdjustment()
        var turn = HSLSecondary(hue: 0)
        turn.hueShift = 120
        adjustment.grade.secondaries = [turn, selection]
        let highlight = linear(3, 0, 0)
        let mask = pixel(ColorGradeRenderer.apply(highlight, adjustment, sourceTime: .zero, keepHighlights: true))
        XCTAssertEqual(mask[0], mask[1], accuracy: 0.01)
        XCTAssertEqual(mask[0], mask[2], accuracy: 0.01)
        XCTAssertLessThanOrEqual(mask[0], 1.01)
        adjustment.grade.off = [.secondary]
        let bypass = pixel(ColorGradeRenderer.apply(highlight, adjustment, sourceTime: .zero, keepHighlights: true))
        XCTAssertEqual(bypass[0], 3, accuracy: 0.01)
    }
}
