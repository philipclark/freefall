import Foundation
import FreefallCore

var passed = 0
var failed = 0

func check(_ cond: @autoclosure () -> Bool, _ msg: String, file: String = #file, line: Int = #line) {
    if cond() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(file):\(line)] \(msg)\n", stderr)
    }
}

func checkThrows(_ block: () throws -> Void, _ msg: String, file: String = #file, line: Int = #line) {
    do {
        try block()
        failed += 1
        fputs("FAIL [\(file):\(line)] Expected throw: \(msg)\n", stderr)
    } catch {
        passed += 1
    }
}

// 1. CoordinateMapper half-open bounds + Dock visibleBounds clamping
do {
    let mapper = CoordinateMapper(
        displayBounds: FFRect(x: 0, y: 0, width: 1728, height: 1117),
        pictureWidth: 1440,
        pictureHeight: 931,
        // left-mounted Dock + 32px menu bar + 60px bottom inset
        visibleBounds: FFRect(x: 70, y: 32, width: 1658, height: 1025)
    )
    let pic = FFPoint(x: 720, y: 465.5)
    let global = mapper.pictureToGlobal(pic)
    check(abs(global.x - 864.0) < 0.5, "pictureToGlobal x")
    check(abs(global.y - 558.5) < 0.5, "pictureToGlobal y")
    let back = mapper.globalToPicture(global)
    check(abs(back.x - pic.x) < 0.5 && abs(back.y - pic.y) < 0.5, "globalToPicture roundtrip")

    // Half-open pixel bounds
    check(mapper.isInsidePicture(FFPoint(x: 0, y: 0)), "origin inside picture")
    check(mapper.isInsidePicture(FFPoint(x: 1439.9, y: 930.9)), "max-eps inside picture")
    check(!mapper.isInsidePicture(FFPoint(x: 1440, y: 100)), "x==pictureWidth rejected")
    check(!mapper.isInsidePicture(FFPoint(x: 100, y: 931)), "y==pictureHeight rejected")

    // visibleBounds Dock + menu bar clamping works even with dockHeight=0
    let settings = InputSettings(keepMouseBelowMenuBar: true, avoidDock: true, menuBarHeight: 25, dockHeight: 0)
    let clampedTopLeft = mapper.clampGlobal(FFPoint(x: 10, y: 5), settings: settings)
    check(clampedTopLeft.x == 70, "left Dock clamped via visibleBounds")
    check(clampedTopLeft.y == 32, "menu bar clamped via visibleBounds")
    let clampedBottom = mapper.clampGlobal(FFPoint(x: 500, y: 1100), settings: settings)
    check(clampedBottom.y == 32 + 1025 - 1, "bottom Dock clamped via visibleBounds")
}

// 2. ColorParser
do {
    check(FFColor.parse("red") == .accentRed, "named color red")
    check(FFColor.parse("#FF0000") == FFColor(r: 1, g: 0, b: 0, a: 1), "hex6 color")
    if let alpha = FFColor.parse("#00FF0080") {
        check(abs(alpha.g - 1.0) < 0.01 && abs(alpha.a - 128.0 / 255.0) < 0.01, "hex8 color")
    } else {
        check(false, "hex8 parse")
    }
    check(FFColor.parse("notacolor") == nil, "invalid color rejected")
}

