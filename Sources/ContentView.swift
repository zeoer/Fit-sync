import SwiftUI
import HealthKit
import AppIntents

// MARK: - 1. 真实作息步数模拟引擎

struct WalkingBurst: Sendable {
    let start: Date
    let end: Date
    let steps: Int
    let distanceMeters: Double
}

struct DayGenerationSummary: Identifiable, Sendable {
    let id = UUID()
    let date: Date
    let totalSteps: Int
    let totalDistanceKm: Double
    let burstCount: Int
}

struct GenerationReport: Sendable {
    let days: [DayGenerationSummary]
    let totalSteps: Int
    let sampleCount: Int
}

enum StepSimulator {
    private struct DailyWindow {
        let startMinute: Int
        let endMinute: Int
        let burstCountRange: ClosedRange<Int>
        let stepsRange: ClosedRange<Int>
    }

    // 7 个贴近真实人类的日常活动时段（00:00-07:20 睡眠期保持 0 步）
    private static let windows: [DailyWindow] = [
        DailyWindow(startMinute: 7 * 60 + 20,  endMinute: 9 * 60 + 20,  burstCountRange: 4...6, stepsRange: 340...520),
        DailyWindow(startMinute: 9 * 60 + 30,  endMinute: 11 * 60 + 45, burstCountRange: 3...5, stepsRange: 140...280),
        DailyWindow(startMinute: 11 * 60 + 55, endMinute: 13 * 60 + 35, burstCountRange: 3...5, stepsRange: 320...500),
        DailyWindow(startMinute: 14 * 60 + 0,  endMinute: 17 * 60 + 30, burstCountRange: 4...6, stepsRange: 150...290),
        DailyWindow(startMinute: 17 * 60 + 45, endMinute: 20 * 60 + 15, burstCountRange: 7...9, stepsRange: 520...700),
        DailyWindow(startMinute: 18 * 60 + 15, endMinute: 21 * 60 + 30, burstCountRange: 1...5, stepsRange: 420...760),
        DailyWindow(startMinute: 20 * 60 + 30, endMinute: 22 * 60 + 40, burstCountRange: 2...4, stepsRange: 160...310)
    ]

    static func generateBursts(
        for date: Date,
        minDailySteps: Int,
        clampToNow: Bool
    ) -> [WalkingBurst] {
        let calendar = Calendar.current
        let dayStart = calendar.startOfDay(for: date)
        let hardEndLimit = clampToNow
            ? Date()
            : dayStart.addingTimeInterval(23 * 3600 + 35 * 60)

        var rawCandidates: [(startSec: Double, steps: Int)] = []

        for w in windows {
            let count = Int.random(in: w.burstCountRange)
            let lowSec = Double(w.startMinute * 60)
            let highSec = Double(max(w.startMinute * 60 + 60, w.endMinute * 60 - 240))
            for _ in 0..<count {
                rawCandidates.append((Double.random(in: lowSec...highSec), Int.random(in: w.stepsRange)))
            }
        }

        if !clampToNow {
            var currentTotal = rawCandidates.reduce(0) { $0 + $1.steps }
            let targetWithJitter = minDailySteps + Int.random(in: 200...1800)
            var guardLoops = 0
            while currentTotal < targetWithJitter && guardLoops < 15 {
                let extraSteps = Int.random(in: 380...680)
                let extraStartSec = Double.random(in: (17 * 3600 + 50 * 60)...(21 * 3600 + 40 * 60))
                rawCandidates.append((extraStartSec, extraSteps))
                currentTotal += extraSteps
                guardLoops += 1
            }
        }

        rawCandidates.sort { $0.startSec < $1.startSec }

        var bursts: [WalkingBurst] = []
        var lastEndDate = dayStart

        for item in rawCandidates {
            let proposedStart = dayStart.addingTimeInterval(item.startSec)
            let actualStart = max(proposedStart, lastEndDate.addingTimeInterval(Double.random(in: 20...110)))

            let cadencePerMin = Double.random(in: 88...116)
            let durationSec = max(25.0, (Double(item.steps) / cadencePerMin) * 60.0 + Double.random(in: -6...6))
            let actualEnd = actualStart.addingTimeInterval(durationSec)

            if actualEnd > hardEndLimit { continue }

            let distanceMeters = Double(item.steps) * Double.random(in: 0.68...0.78)
            bursts.append(WalkingBurst(start: actualStart, end: actualEnd, steps: item.steps, distanceMeters: distanceMeters))
            lastEndDate = actualEnd
        }

        return bursts
    }
}

// MARK: - 2. HealthKit 分批写入与清理服务

enum HealthStepError: LocalizedError {
    case unavailable
    case invalidDays
    case noSamplesGenerated

    var errorDescription: String? {
        switch self {
        case .unavailable: return "当前设备不支持 Apple 健康（请使用 iPhone 真机运行）"
        case .invalidDays: return "请输入 1 到 365 之间的有效天数"
        case .noSamplesGenerated: return "当前时间点之前暂无可写入的时段（如凌晨 07:20 前选择今天）"
        }
    }
}

