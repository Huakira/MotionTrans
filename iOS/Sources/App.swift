import SwiftUI

@main
struct MotionTransApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

@MainActor
final class ImportModel: ObservableObject {
    @Published var isRunning = false
    @Published var sources: [ImportSource] = []
    @Published var statusText = "点击「添加」选择安卓动态照片文件或文件夹。"
    @Published var progress = 0.0
    @Published var progressText = ""
    @Published var summary: ImportSummary?
    @Published var history: [ImportSummary] = []
    // 醒图等相机不写 EXIF 时间；仅当没有任何常见 EXIF 时间时，用文件修改时间回填。
    @AppStorage("fileTimeFallback") var fileTimeFallback: Bool = true

    private var accessedRoots: [URL] = []

    init() { history = loadHistory() }

    var totalLive: Int { sources.reduce(0) { $0 + $1.live } }
    var totalStill: Int { sources.reduce(0) { $0 + $1.still } }
    var totalVideo: Int { sources.reduce(0) { $0 + $1.video } }
    var totalSkipped: Int { sources.reduce(0) { $0 + $1.skipped } }
    var totalMedia: Int { totalLive + totalStill + totalVideo }

    func addSelection(_ roots: [URL]) {
        guard !isRunning else { return }
        var newRoots: [URL] = []
        for root in roots where root.startAccessingSecurityScopedResource() {
            accessedRoots.append(root)
            newRoots.append(root)
        }
        statusText = "正在扫描 \(newRoots.count) 个项目..."
        Task.detached(priority: .userInitiated) {
            let scanned = newRoots.map { scanSource($0) }
            await MainActor.run {
                var seen = Set(self.sources.map { $0.url.standardizedFileURL.path })
                var merged = self.sources
                for s in scanned where seen.insert(s.url.standardizedFileURL.path).inserted { merged.append(s) }
                self.sources = merged.sorted { $0.url.path < $1.url.path }
                self.summary = nil
                self.statusText = self.sources.isEmpty ? "没有找到可导入的项目。" : ""
            }
        }
    }

    func remove(_ source: ImportSource) { sources.removeAll { $0.id == source.id } }

    func clearQueue() {
        sources.removeAll()
        stopAccess()
        statusText = "点击「添加」选择安卓动态照片文件或文件夹。"
    }

    private func stopAccess() {
        for url in accessedRoots { url.stopAccessingSecurityScopedResource() }
        accessedRoots.removeAll()
    }

