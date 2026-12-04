import Foundation
import Testing
import BookmarkerCore
@testable import Bookmarker

struct CleanupToolsTests {
    private func item(_ id: String, _ title: String, _ url: String? = nil, parent: String? = nil, index: Int = 0) -> ChromeItem {
        ChromeItem(guid: id, parentGUID: parent, index: index, kind: url == nil ? .folder : .bookmark, title: title, url: url)
    }
    private let folderA = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    private let folderB = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"
    private let one = "11111111-1111-4111-8111-111111111111"
    private let two = "22222222-2222-4222-8222-222222222222"
    private let three = "33333333-3333-4333-8333-333333333333"

    @Test func trackingPreservesFunctionalAndSignedURLs() {
        #expect(CleanupTools.stripTracking("https://example.com/p?utm_source=x&id=4&fbclid=y#top") == "https://example.com/p?id=4#top")
        #expect(CleanupTools.stripTracking("https://example.com/p?%75tm_source=x") == "https://example.com/p")
        #expect(CleanupTools.stripTracking("https://example.com/p?utm_source=x&X-Amz-Signature=123") == "https://example.com/p?utm_source=x&X-Amz-Signature=123")
        #expect(CleanupTools.stripTracking("https://example.com/p?utm_source=x&token=abc") == "https://example.com/p?utm_source=x&token=abc")
        #expect(CleanupTools.stripTracking("https://example.com/p?utm_source=x&code=abc") == "https://example.com/p?utm_source=x&code=abc")
        #expect(CleanupTools.stripTracking("https://example.com/p?utm_source=x&hash=abc") == "https://example.com/p?utm_source=x&hash=abc")
        #expect(CleanupTools.stripTracking("https://example.com/p?utm_source=x&exp=123") == "https://example.com/p?utm_source=x&exp=123")
        #expect(CleanupTools.stripTracking("mailto:user@example.com?utm_source=x") == "mailto:user@example.com?utm_source=x")
        #expect(CleanupTools.stripTracking("https://example.com/p?id=a%2Fb&empty=&utm_x=y") == "https://example.com/p?id=a%2Fb&empty=")
    }

    @Test func repeatedSiteSuffixAndWhitespace() {
        #expect(CleanupTools.cleanTitle("  Manual | Site | Site  ") == "Manual | Site")
        #expect(CleanupTools.cleanTitle("Part one - Part two") == "Part one - Part two")
    }

    @Test func duplicateGroupingAndSelectedCopies() throws {
        let items = [item(one, " First ", "https://example.com/?utm_source=a", index: 0),
                     item(two, "Second", "https://example.com/", index: 1),
                     item(three, "Signed", "https://example.com/?utm_source=a&sig=x", index: 2)]
        let groups = CleanupTools.duplicates(items)
        #expect(groups.count == 1)
        #expect(groups[0].items.map(\.guid) == [one, two])
        var options = CleanupOptions()
        options.stripTracking = true
        options.cleanTitles = true
        options.removedGUIDs = [one]
        options.titles = [two: "Chosen"]
        let output = CleanupTools.result(items: items, rules: [], options: options)
        #expect(output.map(\.guid) == [two, three])
        #expect(output[0].title == "Chosen")
        #expect(output.map(\.index) == [0, 1])
        #expect(CleanupTools.validationError(output) == nil)
        let exact = CleanupTools.duplicates([item(one, "One", "https://example.com/a"), item(two, "Two", "https://example.com/a")])
        #expect(exact.count == 1)
        #expect(CleanupTools.duplicates([item(one, "One", "https://example.com/?id=1"), item(two, "Two", "https://example.com/?id=2")]).isEmpty)
    }

