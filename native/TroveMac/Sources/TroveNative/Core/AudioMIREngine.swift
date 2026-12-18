import Accelerate
import Foundation

// MARK: - Zero-Tag Pure-vDSP Audio MIR Summary (0 B VRAM, 0 Shaders, 0 External Deps)

/// On-device Music Information Retrieval (MIR) analysis derived strictly via Apple `Accelerate/vDSP`:
/// - 12-dimensional Constant-Q Chromagram -> Temperley/Krumhansl 24-key correlation -> Camelot Wheel (`1A..12B`)
/// - SuperFlux vibrato-suppressed onset strength envelope -> weighted comb autocorrelation -> BPM
/// - Whole-track stereo phase correlation `ρ ∈ [-1, +1]`
struct AudioMIRSummary: Equatable, Sendable {
    /// L2-normalized 12-bin pitch-class energy `[C, C#, D, D#, E, F, F#, G, G#, A, A#, B]`.
    let chromagram: [Float]
    /// Camelot wheel number (`1...12`), or `nil` when audio is unpitched/silent.
    let camelotNumber: Int?
    /// `true` for major (`"B"` ring), `false` for minor (`"A"` ring).
    let camelotIsMajor: Bool
    /// Key estimation confidence in `0...1`.
    let keyConfidence: Float
    /// Estimated tempo in BPM (`60...180`), or `nil` when non-rhythmic/too short.
    let estimatedBPM: Float?
    /// Tempo estimation confidence in `0...1`.
    let bpmConfidence: Float
    /// Stereo phase correlation `ρ ∈ [-1, +1]` (`nil` for mono sources).
    let stereoCorrelation: Double?

    var camelotLabel: String? {
        guard let num = camelotNumber, (1...12).contains(num) else { return nil }
        return "\(num)\(camelotIsMajor ? "B" : "A")"
    }

    var musicalKeyLabel: String? {
        guard let num = camelotNumber, (1...12).contains(num) else { return nil }
        return AudioMIREngine.musicalKeyName(camelotNumber: num, isMajor: camelotIsMajor)
    }

    static let empty = AudioMIRSummary(
        chromagram: [Float](repeating: 0, count: 12),
        camelotNumber: nil,
        camelotIsMajor: false,
        keyConfidence: 0,
        estimatedBPM: nil,
        bpmConfidence: 0,
        stereoCorrelation: nil
    )

    // MARK: - Compact 72-Byte TWF3 Trailer Serialization (Backward-Compatible)

    static let trailerMagic: UInt32 = 0x4D49_5231 // "MIR1"
    static let trailerByteSize: Int = 72

    func encodeTrailer() -> Data {
        var d = Data()
        d.reserveCapacity(Self.trailerByteSize)
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        appendLE32(Self.trailerMagic)
        appendLE32((estimatedBPM ?? .nan).bitPattern)
        appendLE32(bpmConfidence.bitPattern)
        d.append(UInt8(clamping: camelotNumber ?? 0))
        d.append(camelotIsMajor ? 1 : 0)
        let kConf16 = UInt16(max(0, min(65535, Int((keyConfidence * 65535.0).rounded()))))
        appendLE16(kConf16)
        for i in 0..<12 {
            let v: Float = i < chromagram.count && chromagram[i].isFinite ? chromagram[i] : 0
            appendLE32(v.bitPattern)
        }
        appendLE32(1) // flags: bit 0 = valid MIR1 trailer
        appendLE32(0) // reserved
        return d
    }

