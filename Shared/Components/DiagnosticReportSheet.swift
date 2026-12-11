import SwiftUI
import UIKit

/// One-tap issue & playback diagnostic report exporter so real-device sync/playback logs
/// can be copied directly into chat or AirDropped as a `.txt` file.
struct DiagnosticReportSheet: View {
    let snapshot: PlaybackDiagnosticsLog.LivePlaybackSnapshot?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedCategory = "歌词与进度/声音对不上"
    @State private var userNote = ""
    @State private var copiedFeedback = false
    @State private var exportedFileURL: ExportedDiagnosticFile?

    private let categories = [
        "歌词与进度/声音对不上",
        "重启后进度/歌词异常",
        "拖动进度条后错位",
        "卡加载 / 无法播放",
        "歌词缺失 / 翻译异常",
        "其他问题",
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("问题类型") {
                    Picker("分类", selection: $selectedCategory) {
                        ForEach(categories, id: \.self) { category in
                            Text(category).tag(category)
                        }
                    }
                    .pickerStyle(.menu)

                    TextField(
                        "补充说明（可选，例如：第 2 分钟左右声音还在前一段）",
                        text: $userNote,
                        axis: .vertical
                    )
                    .lineLimit(2...4)
                }

                if let snapshot {
                    Section("当前采集到的实时状态") {
                        LabeledContent("歌曲", value: snapshot.title)
                        LabeledContent(
                            "格式",
                            value: [
                                snapshot.suffix.uppercased(),
                                snapshot.bitRate.map { "\($0) kbps" },
                            ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                        )
                        LabeledContent(
                            "播放器进度 / 底层时钟",
                            value: "\(PlaybackDiagnosticsLog.fmtSeconds(snapshot.storeProgress)) / \(snapshot.itemCurrentTime.map { PlaybackDiagnosticsLog.fmtSeconds($0) } ?? "nil")"
                        )
                        LabeledContent(
                            "曲目时长 / 流时长",
                            value: "\(PlaybackDiagnosticsLog.fmtSeconds(snapshot.songDuration)) / \(snapshot.itemDuration.map { PlaybackDiagnosticsLog.fmtSeconds($0) } ?? "nil")"
                        )
                        if let lyricText = snapshot.highlightedLyricText {
                            LabeledContent("当前高亮歌词") {
                                Text(lyricText)
                                    .lineLimit(1)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        let report = generateReport()
                        UIPasteboard.general.string = report
                        copiedFeedback = true
                    } label: {
                        Label(
                            copiedFeedback ? "已复制诊断报告（可直接粘贴发送）" : "一键复制诊断报告",
                            systemImage: copiedFeedback ? "checkmark.circle.fill" : "doc.on.doc"
                        )
                        .foregroundStyle(copiedFeedback ? .green : .accentColor)
                    }

                    Button {
                        let report = generateReport()
                        if let url = PlaybackDiagnosticsLog.shared.exportReportFile(content: report) {
                            exportedFileURL = ExportedDiagnosticFile(url: url)
                        }
                    } label: {
                        Label("导出 / 隔空投送 .txt 日志文件", systemImage: "square.and.arrow.up")
                    }
                } header: {
                    Text("提交诊断信息")
                } footer: {
                    Text("诊断报告仅包含播放时间轴、AVPlayer 状态、缓冲区间与歌词时间戳（已自动脱敏，绝不包含密码、服务器 Token 或 DeepSeek API Key）。当前已记录 \(PlaybackDiagnosticsLog.shared.entryCount) 条事件。")
                }
            }
            .navigationTitle("问题诊断与反馈")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $exportedFileURL) { item in
                ShareSheet(activityItems: [item.url])
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func generateReport() -> String {
        PlaybackDiagnosticsLog.shared.record(
            category: "User",
            event: "issueReportCreated",
            fields: [
                "category": selectedCategory,
                "note": userNote,
            ]
        )
        return PlaybackDiagnosticsLog.shared.buildReport(
            issueCategory: selectedCategory,
            userNote: userNote,
            snapshot: snapshot
        )
    }
}

private struct ExportedDiagnosticFile: Identifiable {
    let id = UUID()
    let url: URL
}
