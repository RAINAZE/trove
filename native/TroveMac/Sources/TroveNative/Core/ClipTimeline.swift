import Accelerate
import AVFoundation
import Foundation

/// Bounds in media time. The displayed waveform can span a short window of a
/// long recording without changing the values passed to playback or export.
struct ClipTimeline: Equatable, Sendable {
    let duration: Double
    let start: Double
    let end: Double
    var length: Double { end - start }
    var zoomed: Bool { start > 0 || end < duration }

    init(duration: Double, center: Double = 0, span: Double? = nil) {
        let duration = duration.isFinite ? max(0, duration) : 0
        let window = min(duration, max(0.1, span ?? duration))
        self.duration = duration
        self.start = min(duration - window, max(0, center - window * 0.5))
        self.end = min(duration, start + window)
    }

    func shifted(_ direction: Int) -> Self {
        Self(duration: duration, center: (start + end) / 2 + Double(direction) * length / 2, span: length)
    }

    func time(at fraction: Double) -> Double {
        start + min(1, max(0, fraction)) * length
    }

    func fraction(at time: Double) -> Double {
        length > 0 ? min(1, max(0, (time - start) / length)) : 0
    }

    func selection(start: Double, end: Double) -> ClosedRange<Double>? {
        guard start.isFinite, end.isFinite, start >= 0, end <= duration, end > start + 0.02 else { return nil }
        return start...end
    }

    func transcriptRange(_ segment: TranscriptSegment) -> ClosedRange<Double>? {
        selection(start: max(0, segment.startSec), end: min(duration, segment.endSec))
    }

    func nudged(_ range: ClosedRange<Double>, end: Bool, by delta: Double) -> ClosedRange<Double>? {
        let a = end ? range.lowerBound : max(0, range.lowerBound + delta)
        let b = end ? min(duration, range.upperBound + delta) : range.upperBound
        return selection(start: a, end: b)
    }

    static func timecode(_ seconds: Double) -> String {
        let millis = Int((seconds * 1_000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", millis / 3_600_000, millis / 60_000 % 60,
                      millis / 1_000 % 60, millis % 1_000)
    }

    static func seconds(_ text: String) -> Double? {
        let pieces = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".").split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(pieces.count) else { return nil }
        var total = 0.0
        for (index, part) in pieces.enumerated() {
            guard let value = Double(part), value.isFinite, value >= 0,
                  index == 0 || value < 60, index == pieces.count - 1 || Int(part) != nil else { return nil }
            total = total * 60 + value
        }
        return total.isFinite ? total : nil
    }

    /// Stream only frames in the displayed window, reusing one PCM buffer.
    /// Do not enlarge the full-track envelope to impersonate detail.
    func peaks(url: URL, count: Int = 144) async -> [UInt8] {
        guard zoomed, count > 0, let file = try? AVAudioFile(forReading: url) else { return [] }
        let format = file.processingFormat
        let first = Int64((start * format.sampleRate).rounded(.down))
        let last = min(file.length, Int64((end * format.sampleRate).rounded(.up)))
        guard last > first, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else { return [] }
        file.framePosition = first
        var values = [Float](repeating: 0, count: count)
        var position = first
        while position < last {
            guard !Task.isCancelled else { return [] }
            let n = AVAudioFrameCount(min(last - position, Int64(buffer.frameCapacity)))
            do { try file.read(into: buffer, frameCount: n) } catch { return [] }
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { return [] }
            let limit = position + Int64(buffer.frameLength)
            var cursor = position
            while cursor < limit {
                let bin = min(count - 1, Int((cursor - first) * Int64(count) / (last - first)))
                let boundary = first + ((last - first) * Int64(bin + 1) + Int64(count) - 1) / Int64(count)
                let stop = min(limit, boundary)
                for channel in 0..<Int(format.channelCount) {
                    var peak: Float = 0
                    vDSP_maxmgv(channels[channel].advanced(by: Int(cursor - position)), 1, &peak, vDSP_Length(stop - cursor))
                    if peak.isFinite { values[bin] = max(peak, values[bin]) }
                }
                cursor = stop
            }
            position = limit
        }
        let maximum = max(0.001, values.max() ?? 0)
        return values.map { UInt8(clamping: Int(($0 / maximum * 255).rounded())) }
    }
}

@MainActor
extension AmbientAudioEngine {
    func markAudioBoundary(end: Bool) {
        if end {
            guard currentTime > 0.02 else { return }
            if currentTime <= (inPoint ?? 0) + 0.02 { inPoint = 0 }
            outPoint = currentTime
        } else {
            if let outPoint, outPoint <= currentTime + 0.02 { self.outPoint = nil }
            inPoint = currentTime
        }
    }

    func nudgeAudioBoundary(end: Bool, delta: Int) {
        let timeline = ClipTimeline(duration: duration)
        guard let range = timeline.selection(start: inPoint ?? 0, end: outPoint ?? duration),
              let edited = timeline.nudged(range, end: end, by: Double(delta) / 100) else { return }
        if end { outPoint = edited.upperBound } else { inPoint = edited.lowerBound }
        seek(to: end ? edited.upperBound : edited.lowerBound)
    }
}

@MainActor
extension LightboxVideoController {
    @discardableResult
    func selectClip(_ range: ClosedRange<Double>) -> Bool {
        guard let valid = ClipTimeline(duration: durationSeconds).selection(start: range.lowerBound, end: range.upperBound),
              valid.upperBound > valid.lowerBound + 0.05 else { return false }
        loopInSeconds = valid.lowerBound
        loopOutSeconds = valid.upperBound
        isABLoopEnabled = true
        seek(toSeconds: valid.lowerBound)
        return true
    }

