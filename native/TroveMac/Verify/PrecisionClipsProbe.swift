import AVFoundation
import Foundation

@MainActor
func verifyPrecisionClips() async throws {
    let root = try E2EProbeUtil.makeTempDir("precision-" + UUID().uuidString, under: FileManager.default.temporaryDirectory)
    defer { try? FileManager.default.removeItem(at: root) }

    // A sparse one-hour WAV has two seconds of signal in its middle.
    let sampleRate: UInt32 = 16_000
    let signal = root.appendingPathComponent("signal.wav")
    try E2EProbeUtil.writeSyntheticWAV(to: signal, sampleRate: sampleRate, durationSeconds: 2, frequencyHz: 440)
    let source = root.appendingPathComponent("one-hour.wav")
    var wav = try Data(contentsOf: signal)
    let stride = sampleRate * 2
    let size = stride * 3600
    var riff = Data()
    riff.appendLE(size + 36)
    wav.replaceSubrange(4..<8, with: riff)
    var bytes = Data()
    bytes.appendLE(size)
    wav.replaceSubrange(40..<44, with: bytes)
    try wav.prefix(44).write(to: source)
    let handle = try FileHandle(forWritingTo: source)
    try handle.truncate(atOffset: 44 + UInt64(size))
    try handle.seek(toOffset: 44 + UInt64(1800 * stride))
    try handle.write(contentsOf: wav.dropFirst(44))
    try handle.close()

    let window = ClipTimeline(duration: 3600, center: 1801, span: 10)
    let a = try E2EProbeUtil.unwrap(ClipTimeline.seconds("00:30:00.000"), "hour timestamp")
    let b = try E2EProbeUtil.unwrap(ClipTimeline.seconds("30:02"), "minute timestamp")
    try E2EProbeUtil.expect(window.time(at: 0.4) == a && window.time(at: 0.6) == b,
                            "zoom maps fractional drag to exact media times")
    let range = try E2EProbeUtil.unwrap(window.selection(start: a, end: b), "two seconds in one hour")
    let segment = TranscriptSegment(startSec: a, endSec: b, text: "Selected sentence")
    try E2EProbeUtil.expect(window.transcriptRange(segment) == range && window.nudged(range, end: true, by: 0.01)?.upperBound == 1802.01,
                            "transcript and precise boundary nudge")
    try E2EProbeUtil.expect(window.selection(start: b, end: a) == nil && ClipTimeline.seconds("00:61:10") == nil,
                            "invalid inputs rejected")
    let peaks = await window.peaks(url: source, count: 100)
    try E2EProbeUtil.expect(peaks.count == 100 && peaks[0] == 0 && peaks[50] > 0 && peaks[99] == 0,
                            "waveform reads the zoomed region")
    let sliced = try await AmbientAudioEngine.exportRegionWAV(sourcePath: source.path, stems: [], inSec: a,
                                                              outSec: b, baseName: "two-seconds")
    defer { try? FileManager.default.removeItem(at: sliced) }
    let result = try AVAudioFile(forReading: sliced)
    try E2EProbeUtil.expect(result.length == Int64(sampleRate) * 2, "export exactly two seconds of PCM")
    let video = LightboxVideoController()
    video.durationSeconds = 3600
    video.nominalFrameRate = 25
    try E2EProbeUtil.expect(video.selectClip(range), "video selects transcript bounds")
    video.nudgeVideoBoundary(end: true, delta: 1)
    try E2EProbeUtil.expect(video.loopOutSeconds == 1802.04, "25 fps frame nudge")
    video.addRangeBookmark(label: segment.text)
    try E2EProbeUtil.expect(video.selectClip(2000...2002), "second video range")
    video.addRangeBookmark(label: "second")
    try E2EProbeUtil.expect(video.bookmarks.count == 2 && video.bookmarks[0].endTimestampSeconds == 1802.04 &&
                            video.bookmarks[1].timestampSeconds == 2000, "ordered ranges survive successive edits")
    video.clearABLoop()
    for (duration, cursor, start, end) in [(2.0, 2.0, 0.0, 2.0), (60, 61, 57, 60), (60, 59, 59, 60), (60, -1, 0, 3)] {
        video.durationSeconds = duration
        video.currentTimeSeconds = cursor
        let bookmark = video.addRangeBookmark()
        try E2EProbeUtil.expect(bookmark.timestampSeconds == start && bookmark.endTimestampSeconds == end,
                                "nonempty range within media bounds")
    }
}
