import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import JarvisMacOS

final class DesktopInterfaceTests: XCTestCase {
    @MainActor
    func testBundledDesktopLoadsWithNativeBridgeAndResponsiveLayout() async throws {
        let state = AppState(activateServices: false)
        let session = DesktopSession(app: state)
        let web = session.makeView()
        web.frame = NSRect(x: 0, y: 0, width: 1324, height: 890)
        try await waitForDesktop(web, condition: "document.querySelectorAll('#workspaceFolder option').length >= 4")

        let speech = try await web.callAsyncJavaScript("""
            return {
                shortcuts: Array.from(document.getElementById('shortcutModel').options, option => option.value),
                catalog: Array.from(document.getElementById('speechModels').children, row => row.id)
            };
            """, arguments: [:], in: nil, contentWorld: .page) as? [String: [String]]
        XCTAssertEqual(speech?["shortcuts"], ["fluid", "moonshine"])
        XCTAssertEqual(speech?["catalog"], ["speech-model-moonshine", "speech-model-fluid"])

        let badges = try await web.callAsyncJavaScript("""
            const {state} = await native('ready');
            window.jarvisUI.state({...state, preferences: {...state.preferences, shortcutEngine: 'fluid', modelIdle: 0},
                assistant: {...state.assistant, live: true, liveEngine: 'apple'}});
            const input = document.querySelector('[data-pref="modelIdle"]');
            const result = {shortcut:document.querySelector('#engShortcut').textContent,
              live:document.querySelector('#engStatus').textContent, value:input.value, min:input.min, max:input.max,
              label:input.getAttribute('aria-label'), toggle:document.getElementById('live').getAttribute('aria-checked')};
            window.jarvisUI.state(state);
            return result;
            """, arguments: [:], in: nil, contentWorld: .page) as? [String: String]
        XCTAssertEqual(badges, ["shortcut": "Fluid Speech Pro", "live": "Live · Apple Speech",
                               "value": "0", "min": "0", "max": "1440", "label": "Speech model idle timeout in minutes",
                               "toggle": "true"])

        let initialTitle = try await web.evaluateJavaScript("document.getElementById('presTitle').textContent") as? String
        XCTAssertEqual(initialTitle, "Ready when you are")
        let emptyStream = try await web.evaluateJavaScript("document.getElementById('stream').childElementCount") as? Int
        XCTAssertEqual(emptyStream, 0)

        _ = try await web.evaluateJavaScript("""
            document.getElementById('formatInput').value = 'meeting starts soon';
            document.getElementById('formatForm').dispatchEvent(new Event('submit', {cancelable:true}));
            """)
        try await waitForDesktop(web, condition: "!document.getElementById('formatOut').hidden")
        let formattedDraft = try await web.evaluateJavaScript("document.getElementById('formatOut').textContent") as? String
        XCTAssertEqual(formattedDraft, "Meeting starts soon.")
        let canCorrelate = try await web.evaluateJavaScript("typeof crypto.randomUUID === 'function'") as? Bool
        XCTAssertEqual(canCorrelate, true)

        let result = try await web.callAsyncJavaScript("""
            const search = await native('searchState');
            document.querySelector('nav [data-view="appearance"]').click();
            document.querySelector('#orbGrid [data-o="halo"]').click();
            await new Promise(resolve => setTimeout(resolve, 120));
            const orb = document.querySelector('#orbName').textContent;
            const tideOrb = document.getElementById('orbMain').classList.contains('tide-orb');
            await native('appearance', {key:'orb', value:oldOrb});
            document.getElementById('previewPanels').click();
            const gallery = document.getElementById('gallery');
            const titles = Array.from(gallery.querySelectorAll('.hud-row h2'), node => node.textContent);
            const app = document.getElementById('app');
            const metrics = {
                files: search.files.length, orb, tideOrb, titles,
                recordingBars: gallery.querySelector('.sound').children.length,
                width: app.offsetWidth, height: app.offsetHeight, radius: getComputedStyle(app).borderRadius,
                x: app.getBoundingClientRect().x, y: app.getBoundingClientRect().y,
                modal: document.querySelector('main').inert
            };
            document.querySelector('#sheet [data-close]').click();
            return metrics;
            """, arguments: ["oldOrb": AppAppearance.shared.orbStyle.rawValue], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(result?["files"] as? Int, 0)
        XCTAssertEqual(result?["orb"] as? String, "Halo")
        XCTAssertEqual(result?["tideOrb"] as? Bool, false)
        XCTAssertEqual(result?["titles"] as? [String], ["Dictating", "Transcribing…", "No text field to paste into",
                                                       "Listening for a command", "Done"])
        XCTAssertEqual(result?["recordingBars"] as? Int, 78)
        XCTAssertEqual(result?["width"] as? Int, 1324)
        XCTAssertEqual(result?["height"] as? Int, 890)
        XCTAssertEqual(result?["x"] as? Int, 0)
        XCTAssertEqual(result?["y"] as? Int, 0)
        XCTAssertEqual(result?["modal"] as? Bool, true)
        XCTAssertEqual(result?["radius"] as? String, "26px")

        web.frame.size = CGSize(width: 480, height: 540)
        let compact = try await web.callAsyncJavaScript("""
            await new Promise(resolve => setTimeout(resolve, 100));
            return {
                width: document.getElementById('app').offsetWidth,
                scrollWidth: document.documentElement.scrollWidth,
                height: document.getElementById('app').offsetHeight,
                sidebar: document.querySelector('aside').offsetWidth,
                menu: document.getElementById('showSide').offsetWidth > 0 ? 1 : 0
            };
            """, arguments: [:], in: nil, contentWorld: .page) as? [String: Int]
        XCTAssertEqual(compact, ["width": 480, "scrollWidth": 480, "height": 540, "sidebar": 0, "menu": 1])

        let searchReady = try await web.callAsyncJavaScript("""
            document.getElementById('showSide').click();
            document.getElementById('sideSearch').click();
            await new Promise(resolve => setTimeout(resolve, 120));
            return document.getElementById('shade').dataset.kind === 'files'
                && document.activeElement === document.getElementById('spotInput')
                && document.querySelector('main').inert
                && !document.getElementById('app').classList.contains('open');
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(searchReady, true)
    }

    @MainActor
    func testResultCardShowsEachStepWithItsOwnOutcome() async throws {
        let session = DesktopSession(app: AppState(activateServices: false))
        let web = session.makeView()
        defer { withExtendedLifetime(session) {} }
        web.frame = NSRect(x: 0, y: 0, width: 1100, height: 760)
        try await waitForDesktop(web)
        let mixed = DesktopCommandResult(id: UUID(), command: "close WhatsApp and close Chrome", outcome: "partialFailure",
            message: "WhatsApp is <still> open.\nClosed Google Chrome.", steps: [
                .init(title: "Close 'WhatsApp'", state: .failed, message: "WhatsApp is <still> open."),
                .init(title: "Close 'Google Chrome'", state: .done, message: "Closed Google Chrome.")
            ], milliseconds: 8500)
        let card = try await web.callAsyncJavaScript("""
            window.jarvisUI.result(result);
            const card = document.querySelector('#stream .reply');
            return {
                badge: card.querySelector('.reply-head b').textContent, count: card.querySelector('.count').textContent,
                message: card.querySelectorAll('.reply-text').length, time: card.querySelector('.reply-meta span').textContent,
                states: Array.from(card.querySelectorAll('.step'), step => step.className),
                texts: Array.from(card.querySelectorAll('.step > div'), step => step.textContent)
            };
            """, arguments: ["result": mixed.values], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(card?["badge"] as? String, "Partly done")
        XCTAssertEqual(card?["count"] as? String, "1 of 2 steps")
        XCTAssertEqual(card?["message"] as? Int, 0, "the steps already say it")
        XCTAssertEqual(card?["time"] as? String, "8.5 s")
        XCTAssertEqual(card?["states"] as? [String], ["step failed", "step done"])
        XCTAssertEqual(card?["texts"] as? [String], ["Close 'WhatsApp'WhatsApp is <still> open.", "Closed Google Chrome."])
    }

    @MainActor
    func testEverySetupTopicOpensInTheDesktopThemeAndShowsProgress() async throws {
        let session = DesktopSession(app: AppState(activateServices: false))
        let web = session.makeView()
        defer { withExtendedLifetime(session) {} }
        web.frame = NSRect(x: 0, y: 0, width: 1100, height: 760)
        try await waitForDesktop(web)
        let result = try await web.callAsyncJavaScript("""
            const {state} = await native('ready');
            const titles = [];
            for (const button of document.querySelectorAll('#setupList [data-setup]')) {
                button.click();
                titles.push(document.getElementById('sheetTitle').textContent + (document.querySelector('.setup-state b').textContent ? '' : ' (empty)'));
                document.querySelector('#sheet [data-close]').click();
            }
            document.querySelector('#setupList [data-setup="ollama"]').click();
            const details = {...state.setup.details, busy: 'ollama', progress: 'Working on it'};
            window.jarvisUI.state({...state, setup: {...state.setup, details}});
            const busy = {note: document.querySelector('.setup-note').textContent.trim(),
                leftover: document.querySelectorAll('[data-action="setupDetails"], [data-action="settingsDetails"]').length};
            window.jarvisUI.state(state);
            document.querySelector('#sheet [data-close]').click();
            document.querySelector('[data-sub="services"]').click();
            busy.services = [...document.querySelectorAll('#subContent h3')].map(title => title.textContent);
            busy.history = !!document.querySelector('#subContent [data-toggle="eventLog"], #subContent [data-switch="eventLog"], #subContent [data-pref="eventLog"]');
            return {titles, ...busy};
            """, arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(result?["titles"] as? [String], ["Microphone", "Accessibility", "Intent command model", "Ollama and AI model",
                                                       "Local helper", "Spotify"])
        XCTAssertEqual(result?["note"] as? String, "Working on it")
        XCTAssertEqual(result?["services"] as? [String], ["Local services", "History", "Spotify"])
        XCTAssertEqual(result?["history"] as? Bool, true)
        XCTAssertEqual(result?["leftover"] as? Int, 0)
    }

    @MainActor
    func testOnlyTheCurrentConfirmationReportsBeingShown() async throws {
        let web = DesktopWebView(document: "panel", transparent: true)
        web.frame = NSRect(x: 0, y: 0, width: 380, height: 130)
        let shown = expectation(description: "Current question rendered")
        web.handle = { action, _ in
            XCTAssertNotEqual(action, "shown:old")
            if action == "shown:new" { shown.fulfill() }
            return nil
        }
        try await waitForDesktop(web)
        _ = try await web.evaluateJavaScript("""
            // An offscreen web view does not schedule animation frames.
            const frames = [];
            window.requestAnimationFrame = callback => frames.push(callback);
            window.jarvisUI.confirm({id:'old', title:'First?'});
            window.jarvisUI.confirm({id:'new', title:'Second?'});
            frames.forEach(callback => callback());
            """)
        await fulfillment(of: [shown], timeout: 2)
    }

    @MainActor
    func testFloatingQuickAnswerStillRendersPlainTextAndCanClose() async throws {
        let web = DesktopWebView(document: "panel", transparent: true)
        web.frame = NSRect(x: 0, y: 0, width: 440, height: 220)
        let close = expectation(description: "Quick answer closes")
        web.handle = { action, _ in
            if action == "close" { close.fulfill() }
            return nil
        }
        try await waitForDesktop(web)
        let result = try await web.callAsyncJavaScript("""
            window.jarvisUI.answer({title:'Quick Answer', text:'<b>Typed</b>', meta:'Local clock'});
            const result = document.querySelector('.quick-answer-val');
            document.querySelector('[data-hud="close"]').click();
            return {text: result.textContent, count: result.childElementCount};
            """, arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(result?["text"] as? String, "<b>Typed</b>")
        XCTAssertEqual(result?["count"] as? Int, 0)
        await fulfillment(of: [close], timeout: 1)
    }

    @MainActor
    func testGlassRecordingPanelUsesLiveTextAndNativeActions() async throws {
        let web = DesktopWebView(document: "recording", transparent: true)
        web.frame = NSRect(x: 0, y: 0, width: 460, height: 200)
        let copy = expectation(description: "Original transcript copied through the native bridge")
        web.handle = { action, arguments in
            if action == "copy", arguments["original"] as? Bool == true {
                copy.fulfill()
                return true
            }
            return nil
        }
        try await waitForDesktop(web)
        let result = try await web.callAsyncJavaScript("""
            const panel = window.jarvisUI;
            const common = {mode:'dictation', session:'test', layout:'dictation', level:0.5};
            panel.recording({...common, phase:'recording', limit:5, elapsed:8});
            const bars = document.querySelectorAll('.sound i').length;
            const timer = document.querySelector('[data-timer]').textContent;
            panel.recording({...common, phase:'result', message:'<b>Formatted</b>', original:'raw words'});
            const formatted = document.querySelector('.words').textContent;
            document.querySelector('[data-hud="orig"]').click();
            const original = document.querySelector('.words').textContent;
            document.querySelector('[data-hud="copy"]').click();
            await new Promise(resolve => setTimeout(resolve, 100));
            return {bars, timer, formatted, original, status:document.querySelector('[data-status]').textContent};
            """, arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(result?["bars"] as? Int, 78)
        XCTAssertEqual(result?["timer"] as? String, "0:08 / 5:00")
        XCTAssertEqual(result?["formatted"] as? String, "<b>Formatted</b>")
        XCTAssertEqual(result?["original"] as? String, "raw words")
        XCTAssertEqual(result?["status"] as? String, "Copied to clipboard")
        await fulfillment(of: [copy], timeout: 1)
    }

    @MainActor
    func testDictationUsesNativePanelAndCleansRepeatedWordsBeforeDisplayingResult() async throws {
        let app = NSApplication.shared
        let existingWindows = Set(app.windows.map(ObjectIdentifier.init))
        let suite = "jarvis-hud-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: "jarvis.dictation.insertAtCursor")
        var phase: AppPhase = .Ready
        let controller = DictationController(defaults: defaults, capture: DictationCapture(
            phase: { phase },
            start: { phase = .Recording; return true },
            stop: { phase = .Processing },
            cancel: { phase = .Ready }
        ), releaseTransientMic: {})
        var window: NSWindow?
        defer {
            controller.dismissTranscript()
            window?.contentView = nil
            defaults.removePersistentDomain(forName: suite)
        }

        controller.toggleDictation()
        window = app.windows.first { $0 is NSPanel && !existingWindows.contains(ObjectIdentifier($0)) }
        let panel = try XCTUnwrap(window)
        let host = try XCTUnwrap(panel.contentView as? DesktopRecordingPanel)
        XCTAssertEqual(panel.frame.size, DictationHUDLayout.recordingSize)
        controller.livePreviewEnabled = true
        controller.partialTranscript = "Check the API"
        XCTAssertEqual(panel.frame.size, DictationHUDLayout.recordingSize(showingPreview: true))

        controller.toggleDictation()
        XCTAssertEqual(panel.frame.size, DictationHUDLayout.processingSize)
        let raw = "Check the " + String(repeating: "API. ", count: 23)
        controller.receiveDictationTranscript(raw, speechSeconds: 2)
        XCTAssertTrue(panel.contentView === host)
        XCTAssertEqual(panel.frame.width, DictationHUDLayout.transcriptWidth)
        XCTAssertEqual(controller.transcript, "Check the API.")
        XCTAssertEqual(controller.originalTranscript, raw)
        try await waitForDesktop(host.web, condition: "document.querySelector('.hud-result .words')?.textContent === 'Check the API.'")
        let shortHeight = try XCTUnwrap(host.resultHeight)
        XCTAssertEqual(panel.frame.height, shortHeight)
        _ = try await host.web.evaluateJavaScript("document.querySelector('[data-hud=orig]').click()")
        try await waitForDesktop(host.web, condition: "document.querySelector('.hud-row .title')?.textContent === 'Original transcript'")
        let originalHeight = try XCTUnwrap(host.resultHeight)
        XCTAssertGreaterThan(originalHeight, shortHeight)
        controller.showPanelIfNeeded()
        XCTAssertEqual(panel.frame.height, originalHeight)

        controller.dismissTranscript()
        controller.toggleAction()
        XCTAssertEqual(controller.mode, .action)
        XCTAssertTrue(panel.contentView === host)
        XCTAssertEqual(panel.frame.size, DictationHUDLayout.recordingSize)
        controller.partialTranscript = "Find the API key"
        XCTAssertEqual(panel.frame.size, DictationHUDLayout.recordingSize(showingPreview: true))
        controller.toggleAction()
        XCTAssertEqual(panel.frame.size, DictationHUDLayout.processingSize)
        controller.phase = .TranscriptReady
        controller.showPanelIfNeeded()
        XCTAssertEqual(panel.frame.size, DictationHUDLayout.processingSize)
        controller.receiveActionTranscript("Find the API key") {
            XCTAssertFalse(panel.isVisible)
            XCTAssertEqual(STTRouter.shared.owner, .action)
        }
        XCTAssertEqual(STTRouter.shared.owner, .none)
    }

    @MainActor
    func testWhisperIdleTimeoutPersistsAndUpdatesTheCore() throws {
        let suite = "jarvis-stt-timeout-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var updates: [UInt64] = []
        let capture = DictationCapture(phase: { .Idle }, start: { false }, stop: {}, cancel: {},
                                       configureIdleTimeout: { updates.append($0) })
        let settings = DictationController(defaults: defaults, capture: capture, presentsUI: false)
        XCTAssertEqual(settings.modelIdleMinutes, 15)
        settings.updateModelIdleTimeout(minutes: 3)
        settings.updateModelIdleTimeout(minutes: 0)
        XCTAssertEqual(updates, [180, 0])
        let reopened = DictationController(defaults: defaults, capture: capture, presentsUI: false)
        XCTAssertEqual(reopened.modelIdleMinutes, 0)
    }

    @MainActor
    func testAppNotesInAssistantBehavior() async throws {
        let app = AppState(activateServices: false)
        let session = DesktopSession(app: app)
        defer { withExtendedLifetime(session) {} }
        let web = session.makeView()
        web.frame = NSRect(x: 0, y: 0, width: 960, height: 720)
        try await waitForDesktop(web)
        _ = try await web.evaluateJavaScript("""
            document.querySelector('[data-sheet="behavior"]').click();
            document.querySelector('#noteApp').value = 'Mail';
            document.querySelector('#noteText').value = 'Use <short> replies';
            document.querySelector('#addAppNote button').click();
            """)
        try await waitForDesktop(web, condition: "document.querySelector('#appNotes small')?.textContent === 'Use <short> replies'")
        XCTAssertEqual(app.appNotes.notes.map(\.app), ["Mail"])
        _ = try await web.evaluateJavaScript("document.querySelector('#appNotes button').click()")
        try await waitForDesktop(web, condition: "document.querySelector('#appNotes').hidden")
        XCTAssertTrue(app.appNotes.notes.isEmpty)
    }

    @MainActor
    func testGuideShowsHistoryWithoutADatabaseToInstall() async throws {
        let app = AppState(activateServices: false), session = DesktopSession(app: app)
        defer { withExtendedLifetime(session) {} }
        let web = session.makeView()
        web.frame = NSRect(x: 0, y: 0, width: 960, height: 720)
        try await waitForDesktop(web)
        // Draw the guide from the page's own state; nothing is saved.
        let shown = try await web.callAsyncJavaScript("""
            const {state} = await native('ready'), seen = [];
            for (const on of [true, false]) {
              window.jarvisUI.state({...state, preferences: {...state.preferences, eventLog: on}, setup: {...state.setup, guide: {open: true, step: 'welcome', canContinue: true}}});
              seen.push(document.querySelector('#guideBody [data-pref=eventLog]').getAttribute('aria-checked'));
            }
            return {seen: seen.join(), text: document.body.textContent};
            """, arguments: [:], in: nil, contentWorld: .page) as? [String: String]
        XCTAssertEqual(shown?["seen"], "true,false")
        let text = shown?["text"] ?? ""
        XCTAssertTrue(text.contains("no database to install"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("postgres"))
    }

    @MainActor
    private func waitForDesktop(_ web: WKWebView, condition: String = "true") async throws {
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            if (try? await web.evaluateJavaScript("Boolean(window.jarvisUI && document.readyState === 'complete' && (\(condition)))")) as? Bool == true {
                // The reply to the startup message supplies the initial view model.
                try await Task.sleep(for: .milliseconds(120))
                return
            }
        }
        throw DesktopUIError("The bundled desktop scripts did not load.")
    }
}
