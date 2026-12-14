import XCTest

/// Clears the search field and leaves search; the buttons' labels differ from one iOS to the next.
private func closeSearch(_ app: XCUIApplication) {
    let field = app.searchFields.firstMatch
    guard field.exists else { return }
    if let text = field.value as? String, !text.isEmpty, text != field.placeholderValue {
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count))
    }
    for label in ["关闭", "Close", "取消", "Cancel"] where app.buttons[label].exists {
        app.buttons[label].firstMatch.tap()
        return
    }
}

/// Disposable, local-only input. This never reads a saved login.
private func sample(_ prefix: String = "") -> String {
    prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")
}

/// A fresh install with no backend, driven by taps.
final class FreshInstallTests: XCTestCase {
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func type(_ app: XCUIApplication, _ element: XCUIElement, _ text: String) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), "missing field")
        // The sheet may still be sliding in, and a new simulator shows a typing tutorial the first time.
        for attempt in 0..<4 {
            Thread.sleep(forTimeInterval: 0.8)
            element.coordinate(withNormalizedOffset: CGVector(dx: attempt % 2 == 0 ? 0.3 : 0.7, dy: 0.5)).tap()
            let tutorial = app.buttons["Continue"]
            if tutorial.waitForExistence(timeout: 1) { tutorial.tap() }
            if element.value(forKey: "hasKeyboardFocus") as? Bool == true { break }
        }
        element.typeText(text)
    }

    func testAddByHandAndCopy() throws {
        continueAfterFailure = false
        let password = sample(), first = sample("sk-"), second = sample("sk-"), door = sample()
        let app = XCUIApplication()
        app.launchEnvironment["VAULT_SIM_LOCAL"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.staticTexts["还没有东西"].waitForExistence(timeout: 20))
        shot(app, "friend-01-fresh")

        // A login, typed field by field. Switching the kind afterwards must not carry it along.
        app.buttons["add-first"].tap()
        app.buttons["账号密码"].tap()
        type(app, app.textFields["name"], "示例网站")
        type(app, app.textFields["url"], "https://site.example")
        type(app, app.textFields["username"], "demo-user")
        type(app, app.secureTextFields["secret"], password)
        app.buttons["备注"].tap()
        let body = app.textViews["secret"].exists ? app.textViews["secret"] : app.textFields["secret"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertNotEqual(body.value as? String, password, "a password never reaches the note box")
        shot(app, "friend-01b-switched-to-note-is-empty")
        app.buttons["账号密码"].tap()
        app.buttons["save"].tap()
        XCTAssertTrue(app.staticTexts["示例网站"].waitForExistence(timeout: 10))

        // Two sites in one paste: each key keeps its own address and is confirmed by itself.
        app.buttons["add"].tap()
        let paste = app.textViews["paste"].exists ? app.textViews["paste"] : app.textFields["paste"]
        type(app, paste, "https://relay.example/v1 \(first) https://other.example/v1 \(second)")
        app.buttons["自动认出来"].tap()
        let confirms = app.switches.matching(NSPredicate(format: "label == %@", "网址和这把对得上"))
        XCTAssertTrue(confirms.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["save"].isEnabled, "nothing is saved before each pair is confirmed")
        for i in 0..<2 {
            let toggle = confirms.element(boundBy: i)
            for _ in 0..<3 where !toggle.isHittable { app.swipeUp() }
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
        shot(app, "friend-01c-pairs-confirmed")
        app.buttons["save"].tap()
        XCTAssertTrue(app.staticTexts["relay"].waitForExistence(timeout: 10))

        // A note.
        app.buttons["add"].tap()
        app.buttons["备注"].tap()
        type(app, app.textFields["name"], "门禁")
        type(app, app.textViews["secret"].exists ? app.textViews["secret"] : app.textFields["secret"], door)
        app.buttons["save"].tap()
        XCTAssertTrue(app.staticTexts["门禁"].waitForExistence(timeout: 10))
        shot(app, "friend-02-library")

        // Expand a vendor card; the key's own page asks before anything goes on the network.
        app.staticTexts["relay"].tap()
        XCTAssertTrue(app.staticTexts["relay.example/v1"].firstMatch.waitForExistence(timeout: 5))
        shot(app, "friend-03-expanded")
        app.staticTexts["relay.example/v1"].firstMatch.tap()
        XCTAssertTrue(app.buttons["copy-key"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["稳定性"].exists)
        XCTAssertTrue(app.staticTexts["还没查过余额"].exists, "saving asked nobody anything")
        shot(app, "friend-03b-key-page")
        app.buttons["check-own"].tap()
        XCTAssertTrue(app.buttons["发过去查一下"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "relay.example")).firstMatch.exists)
        shot(app, "friend-03c-ask-before-sending")
        app.buttons["发过去查一下"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "上次查询")).firstMatch
            .waitForExistence(timeout: 75), "the check ends and says when it was")
        shot(app, "friend-03d-checked")
        // The yes to asking again on a pull can be taken back.
        let pull = app.switches["pull-allowed"]
        XCTAssertTrue(pull.waitForExistence(timeout: 5))
        pull.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "只有点了才联网")).firstMatch
            .waitForExistence(timeout: 5))
        XCTAssertFalse(pull.exists)
        shot(app, "friend-03d2-pull-off")
        app.buttons["修改"].tap()
        XCTAssertTrue(app.textFields["url"].waitForExistence(timeout: 5))
        shot(app, "friend-03e-key-edit")
        app.buttons["取消"].tap()
        app.navigationBars.buttons.firstMatch.tap()

        app.buttons["全部"].firstMatch.tap()
        app.buttons["账号"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["示例网站"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["门禁"].exists)

        // The login's page. It is shown once, checked, hidden again, and only then photographed.
        app.staticTexts["示例网站"].tap()
        XCTAssertTrue(app.buttons["copy-secret"].waitForExistence(timeout: 5))
        shot(app, "friend-04-password")
        app.buttons["显示密码"].tap()
        XCTAssertTrue(app.staticTexts["secret-value"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["secret-value"].label == password, "what is shown is what was typed")
        app.buttons["隐藏密码"].tap()
        XCTAssertFalse(app.staticTexts["secret-value"].exists)
        shot(app, "friend-05-password-hidden-again")
        app.buttons["copy-secret"].tap()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["示例网站"].waitForExistence(timeout: 5), "back lands where it was, category kept")

        // A note's text is searched only when asked.
        app.buttons["账号"].firstMatch.tap()
        app.buttons["全部"].firstMatch.tap()
        let search = app.searchFields.firstMatch
        type(app, search, String(door.suffix(8)))
        let inNotes = app.switches["也搜备注正文（只在本机）"]
        XCTAssertTrue(inNotes.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["门禁"].exists)
        inNotes.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["门禁"].waitForExistence(timeout: 5))
        closeSearch(app)
        type(app, search, "demo-user")
        XCTAssertTrue(app.staticTexts["示例网站"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["找到 1 条"].exists)
        shot(app, "friend-06-search")
        closeSearch(app)

        app.tabBars.buttons["设置"].tap()
        XCTAssertTrue(app.textFields["backend-address"].waitForExistence(timeout: 5))
        shot(app, "friend-07-settings")
        // A backend that does not answer changes nothing.
        type(app, app.textFields["backend-address"], "127.0.0.1:9")
        type(app, app.secureTextFields.firstMatch, UUID().uuidString)
        app.buttons["连接并保存"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "没有连上")).firstMatch.waitForExistence(timeout: 30))
        shot(app, "friend-08-backend-refused")
        let onlyHere = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "只存在本机")).firstMatch
        XCTAssertTrue(onlyHere.exists)
        for _ in 0..<3 where !app.buttons["检查更新"].isHittable { app.swipeUp() }
        shot(app, "friend-09-copy-settings")
        type(app, app.textFields["update-address"], "https://updates.invalid/vault.json")
        app.buttons["检查更新"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "没读到版本信息")).firstMatch
            .waitForExistence(timeout: 30))
        shot(app, "friend-10-update")

        // Still there after a relaunch, and the last thing copied is the password.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["示例网站"].waitForExistence(timeout: 20))
        app.buttons["复制 示例网站"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已复制 示例网站")).firstMatch
            .waitForExistence(timeout: 5))
    }
}

