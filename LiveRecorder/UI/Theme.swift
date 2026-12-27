import SwiftUI

enum Theme {
    static let accent = Color(red: 1.0, green: 0.30, blue: 0.27)
    static let good = Color.green
    static let warn = Color.orange
    static let cardBackground = Color(.secondarySystemGroupedBackground)
}

func formatDuration(_ s: TimeInterval) -> String {
    let t = Int(max(0, s))
    return String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
}

func formatHours(_ s: TimeInterval) -> String {
    let h = Int(s) / 3600, m = (Int(s) % 3600) / 60
    return h > 0 ? "\(h) Std \(m) Min" : "\(m) Min"
}

private let clockFormatter: DateFormatter = {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
}()
func clock(_ d: Date) -> String { clockFormatter.string(from: d) }

struct Card<Content: View>: View {
    var title: String?
    var symbol: String?
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Label(title, systemImage: symbol ?? "circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct SharedItems: Identifiable { let id = UUID(); let urls: [URL] }