    @Test func rulesResolveOverlapAndKeepTreeValid() throws {
        let items = [item(folderA, "A", index: 0), item(folderB, "B", index: 1),
                     item(one, " News  today ", "https://sub.example.com/news/a?utm_x=1", parent: folderA, index: 0),
                     item(two, "Existing", "https://elsewhere.test", parent: folderB, index: 0),
                     item(three, "Other", "https://badexample.com/news", parent: folderA, index: 1)]
        let domain = CleanupRule(field: .domain, pattern: "example.com", folderGUID: folderB)
        let title = CleanupRule(field: .title, pattern: "news", folderGUID: folderA)
        let path = CleanupRule(field: .path, pattern: "/news", folderGUID: folderB)
        let regex = CleanupRule(field: .regex, pattern: "sub\\.example", folderGUID: folderA)
        #expect(domain.matches(items[2]))
        #expect(!domain.matches(items[4]))
        #expect(title.matches(items[2]))
        #expect(path.matches(items[2]))
        #expect(regex.matches(items[2]))
        #expect(!CleanupRule(field: .regex, pattern: "[", folderGUID: folderA).validPattern)
        var options = CleanupOptions()
        options.applyRules = true
        options.cleanTitles = true
        let output = CleanupTools.result(items: items, rules: [domain, title], options: options)
        #expect(output.first { $0.guid == one }?.parentGUID == folderB)
        #expect(output.first { $0.guid == one }?.index == 1)
        #expect(output.first { $0.guid == three }?.index == 0)
        #expect(output.first { $0.guid == one }?.title == "News today")
        #expect(CleanupTools.validationError(output) == nil)
    }

    @Test func summaryCountsFieldsAndIgnoresShiftedPositions() {
        let copies = [one, two, three].enumerated().map { item($0.element, "Copy", "https://example.com/\($0.offset)", parent: folderA, index: $0.offset) }
        let items = [item(folderA, "A")] + copies
        var options = CleanupOptions()
        options.removedGUIDs = [one]
        let output = CleanupTools.result(items: items, rules: [], options: options)
        // The two copies that stay move up one position. Only the removal is a change.
        #expect(output.filter { $0.kind == .bookmark }.map(\.index) == [0, 1])
        #expect(CleanupSummary(before: items, after: output).text == "1 removed")

        let gapped = [item(folderA, "A"), item(one, "One", "https://example.com/1", parent: folderA, index: 2)]
        let renumbered = CleanupTools.result(items: gapped, rules: [], options: CleanupOptions())
        #expect(renumbered != gapped)
        #expect(CleanupSummary(before: gapped, after: renumbered).isEmpty)
    }

    @Test func summaryAndRuleEffectsCountEachField() {
        let items = [item(folderA, "A", index: 0), item(folderB, "B", index: 1),
                     item(one, " News  today ", "https://sub.example.com/news/a?utm_x=1", parent: folderA, index: 0),
                     item(two, "Existing", "https://elsewhere.test", parent: folderB, index: 0),
                     item(three, "Other", "https://badexample.com/news", parent: folderA, index: 1)]
        let domain = CleanupRule(field: .domain, pattern: "example.com", folderGUID: folderB)
        let title = CleanupRule(field: .title, pattern: "news", folderGUID: folderA)
        var options = CleanupOptions()
        options.stripTracking = true
        options.cleanTitles = true
        options.applyRules = true
        let output = CleanupTools.result(items: items, rules: [domain, title], options: options)
        #expect(CleanupSummary(before: items, after: output).text == "1 address · 1 title · 1 move")

        let effects = CleanupRuleEffects(items: items, rules: [domain, title])
        #expect(effects.matches[domain.id] == [items[2]])
        #expect(effects.matches[title.id] == [items[2]])
        #expect(effects.moves == 1)
        #expect(effects.overlaps == [CleanupRuleEffects.Overlap(title: " News  today ", count: 2, destination: folderB)])

        var off = domain
        off.enabled = false
        let disabled = CleanupRuleEffects(items: items, rules: [off])
        #expect(disabled.matches[off.id] == [items[2]])
        #expect(disabled.moves == 0)
    }

