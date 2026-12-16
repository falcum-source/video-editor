import AVFoundation
import CoreImage
import CoreVideo
import EditorCore

/// HDR on the graphics chip (HDRKernels.metal, which follows Core/Sources/EditorCore/HDR.swift). The compositor's
/// HDR pipelines draw in linear BT.2020 light, 16-bit floating point, where 1.0 is reference white: SDR clips,
/// titles and graphics land there by Core Image's own colour management (their white is 1.0), HDR clips are decoded
/// here so their highlights go above it. Safe from any thread.
///
/// HLG and PQ are decoded and encoded by the app's kernels rather than by Core Image's colour spaces, so the scale
/// (203 nits at 1.0) is the app's own and doesn't depend on how a system version maps HDR into extended range.
enum HDRRenderer {
    /// Linear BT.2020, extended range: the HDR contexts' working space, and the space the kernels read and write.
    static let linear2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) ?? CGColorSpaceCreateDeviceRGB()

    /// What decoders hand the compositor when it takes HDR sources: 10-bit for HDR files, 8-bit for the rest.
    static let sourceFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ]
    /// What an HDR pipeline draws into: 16-bit floating point RGBA, holding HLG or PQ values (encoded by `encode`).
    /// The export's reader turns it into 10-bit 4:2:0 for the encoder (`ExportFormats.readerPixelFormat`).
    static let renderFormat: OSType = kCVPixelFormatType_64RGBAHalf

    /// HLG or PQ when a decoded frame says it is one (its Core Video attachments), nil for SDR or no say.
    static func transfer(of buffer: CVPixelBuffer) -> TransferFunction? {
        guard let value = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String else { return nil }
        let transfer = MediaColorInfo.detect(transferFunction: value, primaries: nil).transfer
        return transfer == .sdr ? nil : transfer
    }

    /// A decoded frame as a picture in the context's working space. `transfer` HLG or PQ (`transfer(of:)`): decoded
    /// by the app's kernel (1.0 reference white, highlights above); nil: left to Core Image's colour management.
    static func sourceImage(_ buffer: CVPixelBuffer, transfer: TransferFunction?) -> CIImage {
        guard let transfer, transfer != .sdr, let kernel = decodeKernel else {
            return CIImage(cvPixelBuffer: buffer)
        }
        // No colour space: the HLG / PQ values as they are (Core Image still turns 4:2:0 into RGB by the frame's
        // matrix), for the kernel to decode.
        let raw = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        let tag = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) as? String
        let primaries: NSNumber
        if tag == (kCVImageBufferColorPrimaries_P3_D65 as String) { primaries = 1 }
        else if tag == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String) { primaries = 2 }
        else { primaries = 0 }   // BT.2020, including untagged HDR
        guard let linear = kernel.apply(extent: raw.extent, arguments: [raw, code(transfer), primaries]) else {
            return CIImage(cvPixelBuffer: buffer)
        }
        return linear
    }

    /// An HDR clip's picture brought down to SDR (0…1) by its method (`HDRToneMapping.curve`).
    static func toneMap(_ image: CIImage, _ method: HDRToneMapping) -> CIImage {
        guard let kernel = toneMapKernel else { return image }
        let extent = image.extent
        // Both HDR contexts already work in linear BT.2020. Preserve values above white.
        return kernel.apply(extent: extent, arguments: [image, NSNumber(value: method.drawn.knee)]) ?? image
    }

    /// The finished frame as HLG or PQ values, to render with no colour space (`CIRenderDestination.colorSpace`
    /// nil) into an HDR pipeline's buffer.
    static func encode(_ image: CIImage, _ transfer: TransferFunction) -> CIImage {
        guard transfer != .sdr, let kernel = encodeKernel else { return image }
        return kernel.apply(extent: image.extent, arguments: [image, code(transfer)]) ?? image
    }

    /// Grading in an HDR project (`HDRMath.gradeKeepingHighlights`): `grade` gets the picture up to reference
    /// white, and what was above white is added back to its result. Both in the working space (linear).
    static func gradeKeepingHighlights(_ image: CIImage, showingMask: Bool = false, _ grade: (CIImage) -> CIImage) -> CIImage {
        guard let clamp = clampKernel, let carry = carryKernel,
              let base = clamp.apply(extent: image.extent, arguments: [image]) else { return grade(image) }
        let graded = grade(base)
        // A selection preview replaces the picture. Restoring source highlights
        // here would reveal coloured details even in a black-and-white mask.
        if showingMask { return graded }
        return carry.apply(extent: graded.extent, arguments: [graded, image]) ?? graded
    }

    /// Says on a drawn frame what it is (BT.2020, HLG or PQ), for the player, the scopes and the export's
    /// conversion to 4:2:0.
    static func tag(_ buffer: CVPixelBuffer, _ transfer: TransferFunction) {
        let function: CFString
        switch transfer {
        case .hlg: function = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        case .pq: function = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case .sdr: return
        }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, function, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
    }

    /// The video composition's colour properties for a pipeline: what the finished frames are.
    static func compositionColor(_ pipeline: ColorPipeline) -> (primaries: String, transfer: String, matrix: String) {
        switch pipeline {
        case .hdr(.hlg):
            return (AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunction_ITU_R_2100_HLG, AVVideoYCbCrMatrix_ITU_R_2020)
        case .hdr(.pq):
            return (AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunction_SMPTE_ST_2084_PQ, AVVideoYCbCrMatrix_ITU_R_2020)
        default:
            return (AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrix_ITU_R_709_2)
        }
    }

    private static func code(_ transfer: TransferFunction) -> NSNumber { NSNumber(value: transfer == .pq ? 2.0 : 1.0) }

    // MARK: Kernels

    private static let decodeKernel: CIColorKernel? = EffectRenderer.kernel("hdrDecode") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let encodeKernel: CIColorKernel? = EffectRenderer.kernel("hdrEncode") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let toneMapKernel: CIColorKernel? = EffectRenderer.kernel("hdrToneMap") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let clampKernel: CIColorKernel? = EffectRenderer.kernel("hdrClampToWhite") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let carryKernel: CIColorKernel? = EffectRenderer.kernel("hdrCarryHighlights") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
}