// 3. KeyMap & SymbolicHotKeys
do {
    let chord = KeyMap.parseChord("cmd+shift+p")
    check(chord?.keyCode == 0x23 && chord?.modifiers == [.command, .shift], "chord parse")
    check(KeyMap.keyCode(for: "arrowleft") == 0x7B, "arrowleft alias")
    check(KeyMap.canonicalKeyName(for: 0x24) == "return", "canonical return")
    check(SymbolicHotKeyName.parse("mission_control") == .missionControl, "symbolic hotkey snake_case")
    check(SymbolicHotKeyName.parse("spotlight") == .spotlight, "symbolic hotkey spotlight")
    check(SymbolicHotKeyName.allCases.count == 34, "34 symbolic hotkeys")

    // Right-hand modifier semantics (#28)
    let rshift = KeyMap.parseChord("rightshift")
    check(
        rshift?.keyCode == 0x3C && rshift?.modifiers == [.shift],
        "rightshift sets .shift modifier while keeping keyCode 0x3C")
    let ropt = KeyMap.parseChord("rightoption")
    check(ropt?.keyCode == 0x3D && ropt?.modifiers == [.option], "rightoption sets .option modifier")
    let rctrl = KeyMap.parseChord("rightcontrol")
    check(rctrl?.keyCode == 0x3E && rctrl?.modifiers == [.control], "rightcontrol sets .control modifier")
    let rcmd = KeyMap.parseChord("rightcommand")
    check(rcmd?.keyCode == 0x36 && rcmd?.modifiers == [.command], "rightcommand sets .command modifier")
    check(KeyMap.canonicalKeyName(for: 0x3C) == "rightshift", "canonical rightshift")

    // Right-hand modifiers as terminal chord keys (#24)
    let cmdRShift = KeyMap.parseChord("cmd+rightshift")
    check(
        cmdRShift?.keyCode == 0x3C && cmdRShift?.modifiers == [.command, .shift],
        "cmd+rightshift includes .shift modifier")
    let ctrlROpt = KeyMap.parseChord("ctrl+rightoption")
    check(
        ctrlROpt?.keyCode == 0x3D && ctrlROpt?.modifiers == [.control, .option],
        "ctrl+rightoption includes .option modifier")
    let shiftRCtrl = KeyMap.parseChord("shift+rightcontrol")
    check(
        shiftRCtrl?.keyCode == 0x3E && shiftRCtrl?.modifiers == [.shift, .control],
        "shift+rightcontrol includes .control modifier")
    let optRCmd = KeyMap.parseChord("opt+rightcommand")
    check(
        optRCmd?.keyCode == 0x36 && optRCmd?.modifiers == [.option, .command],
        "opt+rightcommand includes .command modifier")
}

