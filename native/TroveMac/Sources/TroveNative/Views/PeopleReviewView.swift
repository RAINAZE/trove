import SwiftUI

/// A review session works through the original pairs once. Skipping is local to the session.
struct PeopleReviewView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var engine: FaceRecognitionEngine
    @ViewState private var queue: [FaceMergeSuggestion] = []
    @ViewState private var skipped = Set<String>()
    @ViewState private var rejected = Set<String>()
    @ViewState private var started = false

    static func distinctSamples(_ rows: [FaceOverlayInfo]) -> [FaceOverlayInfo] {
        var seen = Set<String>()
        var samples: [FaceOverlayInfo] = []
        for face in rows where seen.insert(face.itemId).inserted {
            samples.append(face)
            if samples.count == 6 { break }
        }
        return samples
    }

    var body: some View {
        let catalog = appState.visiblePeopleCatalog
        let remaining = catalog.suggestions(queue).filter { !skipped.contains($0.id) && !rejected.contains($0.id) }
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                Button { appState.peopleBrowseState.reviewing = false } label: {
                    Label(TroveL10n.t("scope.people", fallback: "人物"), systemImage: "chevron.left")
                }.buttonStyle(.borderless)
                Divider().frame(height: 14)
                Text(PeopleText.t("review.title")).font(.headline)
                Spacer()
                Text("\(min(queue.count, queue.count - remaining.count + 1)) / \(queue.count)")
                    .monospacedDigit().foregroundStyle(.secondary)
            }.padding(.horizontal, 14).frame(height: 36).troveGlassCapsule()

            if let pair = remaining.first, let left = catalog.byID[pair.pidA], let right = catalog.byID[pair.pidB] {
                ScrollView {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 24) {
                            samples(left).frame(minWidth: 240)
                            samples(right).frame(minWidth: 240)
                        }
                        VStack(spacing: 22) { samples(left); samples(right) }
                    }.frame(maxWidth: 890).padding(.horizontal, 4)
                    Text(TroveL10n.f("people.suggestions.meta_fmt", fallback: "相似度 %d%% · 共 %d 张人脸",
                                     Int((pair.similarity * 100).rounded()), left.n + right.n))
                        .font(.caption).foregroundStyle(.secondary).padding(.top, 12)
                }.id(pair.id)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { decisions(pair) }.fixedSize()
                    VStack(spacing: 8) { decisions(pair) }
                }.padding(.bottom, 18)
            } else {
                TroveEmptyStateView {
                    Label(PeopleText.t("review.done"), systemImage: "checkmark.circle")
                } description: {
                    Text(TroveL10n.f("people.review.summary", fallback: "已处理 %d 组，暂时跳过 %d 组", queue.count - skipped.count, skipped.count))
                } actions: {
                    Button(PeopleText.t("action.all_people")) { appState.peopleBrowseState.reviewing = false }
                }.frame(maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 14)
        .onAppear {
            if !started {
                queue = catalog.suggestions(engine.mergeSuggestions)
                started = true
            }
        }
    }

    private func samples(_ person: FacePersonRecord) -> some View {
        PeopleReviewSamples(appState: appState, person: person, revision: engine.catalogRevision)
            .id(person.id)
    }

    @ViewBuilder private func decisions(_ pair: FaceMergeSuggestion) -> some View {
        Button(PeopleText.t("review.skip")) { skipped.insert(pair.id) }
        Button(PeopleText.t("review.different")) {
            rejected.insert(pair.id)
            engine.dismissMergeSuggestion(pidA: pair.pidA, pidB: pair.pidB, appState: appState)
        }
        Button(PeopleText.t("batch.merge_selected")) { appState.peopleWorkspace.mergeIDs = [pair.pidA, pair.pidB] }
            .buttonStyle(.borderedProminent)
    }
}

private struct PeopleReviewSamples: View {
    let appState: AppState
    let person: FacePersonRecord
    let revision: UInt64
    @ViewState private var samples: [FaceOverlayInfo] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(person.displayLabel).font(.title3.weight(.semibold)).lineLimit(1)
            Text(PeopleText.faces(person.n))
                .font(.callout).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(samples) { face in
                    GeometryReader { geo in
                        Button { appState.previewFace(face, in: samples) } label: {
                            PersonAvatarView(path: face.cropPath, size: geo.size.width, cornerRadius: 10)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(PeopleText.t("faces.view_in_lightbox"))
                    }.aspectRatio(1, contentMode: .fit)
                }
            }
        }
        .task(id: revision) {
            let rows = appState.faceEngine.faces(forPersonId: person.id) { appState.isItemHiddenInLockedVault(itemId: $0) }
            samples = PeopleReviewView.distinctSamples(rows)
        }
    }
}