    func nudgeVideoBoundary(end: Bool, delta: Int) {
        let timeline = ClipTimeline(duration: durationSeconds)
        guard let range = timeline.selection(start: loopInSeconds ?? 0, end: loopOutSeconds ?? durationSeconds),
              let edited = timeline.nudged(range, end: end, by: Double(delta) / Double(max(1, nominalFrameRate))),
              edited.upperBound > edited.lowerBound + 0.05 else { return }
        if end { loopOutSeconds = edited.upperBound } else { loopInSeconds = edited.lowerBound }
        seek(toSeconds: end ? edited.upperBound : edited.lowerBound)
    }
}

enum ClipText {
    static func t(_ key: String) -> String { TroveL10n.t("clip." + key, fallback: key) }
}


private struct MarkedClipRequest: Codable {
    let itemID: String
    let preset: String
    let ranges: [ClosedRange<Double>]
}

extension AppState {
    func retryMarkedClips(_ previous: TaskReceipt) {
        guard previous.kind == .clip, previous.libraryID == workbench.libraryID, !previous.isActive,
              let context = previous.context, let request = try? JSONDecoder().decode(MarkedClipRequest.self, from: context),
              let preset = VideoSubclipPreset(rawValue: request.preset),
              let index = itemIndex(forItemId: request.itemID), !isItemHiddenInLockedVault(itemIdx: index),
              let path = libHandle?.originalPath(itemIdx: index), DeliveryManifest.readable(path) else {
            showToast(WorkText.t("unavailable"), severity: .warning)
            return
        }
        guard let folder = TroveFilePanel.chooseDirectory(title: ClipText.t("chooseFolder")) else { return }
        exportMarkedClips(itemID: request.itemID, source: URL(fileURLWithPath: path),
                          ranges: request.ranges, preset: preset, folder: folder, previous: previous)
    }

    func exportMarkedClips(itemID: String, source: URL, ranges: [ClosedRange<Double>], preset: VideoSubclipPreset,
                           folder: URL, previous: TaskReceipt? = nil) {
        guard let library = libHandle, !ranges.isEmpty,
              itemIndex(forItemId: itemID) != nil, !isItemHiddenInLockedVault(itemId: itemID) else {
            showToast(WorkText.t("unavailable"), severity: .warning)
            return
        }
        guard !ImportPipelineController.isSameOrInsideLibrary(folder, libraryPath: libraryPath) else {
            showToast(TroveL10n.t("export.err.inside_lib", fallback: "导出目标目录不能位于当前资源库内"), severity: .warning)
            return
        }
        let ext = preset == .passthrough && !source.pathExtension.isEmpty ? source.pathExtension : preset.preferredExtension
        let destination = folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent
            + "-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        let request = MarkedClipRequest(itemID: itemID, preset: preset.rawValue, ranges: ranges)
        let title = ClipText.t("export")
        var receipt = previous ?? TaskReceipt(libraryID: workbench.libraryID, kind: .clip, title: title, entries: ranges.map {
            TaskEntry(assetID: itemID, title: ClipTimeline.timecode($0.lowerBound) + " – " + ClipTimeline.timecode($0.upperBound), status: .pending)
        }, context: try? JSONEncoder().encode(request))
        guard receipt.entries.count == ranges.count, receipt.libraryID == workbench.libraryID else { return }
        let indices = ranges.indices.filter { receipt.entries[$0].status != .success }
        guard !indices.isEmpty else { return }
        for i in indices { receipt.entries[i].status = .running }
        workbench.record(receipt)
        exportController.runDetachedVideoOutboundTask(title: title, detail: destination.lastPathComponent,
                                                      revealURLOnSuccess: destination) { [weak self] in
            guard let self else { throw CancellationError() }
            defer {
                for i in indices where receipt.entries[i].status == .running {
                    receipt.entries[i].status = .cancelled
                }
                self.workbench.record(receipt)
            }
            do {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            } catch {
                for i in indices {
                    receipt.entries[i].status = .failed
                    receipt.entries[i].detail = error.localizedDescription
                }
                throw error
            }
            var failures: [String] = []
            for i in indices {
                try Task.checkCancellation()
                guard self.libHandle === library, !self.isItemHiddenInLockedVault(itemId: itemID) else { throw CancellationError() }
                let range = ranges[i]
                let filename = String(format: "%03d", i + 1) + "." + ext
                let output = destination.appendingPathComponent(filename)
                do {
                    try await VideoOutboundExporter.exportSubclip(url: source, inTime: range.lowerBound, outTime: range.upperBound,
                                                                  to: output, preset: preset)
                    receipt.entries[i].status = .success
                    receipt.entries[i].output = output.path
                    receipt.entries[i].detail = ""
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    receipt.entries[i].status = .failed
                    receipt.entries[i].detail = error.localizedDescription
                    failures.append(filename + " · " + error.localizedDescription)
                }
                self.workbench.record(receipt)
            }
            if !failures.isEmpty {
                throw NSError(domain: "Trove.Clip", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.f("clip.failed", fallback: "导出 %lld 项，失败 %lld 项。%@",
                        indices.count - failures.count, failures.count, failures.joined(separator: " · "))
                ])
            }
            return TroveL10n.f("clip.exported", fallback: "已导出 %lld 个视频片段", indices.count)
        }
    }
}
