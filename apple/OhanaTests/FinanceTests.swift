import Foundation
import Testing
@testable import Ohana

/// The finance API's JSON as server/lib/finance/finance.ts writes it (dumped from the server's
/// routes), decoded by the app's models.
struct FinanceDecodingTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try APIClient.decoder.decode(T.self, from: Data(json.utf8))
    }

    @Test func decodesTheOverview() throws {
        let json = """
        {"currency":"EUR","csvMappings":[{"signature":"Datum;Betrag","encoding":"utf-8","delimiter":";","skipRows":0,
        "hasHeader":true,"date":0,"dateFormat":"DD.MM.YYYY","amount":1,"debit":null,"credit":null,"decimal":",",
        "payee":null,"description":[]},{"signature":"odd","something":"else"}],
        "benchmark":{"label":"Destatis","income":{"lowCents":400000,"highCents":400000},
        "expense":{"lowCents":250000,"highCents":320000},"categories":[{"categoryId":"groceries","lowCents":50000,"highCents":70000}]},
        "categories":[{"id":"salary","name":"Salary","color":"#22c55e","icon":"💼","kind":"income","position":0,
        "parentId":null,"inCount":3,"outCount":0},
        {"id":"groceries","name":"Groceries","color":"#f97316","icon":"🛒","kind":"expense","position":2,"parentId":null},
        {"id":"bakery","name":"Bakery","color":"#f97316","icon":"","kind":"expense","position":0,"parentId":"groceries"}],
        "accounts":[{"id":"giro","name":"Giro","color":"#3b82f6","icon":"","openingCents":10000,"position":0,"balanceCents":-5000}]}
        """
        let overview = try decode(FinanceOverview.self, json)
        #expect(overview.currency == "EUR")
        #expect(overview.categories.count == 3)
        #expect(overview.categories[2].parentId == "groceries")
        // The kind (from older servers) is ignored; the counts come from GET /finance only.
        #expect(overview.categories[0].inCount == 3 && overview.categories[1].inCount == nil)
        #expect(overview.accounts[0].balanceCents == -5000)
        #expect(overview.benchmark?.expense == FinanceCentsRange(lowCents: 250000, highCents: 320000))
        #expect(overview.benchmark?.categories.first?.categoryId == "groceries")
        // The mapping the app can't read is kept as JSON but not offered.
        #expect(overview.csvMappings.count == 2)
        #expect(overview.mappings.count == 1)
        #expect(overview.mappings[0].amount == 1)
        #expect(overview.mappings[0].dateFormat == .german)
    }

    @Test func decodesTransactionsWithTheirLinks() throws {
        let json = """
        {"transactions":[
        {"id":"693795f2-ec25-4c50-af60-3527fcd4b75e","date":"2026-10-04","amountCents":-4250,"payee":"Rewe","description":"",
         "categoryId":"groceries","accountId":null,"transferId":null,"splitOf":null,"split":null,"note":"weekly","imported":false},
        {"id":"04272196-fca1-44de-a5aa-39aab8291e9a","date":"2026-10-03","amountCents":-10000,"payee":"Amazon",
         "description":"Splitbuchung","categoryId":"shopping","accountId":"giro","transferId":null,"splitOf":null,
         "split":{"parts":1,"remainderCents":-7000},"note":"","imported":false},
        {"id":"9894fd66-f1d4-4840-b6af-c28f740def84","date":"2026-10-03","amountCents":-3000,"payee":"","description":"Book",
         "categoryId":"leisure","accountId":"giro","transferId":null,"splitOf":"04272196-fca1-44de-a5aa-39aab8291e9a",
         "split":null,"note":"","imported":true},
        {"id":"fbdcd996-2084-4b3f-b5ae-253c8f9b4ce8","date":"2026-10-02","amountCents":5000,"payee":"Savings in","description":"",
         "categoryId":null,"accountId":"savings","transferId":"31f57e70-c0b0-423a-84ce-87fe3f2deda6","splitOf":null,
         "split":null,"note":"","imported":false}],
        "total":5,"incomeCents":0,"expenseCents":14250}
        """
        let list = try decode(FinanceTransactionList.self, json)
        #expect(list.total == 5)
        #expect(list.expenseCents == 14250)
        #expect(list.transactions[1].split == FinanceSplitInfo(parts: 1, remainderCents: -7000))
        #expect(list.transactions[2].splitOf == "04272196-fca1-44de-a5aa-39aab8291e9a")
        #expect(list.transactions[2].title == "Book")
        #expect(list.transactions[2].imported)
        #expect(list.transactions[3].transferId != nil)
        #expect(list.transactions[0].accountId == nil)
        #expect(list.transactions[0].day == Day(year: 2026, month: 10, day: 4))

        let groups = FinanceDayGroup.groups(list.transactions)
        #expect(groups.map(\.date) == ["2026-10-04", "2026-10-03", "2026-10-02"])
        #expect(groups[1].items.map(\.payee) == ["Amazon", ""])
    }

    @Test func decodesSummaryAndBalances() throws {
        let summary = try decode(FinanceSummary.self, """
        {"currency":"EUR","incomeCents":0,"expenseCents":14250,"count":3,
         "months":[{"month":"2026-10","incomeCents":0,"expenseCents":14250}],
         "categories":[{"categoryId":"shopping","incomeCents":0,"expenseCents":7000,"count":1},
                       {"categoryId":null,"incomeCents":100,"expenseCents":0,"count":1}]}
        """)
        #expect(summary.months.first?.month == "2026-10")
        #expect(summary.categories[1].categoryId == nil)

        let at = try decode(FinanceAccountsAt.self, """
        {"at":"2026-10-02","accounts":[{"id":"giro","name":"Giro","color":"#3b82f6","icon":"","openingCents":10000,
         "position":0,"balanceCents":5000}]}
        """)
        #expect(at.at == "2026-10-02")
        let now = try decode(FinanceAccountsAt.self, #"{"at":null,"accounts":[]}"#)
        #expect(now.at == nil)
    }

    @Test func decodesChangesAndTheirUndo() throws {
        let change = try decode(FinanceChangeResult.self, """
        {"ok":true,"changed":2,"added":[],"inverse":[{"action":"add","id":"f7c0de00-8fb4-4453-ad26-553842852f51",
         "date":"2026-10-01","amountCents":-5000,"payee":"Giro out","description":"","categoryId":null,"accountId":"giro",
         "transferId":null,"splitOf":null,"note":""}]}
        """)
        #expect(change.changed == 2)
        #expect(change.linked == nil)
        // The inverse goes back as it came: amounts as whole numbers, nulls as null.
        let body = try APIClient.encoder.encode(JSONValue.object(["ops": .array(change.inverse)]))
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains(#""amountCents":-5000"#))
        #expect(text.contains(#""categoryId":null"#))

        let auto = try decode(FinanceChangeResult.self,
                              #"{"ok":true,"changed":0,"added":[],"inverse":[],"linked":3,"splits":1}"#)
        #expect(auto.linked == 3 && auto.splits == 1)

        let imported = try decode(FinanceImportResult.self,
                                  #"{"added":2,"duplicates":[0,3],"ids":["a","b"],"transfers":1,"splits":0}"#)
        #expect(imported.duplicates == [0, 3])
        let dry = try decode(FinanceImportResult.self, #"{"added":0,"duplicates":[],"ids":[]}"#)
        #expect(dry.transfers == nil)

        let categorized = try decode(FinanceCategorizeResult.self, """
        {"changed":1,"matched":1,"considered":2,"remaining":0,"ai":false,
         "inverse":[{"action":"add","id":"x","date":"2026-10-01","amountCents":-1}],
         "assignments":[{"id":"x","categoryId":"groceries","source":"similar"}]}
        """)
        #expect(categorized.matched == 1 && categorized.inverse.count == 1)
    }

    @Test func decodesTransferSuggestions() throws {
        let tx = { (id: String, cents: Int, account: String) in
            """
            {"id":"\(id)","date":"2026-10-01","amountCents":\(cents),"payee":"","description":"Umbuchung","categoryId":null,
             "accountId":"\(account)","transferId":null,"splitOf":null,"split":null,"note":"","imported":true}
            """
        }
        let res = try decode(FinanceTransferSuggestions.self,
                             #"{"pairs":[{"out":\#(tx("a", -5000, "giro")),"in":\#(tx("b", 5000, "savings"))}]}"#)
        #expect(res.pairs.first?.out.id == "a")
        #expect(res.pairs.first?.incoming.accountId == "savings")
        #expect(res.pairs.first?.id == "a|b")
    }

    @Test func buildsOps() throws {
        let fields = FinanceOp.Fields(date: "2026-10-01", amountCents: -1250, payee: "Bakery", description: "",
                                      categoryId: nil, accountId: "giro", note: "")
        let add = try #require(FinanceOp.add(fields).objectValue)
        #expect(add["action"] == .string("add"))
        #expect(add["amountCents"] == .number(-1250))
        #expect(add["categoryId"] == .null)
        let update = try #require(FinanceOp.update("id-1", fields).objectValue)
        #expect(update["action"] == .string("update") && update["id"] == .string("id-1"))
        let split = try #require(FinanceOp.split(booking: "b", parts: ["p1", "p2"]).objectValue)
        #expect(split["id"] == .string("b"))
        #expect(split["ids"] == .array([.string("p1"), .string("p2")]))
        #expect(FinanceOp.unlink("x").objectValue?["ids"] == .array([.string("x")]))
    }
}

struct FinanceCategoryTreeTests {
    private func category(_ id: String, _ name: String, parent: String? = nil, position: Int = 0,
                          moneyIn: Int? = nil, moneyOut: Int? = nil) -> FinanceCategory {
        FinanceCategory(id: id, name: name, color: "#000000", icon: "", position: position, parentId: parent,
                        inCount: moneyIn, outCount: moneyOut)
    }

    @Test func ordersDepthFirstBySiblingPosition() {
        let tree = FinanceCategoryTree([
            category("food", "Food", position: 1),
            category("bakery", "Bakery", parent: "groceries", position: 0),
            category("groceries", "Groceries", parent: "food", position: 1),
            category("out", "Eating out", parent: "food", position: 0),
            category("salary", "Salary", position: 0),
            category("orphan", "Orphan", parent: "gone", position: 2),
        ])
        #expect(tree.ordered.map(\.id) == ["salary", "food", "out", "groceries", "bakery", "orphan"])
        #expect(tree.ordered.map(\.depth) == [0, 0, 1, 1, 2, 0])
        #expect(tree.roots == ["salary", "food", "orphan"])
        #expect(tree.path("bakery") == "Food › Groceries › Bakery")
        #expect(tree.subtree("food") == ["food", "out", "groceries", "bakery"])
        #expect(tree.top(of: "bakery") == "food")
        #expect(tree.top(of: nil) == "")
        #expect(tree.top(of: "gone") == "")
        #expect(tree.parent(of: "groceries")?.id == "food")
        #expect(tree.moveTargets(for: "food").map(\.id) == ["salary", "orphan"])
    }

    @Test func survivesLoops() {
        let tree = FinanceCategoryTree([category("a", "A", parent: "b"), category("b", "B", parent: "a")])
        #expect(tree.ordered.count == 2)
        #expect(tree.roots.count == 1)
    }

    @Test func reordersSiblings() {
        let tree = FinanceCategoryTree([
            category("a", "A", position: 0), category("b", "B", position: 1), category("c", "C", position: 5),
        ])
        #expect(tree.reorder("c", by: -1).map { "\($0.0)=\($0.1)" } == ["c=1", "b=2"])
        #expect(tree.reorder("a", by: -1).isEmpty)
    }

    @Test func putsTheCategoriesUsedThatWayFirst() {
        let tree = FinanceCategoryTree([
            category("food", "Food", position: 0, moneyOut: 9),
            category("groceries", "Groceries", parent: "food", moneyIn: 1, moneyOut: 20),
            category("kids", "Kids", position: 1, moneyIn: 2, moneyOut: 2),
            category("clothes", "Clothes", parent: "kids", moneyIn: 3, moneyOut: 1),
            category("salary", "Salary", position: 2, moneyIn: 12),
            category("new", "New", position: 3)
        ])
        // Subcategories count with their top-level category: Kids is mostly money in.
        #expect(tree.usuallyIncome("food") == false)
        #expect(tree.usuallyIncome("kids") == true)
        #expect(tree.usuallyIncome("new") == nil)
        let money = tree.roots(for: true)
        #expect(money.usual.map(\.id) == ["kids", "salary"])
        #expect(money.rest.map(\.id) == ["food", "new"])
        #expect(tree.ordered(for: true).map(\.id) == ["kids", "clothes", "salary", "food", "groceries", "new"])
        // Without a way, or when it doesn't tell them apart: the tree's order, everything offered.
        #expect(tree.roots(for: nil).usual.isEmpty && tree.roots(for: nil).rest.count == 4)
        #expect(tree.ordered(for: nil).map(\.id) == tree.ordered.map(\.id))
        let unused = FinanceCategoryTree([category("a", "A"), category("b", "B", position: 1)])
        #expect(unused.roots(for: false).usual.isEmpty && unused.roots(for: false).rest.count == 2)
    }

    @Test func breaksDownByCategoryWithSubcategories() {
        let tree = FinanceCategoryTree([
            category("food", "Food"), category("groceries", "Groceries", parent: "food"), category("car", "Car", position: 1),
        ])
        let summary = FinanceSummary(currency: "EUR", incomeCents: 0, expenseCents: 1000, count: 4, months: [], categories: [
            FinanceSummaryCategory(categoryId: "groceries", incomeCents: 0, expenseCents: 400, count: 1),
            FinanceSummaryCategory(categoryId: "food", incomeCents: 0, expenseCents: 100, count: 1),
            FinanceSummaryCategory(categoryId: "car", incomeCents: 0, expenseCents: 300, count: 1),
            FinanceSummaryCategory(categoryId: nil, incomeCents: 0, expenseCents: 200, count: 1),
        ])
        let rows = FinanceCategoryBreakdown.rows(summary, tree: tree, income: false)
        #expect(rows.map(\.id) == ["food", "car", "none"])
        #expect(rows[0].cents == 500)
        #expect(rows[0].children.map(\.id) == ["groceries", "food:direct"])
    }
}

struct FinanceDonutTests {
    private let rect = CGRect(x: 0, y: 0, width: 180, height: 180)

    @Test func sharesTheRingByAmount() {
        #expect(FinanceDonut.ranges([500, 300, 200]) == [0...0.5, 0.5...0.8, 0.8...1])
        #expect(FinanceDonut.ranges([1000]) == [0...1])
        // Nothing, or less, takes no part of it.
        #expect(FinanceDonut.ranges([100, 0, -50]) == [0...1, 1...1, 1...1])
        #expect(FinanceDonut.ranges([0, 0]) == [0...0, 0...0])
        #expect(FinanceDonut.ranges([]).isEmpty)
    }

    @Test func leavesAGapOnlyWhereThereIsRoom() {
        #expect(FinanceDonutSlice.gap(span: .pi, radius: 90) == 1.5 / 90)
        // A sliver keeps half its width, the whole ring has no gap.
        #expect(FinanceDonutSlice.gap(span: 0.001, radius: 90) == 0.001 / 4)
        #expect(FinanceDonutSlice.gap(span: 2 * .pi, radius: 90) == 0)
    }

    @Test func drawsClockwiseFromTheTopAroundTheHole() {
        let quarter = FinanceDonutSlice(start: 0, end: 0.25).path(in: rect)
        #expect(quarter.contains(CGPoint(x: 90 + 52, y: 90 - 52)))
        #expect(!quarter.contains(CGPoint(x: 90 - 52, y: 90 - 52)))
        #expect(!quarter.contains(CGPoint(x: 90 + 20, y: 90 - 20)))
    }

    /// A single category is the whole ring, and an animation goes a little under and over it.
    @Test func theWholeRingKeepsItsHole() {
        for start in [-0.02, 0, 0.1, 0.37] {
            for span in [0.9999, 1 - 1e-12, 1, 1 + 1e-12, 1.02] {
                let ring = FinanceDonutSlice(start: start, end: start + span).path(in: rect)
                #expect(ring.contains(CGPoint(x: 90 + 52, y: 90 + 50)), "\(start) + \(span)")
                #expect(ring.contains(CGPoint(x: 90 - 52, y: 90 - 50)), "\(start) + \(span)")
                // Not the very center: `contains` is wrong on the line through the seam at the top.
                #expect(!ring.contains(CGPoint(x: 97, y: 85)), "\(start) + \(span)")
            }
        }
    }

    /// Swift Charts crashed on a value in the middle of an animation: whatever one passes through
    /// (springs overshoot) gives a path of finite points within the rect, or none.
    @Test func everyValueGivesAFinitePath() {
        let values = [-1, -0.01, 0, 1e-12, 1e-6, 0.001, 0.25, 0.5, 0.999999, 1, 1.02, 3, .nan, .infinity, -.infinity]
        for size in [0, 0.5, 180, .infinity, .nan] as [CGFloat] {
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            for start in values {
                for end in values {
                    let path = FinanceDonutSlice(start: start, end: end).path(in: rect)
                    guard !path.isEmpty else { continue }
                    let box = path.boundingRect
                    #expect(rect.insetBy(dx: -0.01, dy: -0.01).contains(box), "\(start)…\(end) in \(size): \(box)")
                }
            }
        }
    }
}

struct FinanceMoneyTests {
    @Test func parsesAmountsAsTypedOrExported() {
        let cases: [(String, Int?)] = [
            ("12", 1200), ("12.5", 1250), ("12,50", 1250), ("-1.234,56", -123456), ("1,234.56", 123456),
            ("-3,20 €", -320), ("€ 1 234,00", 123400), ("(45.00)", -4500), ("12,50-", -1250), ("+7", 700),
            ("1.234", 123400), ("abc", nil), ("", nil),
        ]
        for (input, cents) in cases {
            #expect(FinanceMoney.parse(input) == cents, "\(input)")
        }
        #expect(FinanceMoney.parse("1.234", decimal: ".") == nil)
        #expect(FinanceMoney.parse("1,5", decimal: ",") == 150)
    }

    @Test func writesEditableAmounts() {
        #expect(FinanceMoney.input(-123456, locale: Locale(identifier: "de_DE")) == "1234,56")
        #expect(FinanceMoney.input(5, locale: Locale(identifier: "en_US")) == "0.05")
        let formatted = FinanceMoney.format(-4250, currency: "EUR", locale: Locale(identifier: "en_US"))
        #expect(formatted.contains("42.50") && formatted.contains("-"))
        #expect(FinanceMoney.format(4250, currency: "EUR", sign: true, locale: Locale(identifier: "en_US")).contains("+"))
        #expect(!FinanceMoney.format(4250, currency: "EUR", whole: true, locale: Locale(identifier: "en_US")).contains("."))
    }

    @Test func roundTripsColors() {
        #expect(FinanceColor.hex(FinanceColor.color("#22c55e")) == "#22c55e")
        #expect(FinanceColor.hex(FinanceColor.color("#3B82F6")) == "#3b82f6")
        #expect(FinanceColor.next(used: ["#3b82f6", "#EC4899"]) == "#8b5cf6")
    }

    @Test func readsRangeDrafts() {
        #expect(FinanceRangeDraft(low: "", high: "").parsed == .ok(nil))
        #expect(FinanceRangeDraft(low: "100", high: "").parsed == .ok(FinanceCentsRange(lowCents: 10000, highCents: 10000)))
        #expect(FinanceRangeDraft(low: "200", high: "100").parsed == .invalid)
        #expect(FinanceRangeDraft(low: "x", high: "").parsed == .invalid)
        #expect(FinanceRangeDraft(low: "-5", high: "").parsed == .invalid)
    }
}

struct FinancePeriodTests {
    @Test func coversMonthsAndYears() {
        let month = FinancePeriod(mode: .month, year: 2024, month: 2)
        #expect(month.range.from == "2024-02-01" && month.range.to == "2024-02-29")
        #expect(month.stepped(-2) == FinancePeriod(mode: .month, year: 2023, month: 12))
        #expect(month.stepped(11) == FinancePeriod(mode: .month, year: 2025, month: 1))
        let year = FinancePeriod(mode: .year, year: 2026, month: 5)
        #expect(year.range.from == "2026-01-01" && year.range.to == "2026-12-31")
        #expect(year.stepped(1).year == 2027)
        #expect(FinancePeriod(mode: .all, year: 2026, month: 5).range.from == nil)
    }

    @Test func picksTheBalanceDay() {
        let today = Day(year: 2026, month: 10, day: 30)
        #expect(FinancePeriod(mode: .month, year: 2026, month: 10).balanceDay(today: today) == "2026-10-30")
        #expect(FinancePeriod(mode: .month, year: 2026, month: 9).balanceDay(today: today) == "2026-09-30")
        #expect(FinancePeriod(mode: .all, year: 2026, month: 9).balanceDay(today: today) == nil)
    }

    @Test func comparesWithOtherPeriods() {
        let today = Day(year: 2026, month: 10, day: 30)
        let month = FinancePeriod(mode: .month, year: 2026, month: 1).comparisonRanges(today: today)
        #expect(month.map(\.key) == [.month, .lastMonth])
        #expect(month[1].from == "2025-12-01" && month[1].to == "2025-12-31")
        let year = FinancePeriod(mode: .year, year: 2026, month: 1).comparisonRanges(today: today)
        #expect(year.map(\.key) == [.year, .lastYear])
        // Averages end with the last completed month.
        #expect(year[0].to == "2026-09-30" && year[1].to == "2025-12-31")
        #expect(FinancePeriod(mode: .all, year: 2026, month: 1).comparisonRanges(today: today)[0].from == nil)
        #expect(financeMonthsBetween("2025-11", "2026-02") == 4)
    }

    @Test func averagesPerMonth() {
        let summary = FinanceSummary(currency: "EUR", incomeCents: 3000, expenseCents: 1001, count: 2,
                                     months: [FinanceSummaryMonth(month: "2026-07", incomeCents: 3000, expenseCents: 1001)],
                                     categories: [FinanceSummaryCategory(categoryId: nil, incomeCents: 0, expenseCents: 1001, count: 1)])
        let column = FinanceComparison.from(summary, range: FinanceComparisonRange(key: .year, average: true, from: "2026-01-01", to: "2026-09-30"))
        #expect(column.first == "2026-07" && column.months == 3)
        #expect(column.incomeCents == 1000 && column.expenseCents == 334)
        #expect(column.categories[""]?.expense == 334)
    }

    @Test func netsRefundsForTheBenchmark() {
        func cat(_ id: String, parent: String? = nil) -> FinanceCategory {
            FinanceCategory(id: id, name: id, color: "#000000", icon: "", position: 0, parentId: parent)
        }
        let categories = [cat("clothes"), cat("shoes", parent: "clothes"), cat("salary")]
        let tree = FinanceCategoryTree(categories)
        let summary = FinanceSummary(currency: "EUR", incomeCents: 400_000 + 8_000 + 2_000 + 500, expenseCents: 30_000 + 1_000 + 700, count: 6,
                                     months: [FinanceSummaryMonth(month: "2026-07", incomeCents: 410_500, expenseCents: 31_700)],
                                     categories: [
                                         FinanceSummaryCategory(categoryId: "clothes", incomeCents: 8_000, expenseCents: 30_000, count: 2),
                                         FinanceSummaryCategory(categoryId: "shoes", incomeCents: 2_000, expenseCents: 0, count: 1),
                                         FinanceSummaryCategory(categoryId: "salary", incomeCents: 400_000, expenseCents: 1_000, count: 2),
                                         FinanceSummaryCategory(categoryId: nil, incomeCents: 500, expenseCents: 700, count: 2),
                                     ])
        let column = FinanceComparison.from(summary, range: FinanceComparisonRange(key: .month, average: false, from: "2026-07-01", to: "2026-07-31"))
        let net = column.benchmarkValues(tree)
        // Refunds (also a subcategory's) lower the spending; uncategorized money stays as it is.
        #expect(net.expense["clothes"] == 20_000 && net.income["clothes"] == 0)
        #expect(net.income["salary"] == 399_000 && net.expense["salary"] == 0)
        #expect(net.expense[""] == 700 && net.income[""] == 500)
        #expect(net.expenseCents == 31_700 - 11_000 && net.incomeCents == 410_500 - 11_000)
    }

    @Test func measuresAgainstTheBenchmark() {
        let range = FinanceCentsRange(lowCents: 1000, highCents: 2000)
        #expect(FinanceStanding.of(500, range: range) == .below(50))
        #expect(FinanceStanding.of(3000, range: range) == .above(50))
        #expect(FinanceStanding.of(1200, range: range) == .lowerHalf)
        #expect(FinanceStanding.of(1800, range: range) == .upperHalf)
        #expect(FinanceStanding.of(1000, range: FinanceCentsRange(lowCents: 1000, highCents: 1000)) == .on)
        #expect(FinanceStanding.of(5, range: FinanceCentsRange(lowCents: 0, highCents: 0)) == .aboveZero)
        #expect(FinanceStanding.below(5).tone(higherIsGood: false) == true)
    }
}

struct FinanceSelectionTests {
    private func tx(_ id: String, _ cents: Int, transfer: String? = nil, splitOf: String? = nil,
                    split: FinanceSplitInfo? = nil) -> FinanceTransaction {
        FinanceTransaction(id: id, date: "2026-10-01", amountCents: cents, payee: id, description: "", categoryId: nil,
                           accountId: nil, transferId: transfer, splitOf: splitOf, split: split, note: "", imported: false)
    }

    @Test func picksTheBookingAndWhatCanBeCombined() {
        let plain = [tx("a", -300), tx("b", -1000), tx("c", 1000)]
        #expect(FinanceStore.splitBooking(of: plain)?.id == "b")
        #expect(FinanceStore.canLink(plain) && FinanceStore.canSplit(plain))
        let leg = [tx("a", -300), tx("b", -1000, transfer: "t")]
        #expect(FinanceStore.canLink(leg) && !FinanceStore.canSplit(leg))
        let part = [tx("a", -300, splitOf: "x"), tx("b", -1000)]
        #expect(!FinanceStore.canLink(part))
        #expect(!FinanceStore.canLink([tx("a", 1)]))
    }
}

/// Counted phrases in English (the tests run in English).
struct FinanceTextTests {
    @Test func countsInTheRightNumber() {
        #expect(FinanceText.inflected("^[\(1) transaction](inflect: true) deleted") == "1 transaction deleted")
        #expect(FinanceText.inflected("^[\(3) transaction](inflect: true) deleted") == "3 transactions deleted")
        #expect(FinanceStore.combinedText(transfers: 1, splits: 0) == "1 transfer combined")
        #expect(FinanceStore.combinedText(transfers: 2, splits: 1) == "2 transfers, 1 split booking combined")
    }

    @Test func namesTheMonthsOfAnAverage() {
        func column(first: String) -> FinanceComparison {
            let summary = FinanceSummary(currency: "EUR", incomeCents: 0, expenseCents: 100, count: 1,
                                         months: [FinanceSummaryMonth(month: first, incomeCents: 0, expenseCents: 100)],
                                         categories: [])
            return FinanceComparison.from(summary, range: FinanceComparisonRange(key: .year, average: true,
                                                                                 from: "2026-01-01", to: "2026-09-30"))
        }
        #expect(column(first: "2026-09").detail?.hasSuffix(" · 1 month") == true)
        #expect(column(first: "2026-07").detail?.hasSuffix(" · 3 months") == true)
    }
}

struct FinanceMonthlyTests {
    @Test func aYearHasAllItsMonths() {
        let summary = FinanceSummary(currency: "EUR", incomeCents: 500, expenseCents: 200, count: 2,
                                     months: [FinanceSummaryMonth(month: "2026-03", incomeCents: 500, expenseCents: 200)],
                                     categories: [])
        let year = FinanceMonthlyChart.months(summary, period: FinancePeriod(mode: .year, year: 2026, month: 0))
        #expect(year.count == 12)
        #expect(year.first?.month == "2026-01" && year.last?.month == "2026-12")
        #expect(year[2].incomeCents == 500 && year[3].incomeCents == 0)
        // All time: only the months with transactions.
        #expect(FinanceMonthlyChart.months(summary, period: FinancePeriod(mode: .all, year: 2026, month: 0)).map(\.month) == ["2026-03"])
    }
}

/// Edit → Undo / Redo: each change's inverse ops in the undo manager, undo and redo chained.
@MainActor
struct FinanceUndoTests {
    private final class Log {
        var calls: [(ops: [JSONValue], redoing: Bool)] = []
        var used = 0
    }

    private func registry(_ manager: UndoManager, log: Log) -> FinanceUndoRegistry {
        let registry = FinanceUndoRegistry()
        registry.attach(manager)
        registry.apply = { ops, redoing in
            log.calls.append((ops, redoing))
            // What reverts it: the ops marked once more.
            return ops.map { .string("not " + ($0.stringValue ?? "")) }
        }
        registry.used = { _ in log.used += 1 }
        return registry
    }

    private func manager() -> UndoManager {
        let manager = UndoManager()
        manager.groupsByEvent = false
        return manager
    }

    private func register(_ registry: FinanceUndoRegistry, _ manager: UndoManager, _ ops: [JSONValue]) -> FinanceUndoToken? {
        manager.beginUndoGrouping()
        defer { manager.endUndoGrouping() }
        return registry.register(ops)
    }

    @Test func undoesAndRedoes() async {
        let manager = manager(), log = Log()
        let registry = registry(manager, log: log)
        #expect(register(registry, manager, [.string("delete a")]) != nil)
        #expect(manager.canUndo && !manager.canRedo)

        manager.undo()
        _ = await registry.running?.value
        #expect(log.calls.count == 1 && log.calls[0].ops == [.string("delete a")] && !log.calls[0].redoing)
        #expect(log.used == 1)
        #expect(manager.canRedo && !manager.canUndo)

        manager.redo()
        _ = await registry.running?.value
        #expect(log.calls.count == 2 && log.calls[1].ops == [.string("not delete a")] && log.calls[1].redoing)
        #expect(manager.canUndo && !manager.canRedo)

        manager.undo()
        _ = await registry.running?.value
        #expect(log.calls.last?.ops == [.string("not not delete a")])
    }

    @Test func theToastTakesItsEntryOut() {
        let manager = manager(), log = Log()
        let registry = registry(manager, log: log)
        let first = register(registry, manager, [.string("a")])
        let second = register(registry, manager, [.string("b")])
        #expect(first != nil && second != nil)
        registry.forget(second!)
        #expect(manager.canUndo) // the first one is still there
        registry.forgetAll()
        #expect(!manager.canUndo)
        #expect(log.calls.isEmpty)
    }

    @Test func nothingWithoutAnUndoManager() {
        let registry = FinanceUndoRegistry()
        #expect(registry.register([.string("a")]) == nil)
    }
}

/// The finance page's reads kept on the device: shown at once, kept while the server is down,
/// dropped when it refuses; changes wait meanwhile.
@MainActor
struct FinanceSavedCopyTests {
    /// One answer for every read (the stub answers a host with one body): the overview's, the
    /// list's, the balances' and the summary's fields side by side.
    private static let body = """
    {"currency":"EUR","csvMappings":[],"categories":[],"accounts":[],"transactions":[],"total":7,
     "incomeCents":100,"expenseCents":0,"count":1,"months":[],"configured":false,"pairs":[]}
    """

    private func store(_ host: String, cache: ResponseCache) -> FinanceStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FinanceStubProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://\(host)")!, token: nil,
                               session: URLSession(configuration: config), cache: cache)
        let family = FamilySummary(id: "f1", name: "Family", role: .editor, memberCount: 1)
        return FinanceStore(family: FamilyContext(family: family, api: FamilyAPI(client: client, familyID: "f1")))
    }

    @Test func showsTheCopyWhileTheServerIsDown() async {
        let host = "finance-copy.example"
        let cache = ResponseCache(directory: FileManager.default.temporaryDirectory
            .appending(path: "ohana-finance-tests-\(UUID().uuidString)", directoryHint: .isDirectory))
        FinanceStubProtocol.answer(host, status: 200, body: Self.body)
        let first = store(host, cache: cache)
        await first.reloadAll()
        await first.loadSummary()
        #expect(first.savedCopy == nil && first.canEdit)
        ResponseCache.waitForWrites()

        FinanceStubProtocol.answer(host, status: 503, body: #"{"error":"down"}"#)
        let offline = store(host, cache: cache)
        await offline.reloadAll()
        await offline.loadSummary()
        #expect(offline.overview?.currency == "EUR")
        #expect(offline.list?.total == 7)
        #expect(offline.summary?.incomeCents == 100)
        #expect(offline.comparisons != nil)
        #expect(offline.savedCopy?.updating == false)
        #expect(offline.error == nil)
        #expect(!offline.canEdit)

        // Back again: the server's answers, changes allowed.
        FinanceStubProtocol.answer(host, status: 200, body: Self.body)
        await offline.reloadAll()
        #expect(offline.savedCopy == nil && offline.canEdit)

        // The page goes away while it loads (the launch goes through the tabs): it loads all the same.
        let left = store(host, cache: cache)
        let page = Task { await left.revisionChanged(1) }
        page.cancel()
        await page.value
        await left.revisionChanged(1)
        #expect(left.savedCopy == nil && left.canEdit)

        // Refused: as if nothing had been kept.
        FinanceStubProtocol.answer(host, status: 404, body: #"{"error":"Not found"}"#)
        let refused = store(host, cache: cache)
        await refused.reloadAll()
        #expect(refused.overview == nil && refused.list == nil)
        #expect(refused.savedCopy == nil)
        #expect(refused.error != nil)
    }
}

/// How often the finance page asks, and what for.
@MainActor
struct FinanceLoadingTests {
    private func store(_ host: String, cache: ResponseCache? = nil) -> FinanceStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FinancePagesProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://\(host)")!, token: nil,
                               session: URLSession(configuration: config), cache: cache)
        let family = FamilySummary(id: "f1", name: "Family", role: .editor, memberCount: 1)
        return FinanceStore(family: FamilyContext(family: family, api: FamilyAPI(client: client, familyID: "f1")))
    }

    @Test func theOverviewAsksForEachSummaryOnce() async {
        let host = "finance-once.example"
        FinancePagesProtocol.serve(host, total: 1)
        let store = store(host)
        // The page and the overview both ask when the page opens on it.
        async let page: Void = store.loadSummary()
        async let overview: Void = store.loadSummary()
        _ = await (page, overview)
        // This month (also its own comparison) and the last one; the insights once.
        #expect(FinancePagesProtocol.requests(host, "/finance/summary").count == 2)
        #expect(FinancePagesProtocol.requests(host, "/finance/insights").count == 1)
        #expect(store.summary != nil)
        #expect(store.comparisons?.map(\.key) == [.month, .lastMonth])
        // Asked again later, or after a change: anew.
        await store.loadSummary()
        #expect(FinancePagesProtocol.requests(host, "/finance/summary").count == 4)
    }

    @Test func showMoreAsksForTheNextPageOnly() async {
        let host = "finance-more.example"
        FinancePagesProtocol.serve(host, total: 450)
        let store = store(host)
        await store.loadList()
        #expect(store.list?.transactions.count == 200)
        await store.showMore()
        #expect(store.list?.transactions.count == 400)
        await store.showMore()
        #expect(store.list?.transactions.map(\.id) == (0..<450).map { "t\($0)" })
        let asked = FinancePagesProtocol.requests(host, "/finance/transactions")
        #expect(asked.map { $0["offset"] ?? "0" } == ["0", "200", "400"])
        #expect(asked.allSatisfy { $0["limit"] == "200" })

        // Something was added elsewhere: the list is loaded anew instead of joined wrongly.
        await store.setFilter { $0.kind = .expense }
        FinancePagesProtocol.serve(host, total: 451)
        await store.showMore()
        #expect(store.list?.total == 451)
        #expect(store.list?.transactions.map(\.id) == (0..<400).map { "t\($0)" })
    }

    @Test func aLongListReloadsPastTheServersPageSize() async {
        let host = "finance-long.example"
        FinancePagesProtocol.serve(host, total: 1300)
        let store = store(host)
        store.limit = 1200
        await store.loadList()
        #expect(store.list?.transactions.map(\.id) == (0..<1200).map { "t\($0)" })
    }

    /// Counts how often what `read` reads changes.
    private final class Changes {
        var count = 0
        private let read: () -> Void
        init(_ read: @escaping () -> Void) {
            self.read = read
            track()
        }
        private func track() {
            withObservationTracking { read() } onChange: { [self] in
                MainActor.assumeIsolated { count += 1 }
                Task { @MainActor in track() }
            }
        }
    }

    @Test func aRefreshWithoutNewsDrawsNothingAgain() async {
        let host = "finance-quiet.example"
        FinancePagesProtocol.serve(host, total: 30)
        let store = store(host)
        await store.loadOverview()
        await store.loadList()
        await store.loadSummary()
        let changes = Changes {
            _ = (store.canEdit, store.couldNotUpdate, store.loadingList, store.hasSelection)
            _ = (store.overview, store.overviewRevision, store.list, store.listRevision, store.linkInfo)
            _ = (store.summary, store.comparisons, store.insights, store.selected)
        }
        await store.loadOverview()
        await store.loadList()
        await store.loadSummary()
        #expect(changes.count == 0)

        FinancePagesProtocol.serve(host, total: 31)
        await store.loadList()
        #expect(changes.count > 0)
        #expect(store.dayGroups.flatMap(\.items).count == 31)
    }

    @Test func tickingMoreKeepsWhatOnlyAsksForASelection() {
        let store = store("finance-ticks.example")
        let changes = Changes { _ = store.hasSelection }
        store.selected = ["a"]
        #expect(store.hasSelection && changes.count == 1)
        let more = Changes { _ = store.hasSelection }
        store.selected = ["a", "b"]
        #expect(more.count == 0)
        store.selected = []
        #expect(!store.hasSelection)
    }

    @Test func comparisonsDifferByTheirCategoriesToo() {
        func column(_ cents: Int) -> FinanceComparison {
            FinanceComparison(key: .month, average: false, first: "2026-11", last: "2026-11", months: 1,
                              incomeCents: 0, expenseCents: 100, categories: ["food": (0, cents), "": (0, 100 - cents)])
        }
        #expect(column(40) == column(40))
        #expect(column(40) != column(60))
    }

    @Test func theColumnsStackWhenNarrow() {
        let cards = FinanceTwoColumns(minWidth: 860)
        #expect(cards.columns(859) == nil && cards.columns(nil) == nil && cards.columns(.infinity) == nil)
        #expect(cards.columns(1016)?.first == 500 && cards.columns(1016)?.second == 500)
        let donut = FinanceTwoColumns(minWidth: 520, leading: 180, spacing: 20)
        #expect(donut.columns(520)?.first == 180 && donut.columns(520)?.second == 320)
    }

    @Test func aMonthIsItsOwnComparison() {
        let month = FinancePeriod(mode: .month, year: 2026, month: 11)
        #expect(FinanceStore.summaryQueries(month) == [month.query, month.stepped(-1).query])
        #expect(FinanceStore.summaryQueries(FinancePeriod(mode: .all, year: 2026, month: 0)).count == 2)
    }
}

/// A server with `total` transactions, paged as the real one does; it notes what it's asked.
nonisolated final class FinancePagesProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var totals: [String: Int] = [:]
    nonisolated(unsafe) private static var asked: [String: [(path: String, query: [String: String])]] = [:]

    static func serve(_ host: String, total: Int) { lock.withLock { totals[host] = total } }

    static func requests(_ host: String, _ path: String) -> [[String: String]] {
        lock.withLock { (asked[host] ?? []).filter { $0.path.hasSuffix(path) }.map(\.query) }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!, host = url.host() ?? ""
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
        let total = Self.lock.withLock {
            Self.asked[host, default: []].append((url.path(), query))
            return Self.totals[host] ?? 0
        }
        let offset = Int(query["offset"] ?? "") ?? 0, limit = min(1000, Int(query["limit"] ?? "") ?? 200)
        let rows = (offset..<max(offset, min(total, offset + limit))).map {
            #"{"id":"t\#($0)","date":"2026-11-01","amountCents":-100,"payee":"P","description":"","#
                + #""note":"","imported":false}"#
        }
        let body = """
        {"currency":"EUR","csvMappings":[],"accounts":[],
         "transactions":[\(rows.joined(separator: ","))],"total":\(total),
         "incomeCents":0,"expenseCents":\(total * 100),"count":\(total),"months":[],"categories":[]}
        """
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Answers every request with what `answer` set (`ResponseCacheTests`' stub isn't in the
/// generated project yet).
nonisolated final class FinanceStubProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [String: (Int, Data)] = [:]

    static func answer(_ host: String, status: Int, body: String) {
        lock.withLock { answers[host] = (status, Data(body.utf8)) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, body) = Self.lock.withLock { Self.answers[request.url?.host() ?? ""] } ?? (500, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