enum HealthStepService {
    private static let stepType = HKQuantityType(.stepCount)
    private static let distanceType = HKQuantityType(.distanceWalkingRunning)

    static func requestAuthorization(includeDistance: Bool) async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw HealthStepError.unavailable }
        let store = HKHealthStore()
        var shareTypes: Set<HKSampleType> = [stepType]
        if includeDistance { shareTypes.insert(distanceType) }
        try await store.requestAuthorization(toShare: shareTypes, read: [])
    }

    static func writeSimulatedDays(
        daysCount: Int,
        includeToday: Bool,
        minDailySteps: Int,
        includeDistance: Bool,
        onProgress: (@Sendable (Int, Int) async -> Void)? = nil
    ) async throws -> GenerationReport {
        guard HKHealthStore.isHealthDataAvailable() else { throw HealthStepError.unavailable }
        guard (1...365).contains(daysCount) else { throw HealthStepError.invalidDays }

        let store = HKHealthStore()
        let calendar = Calendar.current
        let today = Date()
        let device = HKDevice.local()
        let offsets = includeToday ? Array(0..<daysCount) : Array(1...daysCount)

        var summaries: [DayGenerationSummary] = []
        var totalSamplesSaved = 0

        // 按天分批写入，支持 15/30/90 天大批量回填且不卡顿
        for (idx, offset) in offsets.enumerated() {
            await onProgress?(idx + 1, offsets.count)

            guard let targetDate = calendar.date(byAdding: .day, value: -offset, to: today) else {
                continue
            }
            let bursts = StepSimulator.generateBursts(
                for: targetDate,
                minDailySteps: minDailySteps,
                clampToNow: (offset == 0)
            )
            guard !bursts.isEmpty else { continue }

            var dayObjects: [HKObject] = []
            var daySteps = 0
            var dayMeters = 0.0

            for b in bursts {
                dayObjects.append(HKQuantitySample(
                    type: stepType,
                    quantity: HKQuantity(unit: .count(), doubleValue: Double(b.steps)),
                    start: b.start,
                    end: b.end,
                    device: device,
                    metadata: nil
                ))

                if includeDistance {
                    dayObjects.append(HKQuantitySample(
                        type: distanceType,
                        quantity: HKQuantity(unit: .meter(), doubleValue: b.distanceMeters),
                        start: b.start,
                        end: b.end,
                        device: device,
                        metadata: nil
                    ))
                }
                daySteps += b.steps
                dayMeters += b.distanceMeters
            }

            try await store.save(dayObjects)
            totalSamplesSaved += dayObjects.count

            summaries.append(DayGenerationSummary(
                date: targetDate,
                totalSteps: daySteps,
                totalDistanceKm: dayMeters / 1000.0,
                burstCount: bursts.count
            ))
        }

        guard totalSamplesSaved > 0 else { throw HealthStepError.noSamplesGenerated }

        return GenerationReport(
            days: summaries,
            totalSteps: summaries.reduce(0) { $0 + $1.totalSteps },
            sampleCount: totalSamplesSaved
        )
    }

    static func deleteAllOwnSamples() async throws -> Int {
        guard HKHealthStore.isHealthDataAvailable() else { throw HealthStepError.unavailable }
        let store = HKHealthStore()
        let predicate = HKQuery.predicateForObjects(from: HKSource.default())

        var deletedTotal = try await store.deleteObjects(of: stepType, predicate: predicate)
        if let distDeleted = try? await store.deleteObjects(of: distanceType, predicate: predicate) {
            deletedTotal += distDeleted
        }
        return deletedTotal
    }
}

// MARK: - 3. 快捷指令自动化接口（来源仍为本 App）

struct SyncTodayStepsIntent: AppIntent {
    static let title: LocalizedStringResource = "写入今日模拟步数"
    static let description = IntentDescription("以本 App 为数据源，写入今日真实作息随机步数（保底 >10,000 步）")
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let report = try await HealthStepService.writeSimulatedDays(
            daysCount: 1,
            includeToday: true,
            minDailySteps: 10500,
            includeDistance: true
        )
        return .result(dialog: IntentDialog("已写入今日 \(report.totalSteps) 步（\(report.sampleCount) 条样本）"))
    }
}

// MARK: - 4. 主界面（支持 1/7/15/30 天快捷选择 + 手动输入任意天数）

struct ContentView: View {
    private let presetDays = [1, 7, 15, 30]

    @State private var daysCount: Int = 7
    @State private var daysText: String = "7"
    @State private var includeToday: Bool = false
    @State private var minDailySteps: Int = 10500
    @State private var includeDistance: Bool = true

