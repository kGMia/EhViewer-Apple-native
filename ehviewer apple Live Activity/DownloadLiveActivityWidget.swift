import ActivityKit
import AppIntents
import SwiftUI
import UIKit
import WidgetKit

nonisolated struct DownloadActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        var progress: Double
        var downloadedPages: Int
        var totalPages: Int
        var speed: Int64
        var statusText: String
        var isPaused: Bool = false

        init(
            progress: Double,
            downloadedPages: Int,
            totalPages: Int,
            speed: Int64,
            statusText: String,
            isPaused: Bool = false
        ) {
            self.progress = progress
            self.downloadedPages = downloadedPages
            self.totalPages = totalPages
            self.speed = speed
            self.statusText = statusText
            self.isPaused = isPaused
        }

        enum CodingKeys: String, CodingKey {
            case progress
            case downloadedPages
            case totalPages
            case speed
            case statusText
            case isPaused
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            progress = try container.decode(Double.self, forKey: .progress)
            downloadedPages = try container.decode(Int.self, forKey: .downloadedPages)
            totalPages = try container.decode(Int.self, forKey: .totalPages)
            speed = try container.decode(Int64.self, forKey: .speed)
            statusText = try container.decode(String.self, forKey: .statusText)
            isPaused = try container.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
        }
    }

    var gid: Int64
    var title: String
}

struct ToggleDownloadLiveActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "暂停或继续下载"
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Gallery ID")
    var gidString: String

    @Parameter(title: "Paused")
    var shouldPause: Bool

    init() {}

    init(gid: Int64, shouldPause: Bool) {
        self.gidString = String(gid)
        self.shouldPause = shouldPause
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        .result()
    }
}

@main
struct EhViewerLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivityWidget()
    }
}

struct DownloadLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        context.state.statusText,
                        systemImage: context.state.isPaused ? "pause.circle.fill" : "arrow.down.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(context.state.progress, format: .percent.precision(.fractionLength(0)))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(context.state.isPaused ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                    Button(
                        intent: ToggleDownloadLiveActivityIntent(
                            gid: context.attributes.gid,
                            shouldPause: !context.state.isPaused
                        )
                    ) {
                        Image(systemName: context.state.isPaused ? "play.fill" : "pause.fill")
                            .font(.caption.weight(.semibold))
                            .frame(width: 28, height: 28)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(context.state.isPaused ? "继续" : "暂停下载")
                }
                Text(context.attributes.title)
                    .font(.caption)
                    .lineLimit(1)
                Link(destination: Self.downloadsURL) {
                    ProgressView(value: context.state.progress)
                        .tint(context.state.isPaused ? .orange : .accentColor)
                }
                .accessibilityLabel("打开下载页")
                HStack {
                    Text("\(context.state.downloadedPages)/\(context.state.totalPages) 页")
                    Spacer()
                    if context.state.isPaused {
                        Text("已暂停")
                    } else {
                        Text(Self.speed(context.state.speed))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .padding()
            .activityBackgroundTint(Color(uiColor: .systemBackground))
            .activitySystemActionForegroundColor(.primary)
            .widgetURL(Self.downloadsURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.state.isPaused ? "pause.circle.fill" : "arrow.down.circle.fill")
                        .foregroundStyle(context.state.isPaused ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 8) {
                        Text(context.state.progress, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit()
                            .foregroundStyle(context.state.isPaused ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                        Button(
                            intent: ToggleDownloadLiveActivityIntent(
                                gid: context.attributes.gid,
                                shouldPause: !context.state.isPaused
                            )
                        ) {
                            Image(systemName: context.state.isPaused ? "play.fill" : "pause.fill")
                                .frame(width: 28, height: 28)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(context.state.isPaused ? "继续" : "暂停下载")
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.title).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 5) {
                        Link(destination: Self.downloadsURL) {
                            ProgressView(value: context.state.progress)
                                .tint(context.state.isPaused ? .orange : .accentColor)
                        }
                        .accessibilityLabel("打开下载页")
                        HStack {
                            Text("\(context.state.downloadedPages)/\(context.state.totalPages)")
                            Spacer()
                            if context.state.isPaused {
                                Text("已暂停")
                            } else {
                                Text(Self.speed(context.state.speed))
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.isPaused ? "pause.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(context.state.isPaused ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
            } compactTrailing: {
                Link(destination: Self.downloadsURL) {
                    Text(context.state.progress, format: .percent.precision(.fractionLength(0)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(context.state.isPaused ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                }
            } minimal: {
                Image(systemName: context.state.isPaused ? "pause.fill" : "arrow.down")
                    .foregroundStyle(context.state.isPaused ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
            }
        }
    }

    private static let downloadsURL = URL(string: "ehviewer://downloads")!

    private static func speed(_ bytesPerSecond: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytesPerSecond, countStyle: .file) + "/s"
    }
}
