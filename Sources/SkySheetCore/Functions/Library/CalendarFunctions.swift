import Foundation

/// 日期时间函数里补的一批（2026-12-24）：时刻、工作日、第几周、按年折算。
enum CalendarFunctions {
    static let all: [FunctionSpec] = [
        FunctionSpec("NOW", 0...0, { arguments in .number(Decimal(arguments.context.todaySerial) + arguments.context.dayFraction) }),
        FunctionSpec("TIME", 3...3, { arguments throws(CellError) in
            var seconds = 0
            for (index, unit) in [3600, 60, 1].enumerated() {
                let part = try arguments.integer(index)
                guard abs(part) <= 32_767 else { throw CellError.num }
                seconds += part * unit
            }
            guard seconds >= 0 else { throw CellError.num }
            return .number(Decimal(seconds % 86_400) / 86_400)
        }),
        clock("HOUR") { $0 / 3600 }, clock("MINUTE") { $0 / 60 % 60 }, clock("SECOND") { $0 % 60 },
        FunctionSpec("DATEVALUE", 1...1, { arguments throws(CellError) in
            guard let day = try dated(arguments).day else { throw CellError.value }
            return .number(Decimal(day))
        }),
        FunctionSpec("TIMEVALUE", 1...1, { arguments throws(CellError) in
            let time = try dated(arguments).time
            return .number(time - DecimalMath.floor(time))
        }),
        FunctionSpec("NETWORKDAYS", 2...3, takes: ParameterKinds(.value, .value, .range), { arguments throws(CellError) in
            let first = try serial(arguments, 0), last = try serial(arguments, 1)
            let holidays = try holidays(arguments, 2)
            let count = (min(first, last)...max(first, last)).count { isWorkday($0, holidays, arguments) }
            return .number(Decimal(first <= last ? count : -count))
        }),
        FunctionSpec("WORKDAY", 2...3, takes: ParameterKinds(.value, .value, .range), { arguments throws(CellError) in
            var day = try serial(arguments, 0)
            var left = try arguments.integer(1)
            let holidays = try holidays(arguments, 2)
            let step = left < 0 ? -1 : 1
            while left != 0 {
                day += step
                guard day >= 0, day <= DateSerial.maximumSerial(system: arguments.context.dateSystem) else { throw CellError.num }
                if isWorkday(day, holidays, arguments) { left -= step }
            }
            return .number(Decimal(day))
        }),
        FunctionSpec("WEEKNUM", 1...2, weekNumber),
        FunctionSpec("ISOWEEKNUM", 1...1, { arguments throws(CellError) in .number(Decimal(try isoWeek(try serial(arguments, 0), arguments))) }),
        FunctionSpec("DAYS360", 2...3, { arguments throws(CellError) in
            let first = try civil(arguments, 0), last = try civil(arguments, 1)
            return .number(Decimal(days360(first, last, european: try arguments.bool(2, default: false), endOfFebruary: true)))
        }),
        FunctionSpec("YEARFRAC", 2...3, yearFraction),
    ]

    private static func serial(_ arguments: FunctionArguments, _ index: Int) throws(CellError) -> Int {
        let value = try arguments.number(index)
        guard value >= 0, let serial = DecimalMath.int(DecimalMath.floor(value)),
              serial <= DateSerial.maximumSerial(system: arguments.context.dateSystem) else { throw CellError.num }
        return serial
    }

    private static func civil(_ arguments: FunctionArguments, _ index: Int) throws(CellError) -> CivilDate {
        try DateMath.civil(try serial(arguments, index), system: arguments.context.dateSystem)
    }

    /// 一天里的第几秒，四舍五入到秒：0.5 是 12:00:00。
    private static func clock(_ name: String, _ part: @escaping @Sendable (Int) -> Int) -> FunctionSpec {
        FunctionSpec(name, 1...1, { arguments throws(CellError) in
            let number = try arguments.number(0)
            guard number >= 0, number < Decimal(DateSerial.maximumSerial(system: arguments.context.dateSystem) + 1) else { throw CellError.num }
            let seconds = DecimalMath.int(DecimalMath.round((number - DecimalMath.floor(number)) * 86_400, scale: 0)) ?? 0
            return .number(Decimal(part(seconds % 86_400)))
        })
    }

    private static func dated(_ arguments: FunctionArguments) throws(CellError) -> DateText.Value {
        let value = arguments.scalar(0)
        if case .error(let error) = value { throw error }
        guard case .text(let text) = value,
              let parsed = DateText.parse(text.trimmingCharacters(in: .whitespacesAndNewlines), system: arguments.context.dateSystem)
        else { throw CellError.value }
        return parsed
    }

    // MARK: - 工作日

    private static func holidays(_ arguments: FunctionArguments, _ index: Int) throws(CellError) -> Set<Int> {
        guard !arguments.isOmitted(index) else { return [] }
        var result: Set<Int> = []
        for value in try arguments.matrix(index).values where value != .empty {
            if case .bool = value { throw CellError.value }
            guard let day = DecimalMath.int(DecimalMath.floor(try Coercion.number(value))) else { throw CellError.value }
            result.insert(day)
        }
        return result
    }