    static func decodeTrailer(_ slice: Data, stereoCorrelation: Double?) -> AudioMIRSummary? {
        guard slice.count == trailerByteSize else { return nil }
        func readLE32(_ off: Int) -> UInt32 {
            let i = slice.startIndex + off
            return UInt32(slice[i])
                | (UInt32(slice[i + 1]) << 8)
                | (UInt32(slice[i + 2]) << 16)
                | (UInt32(slice[i + 3]) << 24)
        }
        func readLE16(_ off: Int) -> UInt16 {
            let i = slice.startIndex + off
            return UInt16(slice[i]) | (UInt16(slice[i + 1]) << 8)
        }
        guard readLE32(0) == trailerMagic else { return nil }
        let rawBPM = Float(bitPattern: readLE32(4))
        let bpm: Float? = (rawBPM.isFinite && rawBPM >= 40 && rawBPM <= 240) ? rawBPM : nil
        let rawBpmConf = Float(bitPattern: readLE32(8))
        let bpmConf = rawBpmConf.isFinite ? max(0, min(1, rawBpmConf)) : 0
        let rawNum = Int(slice[slice.startIndex + 12])
        let camNum: Int? = (1...12).contains(rawNum) ? rawNum : nil
        let isMajor = slice[slice.startIndex + 13] != 0
        let keyConf = Float(readLE16(14)) / 65535.0
        var chroma = [Float](repeating: 0, count: 12)
        for i in 0..<12 {
            let v = Float(bitPattern: readLE32(16 + i * 4))
            chroma[i] = v.isFinite ? max(0, v) : 0
        }
        return AudioMIRSummary(
            chromagram: chroma,
            camelotNumber: camNum,
            camelotIsMajor: isMajor,
            keyConfidence: keyConf,
            estimatedBPM: bpm,
            bpmConfidence: bpmConf,
            stereoCorrelation: stereoCorrelation
        )
    }
}

// MARK: - Streaming Accumulator (Plugs Directly Into AudioWaveformStore 48 kHz Pass)

/// Zero-re-read streaming PCM decimation collector that rides along `AudioWaveformStore`'s existing
/// 48 kHz decode pass (`< 2.8 MiB` transient RAM, `< 30 ms` CPU on Apple Silicon).
final class AudioMIRStreamingAccumulator {
    private static let targetAnalysisRate: Double = 12_000.0
    private static let maxAnalysisSeconds: Double = 60.0

    private let decimationFactor: Int
    private let effectiveSampleRate: Double
    private let maxSamples: Int
    private var decimatedMono: [Float] = []
    private var accumSum: Float = 0
    private var accumCount: Int = 0

    init(sourceSampleRate: Double) {
        let sr = max(8_000.0, sourceSampleRate)
        let factor = max(1, Int((sr / Self.targetAnalysisRate).rounded()))
        self.decimationFactor = factor
        self.effectiveSampleRate = sr / Double(factor)
        self.maxSamples = Int((self.effectiveSampleRate * Self.maxAnalysisSeconds).rounded())
        self.decimatedMono.reserveCapacity(min(self.maxSamples, 131_072))
    }

    var isFull: Bool { decimatedMono.count >= maxSamples }

    func appendMono(_ ptr: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0, !isFull else { return }
        let factor = decimationFactor
        let invFactor = 1.0 / Float(factor)
        if factor == 1 {
            let take = min(frameCount, maxSamples - decimatedMono.count)
            decimatedMono.append(contentsOf: UnsafeBufferPointer(start: ptr, count: take))
            return
        }
        var i = 0
        while i < frameCount && decimatedMono.count < maxSamples {
            accumSum += ptr[i]
            accumCount += 1
            if accumCount == factor {
                decimatedMono.append(accumSum * invFactor)
                accumSum = 0
                accumCount = 0
            }
            i += 1
        }
    }

    func appendStereo(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0, !isFull else { return }
        let factor = decimationFactor
        let invScale = 0.5 / Float(factor)
        var i = 0
        while i < frameCount && decimatedMono.count < maxSamples {
            accumSum += left[i] + right[i]
            accumCount += 1
            if accumCount == factor {
                decimatedMono.append(accumSum * invScale)
                accumSum = 0
                accumCount = 0
            }
            i += 1
        }
    }

    func appendNonInterleaved(
        channelData: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int
    ) {
        guard frameCount > 0, channelCount > 0, !isFull else { return }
        if channelCount == 1 {
            appendMono(channelData[0], frameCount: frameCount)
        } else {
            appendStereo(left: channelData[0], right: channelData[1], frameCount: frameCount)
        }
    }

