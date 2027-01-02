import XCTest

/// Smoke-test UI coverage. Menu-bar apps can't be driven through the status
/// item in CI (the status bar lives in a separate process), so these tests
/// use the app's `-UITestMode` and `-UITestOpenSettings[At]` launch arguments
/// to land directly on inspectable windows.
final class StatusMonitorUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Helpers

    private func launchSettings(tab: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestMode", "-UITestOpenSettings"]
        if let tab {
            app.launchArguments = ["-UITestMode", "-UITestOpenSettingsAt", tab]
        }
        app.launch()
        return app
    }

    // MARK: - Tests

    func testAppLaunchesWithoutCrashing() {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestMode"]
        app.launch()
        // LSUIElement apps launch in the background, so the menu bar icon is the
        // sign that launch finished, not the foreground state.
        XCTAssertTrue(app.statusItems.firstMatch.waitForExistence(timeout: 5),
                      "Nazar should show its menu bar icon after launch")
        XCTAssertNotEqual(app.state, .notRunning, "App must still be running after launch")
    }

    func testSettingsWindowOpensWithAllTabs() {
        let app = launchSettings()
        let window = app.windows["Nazar Settings"]
        XCTAssertTrue(window.waitForExistence(timeout: 5), "Settings window should appear")

        // All 5 tabs present in the sidebar.
        for tab in ["Your Services", "Catalog", "Preferences", "Feedback", "Help"] {
            XCTAssertTrue(window.staticTexts[tab].exists, "Sidebar should contain \(tab) tab")
        }
    }

    func testSettingsOpensDirectlyOnFeedbackTab() {
        // Right-click → "Send Feedback…" uses the same tab-routing path. This
        // verifies the tab-navigation fix end-to-end.
        let app = launchSettings(tab: "Feedback")
        let window = app.windows["Nazar Settings"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))

        // Feedback tab renders a "Send Feedback" header. Tab transition can
        // take a moment — 5s timeout matches the Services tab-load wait.
        XCTAssertTrue(window.staticTexts["Send Feedback"].waitForExistence(timeout: 5),
                      "Feedback tab content should appear when launched with -UITestOpenSettingsAt Feedback")
    }

    func testCustomServiceURLValidatorRejectsHTTP() {
        let app = launchSettings(tab: "Your Services")
        let window = app.windows["Nazar Settings"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))

        // Open the Add Custom sheet.
        let addCustomButton = window.buttons["Add Custom..."]
        XCTAssertTrue(addCustomButton.waitForExistence(timeout: 2))
        addCustomButton.click()

        // The sheet becomes the frontmost window.
        let nameField = app.textFields.element(boundBy: 0)
        XCTAssertTrue(nameField.waitForExistence(timeout: 2))
        nameField.click()
        nameField.typeText("Test Service")

        let urlField = app.textFields.element(boundBy: 1)
        urlField.click()
        urlField.typeText("http://status.example.com")

        // Inline validation should appear.
        let validationMessage = app.staticTexts["URL must be a valid https:// address with a host"]
        XCTAssertTrue(validationMessage.waitForExistence(timeout: 2),
                      "http:// URL must surface the validation banner")

        // Add button must be disabled.
        let addButton = app.sheets.firstMatch.buttons["Add"]
        if addButton.exists {
            XCTAssertFalse(addButton.isEnabled, "Add must be disabled while URL is invalid")
        }
    }

    func testCustomServiceURLValidatorAcceptsHTTPS() {
        let app = launchSettings(tab: "Your Services")
        let window = app.windows["Nazar Settings"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))

        window.buttons["Add Custom..."].click()

        let nameField = app.textFields.element(boundBy: 0)
        XCTAssertTrue(nameField.waitForExistence(timeout: 2))
        nameField.click()
        nameField.typeText("Example")

        let urlField = app.textFields.element(boundBy: 1)
        urlField.click()
        urlField.typeText("https://status.example.com")

        // Validation banner must be absent.
        let validationMessage = app.staticTexts["URL must be a valid https:// address with a host"]
        XCTAssertFalse(validationMessage.exists,
                       "A valid https URL should not trigger the validation banner")

        // Add button must be enabled.
        let addButton = app.sheets.firstMatch.buttons["Add"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 2))
        XCTAssertTrue(addButton.isEnabled)
    }

    func testCustomServiceSheetTakesEscapeAndReturnAndServiceCanBeRemoved() {
        let app = launchSettings(tab: "Your Services")
        let window = app.windows["Nazar Settings"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let addCustomButton = window.buttons["Add Custom..."]
        let sheet = app.sheets.firstMatch

        addCustomButton.click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "Escape should cancel the sheet")

        addCustomButton.click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        // Suggesting the service would open a browser.
        sheet.checkBoxes.firstMatch.click()
        let nameField = app.textFields.element(boundBy: 0)
        nameField.click()
        nameField.typeText("Example")
        let urlField = app.textFields.element(boundBy: 1)
        urlField.click()
        urlField.typeText("https://status.example.com")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "Return should add the service")
        XCTAssertTrue(window.staticTexts["Example"].waitForExistence(timeout: 5), "The new service should be listed")

        window.buttons["Mute Example"].click()
        XCTAssertTrue(window.buttons["Unmute Example"].waitForExistence(timeout: 5), "The mute button should say what it does next")
        let remove = window.buttons["Remove Example"], undo = window.buttons["Undo removing Example"]
        remove.doubleClick()
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "The removed service should stay in its place")
        XCTAssertFalse(remove.waitForExistence(timeout: 2), "The second click should not undo the first")
        XCTAssertTrue(window.staticTexts["Removed for good when you close Settings"].exists, "A custom service is not in the catalog")
        addCustomButton.click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(undo.exists, "Closing the sheet should keep the removed service")
        undo.doubleClick()
        XCTAssertTrue(window.buttons["Unmute Example"].waitForExistence(timeout: 5), "Undo should bring back its settings")
        XCTAssertFalse(undo.waitForExistence(timeout: 2), "The second click should not remove it again")

        // Removed in the panel, then Settings opens and closes on another tab.
        window.typeKey("w", modifierFlags: .command)
        app.statusItems.firstMatch.click()
        let row = app.descendants(matching: .any)["service-row-Example"]
        XCTAssertTrue(row.waitForExistence(timeout: 30))
        row.rightClick()
        app.menuItems["Remove Example"].click()
        let browse = app.buttons["onboarding-browse"]
        XCTAssertTrue(browse.waitForExistence(timeout: 5))
        browse.click()
        XCTAssertTrue(window.staticTexts["Service Catalog"].waitForExistence(timeout: 5))
        window.typeKey("w", modifierFlags: .command)
        app.statusItems.firstMatch.click()
        XCTAssertTrue(browse.waitForExistence(timeout: 5))
        app.menuButtons["Settings and more"].click()
        // The app's hidden main menu also has a "Settings…" item; click the visible one.
        (app.menuItems.matching(identifier: "Settings…").allElementsBoundByIndex.first { $0.isHittable } ?? app.menuItems["Settings…"].firstMatch).click()
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "Settings has not said yet that the service goes for good")
    }

    func testPreferencesOfferNotificationsBeforePermissionWasAsked() {
        // Nazar asks when the first service is added, and this launch has none.
        let app = launchSettings(tab: "Preferences")
        let window = app.windows["Nazar Settings"]
        XCTAssertTrue(window.staticTexts["Send notifications on status changes"].waitForExistence(timeout: 5))
        // The permission is read after the tab appears.
        XCTAssertFalse(window.staticTexts["Notifications are disabled in System Settings"].waitForExistence(timeout: 2))
    }

    func testCustomServiceTypeMenuFitsAndListsEveryType() {
        let app = launchSettings(tab: "Your Services")
        let window = app.windows["Nazar Settings"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))

        window.buttons["Add Custom..."].click()

        let sheet = app.sheets.firstMatch
        let typeMenu = sheet.popUpButtons.firstMatch
        XCTAssertTrue(typeMenu.waitForExistence(timeout: 2), "Type should be a pop-up menu")
        XCTAssertTrue(sheet.frame.contains(typeMenu.frame),
                      "Type menu \(typeMenu.frame) must stay inside the sheet \(sheet.frame)")

        typeMenu.click()
        let rss = typeMenu.menuItems["RSS or Atom feed"]
        XCTAssertTrue(rss.waitForExistence(timeout: 2), "Type menu should open")
        XCTAssertEqual(typeMenu.menuItems.allElementsBoundByIndex.map(\.title),
                       ["Statuspage or incident.io", "Better Stack", "Instatus", "Datadog", "PagerDuty", "Checkly", "LIVCK", "RSS or Atom feed"])
        rss.click()
        XCTAssertTrue(sheet.staticTexts["Enter the full address of the feed."].waitForExistence(timeout: 2),
                      "The hint should follow the chosen type")
    }

    func testHelpTabShowsVersionAndLinks() {
        let app = launchSettings(tab: "Help")
        let window = app.windows["Nazar Settings"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))

        // Tab transition can take a moment after window appearance.
        XCTAssertTrue(window.staticTexts["How It Works"].waitForExistence(timeout: 5),
                      "Help tab content should render")

        // SwiftUI `Link` surfaces via several accessibility roles depending on
        // macOS version; scan the descendants broadly to avoid a brittle role
        // check.
        let predicate = NSPredicate(format: "label CONTAINS[c] 'github repository'")
        let descendants = window.descendants(matching: .any).matching(predicate)
        XCTAssertGreaterThan(descendants.count, 0,
                             "Help tab should surface the GitHub Repository link")
    }

    func testSettingsOffersCheckForUpdates() {
        for tab in ["Preferences", "Help"] {
            let app = launchSettings(tab: tab)
            let window = app.windows["Nazar Settings"]
            XCTAssertTrue(window.waitForExistence(timeout: 5))
            XCTAssertTrue(window.buttons["Check for Updates…"].waitForExistence(timeout: 5),
                          "\(tab) tab should offer Check for Updates")
            app.terminate()
        }
    }
}

