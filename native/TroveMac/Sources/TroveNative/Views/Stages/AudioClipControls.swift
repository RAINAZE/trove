import SwiftUI

struct AudioClipControls: View {
    let timeline: ClipTimeline
    let start: Double
    let end: Double
    let selected: Bool
    let playhead: () -> Double
    let onWindow: (ClipTimeline) -> Void
    let onChange: (ClosedRange<Double>) -> Void
    @ViewState private var draftStart = ""
    @ViewState private var draftEnd = ""
    @ViewState private var invalid = false

    private var center: Double {
        if selected && end - start <= 60 { return (start + end) / 2 }
        return playhead()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(ClipText.t("in"), systemImage: "arrow.right.to.line")
                TextField("00:00:00.000", text: $draftStart)
                    .accessibilityLabel(ClipText.t("in"))
                    .onSubmit { apply() }
                    .frame(width: 115)
                Label(ClipText.t("out"), systemImage: "arrow.left.to.line")
                TextField("00:00:00.000", text: $draftEnd)
                    .accessibilityLabel(ClipText.t("out"))
                    .onSubmit { apply() }
                    .frame(width: 115)
                Button(ClipText.t("apply")) { apply() }
                if selected { Text(ClipTimeline.timecode(end - start)).foregroundStyle(.orange) }
                Spacer(minLength: 0)
                Button(ClipText.t("fit")) {
                    onWindow(ClipTimeline(duration: timeline.duration, center: (start + end) / 2, span: (end - start) * 1.35))
                }
                .disabled(!selected)
            }
            .font(.callout.monospacedDigit())
            .textFieldStyle(.roundedBorder)
            HStack(spacing: 6) {
                Button(ClipText.t("full")) { onWindow(ClipTimeline(duration: timeline.duration)) }
                    .disabled(!timeline.zoomed)
                ForEach([60, 10, 2], id: \.self) { span in
                    Button("\(span) s") {
                        onWindow(ClipTimeline(duration: timeline.duration, center: center, span: Double(span)))
                    }
                    .disabled(timeline.duration <= Double(span))
                }
                Button { onWindow(timeline.shifted(-1)) } label: {
                    Image(systemName: "chevron.left").frame(width: 20, height: 20)
                }
                .accessibilityLabel(ClipText.t("earlier"))
                .disabled(timeline.start <= 0)
                Button { onWindow(timeline.shifted(1)) } label: {
                    Image(systemName: "chevron.right").frame(width: 20, height: 20)
                }
                .accessibilityLabel(ClipText.t("later"))
                .disabled(timeline.end >= timeline.duration)
                Spacer()
                Text(invalid ? ClipText.t("invalid") : ClipText.t("nudge"))
                    .foregroundStyle(invalid ? Color.orange : Color.secondary)
                    .font(.caption)
            }
        }
        .disabled(timeline.duration <= 0)
        .onAppear { reset() }
        .troveOnChange(of: start) { _, _ in reset() }
        .troveOnChange(of: end) { _, _ in reset() }
    }

    private func reset() {
        draftStart = ClipTimeline.timecode(start)
        draftEnd = ClipTimeline.timecode(end)
        invalid = false
    }

    private func apply() {
        guard let a = ClipTimeline.seconds(draftStart), let b = ClipTimeline.seconds(draftEnd),
              let range = timeline.selection(start: a, end: b) else {
            invalid = true
            return
        }
        invalid = false
        onChange(range)
        onWindow(ClipTimeline(duration: timeline.duration, center: (a + b) / 2, span: (b - a) * 1.35))
    }
}