    @State private var isWorking: Bool = false
    @State private var statusMessage: String = "首次使用请先点击「授权 Apple 健康写入权限」"
    @State private var isError: Bool = false
    @State private var lastReport: GenerationReport?
    @State private var showDeleteConfirm: Bool = false
    @FocusState private var isDaysFocused: Bool

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd (E)"
        df.locale = Locale(identifier: "zh_CN")
        return df
    }()

    var body: some View {
        NavigationStack {
            Form {
                Section("回填天数设置") {
                    // 快捷预设：1天 / 7天 / 15天 / 30天
                    HStack(spacing: 10) {
                        ForEach(presetDays, id: \.self) { preset in
                            Button {
                                daysCount = preset
                                daysText = "\(preset)"
                                isDaysFocused = false
                            } label: {
                                Text("过去\(preset)天")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(daysCount == preset ? Color.accentColor : Color.secondary.opacity(0.15))
                                    .foregroundStyle(daysCount == preset ? .white : .primary)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)

                    // 手动精准指定任意天数（支持键盘输入 + 微调）
                    HStack {
                        Text("手动指定天数")
                        Spacer()
                        TextField("1-365", text: $daysText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 72)
                            .textFieldStyle(.roundedBorder)
                            .focused($isDaysFocused)
                            .onChange(of: daysText) { _, newValue in
                                let filtered = newValue.filter(\.isNumber)
                                if filtered != newValue { daysText = filtered }
                                if let val = Int(filtered), val >= 1 {
                                    daysCount = min(val, 365)
                                }
                            }
                        Text("天")
                            .foregroundStyle(.secondary)
                    }

                    Toggle("包含今天（仅写当前时间前）", isOn: $includeToday)
                }

                Section("步数模拟参数") {
                    Stepper("每日保底：\(minDailySteps) 步", value: $minDailySteps, in: 10000...25000, step: 500)
                    Toggle("同步写入匹配步行距离", isOn: $includeDistance)
                }

                Section("操作") {
                    Button {
                        isDaysFocused = false
                        Task { await authorize() }
                    } label: {
                        Label("1. 授权 Apple 健康写入权限", systemImage: "heart.text.square")
                    }
                    .disabled(isWorking)

                    Button {
                        isDaysFocused = false
                        Task { await runGeneration() }
                    } label: {
                        HStack {
                            Label("2. 写入过去 \(daysCount) 天模拟步数", systemImage: "figure.walk")
                            Spacer()
                            if isWorking { ProgressView() }
                        }
                    }
                    .disabled(isWorking)
                }

                Section("运行状态") {
                    Text(statusMessage)
                        .font(.subheadline)
                        .foregroundStyle(isError ? .red : .secondary)

                    if let report = lastReport {
                        ForEach(report.days) { day in
                            HStack {
                                Text(Self.dateFormatter.string(from: day.date))
                                    .font(.callout)
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text("\(day.totalSteps) 步").font(.callout.bold())
                                    Text(String(format: "%.2f km · %d 波次", day.totalDistanceKm, day.burstCount))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("数据清理") {
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("一键清空本 App 写入的所有记录", systemImage: "trash")
                    }
                    .disabled(isWorking)
                }
            }
            .navigationTitle("FitSync")
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        syncDaysText()
                        isDaysFocused = false
                    }
                }
            }
            .alert("确认清空数据？", isPresented: $showDeleteConfirm) {
                Button("取消", role: .cancel) {}
                Button("全部删除", role: .destructive) {
                    Task { await deleteOwnData() }
                }
            } message: {
                Text("仅删除由本 App 写入的步数与距离记录，不会影响 iPhone 或 Apple Watch 的真实健康数据。")
            }
        }
    }

    private func syncDaysText() {
        let parsed = Int(daysText) ?? daysCount
        daysCount = min(max(parsed, 1), 365)
        daysText = "\(daysCount)"
    }

    private func authorize() async {
        isWorking = true
        isError = false
        defer { isWorking = false }

        do {
            try await HealthStepService.requestAuthorization(includeDistance: includeDistance)
            statusMessage = "已弹出健康授权页，请确保打开「步数」和「步行+跑步距离」的写入权限。"
        } catch {
            isError = true
            statusMessage = "授权失败：\(error.localizedDescription)"
        }
    }

    private func runGeneration() async {
        syncDaysText()
        isWorking = true
        isError = false
        defer { isWorking = false }

        do {
            let report = try await HealthStepService.writeSimulatedDays(
                daysCount: daysCount,
                includeToday: includeToday,
                minDailySteps: minDailySteps,
                includeDistance: includeDistance
            ) { current, total in
                await MainActor.run {
                    statusMessage = "正在分批写入第 \(current) / \(total) 天..."
                }
            }
            lastReport = report
            statusMessage = "写入完成：共 \(report.days.count) 天，合计 \(report.totalSteps) 步（\(report.sampleCount) 条样本）。"
        } catch {
            isError = true
            statusMessage = "写入失败：\(error.localizedDescription)"
        }
    }

    private func deleteOwnData() async {
        isWorking = true
        isError = false
        defer { isWorking = false }

        do {
            let count = try await HealthStepService.deleteAllOwnSamples()
            lastReport = nil
            statusMessage = "清理完成：共删除本 App 写入的 \(count) 条记录。"
        } catch {
            isError = true
            statusMessage = "清理失败：\(error.localizedDescription)"
        }
    }
}

#Preview {
    ContentView()
}