/// The owner: a dozen made-up keys behind a disposable backend. Skipped unless the runner provides one.
final class OwnerWalkTests: XCTestCase {
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func type(_ app: XCUIApplication, _ element: XCUIElement, _ text: String) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), "missing field")
        Thread.sleep(forTimeInterval: 0.8)
        element.tap()
        let tutorial = app.buttons["Continue"]
        if tutorial.waitForExistence(timeout: 1) { tutorial.tap(); element.tap() }
        element.typeText(text)
    }

    private func back(_ app: XCUIApplication) { app.navigationBars.buttons.firstMatch.tap() }

    private func reveal(_ app: XCUIApplication, _ element: XCUIElement) {
        for _ in 0..<5 where !(element.exists && element.isHittable) { app.swipeUp() }
    }

    /// One tap the moment the menu has gone, then a paste inside the App to see what really landed.
    private func copiesWhatItNames(_ app: XCUIApplication, _ name: String) {
        let menuGone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                                 object: app.buttons["复制地址和 Key"].firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [menuGone], timeout: 5), .completed, "the menu never closed")
        let tile = app.buttons["tile-copy"]
        guard let mark = tile.label.range(of: "尾号 ") else {
            XCTAssertFalse(tile.isEnabled, "with nothing to name there is nothing to copy")
            shot(app, name)
            return
        }
        let tail = String(tile.label[mark.upperBound...].prefix(4))
        tile.tap()
        let said = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已复制")).firstMatch
        XCTAssertTrue(said.waitForExistence(timeout: 5), "the first tap copied nothing for \(tail)")
        XCTAssertTrue(said.label.contains("尾号 " + tail + " 的"), "named \(tail) but said: \(said.label)")
        shot(app, name)
        // The clipboard itself: pasted into the search box, never photographed, then cleared.
        app.tabBars.buttons["资产库"].tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        Thread.sleep(forTimeInterval: 0.6)
        field.press(forDuration: 1.2)
        let paste = app.menuItems.matching(NSPredicate(format: "label IN %@", ["粘贴", "Paste"])).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue((field.value as? String)?.hasSuffix(tail) == true, "the clipboard does not end in \(tail)")
        closeSearch(app)
        app.tabBars.buttons["总览"].tap()
        XCTAssertTrue(tile.waitForExistence(timeout: 5))
    }

    func testOwnerWalk() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["VAULT_SIM_TOKEN"] != nil, "requires a disposable test backend")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VAULT_SIM_TOKEN"] = environment["VAULT_SIM_TOKEN"]
        app.launchEnvironment["VAULT_SIM_LIVE_PORT"] = environment["VAULT_SIM_LIVE_PORT"]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()

        XCTAssertTrue(app.staticTexts["DeepSeek 官方"].waitForExistence(timeout: 30))
        shot(app, "boss-01-home")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "欠费")).firstMatch.tap()
        shot(app, "boss-02-filter-arrears")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "欠费")).firstMatch.tap()

        app.staticTexts["DeepSeek 官方"].tap()
        XCTAssertTrue(app.staticTexts["••••…d101"].waitForExistence(timeout: 5))
        shot(app, "boss-03-expanded")
        // The group's menu offers the key on screen by name and tail.
        app.buttons["DeepSeek 官方 更多"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "尾号 d101")).firstMatch.waitForExistence(timeout: 5))
        shot(app, "boss-03b-group-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.93)).tap()
        app.staticTexts["••••…d101"].tap()
        XCTAssertTrue(app.buttons["copy-key"].waitForExistence(timeout: 5))
        shot(app, "boss-04-detail-official")
        app.buttons["copy-key"].tap()
        shot(app, "boss-05-copied")
        let balance = app.staticTexts["余额和花费"].firstMatch
        reveal(app, balance)
        balance.tap()
        shot(app, "boss-06-balance-page")
        back(app)
        back(app)
        XCTAssertTrue(app.staticTexts["••••…d101"].waitForExistence(timeout: 5), "the card stays open after going back")

        // A relay: its page, the second level, and the fingerprint confirmation (which is cancelled).
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("lime")
        XCTAssertTrue(app.staticTexts["••••…m401"].waitForExistence(timeout: 5))
        shot(app, "boss-07-search")
        app.staticTexts["••••…m401"].tap()
        XCTAssertTrue(app.buttons["copy-key"].waitForExistence(timeout: 5))
        shot(app, "boss-08-detail-relay")
        app.buttons["修改"].tap()
        XCTAssertTrue(app.buttons["取消"].waitForExistence(timeout: 5))
        shot(app, "boss-08b-edit")
        app.buttons["取消"].tap()
        let models = app.staticTexts["模型和测试"].firstMatch
        reveal(app, models)
        models.tap()
        shot(app, "boss-09-models-page")
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "gpt-5.4")).firstMatch.tap()
        shot(app, "boss-09b-model-name-copied")
        let fingerprint = app.staticTexts["核对模型身份"].firstMatch
        reveal(app, fingerprint)
        fingerprint.tap()
        let six = app.buttons["测前 6 个"]
        XCTAssertTrue(six.waitForExistence(timeout: 5))
        six.tap()
        XCTAssertTrue(app.buttons["开始识别"].waitForExistence(timeout: 5))
        shot(app, "boss-10-fingerprint-confirm")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        // Out of the fingerprint page, the models page and the key's page, however many taps the popover ate.
        for _ in 0..<5 where !app.staticTexts["资产库"].exists && !app.buttons["add"].exists {
            back(app)
            Thread.sleep(forTimeInterval: 1)
        }
        closeSearch(app)

        app.tabBars.buttons["总览"].tap()
        XCTAssertTrue(app.buttons["换一把"].waitForExistence(timeout: 5))
        shot(app, "boss-11-overview")
        // Pick by model, then by another model: each time the tail on the tile is the tail that gets copied.
        for (n, want) in ["GPT", "Claude", "国产"].enumerated() {
            app.buttons["换一把"].tap()
            let kind = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "想用哪类")).firstMatch
            XCTAssertTrue(kind.waitForExistence(timeout: 5))
            kind.tap()
            XCTAssertTrue(app.buttons[want].waitForExistence(timeout: 5))
            app.buttons[want].tap()
            copiesWhatItNames(app, "boss-11b\(n)-copy-\(want)")
        }
        app.buttons["换一把"].tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "想用哪类")).firstMatch.tap()
        app.buttons["都行"].tap()
        app.staticTexts["lime-relay"].firstMatch.press(forDuration: 1.0)
        shot(app, "boss-12-long-press-copied")
        app.buttons["换一把"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "DeepSeek 官方")).count >= 2,
                      "a vendor key verified only by its model list is still offered")
        shot(app, "boss-13-switch-menu")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Kimi")).firstMatch.tap()
        shot(app, "boss-14-switched")
        copiesWhatItNames(app, "boss-14b-copied-the-switched-one")

        // Backing up: nothing of the phone's own, nothing to overwrite the backend with.
        app.tabBars.buttons["设置"].tap()
        shot(app, "boss-15-settings")
        let backup = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "备份本机")).firstMatch
        reveal(app, backup)
        XCTAssertFalse(backup.isEnabled, "an empty phone cannot replace the backup")
        shot(app, "boss-15b-empty-cannot-back-up")
        app.tabBars.buttons["资产库"].tap()
        closeSearch(app)
        app.buttons["add"].tap()
        app.buttons["备注"].tap()
        type(app, app.textFields["name"], "备用备注")
        type(app, app.textViews["secret"].exists ? app.textViews["secret"] : app.textFields["secret"], "不重要的一句话")
        app.buttons["save"].tap()
        // A first backup that fails stays said; a code alone brings nothing back.
        app.terminate()
        app.launchEnvironment["VAULT_SIM_BACKUP_FAILS"] = "1"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["设置"].waitForExistence(timeout: 20))
        app.tabBars.buttons["设置"].tap()
        reveal(app, backup)
        backup.tap()
        XCTAssertTrue(app.buttons["确认备份"].waitForExistence(timeout: 20))
        app.buttons["确认备份"].tap()
        let failed = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "尚未确认备份成功")).firstMatch
        XCTAssertTrue(failed.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 6)
        XCTAssertTrue(failed.exists, "still said after the toast has gone")
        shot(app, "boss-15b2-backup-failed-stays-said")
        app.terminate()
        app.launchEnvironment["VAULT_SIM_BACKUP_FAILS"] = nil
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["设置"].waitForExistence(timeout: 20))
        app.tabBars.buttons["设置"].tap()
        reveal(app, backup)
        backup.tap()
        XCTAssertTrue(app.buttons["确认备份"].waitForExistence(timeout: 20))
        shot(app, "boss-15c-backup-confirm")
        app.buttons["确认备份"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已备份 1 条")).firstMatch
            .waitForExistence(timeout: 20))
        shot(app, "boss-15d-backed-up")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "尚未确认备份成功")).firstMatch.exists)
        // Without leaving the page: the code can be saved right away.
        let save = app.buttons["save-recovery"]
        XCTAssertTrue(save.waitForExistence(timeout: 3))
        XCTAssertTrue(save.isEnabled && save.isHittable, "the recovery code is one tap away after the first backup")
        save.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "恢复码已复制")).firstMatch
            .waitForExistence(timeout: 5))
        shot(app, "boss-15e-recovery-code-saved")

        // A new phone: nothing on it, no code remembered. The copied code brings everything back.
        app.terminate()
        app.launchEnvironment["VAULT_SIM_NEW_PHONE"] = "1"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["设置"].waitForExistence(timeout: 20))
        app.tabBars.buttons["设置"].tap()
        let field = app.secureTextFields["recovery-field"]
        reveal(app, field)
        field.tap()
        field.press(forDuration: 1.2)
        let paste = app.menuItems.matching(NSPredicate(format: "label IN %@", ["粘贴", "Paste"])).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
        field.typeText("\n")  // puts the keyboard away
        let restore = app.buttons["从后端取回"]
        for _ in 0..<3 where !(restore.exists && restore.isHittable) { app.swipeDown() }
        restore.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "取回了 1 条")).firstMatch
            .waitForExistence(timeout: 20))
        shot(app, "boss-15f-new-phone-restored")
        app.launchEnvironment["VAULT_SIM_NEW_PHONE"] = nil

        // Green, yellow and not-proven read differently on the key's own page, with when it was last verified.
        app.tabBars.buttons["资产库"].tap()
        for (n, tail) in ["p101", "p201", "p301"].enumerated() {
            closeSearch(app)
            type(app, app.searchFields.firstMatch, tail)
            let row = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", tail)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
            XCTAssertTrue(app.staticTexts["why"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["verified-when"].exists)
            let why = app.staticTexts["why"].label
            XCTAssertTrue(why.contains(["只剩旧模型", "免费账号", "太久了"][n]), why)
            shot(app, "boss-17\(n)-status-" + tail)
            back(app)
        }
        closeSearch(app)

        // The Mac goes out of reach: colours and order stay, one line says so, the backend's keys are read only.
        if let flag = environment["VAULT_SIM_OFFLINE_FLAG"] {
            app.tabBars.buttons["总览"].tap()
            let ring = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "把能用")).firstMatch
            XCTAssertTrue(ring.waitForExistence(timeout: 5))
            let before = ring.label
            XCTAssertTrue(FileManager.default.createFile(atPath: flag, contents: Data()))
            app.swipeDown(velocity: .slow)
            let banner = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "连不上 Mac")).firstMatch
            if !banner.waitForExistence(timeout: 8) { app.swipeDown() }
            XCTAssertTrue(banner.waitForExistence(timeout: 20))
            XCTAssertEqual(ring.label, before, "nothing turns grey for want of the Mac")
            XCTAssertFalse(app.buttons["tile-copy"].isEnabled)
            shot(app, "boss-18-offline-overview")
            app.tabBars.buttons["资产库"].tap()
            app.staticTexts["DeepSeek 官方"].firstMatch.tap()
            XCTAssertTrue(app.staticTexts["只能看"].firstMatch.waitForExistence(timeout: 5))
            shot(app, "boss-19-offline-library")
            // A page whose facts are from before: it says from when, and nothing on it pretends it can copy.
            app.staticTexts["••••…d101"].tap()
            XCTAssertTrue(app.buttons["copy-key"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["copy-key"].isEnabled)
            XCTAssertTrue(app.buttons["copy-key"].label.contains("连上 Mac"))
            XCTAssertTrue(app.staticTexts["synced"].exists)
            shot(app, "boss-19b-offline-page")
            back(app)
            try? FileManager.default.removeItem(atPath: flag)
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "连不上 Mac")).firstMatch.tap()
            XCTAssertTrue(app.buttons["复制 Key"].firstMatch.waitForExistence(timeout: 20))
            app.staticTexts["DeepSeek 官方"].firstMatch.tap()
        }

        // A vendor known for a free tier, with no sign either way: asked once, then judged as usual.
        app.tabBars.buttons["资产库"].tap()
        closeSearch(app)
        type(app, app.searchFields.firstMatch, "q401")
        app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", "q401")).firstMatch.tap()
        XCTAssertTrue(app.buttons["confirm-plan"].waitForExistence(timeout: 5))
        shot(app, "boss-20-plan-unknown")
        app.buttons["confirm-plan"].tap()
        XCTAssertTrue(app.buttons["付费账号"].waitForExistence(timeout: 5))
        app.buttons["付费账号"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "付费账号")).firstMatch
            .waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["confirm-plan"].waitForExistence(timeout: 2))
        shot(app, "boss-20b-plan-confirmed")
        back(app)
        closeSearch(app)

        // A dead key: searched by its last four, and its page offers one that works.
        app.tabBars.buttons["资产库"].tap()
        type(app, app.searchFields.firstMatch, "o701")
        XCTAssertTrue(app.staticTexts["••••…o701"].waitForExistence(timeout: 5))
        shot(app, "urgent-00-search-by-tail")
        app.staticTexts["••••…o701"].tap()
        XCTAssertTrue(app.buttons["复制地址和 Key"].firstMatch.waitForExistence(timeout: 5))
        shot(app, "urgent-00b-dead-key-offers-another")
        app.buttons["复制地址和 Key"].firstMatch.tap()
        shot(app, "urgent-00c-pair-copied")
        back(app)
        closeSearch(app)

        // In a hurry: a tool just failed. Open the App and take a key that works, counting the taps.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["总览"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["DeepSeek 官方"].firstMatch.waitForExistence(timeout: 30))
        shot(app, "urgent-01-opened")
        app.tabBars.buttons["总览"].tap()
        let quick = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "复制 Key")).firstMatch
        XCTAssertTrue(quick.waitForExistence(timeout: 5))
        shot(app, "urgent-02-overview")
        quick.tap()
        shot(app, "urgent-03-copied")
        app.buttons["换一把"].tap()
        XCTAssertTrue(app.buttons["复制地址和 Key"].waitForExistence(timeout: 5))
        shot(app, "urgent-04-take-another")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.93)).tap()

        // Back to the library for the other way: the vendor's card, then the key.
        app.tabBars.buttons["资产库"].tap()
        if !app.staticTexts["••••…d101"].exists {
            closeSearch(app)
            app.staticTexts["DeepSeek 官方"].tap()
        }
        let copy = app.buttons.matching(NSPredicate(format: "label == %@", "复制 Key")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.tap()
        shot(app, "boss-16-final-copy")
    }
}