// 4. SkydiveCommandParser + README example + adversarial edge cases
do {
    let script = """
        # Navigate and annotate
        move 400,300 fast
        move +20,-10
        click right 420,290
        double_click
        drag 100,100 200,150 300,200
        scroll -120,20
        press cmd+k
        hold key left
        hold mouse left
        release
        text Hello Skydive!
        hotkey spotlight
        sleep 100
        confirm 500 500,500
        box 10,20,200,120 red width 4 id target-box
        circle 300,300,45 #FFAA00 fill #FFAA0033 id ring1
        arc 300,300,60,0,180 blue
        line 10,10,200,200 green
        arrow 260,170 360,260 red width 4 id arr1
        polyline 10,10 40,50 90,20 orange
        ink @1200 100,100 120,115 150,140 red id stroke1
        platter 80,80,440,170 tint #111418CC radius 16 id card1
        label 100,104 white style title3 emphasized id "a:b" : Click Export here
        clear_annotations target-box
        """
    let cmds = try SkydiveCommandParser.parseScript(script)
    check(cmds.count == 24, "parsed 24 commands (got \(cmds.count))")
    if case .holdKey(let chord) = cmds[7] {
        check(chord.keyCode == 0x7B, "hold key left parses arrow key")
    } else {
        check(false, "expected holdKey left")
    }
    if case .holdMouse(let btn) = cmds[8] {
        check(btn == .left, "hold mouse left parses left mouse button")
    } else {
        check(false, "expected holdMouse left")
    }
    if case .draw(let ann) = cmds[18] {
        check(ann.kind == .arrow && ann.points.count == 2 && ann.id == "arr1", "two-point arrow syntax works")
    } else {
        check(false, "expected arrow")
    }
    if case .draw(let ann) = cmds[22] {
        check(
            ann.kind == .label && ann.id == "a:b" && ann.text == "Click Export here",
            "quoted colon in label id preserved")
    } else {
        check(false, "expected label with quoted colon id")
    }

    // Adversarial invalid inputs
    checkThrows({ _ = try SkydiveCommandParser.parseLine("release extra") }, "release rejects args")
    checkThrows({ _ = try SkydiveCommandParser.parseLine("box 200,200,100,100") }, "box rejects inverted rect")
    checkThrows({ _ = try SkydiveCommandParser.parseLine("confirm -10 100,100") }, "confirm rejects negative duration")
    checkThrows(
        { _ = try SkydiveCommandParser.parseLine("sleep 9223372036854775807") }, "sleep rejects Int.max overflow")
    checkThrows({ _ = try SkydiveCommandParser.parseLine("scroll 2147483648") }, "scroll rejects Int32 overflow")
    checkThrows(
        { _ = try SkydiveCommandParser.parseLine("scroll -9223372036854775808") },
        "scroll rejects Int.min without trapping")
    checkThrows({ _ = try SkydiveCommandParser.parseLine("click 10,,20") }, "click rejects empty tuple slot")
    checkThrows({ _ = try SkydiveCommandParser.parseLine("scroll ,12") }, "scroll rejects leading empty tuple slot")
    checkThrows({ _ = try SkydiveCommandParser.parseLine("clear \"\"") }, "clear rejects empty quoted id")
    checkThrows({ _ = try SkydiveCommandParser.parseLine("move 10,20 fast extra") }, "move rejects trailing tokens")
    checkThrows(
        { _ = try SkydiveCommandParser.parseLine("label 1,2 id \"unterminated : hi") }, "rejects unterminated quote")

    // DSL text preserves trailing whitespace while stripping leading indentation (#29)
    let wsScript = "  text hello  \n\ttext world\ntext   "
    let wsCmds = try SkydiveCommandParser.parseScript(wsScript)
    check(wsCmds.count == 3, "parsed 3 text commands with trailing spaces")
    check(wsCmds[0] == .text("hello  "), "text preserves trailing spaces")
    check(wsCmds[1] == .text("world"), "text strips leading indentation only")
    check(wsCmds[2] == .text("  "), "text allows pure space payload")

    // Shared standalone confirmation cancellation corpus (Unicode newlines, quoting, comments, long spaces) (#2, #3, #6)
    let longCommentCancel = "# " + String(repeating: "c", count: 6000) + "\n\n  confirm   cancel  \n"
    check(
        SkydiveCommandParser.isStandaloneCancelConfirmation(longCommentCancel),
        "long comment-prefixed confirm cancel classified as standalone")
    check(
        SkydiveCommandParser.isStandaloneCancelConfirmation("// note\ncancel_confirmation"),
        "cancel_confirmation classified as standalone")
    check(
        SkydiveCommandParser.isStandaloneCancelConfirmation("confirm \"cancel\""),
        "quoted confirm \"cancel\" classified as standalone")
    check(
        SkydiveCommandParser.isStandaloneCancelConfirmation("# comment\u{2028}confirm cancel"),
        "Unicode U+2028 newline confirm cancel classified as standalone")
    check(
        !SkydiveCommandParser.isStandaloneCancelConfirmation("# comment\u{2028}sleep 1\nconfirm cancel"),
        "Unicode U+2028 multi-command script NOT standalone")
    check(
        !SkydiveCommandParser.isStandaloneCancelConfirmation("confirm cancel\nsleep 10"),
        "multi-command script not standalone")
    check(
        !SkydiveCommandParser.isStandaloneCancelConfirmation("confirm \"unterminated"),
        "unterminated quote not standalone")
    let bigSpacesCancel = "# " + String(repeating: " ", count: 40_000) + "x\nconfirm cancel"
    check(
        SkydiveCommandParser.isStandaloneCancelConfirmation(bigSpacesCancel),
        "40k-space comment line + confirm cancel parses linearly")

    // Verify DSLParseError conforms to LocalizedError with real line info
    do {
        _ = try SkydiveCommandParser.parseScript("move 10,10\nbad_cmd")
        check(false, "expected bad_cmd error")
    } catch {
        check(
            error.localizedDescription.contains("Line 2"),
            "localizedDescription preserves line number: \(error.localizedDescription)")
    }
} catch {
    check(false, "Unexpected parse error: \(error)")
}

// 5. OverlayAnnotation.validate()
do {
    checkThrows(
        {
            try OverlayAnnotation(id: "c1", kind: .circle, points: [FFPoint(x: 10, y: 10)], radius: nil).validate()
        }, "circle without radius rejected")
    checkThrows(
        {
            try OverlayAnnotation(id: "l1", kind: .label, points: [FFPoint(x: 10, y: 10)], text: "").validate()
        }, "label without text rejected")
    checkThrows(
        {
            try OverlayAnnotation(id: "a1", kind: .arrow, points: [FFPoint(x: 10, y: 10)]).validate()
        }, "arrow with 1 point rejected")
}