    func startImport() {
        guard totalMedia > 0, !isRunning else { return }
        isRunning = true
        summary = nil
        progress = 0

        var files: [URL] = []
        var skippedItems: [ResultItem] = []
        for source in sources {
            for f in expandMediaURLs([source.url]) {
                if classify(f) == .unsupported {
                    skippedItems.append(ResultItem(name: f.lastPathComponent, reason: "非媒体文件"))
                } else {
                    files.append(f)
                }
            }
        }
        let total = files.count
        progressText = "0/\(total)"

        let fileTimeFallback = self.fileTimeFallback
        Task.detached(priority: .userInitiated) {
            let base = dateAlbumBase()
            let album: String
            do {
                album = try PhotosImporter.nextIndexedAlbumName(base: base)
            } catch {
                await MainActor.run {
                    self.isRunning = false
                    self.summary = ImportSummary(date: Date(), album: base, live: 0, still: 0, video: 0,
                                                 failed: total, skipped: skippedItems.count, hdr: 0,
                                                 failedItems: [ResultItem(name: "照片权限", reason: "\(error)")],
                                                 skippedItems: skippedItems)
                    self.clearQueue()
                }
                return
            }

            let converter = LivePhotoConverter(album: album, fileTimeFallback: fileTimeFallback)
            var live = 0, still = 0, video = 0, hdr = 0
            var failedItems: [ResultItem] = []
            for (index, url) in files.enumerated() {
                do {
                    let outcome = try converter.convert(url)
                    switch outcome.kind {
                    case .live: live += 1
                    case .still: still += 1
                    case .video: video += 1
                    }
                    if outcome.isUltraHDR { hdr += 1 }
                } catch {
                    failedItems.append(ResultItem(name: url.lastPathComponent, reason: "\(error)"))
                }
                let done = index + 1
                await MainActor.run {
                    self.progress = total > 0 ? Double(done) / Double(total) : 0
                    self.progressText = "\(done)/\(total)"
                }
            }

            let sum = ImportSummary(date: Date(), album: album, live: live, still: still, video: video,
                                    failed: failedItems.count, skipped: skippedItems.count, hdr: hdr,
                                    failedItems: failedItems, skippedItems: skippedItems)
            await MainActor.run {
                self.isRunning = false
                self.progress = 1
                self.summary = sum
                self.history.insert(sum, at: 0)
                saveHistory(self.history)
                self.clearQueue()
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var model = ImportModel()
    @State private var showPicker = false
    @State private var showHistory = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    actionBar
                    if model.isRunning {
                        progressSection
                    } else if !model.sources.isEmpty {
                        queueSection
                    }
                    if let summary = model.summary {
                        SummaryCard(summary: summary)
                    }
                }
                .padding(16)
            }
            .navigationTitle("实况照片导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showHistory = true
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                }
            }
            .sheet(isPresented: $showPicker) {
                DocumentPicker { urls in model.addSelection(urls) }
                    .ignoresSafeArea()
            }
            .sheet(isPresented: $showHistory) {
                HistoryView(history: model.history)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("把安卓 / OPPO 动态照片转成 iPhone Live Photo")
                .font(.headline)
            Text("每次导入进一个带日期编号的相簿（motiontrans_MMDD_N）。视频只做无损封装，失败会报错让你核查，不做有损重编码。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !model.statusText.isEmpty {
                Text(model.statusText).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button {
                showPicker = true
            } label: {
                Label("添加", systemImage: "plus")
            }
            .disabled(model.isRunning)

            Spacer()

            Toggle(isOn: $model.fileTimeFallback) {
                Text("缺失时间用文件时间补")
            }
            .toggleStyle(.switch)
            .disabled(model.isRunning)
            .help("醒图等相机不写 EXIF 拍摄时间。开启后，仅当没有任何常见 EXIF 时间时用文件修改时间补齐，避免 Photos 用导入时间。")

            if !model.sources.isEmpty && !model.isRunning {
                Button("清空") { model.clearQueue() }
                Button("开始导入") { model.startImport() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.totalMedia == 0)
            }
        }
    }

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("待导入").font(.subheadline.bold())
                Text("共 \(model.totalMedia)").font(.caption).foregroundStyle(.secondary)
                if model.totalLive > 0 { Text("实况 \(model.totalLive)").font(.caption).foregroundStyle(.blue) }
                if model.totalStill > 0 { Text("静态 \(model.totalStill)").font(.caption).foregroundStyle(.teal) }
                if model.totalVideo > 0 { Text("视频 \(model.totalVideo)").font(.caption).foregroundStyle(.purple) }
                if model.totalSkipped > 0 { Text("跳过 \(model.totalSkipped)").font(.caption).foregroundStyle(.orange) }
            }
            ForEach(model.sources) { source in
                sourceRow(source)
                Divider()
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func sourceRow(_ source: ImportSource) -> some View {
        HStack(spacing: 10) {
            Image(systemName: source.isDirectory ? "folder.fill" : (source.kind ?? .still).systemImage)
                .foregroundStyle(source.isDirectory ? Color.orange : (source.kind ?? .still).tint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(source.name).lineLimit(1).truncationMode(.middle)
                if source.isDirectory {
                    Text(folderSubtitle(source)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !source.isDirectory {
                Text((source.kind ?? .still).label).font(.caption).foregroundStyle(.secondary)
            }
            Button {
                model.remove(source)
            } label: {
                Image(systemName: "minus.circle.fill").foregroundStyle(.red)
            }
            .buttonStyle(.plain)
        }
    }

    private func folderSubtitle(_ source: ImportSource) -> String {
        var parts: [String] = ["\(source.mediaCount) 个媒体"]
        var detail: [String] = []
        if source.live > 0 { detail.append("实况 \(source.live)") }
        if source.still > 0 { detail.append("静态 \(source.still)") }
        if source.video > 0 { detail.append("视频 \(source.video)") }
        if !detail.isEmpty { parts.append("（" + detail.joined(separator: " ") + "）") }
        if source.skipped > 0 { parts.append("· 跳过 \(source.skipped)") }
        return parts.joined(separator: " ")
    }

    private var progressSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: model.progress)
            HStack {
                Text("正在导入... \(model.progressText)")
                Spacer()
                Text("\(Int(model.progress * 100))%")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct SummaryCard: View {
    let summary: ImportSummary
    @State private var showFailed = true
    @State private var showSkipped = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(summary.isFullSuccess ? "✅ 导入完成" : "⚠️ 导入完成（有需要确认的项）")
                    .font(.headline)
                Spacer()
                if !summary.album.isEmpty {
                    Text(summary.album).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 18) {
                stat("成功", summary.success, .green)
                stat("实况", summary.live, .blue)
                stat("静态", summary.still, .teal)
                stat("视频", summary.video, .purple)
                if summary.failed > 0 { stat("失败", summary.failed, .red) }
                if summary.skipped > 0 { stat("跳过", summary.skipped, .orange) }
            }
            if summary.hdr > 0 {
                Text("提示：\(summary.hdr) 个实况保留了 UltraHDR/gain map")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(summary.conclusion).font(.callout)
            if !summary.failedItems.isEmpty {
                DisclosureGroup(isExpanded: $showFailed) {
                    resultList(summary.failedItems)
                } label: {
                    Label("失败文件 \(summary.failedItems.count)", systemImage: "xmark.octagon")
                        .foregroundStyle(.red)
                }
            }
            if !summary.skippedItems.isEmpty {
                DisclosureGroup(isExpanded: $showSkipped) {
                    resultList(summary.skippedItems)
                } label: {
                    Label("跳过文件 \(summary.skippedItems.count)", systemImage: "minus.circle")
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
        .background(summary.isFullSuccess ? Color.green.opacity(0.10) : Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func stat(_ label: String, _ value: Int, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(value)").font(.title3.bold()).foregroundStyle(color)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func resultList(_ items: [ResultItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(items) { it in
                VStack(alignment: .leading, spacing: 1) {
                    Text(it.name).font(.caption.monospaced())
                    if !it.reason.isEmpty {
                        Text(it.reason).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .textSelection(.enabled)
    }
}

struct HistoryView: View {
    let history: [ImportSummary]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if history.isEmpty {
                    Text("还没有导入记录").foregroundStyle(.secondary)
                } else {
                    List(history) { s in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(s.isFullSuccess ? "✅" : "⚠️")
                                Text(s.album.isEmpty ? "(未命名相册)" : s.album).font(.body.bold())
                                Spacer()
                                Text(historyDateString(s.date)).font(.caption).foregroundStyle(.secondary)
                            }
                            Text("成功 \(s.success)（实况 \(s.live) 静态 \(s.still) 视频 \(s.video)） · 失败 \(s.failed) · 跳过 \(s.skipped)")
                                .font(.caption).foregroundStyle(.secondary)
                            if !s.failedItems.isEmpty {
                                Text("失败：" + s.failedItems.map { $0.name }.joined(separator: "、"))
                                    .font(.caption2).foregroundStyle(.red)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("导入历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
