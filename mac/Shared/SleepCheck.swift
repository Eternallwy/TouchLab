import CoreGraphics

// One set of limits for the GUI, the probe, and its hard watchdog.
enum SleepCheck {
    static let lockLimit = 15
    static let waitLimit = 90
    static let afterDark = 30
    static let watchdog = lockLimit + waitLimit + afterDark + 5
    static let instructions = "准备完成。请在 \(lockLimit) 秒内按 ⌃⌘Q 手动锁屏。两屏熄灭后再等 \(afterDark) 秒解锁，期间不要碰键鼠。若一直未熄屏，锁屏满 \(waitLimit + 5) 秒后解锁。"
    static let prompt = "请确保能现场解锁。看到「准备完成」再按 ⌃⌘Q。全部熄屏后逐屏对比整屏采集与排除触界自身的采集。可能点亮屏幕。两屏熄灭后再等 \(afterDark) 秒解锁，若一直未熄屏，锁屏满 \(waitLimit + 5) 秒后解锁。"
}

enum DisplayFilter: String, CaseIterable {
    case direct = "A 整屏"
    case excludingSelf = "B 排除触界自身"
}

struct CaptureTrial: Equatable {
    let id: CGDirectDisplayID
    let filter: DisplayFilter
}

struct CapturePlan {
    let trials: [CaptureTrial]
    let filters: [DisplayFilter]
    let frameWait: Duration
    private let required: Set<CGDirectDisplayID>
    private var successes: [DisplayFilter: Set<CGDirectDisplayID>] = [:]

    init(ids: [CGDirectDisplayID], asleep: Bool, canExcludeSelf: Bool) {
        required = Set(ids)
        let modes = asleep && canExcludeSelf ? DisplayFilter.allCases : [.direct]
        filters = modes
        // Vary which filter goes first on successive displays, never overlap streams.
        trials = ids.enumerated().flatMap { index, id in
            let ordered = index.isMultiple(of: 2) ? modes : Array(modes.reversed())
            return ordered.map { CaptureTrial(id: id, filter: $0) }
        }
        // Reserve 10 seconds after darkness for the stable-sleep gate, queries and start/stop.
        let budget = (SleepCheck.afterDark - 10) * 1000 / max(1, trials.count)
        frameWait = .milliseconds(asleep ? min(5000, budget) : 1200)
    }

    mutating func markSuccess(_ trial: CaptureTrial) {
        guard trials.contains(trial) else { return }
        successes[trial.filter, default: []].insert(trial.id)
    }

    func count(_ filter: DisplayFilter) -> Int { successes[filter]?.count ?? 0 }
    var successful: [DisplayFilter] {
        guard !required.isEmpty else { return [] }
        return filters.filter { successes[$0] == required }
    }
    var summary: String {
        filters.map { "\($0.rawValue) \(count($0))/\(required.count) 屏有效" }.joined(separator: "，")
    }
}
