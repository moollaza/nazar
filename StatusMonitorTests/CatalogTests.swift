import XCTest
@testable import StatusMonitor

final class CatalogTests: XCTestCase {

    // Note: These tests rely on the hosted test target (TEST_HOST / BUNDLE_LOADER)
    // so that Bundle.main resolves to the app bundle containing catalog.json.
    // If Catalog.bundled.entries is empty, the test target may not be configured
    // as a hosted unit test — see scripts/add-test-target.md.

    // MARK: - Loading

    func testCatalogLoads() {
        XCTAssertFalse(Catalog.bundled.entries.isEmpty, "Catalog should load entries from catalog.json")
    }

    func testCatalogEntryCount() {
        // catalog.json currently has 72 entries; allow some flexibility
        XCTAssertGreaterThanOrEqual(Catalog.bundled.entries.count, 60,
                                     "Expected at least 60 catalog entries")
    }

    // MARK: - Categories

    func testCatalogCategoriesNotEmpty() {
        XCTAssertFalse(Catalog.bundled.categories.isEmpty)
    }

    func testCatalogCategoriesSorted() {
        let categories = Catalog.bundled.categories
        XCTAssertEqual(categories, categories.sorted())
    }

    func testCatalogCategoriesAreUnique() {
        let categories = Catalog.bundled.categories
        XCTAssertEqual(categories.count, Set(categories).count, "Categories should be unique")
    }

    // MARK: - Filtering

    func testCatalogEntriesInCategory() {
        let devTools = Catalog.bundled.entries(in: "Developer Tools")
        XCTAssertFalse(devTools.isEmpty)
        for entry in devTools {
            XCTAssertEqual(entry.category, "Developer Tools")
        }
    }

    func testCatalogEntriesInUnknownCategory() {
        let results = Catalog.bundled.entries(in: "Nonexistent Category 12345")
        XCTAssertTrue(results.isEmpty)
    }

    // MARK: - Search

    func testCatalogSearchFindsMatch() {
        let results = Catalog.bundled.search("git")
        XCTAssertFalse(results.isEmpty, "Search for 'git' should find at least GitHub")
    }

    func testCatalogSearchEmptyQuery() {
        let results = Catalog.bundled.search("")
        XCTAssertEqual(results.count, Catalog.bundled.entries.count,
                       "Empty search should return all entries")
    }

    func testCatalogSearchNoMatch() {
        let results = Catalog.bundled.search("zzzzzzzzzzz")
        XCTAssertTrue(results.isEmpty)
    }

    func testCatalogSearchCaseInsensitive() {
        let upper = Catalog.bundled.search("GITHUB")
        let lower = Catalog.bundled.search("github")
        XCTAssertFalse(upper.isEmpty)
        XCTAssertEqual(upper.count, lower.count)
    }

    // MARK: - Entry validation

    func testCatalogEntryHasValidFields() {
        for entry in Catalog.bundled.entries {
            XCTAssertFalse(entry.id.isEmpty, "Entry \(entry.name) has empty id")
            XCTAssertFalse(entry.name.isEmpty, "Entry \(entry.id) has empty name")
            XCTAssertFalse(entry.baseURL.isEmpty, "Entry \(entry.id) has empty baseURL")
            XCTAssertFalse(entry.category.isEmpty, "Entry \(entry.id) has empty category")
        }
    }

    func testCatalogEntryBaseURLIsHTTPS() {
        for entry in Catalog.bundled.entries {
            XCTAssertTrue(entry.baseURL.hasPrefix("https://"),
                          "Entry \(entry.id) baseURL should start with https:// but is \(entry.baseURL)")
        }
    }

    func testComponentScopeOnlyOnEntriesThatReadIt() {
        for entry in Catalog.bundled.entries {
            guard let ids = entry.componentIds else { continue }
            let feed = Provider(from: entry).historyFeed
            XCTAssertTrue(entry.type == .statuspage || entry.awsScope?.isArea == true || feed == .googleCloud(productIds: ids), "\(entry.id): nothing reads its component_ids")
            XCTAssertFalse(ids.isEmpty, "\(entry.id): an empty component_ids follows nothing; omit the key instead")
        }
    }

    func testAppleCatalogEntriesResolveToFeeds() {
        let expected = [
            "apple": "https://www.apple.com/support/systemstatus/data/system_status_en_US.js",
            "apple-developer": "https://www.apple.com/support/systemstatus/data/developer/system_status_en_US.js"
        ]
        for (id, feed) in expected {
            guard let entry = Catalog.bundled.entries.first(where: { $0.id == id }) else {
                XCTFail("Missing catalog entry \(id)")
                continue
            }
            XCTAssertEqual(entry.type, .apple)
            XCTAssertEqual(Provider(from: entry).apiURL?.absoluteString, feed, id)
        }
    }

    func testKnownEntryExists() {
        let github = Catalog.bundled.entries.first(where: { $0.id == "github" })
        XCTAssertNotNil(github)
        XCTAssertEqual(github?.name, "GitHub")
    }

    // MARK: - Installed app suggestions

    private func suggestedIds(_ appNames: Set<String>, bundleIds: Set<String> = []) -> [String] {
        Catalog.bundled.suggestions(forAppNames: appNames, isInstalled: { bundleIds.contains($0) }).map(\.id).sorted()
    }

    func testAppMatchesEntryWithSameName() {
        XCTAssertEqual(suggestedIds(["Airtable"]), ["airtable"])
        XCTAssertEqual(suggestedIds(["zoom.us"]), ["zoom"])
    }

    func testAppNameThatExtendsEntryNameMatches() {
        XCTAssertEqual(suggestedIds(["GitHub Desktop"]), ["github"])
        XCTAssertEqual(suggestedIds(["1Password for Safari"]), ["1password"])
    }

    func testEntryNameThatExtendsAppNameDoesNotMatch() {
        XCTAssertEqual(suggestedIds(["Sync"]), [])
        XCTAssertEqual(suggestedIds(["Obsidian"]), [])
        XCTAssertEqual(suggestedIds(["Dropbox"]), ["dropbox"])
        XCTAssertEqual(suggestedIds(["Jira"]), ["jira"])
        XCTAssertEqual(suggestedIds(["Smartsheet"]), ["smartsheet"])
    }

    func testInstalledBundleIdMatchesEntryWhoseNameDiffers() {
        XCTAssertEqual(suggestedIds(["Superhuman"], bundleIds: ["com.superhuman.electron"]), ["superhuman-mail"])
        XCTAssertEqual(suggestedIds(["Superhuman"]), [])
    }

    func testAppBundleIdsAreNonEmptyAndUnique() {
        var owners: [String: String] = [:]
        for entry in Catalog.bundled.entries {
            guard let ids = entry.appBundleIds else { continue }
            XCTAssertFalse(ids.isEmpty, "\(entry.id): an empty app_bundle_ids matches nothing; omit the key instead")
            for id in ids {
                XCTAssertNil(owners[id], "\(id) is listed by both \(owners[id] ?? "") and \(entry.id)")
                owners[id] = entry.id
            }
        }
    }
}