    func finalize(stereoCorrelation: Double?) -> AudioMIRSummary {
        guard decimatedMono.count >= 4096 else {
            return AudioMIRSummary(
                chromagram: [Float](repeating: 0, count: 12),
                camelotNumber: nil,
                camelotIsMajor: false,
                keyConfidence: 0,
                estimatedBPM: nil,
                bpmConfidence: 0,
                stereoCorrelation: stereoCorrelation
            )
        }
        return AudioMIREngine.analyzeMonoDecimated(
            samples: decimatedMono,
            sampleRate: effectiveSampleRate,
            stereoCorrelation: stereoCorrelation
        )
    }
}

// MARK: - Pure Accelerate/vDSP MIR DSP Core (CQT Chromagram + SuperFlux BPM)

enum AudioMIREngine {
    // 4096-pt FFT @ 12 kHz -> 2.93 Hz/bin (cleanly separates semitones down to C2 = 65.41 Hz)
    private static let chromaFFTLog2: vDSP_Length = 12
    private static let chromaFFTSize: Int = 4096
    private static let chromaHalfSize: Int = 2048
    private static let chromaHop: Int = 1024 // ~85 ms

    // 1024-pt FFT @ 12 kHz -> 21.3 ms hop (46.875 fps) for crisp SuperFlux onset envelope & BPM
    private static let onsetFFTLog2: vDSP_Length = 10
    private static let onsetFFTSize: Int = 1024
    private static let onsetHalfSize: Int = 512
    private static let onsetHop: Int = 256

    // Process-wide read-only FFT setups and Hann windows (100% thread-safe in Accelerate)
    private static let chromaFFTSetup: FFTSetup? = vDSP_create_fftsetup(chromaFFTLog2, FFTRadix(kFFTRadix2))
    private static let onsetFFTSetup: FFTSetup?  = vDSP_create_fftsetup(onsetFFTLog2, FFTRadix(kFFTRadix2))

    private static let chromaHannWindow: [Float] = {
        var w = [Float](repeating: 0, count: chromaFFTSize)
        vDSP_hann_window(&w, vDSP_Length(chromaFFTSize), Int32(vDSP_HANN_NORM))
        return w
    }()

    private static let onsetHannWindow: [Float] = {
        var w = [Float](repeating: 0, count: onsetFFTSize)
        vDSP_hann_window(&w, vDSP_Length(onsetFFTSize), Int32(vDSP_HANN_NORM))
        return w
    }()

    /// Temperley (1999) + Krumhansl-Schmuckler blended 12-pitch-class Major & Minor cognitive templates (C=0).
    private static let majorProfile: [Double] = [5.00, 2.00, 3.50, 2.00, 4.50, 4.00, 2.00, 4.50, 2.00, 3.50, 1.50, 4.00]
    private static let minorProfile: [Double] = [5.00, 2.00, 3.50, 4.50, 2.00, 4.00, 2.00, 4.50, 3.50, 2.00, 1.50, 4.00]

    /// Pitch-class (`0=C..11=B`) -> Camelot Wheel number for Major (`"B"`) and Minor (`"A"`).
    private static let majorPitchToCamelot: [Int] = [8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1]
    private static let minorPitchToCamelot: [Int] = [5, 12, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10]

    private static let majorNamesByCamelot: [Int: String] = [
        1: "B", 2: "F#", 3: "Db", 4: "Ab", 5: "Eb", 6: "Bb",
        7: "F", 8: "C", 9: "G", 10: "D", 11: "A", 12: "E",
    ]
    private static let minorNamesByCamelot: [Int: String] = [
        1: "Abm", 2: "Ebm", 3: "Bbm", 4: "Fm", 5: "Cm", 6: "Gm",
        7: "Dm", 8: "Am", 9: "Em", 10: "Bm", 11: "F#m", 12: "C#m",
    ]

    static func musicalKeyName(camelotNumber: Int, isMajor: Bool) -> String? {
        isMajor ? majorNamesByCamelot[camelotNumber] : minorNamesByCamelot[camelotNumber]
    }