    @Test func invalidInputIsRejectedAndRuleEncodingRoundTrips() throws {
        let bad = [item(one, "Child", "https://example.com", parent: folderA)]
        #expect(CleanupTools.validationError(bad) != nil)
        let rule = CleanupRule(field: .regex, pattern: "example\\.com", folderGUID: folderA)
        #expect(try JSONDecoder().decode(CleanupRule.self, from: JSONEncoder().encode(rule)) == rule)
    }
    @Test func draftKeepsSwitchesAndInvalidatesChangedGroups() {
        let items = [item(one, "One", "https://example.com/?utm_x=1"),
                     item(two, "Two", "https://example.com/")]
        let rule = CleanupRule(field: .domain, pattern: "example.com", folderGUID: folderA)
        let state = CleanupToolsState(items: items, rules: [rule])
        state.stripTracking = true
        state.cleanTitles = true
        state.applyRules = true
        state.removed = [two]
        state.chosenTitles = ["https://example.com/": "One"]
        state.updateLibrary(items)
        #expect(state.stripTracking && state.cleanTitles && state.applyRules)
        #expect(state.removed == [two])
        #expect(state.chosenTitles["https://example.com/"] == "One")

        #expect(state.ruleEffects.matches[rule.id] == items)
        var changed = items
        changed[0].title = "Updated"
        state.updateLibrary(changed)
        #expect(state.stripTracking && state.cleanTitles && state.applyRules)
        #expect(state.removed.isEmpty && state.chosenTitles.isEmpty)
        #expect(state.rules == [rule])
        #expect(state.items == changed)
        #expect(state.ruleEffects.matches[rule.id] == changed)
        state.rules[0].pattern = "unmatched.test"
        #expect(state.ruleEffects.matches[rule.id] == nil)
        #expect(state.duplicates[0].items[0].title == "Updated")
    }

    @Test func proposalUpdatesAndRemovedRuleCanBeRestored() {
        let items = [item(one, "One", "https://example.com/?utm_x=1")]
        let first = CleanupRule(field: .domain, pattern: "example.com", folderGUID: folderA)
        let second = CleanupRule(field: .title, pattern: "One", folderGUID: folderB)
        let state = CleanupToolsState(items: items, rules: [first, second])
        var options = CleanupOptions()
        #expect(state.proposal(options: options).summary.isEmpty)
        options.stripTracking = true
        #expect(state.proposal(options: options).summary.addresses == 1)
        state.removeRule(first.id)
        #expect(state.rules == [second])
        state.undoRemoveRule()
        #expect(state.rules == [first, second])
        #expect(state.removedRule == nil)

        let updated = [item(one, "One", "https://example.com/")]
        state.updateLibrary(updated)
        #expect(state.proposal(options: options).summary.isEmpty)
    }

    @Test func regexRulesMatchInEffectsAndProposal() {
        let items = [item(folderA, "A"), item(one, "One", "https://EXAMPLE.com/a")]
        let regex = CleanupRule(field: .regex, pattern: "example\\.com", folderGUID: folderA)
        let invalid = CleanupRule(field: .regex, pattern: "[", folderGUID: folderA)
        let effects = CleanupRuleEffects(items: items, rules: [regex, invalid])
        #expect(effects.matches[regex.id] == [items[1]])
        #expect(effects.matches[invalid.id] == nil)
        var options = CleanupOptions()
        options.applyRules = true
        #expect(CleanupTools.result(items: items, rules: [invalid, regex], options: options)[1].parentGUID == folderA)
    }

}

extension CleanupToolsTests {
    @Test func unrelatedEditRetainsDuplicateDraft() {
        let first = item(one, "One", "https://example.com/")
        let second = item(two, "Two", "https://example.com/")
        let other = item(UUID().uuidString, "Other", "https://other.example/")
        let state = CleanupToolsState(items: [first, second, other], rules: [])
        state.removed = [two]
        state.chosenTitles = ["https://example.com/": "One"]
        state.stripTracking = true; state.cleanTitles = true; state.applyRules = true
        var edited = other; edited.title = "Changed"
        state.updateLibrary([first, second, edited])
        #expect(state.removed == [two] && state.chosenTitles["https://example.com/"] == "One")
        #expect(state.stripTracking && state.cleanTitles && state.applyRules)
        #expect(state.validationError == nil)
    }
}