/// User journeys from the verify skill, run headless on CI instead of driving
/// the maintainer's desktop. A real status page is polled, so a row may read
/// "Unavailable" when the network is down; tests match the service name, not
/// its status.
final class JourneyUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestMode"] + arguments
        app.launch()
        return app
    }

    private func githubRow(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["service-row-github"]
    }

    private func openPanelFromMenuBar(_ app: XCUIApplication) {
        let icon = app.statusItems.firstMatch
        XCTAssertTrue(icon.waitForExistence(timeout: 5), "Nazar should have a menu bar icon")
        icon.click()
    }

    private func setGitHubMonitored(_ monitored: Bool, in app: XCUIApplication) {
        let settings = app.windows["Nazar Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5), "Settings window should be open")
        settings.staticTexts["Catalog"].click()
        XCTAssertTrue(settings.staticTexts["Service Catalog"].waitForExistence(timeout: 5))

        let search = settings.textFields["catalog-search"]
        search.click()
        search.typeKey("a", modifierFlags: .command)
        search.typeText("GitHub")

        let checkbox = settings.checkBoxes["catalog-toggle-github"]
        XCTAssertTrue(checkbox.waitForExistence(timeout: 5), "GitHub should be in the search results")
        if (checkbox.value as? Int == 1) != monitored {
            checkbox.click()
        }
        XCTAssertEqual(checkbox.value as? Int, monitored ? 1 : 0)
    }

    /// Adds GitHub from the catalog, closes Settings, and opens the panel the
    /// way a user does.
    private func launchWithGitHubInPanel() -> XCUIApplication {
        let app = launch(["-UITestOpenSettingsAt", "Catalog"])
        setGitHubMonitored(true, in: app)
        app.windows["Nazar Settings"].typeKey("w", modifierFlags: .command)
        openPanelFromMenuBar(app)
        XCTAssertTrue(githubRow(in: app).waitForExistence(timeout: 30),
                      "A service added from the catalog should appear in the panel")
        return app
    }

    /// Clicks in the parts of a checkbox row that its text doesn't cover. Each
    /// must toggle the row once.
    private func clickEmptySpace(around checkbox: XCUIElement) {
        let size = checkbox.frame.size
        let points: KeyValuePairs = [
            "right end": CGVector(dx: size.width - 1, dy: 2),
            "middle": CGVector(dx: size.width * 0.6, dy: size.height / 2),
            "space below the box": CGVector(dx: 6, dy: size.height - 1),
        ]
        for (place, point) in points {
            let before = checkbox.value as? Int
            checkbox.coordinate(withNormalizedOffset: .zero).withOffset(point).click()
            let toggled = NSPredicate(format: "value == %d", before == 1 ? 0 : 1)
            XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: toggled, evaluatedWith: checkbox)], timeout: 3), .completed,
                           "A click at the \(place) should toggle the row")
        }
    }

    private func searchCatalog(for text: String, in app: XCUIApplication) -> XCUIElement {
        let settings = app.windows["Nazar Settings"]
        let search = settings.textFields["catalog-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        search.typeText(text)
        return settings
    }

    func testCatalogRowTogglesFromItsEmptySpace() {
        let settings = searchCatalog(for: "GitHub", in: launch(["-UITestOpenSettingsAt", "Catalog"]))
        let checkbox = settings.checkBoxes["catalog-toggle-github"]
        XCTAssertTrue(checkbox.waitForExistence(timeout: 5))
        XCTAssertTrue(checkbox.label.hasPrefix("GitHub, "), "VoiceOver should read the name and address, got '\(checkbox.label)'")
        clickEmptySpace(around: checkbox)
    }

    func testIncludedCatalogRowIgnoresClicks() {
        let settings = searchCatalog(for: "aws", in: launch(["-UITestOpenSettingsAt", "Catalog"]))
        let all = settings.checkBoxes["catalog-toggle-aws"], europe = settings.checkBoxes["catalog-toggle-aws-eu"]
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        all.click()
        XCTAssertFalse(europe.isEnabled)
        europe.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)).click()
        XCTAssertEqual(europe.value as? Int, 1, "All of AWS still includes the area")
        XCTAssertEqual(all.value as? Int, 1)
    }

    func testTickedSuggestionStaysInTheList() throws {
        let app = launch(["-UITestOpenSettingsAt", "Catalog"])
        let settings = app.windows["Nazar Settings"]
        XCTAssertTrue(settings.popUpButtons.firstMatch.waitForExistence(timeout: 5))
        settings.popUpButtons.firstMatch.click()
        app.menuItems["Suggested for You"].firstMatch.click()
        settings.buttons["Scan Apps"].click()
        XCTAssertTrue(settings.buttons["Rescan"].waitForExistence(timeout: 5))
        let first = settings.checkBoxes.firstMatch
        try XCTSkipUnless(first.exists, "No installed app matches the catalog")
        let id = first.identifier
        first.click()
        XCTAssertEqual(settings.checkBoxes[id].value as? Int, 1, "The ticked service should stay where it was")
        settings.buttons["Rescan"].click()
        XCTAssertTrue(settings.checkBoxes[id].waitForNonExistence(timeout: 5), "Rescan should leave out monitored services")
    }

    func testClickThatBringsSettingsToTheFrontDoesNotToggleACatalogRow() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Needs allowsWindowActivationEvents") }
        let app = launch(["-UITestOpenSettingsAt", "Catalog"])
        let settings = searchCatalog(for: "GitHub", in: app)
        let checkbox = settings.checkBoxes["catalog-toggle-github"]
        XCTAssertTrue(checkbox.waitForExistence(timeout: 5))
        let box = CGPoint(x: checkbox.frame.minX + 7, y: checkbox.frame.minY + 12)

        // `checkbox.click()` would activate the app first, so click the same
        // point of the screen through Finder.
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(finder.wait(for: .runningForeground, timeout: 5))
        finder.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: box.x - finder.frame.minX, dy: box.y - finder.frame.minY)).click()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5), "The click should bring Settings to the front")
        // A toggle would show a moment after the window comes forward.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(checkbox.value as? Int, 0, "The click that activates the window should not add the service")
        checkbox.click()
        XCTAssertEqual(checkbox.value as? Int, 1)
    }

    func testFirstRunRowTogglesFromItsEmptySpace() {
        let app = launch(["-UITestFirstRun"])
        let checkbox = app.checkBoxes["OpenAI"]
        XCTAssertTrue(checkbox.waitForExistence(timeout: 5))
        clickEmptySpace(around: checkbox)
    }

    func testAllOfAWSReplacesItsAreasAndUntickingItBringsThemBack() {
        let app = launch(["-UITestOpenSettingsAt", "Catalog"])
        let settings = app.windows["Nazar Settings"]
        let search = settings.textFields["catalog-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        search.typeText("aws")
        let all = settings.checkBoxes["catalog-toggle-aws"], europe = settings.checkBoxes["catalog-toggle-aws-eu"]
        let asia = settings.checkBoxes["catalog-toggle-aws-ap"]
        XCTAssertTrue(europe.waitForExistence(timeout: 5))
        europe.click()
        XCTAssertEqual(europe.value as? Int, 1)
        XCTAssertTrue(asia.isEnabled)

        all.click()
        XCTAssertEqual(all.value as? Int, 1)
        for area in [europe, asia] {
            XCTAssertEqual(area.value as? Int, 1, "All of AWS includes the area")
            XCTAssertFalse(area.isEnabled)
        }

        all.click()
        XCTAssertEqual(all.value as? Int, 0)
        XCTAssertTrue(europe.isEnabled)
        XCTAssertEqual(europe.value as? Int, 1, "The replaced area should be back")
        XCTAssertEqual(asia.value as? Int, 0)

        all.click()
        settings.buttons[XCUIIdentifierCloseWindow].click()
        app.statusItems.firstMatch.click()
        let filter = app.textFields["dashboard-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.click()
        filter.typeText("virginia")
        app.buttons["Choose areas in Settings…"].click()
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "aws", "Settings should open at the areas")
    }

    func testFirstRunOpensOnboardingPanelAndBrowseCatalogOpensSettings() {
        let app = launch(["-UITestFirstRun"])

        XCTAssertTrue(app.staticTexts["Welcome to Nazar"].waitForExistence(timeout: 5),
                      "First launch should open the panel on its own with the onboarding picker")
        app.buttons["onboarding-browse"].click()
        XCTAssertTrue(app.windows["Nazar Settings"].waitForExistence(timeout: 5),
                      "Browse Catalog should open Settings")
    }

    func testFirstRunPickerWatchesSelectedServices() {
        let app = launch(["-UITestFirstRun"])

        XCTAssertTrue(app.staticTexts["Welcome to Nazar"].waitForExistence(timeout: 5),
                      "First launch should show the onboarding picker")
        // Installed-app matches start checked; clear them so only the pick below is added.
        let selectNone = app.buttons["Select None"]
        if selectNone.exists { selectNone.click() }
        app.checkBoxes["OpenAI"].click()
        app.buttons["Watch 1 Service"].click()

        XCTAssertTrue(app.descendants(matching: .any)["service-row-openai"].waitForExistence(timeout: 30),
                      "Watch should add the checked service and show the dashboard")
        XCTAssertFalse(app.staticTexts["Welcome to Nazar"].exists,
                       "The picker should not come back once a service is monitored")
    }

    func testMenuBarIconTogglesPanel() {
        let app = launch([])

        openPanelFromMenuBar(app)
        let empty = app.staticTexts["Welcome to Nazar"]
        XCTAssertTrue(empty.waitForExistence(timeout: 5), "Clicking the icon should open the panel")

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(empty.waitForNonExistence(timeout: 5), "Escape should close the panel")
    }

    func testCatalogAddPersistsAcrossRelaunchAndRemoveEmptiesPanel() {
        var app = launchWithGitHubInPanel()

        app.terminate()
        app = launch(["-UITestKeepState"])
        openPanelFromMenuBar(app)
        let row = githubRow(in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 30), "The added service should survive a relaunch")
        let label = row.value as? String ?? ""
        XCTAssertTrue(label.hasPrefix("GitHub, "), "Row should read 'GitHub, <status>', got '\(label)'")

        // Opening Settings closes the panel, so it can't cover the catalog.
        // Reopen the panel afterwards to see the result.
        app.menuButtons["Settings and more"].click()
        // The app's hidden main menu also has a "Settings…" item; click the visible one.
        let settingsItem = app.menuItems.matching(identifier: "Settings…").allElementsBoundByIndex
            .first { $0.isHittable } ?? app.menuItems["Settings…"].firstMatch
        settingsItem.click()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), "Opening Settings should close the panel")
        setGitHubMonitored(false, in: app)
        openPanelFromMenuBar(app)
        XCTAssertTrue(app.staticTexts["Welcome to Nazar"].waitForExistence(timeout: 5),
                      "Unticking the catalog entry should empty the panel")
    }

    func testPanelFilterDetailAndRefresh() {
        let app = launchWithGitHubInPanel()
        let row = githubRow(in: app)

        let filter = app.textFields["dashboard-filter"]
        app.typeText("zzz")
        XCTAssertEqual(filter.value as? String, "zzz", "The filter should have focus when the panel opens")
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), "A filter with no match should hide the row")
        filter.typeKey("a", modifierFlags: .command)
        filter.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Clearing the filter should bring the row back")

        app.typeText("zzz")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Escape should clear the filter and leave the panel open")
        app.typeText("zzz")
        app.buttons["Clear"].click()
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Clear should empty the filter")
        app.typeText("git")
        XCTAssertEqual(filter.value as? String, "git", "The filter should keep focus after Clear")
        filter.typeKey(.escape, modifierFlags: [])

        app.menuButtons["Settings and more"].click()
        app.menuItems["Refresh Now"].click()

        row.click()
        XCTAssertTrue(app.buttons["detail-view-status-page"].waitForExistence(timeout: 5),
                      "Clicking a row should open its detail view")
        // Shown only when the status page has loaded.
        let detailFilter = app.textFields["detail-filter"]
        if detailFilter.waitForExistence(timeout: 30) {
            detailFilter.click()
            app.typeText("zzz")
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertEqual(detailFilter.value as? String, "", "Escape should clear the detail filter")
        }
        app.buttons["detail-back"].click()
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Back should return to the list")

        filter.click()
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(filter.waitForNonExistence(timeout: 5), "Escape in an empty filter should close the panel")
    }

    func testPanelCatalogRowAddsOneServiceAndOffersUndo() {
        let app = launch([])
        openPanelFromMenuBar(app)
        XCTAssertTrue(app.textFields["dashboard-filter"].waitForExistence(timeout: 5))
        app.typeText("git")
        func row(_ label: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
        }
        let add = row("Add GitBook, "), added = row("GitBook, Added")
        let button = { (row: XCUIElement) in
            row.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -20, dy: 0))
        }
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        let addable = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Add Git'"))
        let count = addable.count

        button(add).doubleClick()
        XCTAssertTrue(added.waitForExistence(timeout: 5), "The added row should stay in the list")
        XCTAssertFalse(add.waitForExistence(timeout: 2), "The second click should not undo the first")
        XCTAssertEqual(addable.count, count - 1, "A double-click should add one service")

        added.click()
        XCTAssertFalse(add.waitForExistence(timeout: 2), "Only Undo should remove the service")
        button(added).doubleClick()
        XCTAssertTrue(add.waitForExistence(timeout: 5), "Undo should remove the service")
        XCTAssertFalse(added.waitForExistence(timeout: 2), "The second click should not add the service again")

        add.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        XCTAssertTrue(added.waitForExistence(timeout: 5), "A click on empty space should add the service")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.descendants(matching: .any)["service-row-gitbook"].waitForExistence(timeout: 30),
                      "The added service should be in the list once the search is cleared")
    }

    func testReportWrongInfoIsInGearAndRowMenus() {
        let app = launchWithGitHubInPanel()
        let report = app.menuItems["Report Wrong Service Info…"]

        app.menuButtons["Settings and more"].click()
        XCTAssertTrue(report.waitForExistence(timeout: 5), "The gear menu should offer the report form")
        app.typeKey(.escape, modifierFlags: [])

        githubRow(in: app).rightClick()
        XCTAssertTrue(report.waitForExistence(timeout: 5), "A catalog service's menu should offer the report form")
    }

    func testGearMenuOffersUpdateCheck() {
        let app = launch([])
        openPanelFromMenuBar(app)
        let gear = app.menuButtons["Settings and more"]
        XCTAssertTrue(gear.waitForExistence(timeout: 5), "The panel should show the gear menu")

        gear.click()
        let check = app.menuItems["Check for Updates…"]
        XCTAssertTrue(check.waitForExistence(timeout: 5), "The gear menu should offer an update check")
        XCTAssertFalse(check.isEnabled, "The check should be off while the updater is stopped, as in UI tests")
    }

    func testPanelRemovesAtOnceAndOffersUndoUntilItCloses() {
        let app = launchWithGitHubInPanel()
        let row = githubRow(in: app), undo = app.buttons["Undo removing GitHub"]
        row.rightClick()
        app.menuItems["Remove GitHub"].click()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), "Remove should not ask")
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "Undo should show with the last service gone")
        undo.click()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(undo.waitForNonExistence(timeout: 5))

        row.rightClick()
        app.menuItems["Remove GitHub"].click()
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(undo.waitForNonExistence(timeout: 5), "Escape should close the panel")
        openPanelFromMenuBar(app)
        XCTAssertTrue(app.buttons["onboarding-browse"].waitForExistence(timeout: 5))
        XCTAssertFalse(undo.exists, "Closing the panel ends Undo")
    }

    func testSimulatedOutageUpdatesRowAndResets() {
        let app = launchWithGitHubInPanel()

        let row = githubRow(in: app)
        row.rightClick()
        app.menuItems["Simulate Major Outage"].click()
        XCTAssertTrue(app.staticTexts["1 issue"].waitForExistence(timeout: 5),
                      "Footer should count the simulated outage")
        // The row's value also carries the 28-day history summary when it has loaded.
        let outageLabel = row.value as? String ?? ""
        XCTAssertTrue(outageLabel.hasPrefix("GitHub, Major Outage"), "Row should read 'GitHub, Major Outage…', got '\(outageLabel)'")

        row.rightClick()
        app.menuItems["Mute Notifications"].click()
        XCTAssertTrue(app.staticTexts["1 muted issue"].waitForExistence(timeout: 5),
                      "Footer should still name the outage of a muted service")
        XCTAssertEqual(app.statusItems.firstMatch.label, "Nazar — 1 muted issue",
                       "VoiceOver should read the same words on the menu bar icon")
        row.rightClick()
        app.menuItems["Unmute Notifications"].click()
        XCTAssertTrue(app.staticTexts["1 issue"].waitForExistence(timeout: 5))

        row.rightClick()
        app.menuItems["Reset to Operational"].click()
        XCTAssertTrue(app.staticTexts["All operational"].waitForExistence(timeout: 5),
                      "Reset should clear the outage")
        // Coming back from an outage shows the Recovered badge until it is seen.
        let label = row.value as? String ?? ""
        XCTAssertTrue(label.hasPrefix("GitHub, Recovered"), "Row should read 'GitHub, Recovered…', got '\(label)'")

        // The x in the badge, left of the chevron.
        row.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -46, dy: 0)).click()
        let cleared = NSPredicate(format: "value BEGINSWITH 'GitHub, Operational'")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: cleared, evaluatedWith: row)], timeout: 5), .completed,
                       "Clicking the badge should clear Recovered, got '\(row.value ?? "")'")
        XCTAssertFalse(app.buttons["detail-back"].exists, "Clicking the badge should not open the service")
    }

    func testIncidentRowTogglesOncePerClickAndCanBeIgnored() {
        let app = launchWithGitHubInPanel()
        let row = githubRow(in: app)
        row.rightClick()
        app.menuItems["Simulate Major Outage"].click()
        row.click()

        let ignore = app.buttons["incident-ignore"]
        XCTAssertTrue(ignore.waitForExistence(timeout: 5), "The incident should offer Ignore")
        let title = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Simulated Major Outage' AND identifier == ''")).firstMatch
        let update = app.staticTexts.matching(NSPredicate(format: "value CONTAINS 'This incident is simulated'")).firstMatch
        XCTAssertTrue(update.waitForExistence(timeout: 5), "The first incident should start expanded")

        // The row handles clicks too, so a second toggle would undo the first.
        title.click()
        XCTAssertTrue(update.waitForNonExistence(timeout: 5), "Clicking the title should collapse the row")
        XCTAssertFalse(update.waitForExistence(timeout: 2), "One click should toggle once")
        ignore.coordinate(withNormalizedOffset: CGVector(dx: -1, dy: 0.5)).click()
        XCTAssertTrue(update.waitForExistence(timeout: 5), "The space beside Ignore should toggle the row")

        ignore.click()
        let ignored = app.buttons["ignored-incidents"]
        XCTAssertTrue(ignored.waitForExistence(timeout: 5), "Ignore should move the incident to Ignored")
        XCTAssertFalse(ignore.exists)
        let stop = app.buttons["incident-stop-ignoring"]
        XCTAssertFalse(stop.exists, "Ignored should start closed")
        ignored.click()
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "Clicking Ignored should open it")
        stop.click()
        XCTAssertTrue(ignore.waitForExistence(timeout: 5), "Stop Ignoring should bring it back")

        ignore.click()
        XCTAssertTrue(ignored.waitForExistence(timeout: 5))
        XCTAssertFalse(stop.exists, "A new Ignored list should start closed")
        // The space above the button toggles the row too, once per click.
        ignored.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 2)).click()
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "The space around Ignored should open it")
        XCTAssertFalse(stop.waitForNonExistence(timeout: 2), "One click should toggle once")
    }

    func testActiveIncidentsCloseUntilThePanelDoes() {
        let app = launchWithGitHubInPanel()
        let row = githubRow(in: app)
        row.rightClick()
        app.menuItems["Simulate Major Outage"].click()
        row.click()

        let ignore = app.buttons["incident-ignore"]
        XCTAssertTrue(ignore.waitForExistence(timeout: 5), "The list should start open")
        XCTAssertFalse(app.buttons["incident-view"].exists, "A simulated incident has no page")
        let active = app.buttons["active-incidents"]
        XCTAssertEqual(active.label, "Active Incidents, 1")
        XCTAssertEqual(active.value as? String, "Expanded")

        active.click()
        XCTAssertTrue(ignore.waitForNonExistence(timeout: 5), "Clicking the heading should close the list")
        XCTAssertEqual(active.value as? String, "Collapsed")
        active.click()
        XCTAssertTrue(ignore.waitForExistence(timeout: 5), "Clicking it again should open the list")

        active.click()
        XCTAssertTrue(ignore.waitForNonExistence(timeout: 5))
        openPanelFromMenuBar(app)
        XCTAssertTrue(active.waitForNonExistence(timeout: 5), "A second click on the icon should close the panel")
        openPanelFromMenuBar(app)
        XCTAssertTrue(ignore.waitForExistence(timeout: 5), "The list should be open when the panel opens")
    }

    func testAnIgnoredIncidentThatChangesIsMarkedUntilItsListIsShown() {
        let app = launchWithGitHubInPanel()
        let row = githubRow(in: app)
        func simulateAndOpen() {
            row.rightClick()
            app.menuItems["Simulate Major Outage"].click()
            row.click()
        }
        simulateAndOpen()
        let ignore = app.buttons["incident-ignore"]
        XCTAssertTrue(ignore.waitForExistence(timeout: 5))
        ignore.click()
        let ignored = app.buttons["ignored-incidents"]
        XCTAssertTrue(ignored.waitForExistence(timeout: 5))
        XCTAssertEqual(ignored.value as? String, "Collapsed", "Nothing has changed yet")

        // Simulating again gives the incident a new date.
        app.buttons["detail-back"].click()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        simulateAndOpen()
        XCTAssertTrue(ignored.waitForExistence(timeout: 5))
        XCTAssertEqual(ignored.value as? String, "Collapsed, new update")

        let title = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Simulated Major Outage' AND identifier == ''")).firstMatch
        ignored.click()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.value as? String, "New update")

        ignored.click()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        XCTAssertEqual(ignored.value as? String, "Collapsed", "The list was shown, so the update is seen")
        ignored.click()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertNotEqual(title.value as? String, "New update")
    }
}