// 6. AXTreeTransform: stable cross-revision IDs + full state diff + non-finite geometry safety
do {
    // Reproduce finding #7: empty group later gains a title; Save button MUST keep its exact elementID!
    let prevRaw = RawAXNode(
        role: "AXWindow",
        title: "Editor",
        children: [
            RawAXNode(role: "AXGroup", sourcePath: [0]),
            RawAXNode(
                role: "AXButton", title: "Save", actions: ["AXPress"],
                frame: FFRect(x: 100, y: 200, width: 80, height: 32), sourcePath: [1])
        ],
        sourcePath: []
    )
    let nextRaw = RawAXNode(
        role: "AXWindow",
        title: "Editor",
        children: [
            RawAXNode(role: "AXGroup", title: "New", sourcePath: [0]),
            RawAXNode(
                role: "AXButton", title: "Save", actions: ["AXPress"],
                frame: FFRect(x: 100, y: 200, width: 80, height: 32), sourcePath: [1])
        ],
        sourcePath: []
    )
    let r1 = AXTreeTransform.render(prevRaw, revision: 1)
    let r2 = AXTreeTransform.render(nextRaw, revision: 2, previous: r1)
    let save1 = r1.elements.first { $0.text == "Save" }
    let save2 = r2.elements.first { $0.text == "Save" }
    check(
        save1 != nil && save2 != nil && save1!.elementID == save2!.elementID,
        "Save keeps stable elementID across revisions")

    // Reproduce finding #31: value & action changes MUST appear in diff with updated fields
    var nextRaw3 = nextRaw
    nextRaw3.children[1].value = "dirty"
    nextRaw3.children[1].actions = ["AXPress", "AXShowMenu"]
    let r3 = AXTreeTransform.render(nextRaw3, revision: 3, previous: r2)
    let diffs3 = AXTreeTransform.diff(previous: r2, current: r3)
    check(
        diffs3.contains { $0.kind == .update && $0.value == "dirty" && $0.actions.contains("ShowMenu") },
        "diff reports value & action changes")

    // Reproduce finding #26 & #27: insert Delete BEFORE [Save, Cancel]; Save & Cancel MUST keep
    // their exact IDs (never transfer Save's ID to Delete!), and applyDiff MUST reconstruct exact order!
    let listBefore = RawAXNode(
        role: "AXWindow",
        title: "Dialog",
        identifier: "dlg",
        children: [
            RawAXNode(role: "AXButton", title: "Save", identifier: "btn-save", actions: ["AXPress"], sourcePath: [0]),
            RawAXNode(
                role: "AXButton", title: "Cancel", identifier: "btn-cancel", actions: ["AXPress"], sourcePath: [1])
        ],
        sourcePath: []
    )
    let listAfter = RawAXNode(
        role: "AXWindow",
        title: "Dialog",
        identifier: "dlg",
        children: [
            RawAXNode(
                role: "AXButton", title: "Delete", identifier: "btn-delete", actions: ["AXPress"], sourcePath: [0]),
            RawAXNode(role: "AXButton", title: "Save", identifier: "btn-save", actions: ["AXPress"], sourcePath: [1]),
            RawAXNode(
                role: "AXButton", title: "Cancel", identifier: "btn-cancel", actions: ["AXPress"], sourcePath: [2])
        ],
        sourcePath: []
    )
    let lb1 = AXTreeTransform.render(listBefore, revision: 1)
    let lb2 = AXTreeTransform.render(listAfter, revision: 2, previous: lb1)
    let oldSaveID = lb1.elements.first { $0.text == "Save" }?.elementID
    let newSaveID = lb2.elements.first { $0.text == "Save" }?.elementID
    let newDeleteID = lb2.elements.first { $0.text == "Delete" }?.elementID
    check(oldSaveID != nil && oldSaveID == newSaveID, "Save retains exact ID after sibling insertion before it")
    check(newDeleteID != nil && newDeleteID != oldSaveID, "Delete gets a fresh ID, not Save's old ID")

    let listDiffs = AXTreeTransform.diff(previous: lb1, current: lb2)
    let reconstructed = AXTreeTransform.applyDiff(previous: lb1, diffs: listDiffs)
    check(reconstructed == lb2.elements, "applyDiff reconstructs exact ordered element list")

    // Delimiter collision check (#27): text="a|b", value="c" vs text="a", value="b|c"
    let delim1 = RawAXNode(role: "AXTextField", title: "a|b", value: "c", identifier: "f1", sourcePath: [])
    let delim2 = RawAXNode(role: "AXTextField", title: "a", value: "b|c", identifier: "f1", sourcePath: [])
    let rd1 = AXTreeTransform.render(delim1, revision: 1)
    let rd2 = AXTreeTransform.render(delim2, revision: 2, previous: rd1)
    let delimDiffs = AXTreeTransform.diff(previous: rd1, current: rd2)
    check(delimDiffs.count == 1 && delimDiffs[0].kind == .update, "structured comparison catches pipe-delimiter swap")

    // Non-finite geometry safety (finding #29)
    let nanNode = RawAXNode(
        role: "AXWindow",
        title: "NaN Test",
        frame: FFRect(x: .nan, y: .infinity, width: 1e30, height: 100),
        sourcePath: []
    )
    let rNan = AXTreeTransform.render(nanNode, revision: 1)
    check(rNan.elements.count == 1 && rNan.elements[0].frame == nil, "non-finite frame safely dropped")

    // Source-path-only change after inserting a pruned sibling MUST appear in diff so applyDiff is lossless (#22)
    let spBefore = RawAXNode(
        role: "AXWindow",
        title: "Win",
        identifier: "w1",
        children: [
            RawAXNode(role: "AXButton", title: "OK", identifier: "ok-btn", actions: ["AXPress"], sourcePath: [0])
        ],
        sourcePath: []
    )
    let spAfter = RawAXNode(
        role: "AXWindow",
        title: "Win",
        identifier: "w1",
        children: [
            RawAXNode(role: "AXGroup", enabled: false, sourcePath: [0]),  // pruned!
            RawAXNode(role: "AXButton", title: "OK", identifier: "ok-btn", actions: ["AXPress"], sourcePath: [1])
        ],
        sourcePath: []
    )
    let rsp1 = AXTreeTransform.render(spBefore, revision: 1)
    let rsp2 = AXTreeTransform.render(spAfter, revision: 2, previous: rsp1)
    let spDiffs = AXTreeTransform.diff(previous: rsp1, current: rsp2)
    check(
        spDiffs.count == 1 && spDiffs[0].kind == .update && spDiffs[0].sourcePath == [1],
        "source-path-only change produces update diff")
    check(
        AXTreeTransform.applyDiff(previous: rsp1, diffs: spDiffs) == rsp2.elements,
        "applyDiff reconstructs exact sourcePath")

    // Nonunique AXIdentifier must NOT steal an existing live element's ID (#23)
    let dupIdPrev = RawAXNode(
        role: "AXWindow",
        title: "Rows",
        identifier: "win-rows",
        children: [
            RawAXNode(role: "AXButton", title: "Row A", identifier: "row-btn", actions: ["AXPress"], sourcePath: [0])
        ],
        sourcePath: []
    )
    let dupIdCurr = RawAXNode(
        role: "AXWindow",
        title: "Rows",
        identifier: "win-rows",
        children: [
            RawAXNode(
                role: "AXButton", title: "Inserted Row", identifier: "row-btn", actions: ["AXPress"], sourcePath: [0]),
            RawAXNode(role: "AXButton", title: "Row A", identifier: "row-btn", actions: ["AXPress"], sourcePath: [1])
        ],
        sourcePath: []
    )
    let rDup1 = AXTreeTransform.render(dupIdPrev, revision: 1)
    let rowAOriginalId = rDup1.elements.first { $0.text == "Row A" }!.elementID
    // Simulate live CFEqual match ONLY for Row A at sourcePath [1] (Inserted Row at [0] is new!)
    let rDup2 = AXTreeTransform.render(dupIdCurr, revision: 2, previous: rDup1) { node in
        if node.sourcePath == [1] { return rowAOriginalId }
        return nil
    }
    let rowANewId = rDup2.elements.first { $0.text == "Row A" }?.elementID
    let insertedId = rDup2.elements.first { $0.text == "Inserted Row" }?.elementID
    check(rowANewId == rowAOriginalId, "live element retains exact ID even when new sibling shares AXIdentifier")
    check(insertedId != nil && insertedId != rowAOriginalId, "inserted sibling sharing AXIdentifier gets a fresh ID")

    // Odd duplicate counts (3 identical buttons) must remain ambiguous in role/text fallback (#27)
    let threeDups = RawAXNode(
        role: "AXWindow",
        title: "Menu",
        identifier: "menu-win",
        children: [
            RawAXNode(role: "AXButton", title: "Copy", actions: ["AXPress"], sourcePath: [0]),
            RawAXNode(role: "AXButton", title: "Copy", actions: ["AXPress"], sourcePath: [1]),
            RawAXNode(role: "AXButton", title: "Copy", actions: ["AXPress"], sourcePath: [2])
        ],
        sourcePath: []
    )
    let singleAfter = RawAXNode(
        role: "AXWindow",
        title: "Menu",
        identifier: "menu-win",
        children: [
            RawAXNode(role: "AXButton", title: "Copy", actions: ["AXPress"], sourcePath: [0])
        ],
        sourcePath: []
    )
    let rThree = AXTreeTransform.render(threeDups, revision: 1)
    let prevCopyIds = Set(rThree.elements.filter { $0.text == "Copy" }.map(\.elementID))
    check(prevCopyIds.count == 3, "three identical buttons get 3 distinct IDs")
    let rSingle = AXTreeTransform.render(singleAfter, revision: 2, previous: rThree)
    let singleCopyId = rSingle.elements.first { $0.text == "Copy" }?.elementID
    check(
        singleCopyId != nil && !prevCopyIds.contains(singleCopyId!),
        "odd duplicate count remains ambiguous and allocates fresh ID")

    // Public renderer must NEVER assign duplicate IDs when idResolver reserves ID 1 on a later node (#23)
    let noPrevTree = RawAXNode(
        role: "AXWindow",
        title: "Root",
        children: [
            RawAXNode(role: "AXButton", title: "Child", actions: ["AXPress"], sourcePath: [0])
        ],
        sourcePath: []
    )
    let rDisjoint = AXTreeTransform.render(noPrevTree, revision: 1, previous: nil) { node in
        node.role == "AXButton" ? 1 : nil
    }
    let disjointIDs = rDisjoint.elements.map(\.elementID)
    check(
        disjointIDs.count == 2 && Set(disjointIDs).count == 2 && disjointIDs[1] == 1,
        "idResolver reserving ID 1 on later node never collides with root allocation (got \(disjointIDs))")

    // R9-#5: Pointer-dependent commands (including coordinate-free click, hold mouse, scroll) require an active display
    let ptrScripts = ["click", "hold mouse left", "scroll 100", "move 10,10"]
    for s in ptrScripts {
        let cmds = try! SkydiveCommandParser.parseScript(s)
        check(cmds.count == 1 && cmds[0].requiresActiveDisplay, "'\(s)' requires active display")
    }
    let headlessScripts = ["sleep 10", "release", "cancel_confirmation"]
    for s in headlessScripts {
        let cmds = try! SkydiveCommandParser.parseScript(s)
        check(cmds.count == 1 && !cmds[0].requiresActiveDisplay, "'\(s)' is display-independent")
    }

    // R9-#9: Fast raw UTF-8 scanner rejects 3MB comment + sleep 1 in <30ms (not ~400ms)
    let bigComment = String(repeating: "# " + String(repeating: "a", count: 98) + "\n", count: 30_000) + "sleep 1"
    let tScan = DispatchTime.now().uptimeNanoseconds
    let isCancelBig = SkydiveCommandParser.isStandaloneCancelConfirmation(bigComment)
    let scanMs = Double(DispatchTime.now().uptimeNanoseconds - tScan) / 1_000_000.0
    check(isCancelBig == false, "3MB comment + sleep 1 is not standalone cancel")
    check(scanMs < 50.0, "3MB raw UTF-8 standalone cancel scan completes in <50ms (got \(scanMs)ms)")

    // R11-#18: AX diffs detect UTF-8 byte differences between canonically equivalent Unicode strings (`é` vs `e\u{0301}`)
    let precomposedTree = RawAXNode(
        role: "AXWindow",
        title: "Editor",
        identifier: "ed-win",
        children: [
            RawAXNode(role: "AXTextField", value: "\u{00E9}", identifier: "field-1", sourcePath: [0])
        ],
        sourcePath: []
    )
    let decomposedTree = RawAXNode(
        role: "AXWindow",
        title: "Editor",
        identifier: "ed-win",
        children: [
            RawAXNode(role: "AXTextField", value: "e\u{0301}", identifier: "field-1", sourcePath: [0])
        ],
        sourcePath: []
    )
    let rPre = AXTreeTransform.render(precomposedTree, revision: 1)
    let rDec = AXTreeTransform.render(decomposedTree, revision: 2, previous: rPre)
    let unicodeDiffs = AXTreeTransform.diff(previous: rPre, current: rDec)
    check(
        unicodeDiffs.count == 1 && unicodeDiffs[0].kind == .update,
        "precomposed vs decomposed Unicode emits update diff (got \(unicodeDiffs.count))")
    let rebuiltUnicode = AXTreeTransform.applyDiff(previous: rPre, diffs: unicodeDiffs)
    let rebuiltBytes = Array((rebuiltUnicode.first { $0.identifier == "field-1" }?.value ?? "").utf8)
    check(
        rebuiltBytes == [101, 204, 129],
        "applyDiff reconstructs exact decomposed UTF-8 bytes [101, 204, 129] (got \(rebuiltBytes))")

    // R11-#21: Pure AX identity fallback must NOT suffer U+001F delimiter collisions between role and text
    let delimTree1 = RawAXNode(
        role: "AXWindow",
        title: "Root",
        identifier: "delim-win",
        children: [
            RawAXNode(role: "AXA", title: "B\u{001F}C", actions: ["AXPress"], sourcePath: [0])
        ],
        sourcePath: []
    )
    let delimTree2 = RawAXNode(
        role: "AXWindow",
        title: "Root",
        identifier: "delim-win",
        children: [
            RawAXNode(role: "AXA\u{001F}B", title: "C", actions: ["AXPress"], sourcePath: [0])
        ],
        sourcePath: []
    )
    let rDelim1 = AXTreeTransform.render(delimTree1, revision: 1)
    let rDelim2 = AXTreeTransform.render(delimTree2, revision: 2, previous: rDelim1)
    let id1 = rDelim1.elements.first { $0.role == "A" }?.elementID
    let id2 = rDelim2.elements.first { $0.role == "A\u{001F}B" }?.elementID
    check(
        id1 != nil && id2 != nil && id1 != id2,
        "U+001F delimiter collision prevented between (A, B\\u001FC) and (A\\u001FB, C)")

    // R11-#22: Ink and polyline validation rejects (0.0, 0.0) and (-0.0, 0.0) as identical points
    var rejectedNegZeroInk = false
    do {
        try OverlayAnnotation(id: "nz-ink", kind: .ink, points: [FFPoint(x: 0.0, y: 0.0), FFPoint(x: -0.0, y: 0.0)])
            .validate()
    } catch is AnnotationValidationError {
        rejectedNegZeroInk = true
    } catch {}
    check(rejectedNegZeroInk, "ink annotation with only (0,0) and (-0,0) rejected as non-distinct")

    // R23-#7: AXTreeTransform.render sets `truncated` accurately when maxElements caps output
    let truncRoot = RawAXNode(
        role: "AXWindow",
        title: "BigWin",
        children: (0..<10).map { i in
            RawAXNode(role: "AXButton", title: "Btn \(i)", actions: ["AXPress"], sourcePath: [i])
        },
        sourcePath: []
    )
    let truncCapped = AXTreeTransform.render(truncRoot, revision: 1, maxElements: 5)
    check(
        truncCapped.elements.count == 5 && truncCapped.truncated == true,
        "AXTreeTransform.render marks truncated=true when maxElements caps output")
    let truncFull = AXTreeTransform.render(truncRoot, revision: 1, maxElements: 20)
    check(
        truncFull.elements.count == 11 && truncFull.truncated == false,
        "AXTreeTransform.render marks truncated=false when within maxElements")

    // R24-#6: RawAXNode.displayText preserves AXDescription (`label`) alongside distinct `title` (e.g. "×" + "Delete row")
    let descBtn = RawAXNode(role: "AXButton", title: "×", label: "Delete row", actions: ["AXPress"], sourcePath: [0])
    check(descBtn.displayText == "× (Delete row)", "displayText combines distinct title and AXDescription label")
    let sameDescBtn = RawAXNode(role: "AXButton", title: "Save", label: "Save", actions: ["AXPress"], sourcePath: [1])
    check(sameDescBtn.displayText == "Save", "displayText deduplicates identical title and label")
    let nlBtn = RawAXNode(
        role: "AXButton", title: "Line1\r\n#5 Fake\u{2028}Line3", actions: ["AXPress"], sourcePath: [2])
    let renderedNl = AXTreeTransform.render(
        RawAXNode(role: "AXWindow", title: "W", children: [nlBtn], sourcePath: []), revision: 1)
    check(
        !renderedNl.textPresentation.contains("\r") && !renderedNl.textPresentation.contains("\u{2028}"),
        "textPresentation sanitizes all Unicode line breaks")

    // VoiceInterpreter deterministic reflex, safety barge-in, AX target, and agent-goal tests
    let vStop = VoiceInterpreter.interpret(transcript: "Stop!", isFinal: false, isGoalRunning: true)
    check(
        vStop.kind == .emergencyStop && vStop.tier == .safetyReflex && vStop.fireOnPartial == true,
        "VoiceInterpreter triggers partial barge-in on 'Stop!'")

    let vApprove = VoiceInterpreter.interpret(transcript: "Allow once.", isFinal: false, hasPendingConfirmation: true)
    check(
        vApprove.kind == .confirmApprove && vApprove.fireOnPartial == true,
        "VoiceInterpreter approves pending confirmation on partial")

    let vNoConfirmApprove = VoiceInterpreter.interpret(
        transcript: "Allow once.", isFinal: true, hasPendingConfirmation: false)
    check(
        vNoConfirmApprove.kind != .confirmApprove,
        "VoiceInterpreter does not emit confirmApprove when no confirmation is pending")

    let vScroll = VoiceInterpreter.interpret(transcript: "Hey Freefall, scroll down a lot.")
    check(
        vScroll.kind == .scroll && vScroll.scrollDirection == .down && (vScroll.scrollDelta ?? 0) <= -900,
        "VoiceInterpreter parses wake-word + fast scroll down")

    let vApp = VoiceInterpreter.interpret(transcript: "Open Safari.")
    check(
        vApp.kind == .appActivate && vApp.target == "Safari" && vApp.tier == .desktopReflex,
        "VoiceInterpreter parses direct app activation")

    let vMultiClause = VoiceInterpreter.interpret(transcript: "Open Notes and summarize today's checklist")
    check(
        vMultiClause.kind == .agentGoal && vMultiClause.tier == .agentGoal,
        "VoiceInterpreter escalates multi-clause 'open ... and ...' to agentGoal")

    let vAx = VoiceInterpreter.interpret(transcript: "Click the Export button")
    check(
        vAx.kind == .axAction && vAx.target == "Export" && vAx.axActionName == "press" && vAx.speculativeWarmup == .ax,
        "VoiceInterpreter extracts AX target 'Export' and strips role suffix")

    let vKey = VoiceInterpreter.interpret(transcript: "Press enter")
    check(
        vKey.kind == .keyPress && vKey.key == "return",
        "VoiceInterpreter maps 'Press enter' to keyPress return, not axAction")

    let vType = VoiceInterpreter.interpret(transcript: "Type Hello World.")
    check(
        vType.kind == .typeText && vType.text == "Hello World",
        "VoiceInterpreter preserves casing for typeText and strips single trailing dot")

    let vClear = VoiceInterpreter.interpret(transcript: "Clear annotations.")
    check(vClear.kind == .overlayClear && vClear.tier == .desktopReflex, "VoiceInterpreter parses overlayClear")

    let vDestructive = VoiceInterpreter.interpret(transcript: "Delete all files on my desktop")
    check(
        vDestructive.kind == .agentGoal && vDestructive.requiresConfirmation == true,
        "VoiceInterpreter flags destructive spoken commands for confirmation")

    let vDictate = VoiceInterpreter.interpret(transcript: "Open Safari and click export", mode: .dictate)
    check(
        vDictate.kind == .typeText && vDictate.text == "Open Safari and click export",
        "VoiceInterpreter routes non-safety speech to typeText in dictate mode")

    let vDictateStop = VoiceInterpreter.interpret(transcript: "Stop listening.", mode: .dictate, isFinal: false)
    check(
        vDictateStop.kind == .stopListening && vDictateStop.fireOnPartial == true,
        "VoiceInterpreter honors 'Stop listening' even in dictate mode")
}

print("FreefallCoreTests: \(passed) passed, \(failed) failed")
if failed > 0 { exit(1) }
