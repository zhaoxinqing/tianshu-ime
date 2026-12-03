#if canImport(WidgetKit) && canImport(ActivityKit) && os(iOS)
import ActivityKit
import AppIntents
import MigalaJumpFreeVoice
import SwiftUI
import WidgetKit

@main
struct MigalaVoiceWidgetBundle: WidgetBundle {
    var body: some Widget {
        MigalaVoiceLiveActivityWidget()
    }
}

@available(iOS 17.0, *)
struct MigalaVoiceWidgetAppIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] {
        [MigalaVoiceIntentsPackage.self]
    }
}

struct MigalaVoiceLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MigalaVoiceActivityAttributes.self) { context in
            // Lock Screen / Banner Live Activity UI
            HStack(spacing: 12) {
                Circle()
                    .fill(isRecording(context.state.phase) ? Color.red : Color.blue)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(context.attributes.appName) · \(context.state.engineName)")
                        .font(.subheadline.bold())
                    Text(context.state.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if #available(iOS 17.0, *), isRecording(context.state.phase) {
                    Button(intent: StopVoiceDictationIntent()) {
                        Text("说完了")
                            .font(.caption.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.red)
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: isRecording(context.state.phase) ? "waveform.circle.fill" : "mic.circle.fill")
                            .foregroundStyle(isRecording(context.state.phase) ? .red : .blue)
                        Text("天枢离线语音")
                            .font(.caption.bold())
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("零联网")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.2))
                        .clipShape(Capsule())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Text(context.state.statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if #available(iOS 17.0, *), isRecording(context.state.phase) {
                            Button(intent: StopVoiceDictationIntent()) {
                                Label("完成上屏", systemImage: "checkmark.circle.fill")
                                    .font(.caption.bold())
                            }
                            .tint(.red)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: isRecording(context.state.phase) ? "waveform" : "mic.fill")
                    .foregroundStyle(isRecording(context.state.phase) ? .red : .blue)
            } compactTrailing: {
                Text(isRecording(context.state.phase) ? "聆听" : "待命")
                    .font(.caption2.bold())
                    .foregroundStyle(isRecording(context.state.phase) ? .red : .secondary)
            } minimal: {
                Image(systemName: "mic.fill")
                    .foregroundStyle(isRecording(context.state.phase) ? .red : .blue)
            }
        }
    }

    private func isRecording(_ phase: VoiceDaemonPhase) -> Bool {
        phase == .listening || phase == .holding || phase == .preparing
    }
}
#endif
