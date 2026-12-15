import Accelerate
import EditorCore
import Foundation

/// The core's `SpectralTransform` on Accelerate's real FFT (vDSP_fft_zrip), for the noise reduction and noise
/// profiles. Its setup and work memory are made in `init`; `forward` and `inverse` never allocate.
///
/// vDSP's packed format: after the forward transform, `realp[0]` holds the DC bin and `imagp[0]` the Nyquist bin,
/// and every value is twice the plain DFT's; the inverse gives `size` times the signal. Both are undone here so the
/// results match `RadixTwoFFT` exactly in scale.
final class AccelerateFFT: SpectralTransform {
    let size: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let realp: UnsafeMutablePointer<Float>, imagp: UnsafeMutablePointer<Float>

    /// nil when `size` isn't a power of two or the setup can't be made.
    init?(size: Int) {
        guard size >= 4, size & (size - 1) == 0 else { return nil }
        self.size = size
        log2n = vDSP_Length(size.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        self.setup = setup
        realp = .allocate(capacity: size / 2); imagp = .allocate(capacity: size / 2)
        realp.initialize(repeating: 0, count: size / 2); imagp.initialize(repeating: 0, count: size / 2)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        realp.deallocate(); imagp.deallocate()
    }

    func forward(_ input: UnsafePointer<Float>, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        let half = size / 2
        var split = DSPSplitComplex(realp: realp, imagp: imagp)
        input.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half)) }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
        var scale: Float = 0.5
        vDSP_vsmul(realp, 1, &scale, re, 1, vDSP_Length(half))
        vDSP_vsmul(imagp, 1, &scale, im, 1, vDSP_Length(half))
        // Unpacked: Nyquist to its own bin; DC and Nyquist have no imaginary part.
        re[half] = imagp[0] * 0.5
        im[0] = 0
        im[half] = 0
    }

    func inverse(re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>, output: UnsafeMutablePointer<Float>) {
        let half = size / 2
        // Packed again: Nyquist goes where DC's imaginary part was.
        realp.update(from: re, count: half)
        imagp.update(from: im, count: half)
        imagp[0] = re[half]
        var split = DSPSplitComplex(realp: realp, imagp: imagp)
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
        output.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half)) }
        var scale = 1 / Float(size)
        vDSP_vsmul(output, 1, &scale, output, 1, vDSP_Length(size))
    }
}
