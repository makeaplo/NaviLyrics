import SwiftUI

/// Native iOS sheet for configuring playback sleep timers.
struct SleepTimerSheet: View {
    @Environment(SleepTimerController.self) private var sleepTimer
    @Environment(PlayerStore.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if sleepTimer.isActive, let badge = sleepTimer.badgeText {
                    Section {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("当前睡眠定时运行中")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(badge)
                                    .font(.title2.bold().monospacedDigit())
                                    .foregroundStyle(.purple)
                            }
                            Spacer()
                            Button("取消定时", role: .destructive) {
                                sleepTimer.cancel()
                                player.refreshSleepTimerPreloadState()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section {
                    ForEach(SleepTimerController.Preset.allCases) { preset in
                        Button {
                            sleepTimer.start(preset: preset)
                            player.refreshSleepTimerPreloadState()
                            dismiss()
                        } label: {
                            HStack {
                                Text(preset.title)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if isPresetActive(preset) {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("定时结束后将自动暂停播放；无需保持屏幕常亮。")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("睡眠定时")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    private func isPresetActive(_ preset: SleepTimerController.Preset) -> Bool {
        switch (preset, sleepTimer.mode) {
        case (.endOfCurrentTrack, .endOfCurrentTrack):
            return true
        default:
            return false
        }
    }
}