    private static func isWorkday(_ serial: Int, _ holidays: Set<Int>, _ arguments: FunctionArguments) -> Bool {
        let weekday = DateSerial.weekday(serial: serial, system: arguments.context.dateSystem)
        return weekday != 1 && weekday != 7 && !holidays.contains(serial)
    }

    // MARK: - 第几周

    /// WEEKNUM(日期, [从星期几起=1])：含 1 月 1 日的是第 1 周；21 是 ISO 的算法。
    private static func weekNumber(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let day = try serial(arguments, 0)
        let type = try arguments.integer(1, default: 1)
        if type == 21 { return .number(Decimal(try isoWeek(day, arguments))) }
        // 一周的第一天是星期几（0 是星期日）。
        let first: Int
        switch type {
        case 1, 17: first = 0
        case 2, 11: first = 1
        case 12...16: first = type - 10
        default: throw CellError.num
        }
        let system = arguments.context.dateSystem
        let january = DateSerial.serial(from: CivilDate(year: try civil(arguments, 0).year, month: 1, day: 1), system: system)
        let offset = (DateSerial.weekday(serial: january, system: system) - 1 - first + 7) % 7
        return .number(Decimal((day - january + offset) / 7 + 1))
    }

    /// ISO 8601：星期一起，含当年第一个星期四的是第 1 周。看这一周的星期四落在哪一年。
    private static func isoWeek(_ day: Int, _ arguments: FunctionArguments) throws(CellError) -> Int {
        let system = arguments.context.dateSystem
        let thursday = day + 4 - ((DateSerial.weekday(serial: day, system: system) + 5) % 7 + 1)
        guard thursday >= 0 else { return 52 }
        let year = try DateMath.civil(thursday, system: system).year
        return (thursday - DateSerial.serial(from: CivilDate(year: year, month: 1, day: 1), system: system)) / 7 + 1
    }

    // MARK: - 按年折算

    /// 每月按 30 天算两个日期差几天。美国的规矩里月底另有讲究，欧洲的只把 31 号当 30 号。
    private static func days360(_ first: CivilDate, _ last: CivilDate, european: Bool, endOfFebruary: Bool) -> Int {
        var (d1, d2) = (first.day, last.day)
        var (year, month) = (last.year, last.month)
        if european {
            d1 = min(d1, 30)
            d2 = min(d2, 30)
        } else {
            let startsAtEnd = d1 == DateSerial.daysInMonth(year: first.year, month: first.month)
            if startsAtEnd, d1 == 31 || endOfFebruary || first.month != 2 { d1 = 30 }
            if d2 == 31 {
                if d1 < 30 {
                    d2 = 1
                    month += 1
                    if month > 12 { (year, month) = (year + 1, 1) }
                } else {
                    d2 = 30
                }
            }
        }
        return (year - first.year) * 360 + (month - first.month) * 30 + d2 - d1
    }

    /// YEARFRAC(起, 止, [算法=0])：0 美国 30/360，1 实际/实际，2 实际/360，3 实际/365，4 欧洲 30/360。
    private static func yearFraction(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        var start = try serial(arguments, 0), end = try serial(arguments, 1)
        if start > end { swap(&start, &end) }
        let system = arguments.context.dateSystem
        let first = try DateMath.civil(start, system: system), last = try DateMath.civil(end, system: system)
        let days = Decimal(end - start)
        switch try arguments.integer(2, default: 0) {
        case 0:
            var (d1, d2) = (first.day, last.day)
            func isLastOfFebruary(_ date: CivilDate) -> Bool {
                date.month == 2 && date.day == DateSerial.daysInMonth(year: date.year, month: 2)
            }
            if isLastOfFebruary(first), isLastOfFebruary(last) { d2 = 30 }
            if isLastOfFebruary(first) { d1 = 30 }
            if d2 == 31, d1 >= 30 { d2 = 30 }
            if d1 == 31 { d1 = 30 }
            return .number(Decimal((last.year - first.year) * 360 + (last.month - first.month) * 30 + d2 - d1) / 360)
        case 1:
            // 不到一年的看中间有没有 2 月 29 日；跨几年的用这几年的平均天数。
            let withinYear = last.year == first.year
                || (last.year == first.year + 1 && (last.month, last.day) <= (first.month, first.day))
            let length: Decimal
            if withinYear {
                let leaps = [first.year, last.year].contains { year in
                    guard isLeap(year) else { return false }
                    let leapDay = DateSerial.serial(from: CivilDate(year: year, month: 2, day: 29), system: system)
                    return first.year == last.year || (start <= leapDay && leapDay <= end)
                }
                length = leaps ? 366 : 365
            } else {
                let years = first.year...last.year
                length = Decimal(years.reduce(0) { $0 + (isLeap($1) ? 366 : 365) }) / Decimal(years.count)
            }
            return .number(days / length)
        case 2: return .number(days / 360)
        case 3: return .number(days / 365)
        case 4: return .number(Decimal(days360(first, last, european: true, endOfFebruary: false)) / 360)
        default: throw CellError.num
        }
    }

    private static func isLeap(_ year: Int) -> Bool { DateSerial.daysInMonth(year: year, month: 2) == 29 }
}
