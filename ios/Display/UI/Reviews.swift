import SwiftUI

struct ConfirmRequest: View {
    @ObservedObject var studio: Studio
    @State var review: Studio.RequestReview
    @Environment(\.dismiss) private var dismiss
    @State private var shareAnswerFor: UUID?
    var body: some View {
        DetailSheet(title: "Review request") {
            if review != studio.requestReview {
                VStack(spacing: 16) {
                    Text("The request changed. Check the project and image again before sending.")
                    Button("Close review") { dismiss() }.buttonStyle(MainButton())
                }.padding()
            } else {
                requestForm
            }
        }
    }

    private var requestForm: some View {
        // Capture the rendered request. Reading mutable sheet state inside
        // a delayed tap could target its replacement.
        let reviewed = review
        return Form {
            Section {
                LabeledContent("Project", value: studio.desk.project?.name ?? "Select a project")
                Picker("Action", selection: $studio.draft) {
                    Text("Ask only").tag(false)
                    Text("Draft file").tag(true)
                }.pickerStyle(.segmented)
                Text(
                    studio.draft
                        ? "You’ll review the exact file before it can be saved on your Mac."
                        : "Codex can read allowed project files. It cannot write anything."
                ).font(.footnote).foregroundStyle(.secondary)
            }
            Section("Question") {
                TextField("Question", text: $studio.prompt, axis: .vertical).lineLimit(2...12)
                if let frame = studio.finder.snapshot {
                    LabeledContent("Image source", value: studio.finder.origin ?? "Selected image")
                        .accessibilityIdentifier("imageSource")
                    Image(uiImage: frame).resizable().scaledToFit().frame(maxHeight: 195)
                    Button("Remove image", role: .destructive) {
                        guard reviewed == studio.requestReview else { return }
                        studio.finder.remove()
                        review = studio.requestReview
                    }
                } else {
                    Text("Text only. No camera feed will be sent.").font(.footnote).foregroundStyle(.secondary)
                }
                if studio.proposal {
                    Toggle("Read the result in this Live call", isOn: Binding(
                        get: { shareAnswerFor == reviewed.id },
                        set: { shareAnswerFor = $0 ? reviewed.id : nil }
                    ))
                    Text("This shares the first part of the result with the voice model.").font(.footnote)
                }
            }
            Section {
                Button("Send to Codex") {
                    guard reviewed == studio.requestReview else { return }
                    let share = shareAnswerFor == reviewed.id
                    dismiss()
                    Task { await studio.submit(reviewed, shareWithLive: share) }
                }.disabled(!studio.canAsk || !studio.desk.connected || studio.desk.project == nil)
                    .accessibilityIdentifier("send")
                if studio.proposal {
                    Button("Decline", role: .destructive) {
                        if studio.rejectProposal(reviewed) { dismiss() }
                    }
                }
            } footer: {
                Text(
                    "Your Mac sends this request and relevant project context to Codex. Each project has a separate conversation until you revoke the device or restart the bridge."
                )
            }
        }
    }
}

struct ApprovalView: View {
    @ObservedObject var desk: TaskDesk
    let review: TaskDesk.PendingAction
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        DetailSheet(title: "Review new file") {
            if desk.review == review, let proposal = review.job.approval {
                Form {
                    Section("Destination") {
                        LabeledContent("Project", value: desk.project?.name ?? "Unknown")
                        Text(proposal.destination).font(.body.monospaced()).textSelection(.enabled)
                    }
                    Section("Exact contents") {
                        Text(verbatim: proposal.content).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { time in
                        let invalid = (proposal.expiration ?? .distantPast) <= time.date
                        VStack(alignment: .leading, spacing: 14) {
                            if invalid {
                                WarningLine(message: "Review expired. Check the Mac for the latest status.")
                            } else if let expiry = proposal.expiration {
                                HStack {
                                    Text("Expires in")
                                    Text(expiry, style: .timer)
                                }.font(.footnote).foregroundStyle(.secondary)
                            }
                            Button("Approve and save once") { act(true) }.buttonStyle(MainButton()).disabled(
                                invalid || desk.busy
                            ).accessibilityIdentifier("approve")
                            Button("Decline") { act(false) }.buttonStyle(MainButton(light: false, destructive: true))
                                .disabled(invalid || desk.busy)
                        }
                    }
                }
            }
        }
    }
    private func act(_ approve: Bool) {
        dismiss()
        Task { await desk.decide(review, approve: approve) }
    }
}
