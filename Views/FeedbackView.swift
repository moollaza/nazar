import SwiftUI
import OSLog

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "ui")

enum FeedbackType: String, CaseIterable {
    case bug = "Bug Report"
    case featureRequest = "Feature Request"
    case other = "Other"

    var issueTag: String {
        switch self {
        case .bug: return "[Bug]"
        case .featureRequest: return "[Feature]"
        case .other: return "[Feedback]"
        }
    }

    var descriptionHint: String {
        switch self {
        case .bug: return "Steps to reproduce, expected vs actual behavior..."
        case .featureRequest: return "Describe your idea and how it would help..."
        case .other: return "Share your thoughts..."
        }
    }
}

struct FeedbackView: View {
    @State private var feedbackType: FeedbackType = .bug
    @State private var title: String = ""
    @State private var description: String = ""
    @State private var submitted = false

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private var macOSVersion: String {
        ProcessInfo.processInfo.operatingSystemVersionString
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Send Feedback")
                .font(.headline)

            if submitted {
                // Success state
                VStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(Color(nsColor: ComponentStatus.operational.textColor))
                    Text("Thanks for your feedback!")
                        .font(.headline)
                    Text("A GitHub issue has been opened in your browser.")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                    Button("Send Another") {
                        submitted = false
                        title = ""
                        description = ""
                    }
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Feedback type picker
                Picker("Type", selection: $feedbackType) {
                    ForEach(FeedbackType.allCases, id: \.self) { type in
                        Text(type.rawValue).tag(type)
                    }
                }
                .pickerStyle(.segmented)

                // Title field
                VStack(alignment: .leading, spacing: 4) {
                    Text("Title")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .accessibilityHidden(true)
                    TextField("Title", text: $title, prompt: Text(verbatim: ""))
                        .accessibilityLabel("Title")
                        .outlinedTextField()
                }

                // Description editor
                VStack(alignment: .leading, spacing: 4) {
                    Text("Description")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .accessibilityHidden(true)
                    TextEditor(text: $description)
                        .accessibilityLabel("Description")
                        .accessibilityHint(feedbackType.descriptionHint)
                        .font(.body)
                        .frame(minHeight: 100, maxHeight: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .modifier(FieldOutline())
                        .overlay(alignment: .topLeading) {
                            if description.isEmpty {
                                Text(feedbackType.descriptionHint)
                                    .font(.body)
                                    .foregroundStyle(Color(nsColor: .placeholderTextColor))
                                    .padding(.horizontal, 5)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                }

                // System info
                HStack(spacing: 16) {
                    Label("App \(appVersion)", systemImage: "app")
                    Label("macOS \(macOSVersion)", systemImage: "desktopcomputer")
                }
                .font(.caption)
                .foregroundStyle(.secondaryText)

                Spacer()

                // Submit button
                HStack {
                    Spacer()
                    Button("Submit") {
                        submitFeedback()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(24)
    }

    private func submitFeedback() {
        let issueTitle = "\(feedbackType.issueTag) \(title)"
        let body = """
        **Type:** \(feedbackType.rawValue)
        **App Version:** \(appVersion)
        **macOS:** \(macOSVersion)

        ## Description
        \(description)
        """

        var components = URLComponents(string: "https://github.com/moollaza/nazar/issues/new")!
        components.queryItems = [
            URLQueryItem(name: "title", value: issueTitle),
            URLQueryItem(name: "body", value: body),
        ]

        if let url = components.url {
            NSWorkspace.shared.open(url)
        }

        logger.info("Feedback submitted: \(feedbackType.rawValue) - \(title)")
        submitted = true
    }
}