/// Screens over the owner's own statuses, served masked by real_shots.py. Skipped otherwise.
final class RealShots: XCTestCase {
    func testRealShots() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["VAULT_SIM_REAL"] != nil, "needs real_shots.py")
        let app = XCUIApplication()
        app.launchEnvironment["VAULT_SIM_TOKEN"] = environment["VAULT_SIM_TOKEN"]
        app.launchEnvironment["VAULT_SIM_LIVE_PORT"] = environment["VAULT_SIM_LIVE_PORT"]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        func shot(_ name: String) {
            Thread.sleep(forTimeInterval: 1.5)
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertTrue(app.tabBars.buttons["总览"].waitForExistence(timeout: 30))
        shot("real-01-library")
        app.tabBars.buttons["总览"].tap()
        shot("real-02-overview")
        app.tabBars.buttons["资产库"].tap()
        // Which keys to open is given on the command line, so no real tail is written here.
        let tails = (environment["VAULT_SIM_REAL_TAILS"] ?? "").split(separator: ",").map(String.init)
        for (n, tail) in tails.enumerated() {
            let search = app.searchFields.firstMatch
            search.tap()
            search.typeText(tail)
            let row = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", tail)).firstMatch
            guard row.waitForExistence(timeout: 5) else { continue }
            row.tap()
            shot("real-0\(n + 3)-detail-" + tail)
            app.navigationBars.buttons.firstMatch.tap()
            for label in ["关闭", "Close", "取消", "Cancel"] where app.buttons[label].exists {
                app.buttons[label].firstMatch.tap()
                break
            }
        }
    }
}