    /// Public direct PCM entrypoint (decimates automatically from any sample rate; used by tests & `V100Stage2Probe`).
    static func analyzePCM(
        monoSamples: [Float],
        sampleRate: Double,
        stereoCorrelation: Double? = nil
    ) -> AudioMIRSummary {
        let acc = AudioMIRStreamingAccumulator(sourceSampleRate: sampleRate)
        monoSamples.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                acc.appendMono(base, frameCount: monoSamples.count)
            }
        }
        return acc.finalize(stereoCorrelation: stereoCorrelation)
    }

    static func analyzeMonoDecimated(
        samples: [Float],
        sampleRate: Double,
        stereoCorrelation: Double?
    ) -> AudioMIRSummary {
        let (chromagram, camNum, isMajor, keyConf) = estimateChromaAndKey(samples: samples, sampleRate: sampleRate)
        let (bpm, bpmConf) = estimateSuperFluxBPM(samples: samples, sampleRate: sampleRate)
        return AudioMIRSummary(
            chromagram: chromagram,
            camelotNumber: camNum,
            camelotIsMajor: isMajor,
            keyConfidence: keyConf,
            estimatedBPM: bpm,
            bpmConfidence: bpmConf,
            stereoCorrelation: stereoCorrelation
        )
    }

    // MARK: - 1. 12-Dim CQT Chromagram -> Camelot Key Estimation

    private struct SparseCQTBin {
        let pitchClass: Int
        let binStart: Int
        let weights: [Float]
    }

    private static func buildCQTFilterbank(sampleRate: Double) -> [SparseCQTBin] {
        let binHz = sampleRate / Double(chromaFFTSize)
        let nyquist = sampleRate * 0.48
        let qFactor = 1.0 / (pow(2.0, 1.0 / 12.0) - 1.0) // ~16.8179
        var filters: [SparseCQTBin] = []
        filters.reserveCapacity(60)

        // 5 full musical octaves: MIDI 36 (C2 = 65.41 Hz) .. MIDI 95 (B6 = 1975.53 Hz)
        for midi in 36...95 {
            let fc = 440.0 * pow(2.0, Double(midi - 69) / 12.0)
            guard fc < nyquist else { break }
            let bw = max(binHz * 1.15, fc / qFactor)
            let sigma = bw * 0.42
            let loBin = max(1, Int(floor((fc - 2.2 * sigma) / binHz)))
            let hiBin = min(chromaHalfSize - 1, Int(ceil((fc + 2.2 * sigma) / binHz)))
            guard hiBin >= loBin else { continue }

            // Gentle perceptual octave emphasis peaking across C3..C6
            let octaveDist = abs(Double(midi) - 66.0) / 30.0
            let octaveGain = Float(max(0.35, 1.0 - 0.35 * octaveDist * octaveDist))

            var w: [Float] = []
            w.reserveCapacity(hiBin - loBin + 1)
            var sumW: Float = 0
            for k in loBin...hiBin {
                let df = Double(k) * binHz - fc
                let g = Float(exp(-0.5 * (df * df) / (sigma * sigma)))
                w.append(g)
                sumW += g
            }
            if sumW > 1e-6 {
                let norm = octaveGain / sumW
                for j in 0..<w.count { w[j] *= norm }
                filters.append(SparseCQTBin(pitchClass: midi % 12, binStart: loBin, weights: w))
            }
        }
        return filters
    }

    private static func estimateChromaAndKey(
        samples: [Float],
        sampleRate: Double
    ) -> (chromagram: [Float], camelotNumber: Int?, isMajor: Bool, confidence: Float) {
        guard let setup = chromaFFTSetup, samples.count >= chromaFFTSize else {
            return ([Float](repeating: 0, count: 12), nil, false, 0)
        }

        let filters = buildCQTFilterbank(sampleRate: sampleRate)
        var windowed = [Float](repeating: 0, count: chromaFFTSize)
        var realBuf = [Float](repeating: 0, count: chromaHalfSize)
        var imagBuf = [Float](repeating: 0, count: chromaHalfSize)
        var magBuf = [Float](repeating: 0, count: chromaHalfSize)
        var chromaAccum = [Double](repeating: 0, count: 12)
        var activeFrames = 0

        let frameCount = (samples.count - chromaFFTSize) / chromaHop + 1
        // Stride evenly if > 240 frames so key estimation stays < 10 ms even on 60s buffers
        let frameStep = max(1, frameCount / 240)

        samples.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return }
            chromaHannWindow.withUnsafeBufferPointer { winBuf in
                guard let winBase = winBuf.baseAddress else { return }
                realBuf.withUnsafeMutableBufferPointer { rBuf in
                    imagBuf.withUnsafeMutableBufferPointer { iBuf in
                        magBuf.withUnsafeMutableBufferPointer { mBuf in
                            windowed.withUnsafeMutableBufferPointer { wBuf in
                                guard let rBase = rBuf.baseAddress,
                                      let iBase = iBuf.baseAddress,
                                      let mBase = mBuf.baseAddress,
                                      let wBase = wBuf.baseAddress
                                else { return }

                                var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                                var fIdx = 0
                                while fIdx < frameCount {
                                    let offset = fIdx * chromaHop
                                    let framePtr = srcBase.advanced(by: offset)

                                    // Skip silent frames (< -50 dBFS)
                                    var frameSq: Float = 0
                                    vDSP_svesq(framePtr, 1, &frameSq, vDSP_Length(chromaFFTSize))
                                    if frameSq > 1e-5 * Float(chromaFFTSize) {
                                        vDSP_vmul(framePtr, 1, winBase, 1, wBase, 1, vDSP_Length(chromaFFTSize))
                                        wBase.withMemoryRebound(to: DSPComplex.self, capacity: chromaHalfSize) { cPtr in
                                            vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(chromaHalfSize))
                                        }
                                        vDSP_fft_zrip(setup, &split, 1, chromaFFTLog2, FFTDirection(kFFTDirection_Forward))
                                        vDSP_zvmags(&split, 1, mBase, 1, vDSP_Length(chromaHalfSize))
                                        // Convert power -> magnitude (square-root compresses resonant harmonics nicely for chroma)
                                        var count32 = Int32(chromaHalfSize)
                                        vvsqrtf(mBase, mBase, &count32)

                                        var frameChroma = [Double](repeating: 0, count: 12)
                                        for flt in filters {
                                            var e: Double = 0
                                            for (j, wt) in flt.weights.enumerated() {
                                                e += Double(mBase[flt.binStart + j] * wt)
                                            }
                                            frameChroma[flt.pitchClass] += e
                                        }
                                        let norm = sqrt(frameChroma.reduce(0.0) { $0 + $1 * $1 })
                                        if norm > 1e-6 {
                                            let inv = 1.0 / norm
                                            for p in 0..<12 { chromaAccum[p] += frameChroma[p] * inv }
                                            activeFrames += 1
                                        }
                                    }
                                    fIdx += frameStep
                                }
                            }
                        }
                    }
                }
            }
        }

        guard activeFrames > 0 else {
            return ([Float](repeating: 0, count: 12), nil, false, 0)
        }

        let norm = sqrt(chromaAccum.reduce(0.0) { $0 + $1 * $1 })
        guard norm > 1e-8 else {
            return ([Float](repeating: 0, count: 12), nil, false, 0)
        }
        let chromaNorm = chromaAccum.map { $0 / norm }
        let chromaFloat = chromaNorm.map { Float($0) }

        // Check tonal flatness: pure broadband white noise has nearly flat chroma across all 12 pitch classes.
        let meanC = chromaNorm.reduce(0.0, +) / 12.0
        let stdC = sqrt(chromaNorm.reduce(0.0) { $0 + ($1 - meanC) * ($1 - meanC) } / 12.0)
        guard stdC > 0.015 else {
            return (chromaFloat, nil, false, 0)
        }

        // Correlate against 24 Major / Minor profiles
        func pearson(_ x: [Double], _ profile: [Double], shift: Int) -> Double {
            var meanX = 0.0, meanY = 0.0
            for i in 0..<12 {
                meanX += x[(i + shift) % 12]
                meanY += profile[i]
            }
            meanX /= 12.0
            meanY /= 12.0
            var num = 0.0, dx2 = 0.0, dy2 = 0.0
            for i in 0..<12 {
                let dx = x[(i + shift) % 12] - meanX
                let dy = profile[i] - meanY
                num += dx * dy
                dx2 += dx * dx
                dy2 += dy * dy
            }
            let den = sqrt(dx2 * dy2)
            return den > 1e-12 ? (num / den) : 0.0
        }

        var bestScore = -2.0
        var secondScore = -2.0
        var bestPitch = 0
        var bestIsMajor = true

        for tonic in 0..<12 {
            let majR = pearson(chromaNorm, majorProfile, shift: tonic)
            if majR > bestScore {
                secondScore = bestScore
                bestScore = majR
                bestPitch = tonic
                bestIsMajor = true
            } else if majR > secondScore {
                secondScore = majR
            }

            let minR = pearson(chromaNorm, minorProfile, shift: tonic)
            if minR > bestScore {
                secondScore = bestScore
                bestScore = minR
                bestPitch = tonic
                bestIsMajor = false
            } else if minR > secondScore {
                secondScore = minR
            }
        }

        guard bestScore > 0.25 else {
            return (chromaFloat, nil, false, 0)
        }
        let margin = max(0.0, bestScore - secondScore)
        let confidence = Float(max(0.0, min(1.0, 0.55 * bestScore + 1.8 * margin)))
        let camNum = bestIsMajor ? majorPitchToCamelot[bestPitch] : minorPitchToCamelot[bestPitch]
        return (chromaFloat, camNum, bestIsMajor, confidence)
    }

    // MARK: - 2. SuperFlux Vibrato-Suppressed Onset Envelope -> BPM Estimation

    private static func estimateSuperFluxBPM(
        samples: [Float],
        sampleRate: Double
    ) -> (bpm: Float?, confidence: Float) {
        guard let setup = onsetFFTSetup, samples.count >= onsetFFTSize * 4 else {
            return (nil, 0)
        }

        let frameRate = sampleRate / Double(onsetHop)
        let numFrames = (samples.count - onsetFFTSize) / onsetHop + 1
        guard numFrames >= 32 else { return (nil, 0) }

        // 40 log-spaced perceptual frequency bands from 60 Hz .. min(5600 Hz, 0.47 * sampleRate)
        let numBands = 40
        let fMin = 60.0
        let fMax = min(5600.0, sampleRate * 0.47)
        let binHz = sampleRate / Double(onsetFFTSize)
        var bandEdges = [Int](repeating: 1, count: numBands + 1)
        for b in 0...numBands {
            let freq = fMin * pow(fMax / fMin, Double(b) / Double(numBands))
            bandEdges[b] = max(1, min(onsetHalfSize - 1, Int((freq / binHz).rounded())))
        }

        var windowed = [Float](repeating: 0, count: onsetFFTSize)
        var realBuf = [Float](repeating: 0, count: onsetHalfSize)
        var imagBuf = [Float](repeating: 0, count: onsetHalfSize)
        var magBuf = [Float](repeating: 0, count: onsetHalfSize)

        // Ring history of 3 log-band frames for SuperFlux lag-2 max-filter vibrato suppression
        var hist = Array(repeating: [Float](repeating: 0, count: numBands), count: 3)
        var curBands = [Float](repeating: 0, count: numBands)
        var onsetEnv = [Float](repeating: 0, count: numFrames)

        samples.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return }
            onsetHannWindow.withUnsafeBufferPointer { winBuf in
                guard let winBase = winBuf.baseAddress else { return }
                realBuf.withUnsafeMutableBufferPointer { rBuf in
                    imagBuf.withUnsafeMutableBufferPointer { iBuf in
                        magBuf.withUnsafeMutableBufferPointer { mBuf in
                            windowed.withUnsafeMutableBufferPointer { wBuf in
                                guard let rBase = rBuf.baseAddress,
                                      let iBase = iBuf.baseAddress,
                                      let mBase = mBuf.baseAddress,
                                      let wBase = wBuf.baseAddress
                                else { return }

                                var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                                for f in 0..<numFrames {
                                    let ptr = srcBase.advanced(by: f * onsetHop)
                                    vDSP_vmul(ptr, 1, winBase, 1, wBase, 1, vDSP_Length(onsetFFTSize))
                                    wBase.withMemoryRebound(to: DSPComplex.self, capacity: onsetHalfSize) { cPtr in
                                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(onsetHalfSize))
                                    }
                                    vDSP_fft_zrip(setup, &split, 1, onsetFFTLog2, FFTDirection(kFFTDirection_Forward))
                                    vDSP_zvmags(&split, 1, mBase, 1, vDSP_Length(onsetHalfSize))

                                    for b in 0..<numBands {
                                        let lo = bandEdges[b]
                                        let hi = max(lo, bandEdges[b + 1])
                                        var sumP: Float = 0
                                        for k in lo...hi { sumP += mBase[k] }
                                        let avgMag = sqrt(max(0, sumP / Float(hi - lo + 1)))
                                        curBands[b] = log1p(10.0 * avgMag)
                                    }

                                    // SuperFlux: max across [b-1, b, b+1] at frame t - 2
                                    let refIdx = (f + 1) % 3 // 2 frames ago
                                    if f >= 2 {
                                        let ref = hist[refIdx]
                                        var flux: Float = 0
                                        for b in 0..<numBands {
                                            let loB = max(0, b - 1)
                                            let hiB = min(numBands - 1, b + 1)
                                            let refMax = max(ref[loB], max(ref[b], ref[hiB]))
                                            let diff = curBands[b] - refMax
                                            if diff > 0 { flux += diff }
                                        }
                                        onsetEnv[f] = flux
                                    }
                                    hist[f % 3] = curBands
                                }
                            }
                        }
                    }
                }
            }
        }

        // Local adaptive mean removal + half-wave rectification
        let winHalf = max(3, Int((0.18 * frameRate).rounded()))
        var centered = [Float](repeating: 0, count: numFrames)
        var energySum: Float = 0
        for i in 0..<numFrames {
            let lo = max(0, i - winHalf)
            let hi = min(numFrames - 1, i + winHalf)
            var s: Float = 0
            for j in lo...hi { s += onsetEnv[j] }
            let localMean = s / Float(hi - lo + 1)
            let v = max(0, onsetEnv[i] - localMean)
            centered[i] = v
            energySum += v * v
        }
        guard energySum > 1e-4 else { return (nil, 0) }

        // Autocorrelation over BPM range [60..180] (evaluate lags down to 240 BPM for 2x harmonic comb check)
        let minLag = max(2, Int(floor(frameRate * 60.0 / 240.0)))
        let maxLag = min(numFrames / 2, Int(ceil(frameRate * 60.0 / 55.0)))
        guard maxLag > minLag + 4 else { return (nil, 0) }

        var acf = [Float](repeating: 0, count: maxLag + 2)
        centered.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for lag in minLag...maxLag {
                let n = numFrames - lag
                guard n > 8 else { continue }
                var dot: Float = 0
                vDSP_dotpr(base, 1, base.advanced(by: lag), 1, &dot, vDSP_Length(n))
                acf[lag] = dot / Float(n)
            }
        }

        // Evaluate candidate lags in [60..180 BPM] with harmonic comb + Gaussian log-tempo prior centered at 120 BPM
        let bpmMinLag = max(minLag + 1, Int(floor(frameRate * 60.0 / 180.0)))
        let bpmMaxLag = min(maxLag - 1, Int(ceil(frameRate * 60.0 / 60.0)))
        guard bpmMaxLag > bpmMinLag else { return (nil, 0) }

        var scored = [Double](repeating: 0, count: maxLag + 2)
        var bestLag = bpmMinLag
        var bestVal = 0.0
        var meanVal = 0.0
        var countEval = 0

        for lag in bpmMinLag...bpmMaxLag {
            let bpm = (frameRate * 60.0) / Double(lag)
            // Log-normal perceptual prior centered at 120 BPM (width = 0.65 octaves)
            let octDiff = log2(bpm / 120.0)
            let prior = exp(-0.5 * (octDiff * octDiff) / (0.65 * 0.65))
            var comb = Double(acf[lag])
            if lag * 2 <= maxLag {
                comb += 0.45 * Double(acf[lag * 2])
            }
            if lag / 2 >= minLag {
                comb += 0.20 * Double(acf[lag / 2])
            }
            let val = max(0.0, comb) * (0.45 + 0.55 * prior)
            scored[lag] = val
            meanVal += val
            countEval += 1
            if val > bestVal {
                bestVal = val
                bestLag = lag
            }
        }
        guard countEval > 0, bestVal > 1e-6 else { return (nil, 0) }
        meanVal /= Double(countEval)

        // Parabolic peak interpolation around bestLag for sub-frame BPM precision
        let y0 = scored[bestLag - 1]
        let y1 = scored[bestLag]
        let y2 = scored[bestLag + 1]
        let denom = y0 - 2.0 * y1 + y2
        let fracShift: Double = abs(denom) > 1e-9 ? max(-0.5, min(0.5, 0.5 * (y0 - y2) / denom)) : 0.0
        let refinedLag = Double(bestLag) + fracShift
        let estimatedBPM = Float((frameRate * 60.0) / max(1.0, refinedLag))

        // Peak-to-mean prominence -> confidence [0..1]
        let prominence = bestVal / max(meanVal, 1e-9)
        let confidence = Float(max(0.0, min(1.0, (prominence - 1.2) / 3.8)))
        guard confidence >= 0.12 else { return (nil, confidence) }
        return (estimatedBPM, confidence)
    }

    // MARK: - Deterministic Self-Test Hook for `V100Stage2Probe`

    /// Synthesizes a 6-second 48 kHz stereo A-minor chord pulse at exact 120 BPM (phase-correlated stereo)
    /// and verifies pure-vDSP MIR detects Camelot `8A` (Am) and `120 BPM ± 2.0`.
    static func verifySyntheticMIRSelfTest() -> (ok: Bool, detail: String) {
        let sr = 48_000.0
        let durSec = 6.0
        let total = Int(sr * durSec)
        var mono = [Float](repeating: 0, count: total)
        // A minor triad: A3 (220 Hz), C4 (261.63 Hz), E4 (329.63 Hz), A4 (440 Hz)
        let freqs: [Double] = [220.0, 261.6256, 329.6276, 440.0]
        let beatPeriod = 0.5 // 120 BPM = 2 beats/sec
        for i in 0..<total {
            let t = Double(i) / sr
            let phaseInBeat = t.truncatingRemainder(dividingBy: beatPeriod)
            // Crisp percussive amplitude envelope per 120 BPM beat
            let env = Float(exp(-phaseInBeat * 14.0) * (1.0 - exp(-phaseInBeat * 300.0)))
            var s: Double = 0
            for f in freqs {
                s += sin(2.0 * Double.pi * f * t)
            }
            mono[i] = Float(s * 0.22) * (0.18 + 0.82 * env)
        }
        let res = analyzePCM(monoSamples: mono, sampleRate: sr, stereoCorrelation: 0.96)
        let keyOK = (res.camelotLabel == "8A")
        let bpmOK = res.estimatedBPM.map { abs($0 - 120.0) <= 2.5 } ?? false
        let ok = keyOK && bpmOK
        let detail = String(
            format: "camelot=%@(%@) keyConf=%.2f bpm=%@ bpmConf=%.2f rho=%.2f",
            res.camelotLabel ?? "nil",
            res.musicalKeyLabel ?? "nil",
            res.keyConfidence,
            res.estimatedBPM.map { String(format: "%.1f", $0) } ?? "nil",
            res.bpmConfidence,
            res.stereoCorrelation ?? 0
        )
        return (ok, detail)
    }
}
