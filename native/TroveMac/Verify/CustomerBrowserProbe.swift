import AppKit
import Foundation
import WebKit

private struct CustomerBrowserFailure: LocalizedError, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = "Customer browser: " + reason }
    var errorDescription: String? { description }
}

/// Exercise the real file:// gallery and the real WebKit blob download. File access is restricted
/// to the synthetic review folder. The per-run rule store and browser have no persistent profile.
@MainActor
private final class CustomerBrowserDriver: NSObject, WKNavigationDelegate, WKDownloadDelegate {
    let entry: URL
    let destination: URL
    let filename: String
    var loaded = false
    var scriptFinished = false
    var finished = false
    var failure: Error?
    var activeDownload: WKDownload?

    init(entry: URL, destination: URL, token: String) {
        self.entry = entry
        self.destination = destination
        self.filename = "review-" + token + ".json"
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        if !loaded, url?.isFileURL == true,
           url?.resolvingSymlinksInPath().path == entry.resolvingSymlinksInPath().path {
            decisionHandler(.allow)
        } else if loaded, url?.scheme == "blob", navigationAction.shouldPerformDownload, activeDownload == nil {
            decisionHandler(.download)
        } else {
            failure = CustomerBrowserFailure("unexpected navigation")
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failure = error
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failure = error
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failure = CustomerBrowserFailure("web content process terminated")
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        activeDownload = download
        download.delegate = self
    }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        guard download === activeDownload, response.mimeType == "application/json", suggestedFilename == filename else {
            failure = CustomerBrowserFailure("invalid download filename or MIME type")
            completionHandler(nil)
            return
        }
        // Never honor paths coming from the page.
        completionHandler(destination)
    }
    func downloadDidFinish(_ download: WKDownload) { finished = true }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) { failure = error }

    func waitFor(_ name: String, until predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while !predicate() {
            if let failure { throw failure }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CustomerBrowserFailure(name + " timed out") }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        if let failure { throw failure }
    }
}

/// The two-item form writes the feedback consumed by verifyCustomerDelivery. Larger synthetic
/// fixtures additionally test page boundaries, including a reject on item 37.
@MainActor
func verifyCustomerBrowser(package: URL, token: String, count: Int, mark: Int, destination: URL) async throws {
    let fm = FileManager.default
    guard count >= 2, [1, 2].contains(mark), !fm.fileExists(atPath: destination.path) else {
        throw CustomerBrowserFailure("expected two or more previews and a new feedback path")
    }
    let entry = package.appendingPathComponent("index.html")
    let scratch = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: scratch) }
    let blockNetwork = "[" + ["https?", "wss?", "ftp"].map {
        #"{"trigger":{"url-filter":"^\#($0)://"},"action":{"type":"block"}}"#
    }.joined(separator: ",") + "]"
    let store = WKContentRuleListStore(url: scratch)
    guard let rules = try await store?.compileContentRuleList(forIdentifier: "review-offline", encodedContentRuleList: blockNetwork)
    else { throw CustomerBrowserFailure("network rules not installed") }

    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.add(rules)
    config.userContentController.addUserScript(WKUserScript(source: """
        window.probeViolations = [];
        document.addEventListener('securitypolicyviolation', e => window.probeViolations.push(e.violatedDirective));
        window.addEventListener('error', e => window.probeViolations.push(e.message || 'resource error'), true);
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let driver = CustomerBrowserDriver(entry: entry, destination: destination, token: token)
    let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 720), configuration: config)
    web.navigationDelegate = driver
    defer { web.stopLoading(); web.navigationDelegate = nil; driver.activeDownload?.delegate = nil }
    guard web.loadFileURL(entry, allowingReadAccessTo: package) != nil else {
        throw CustomerBrowserFailure("could not start file navigation")
    }
    try await driver.waitFor("load") { driver.loaded }
    let script = #"""
    const q = s => document.querySelector(s);
    const assert = (ok, reason) => { if (!ok) throw new Error(reason); };
    const cards = () => document.querySelectorAll('main article');
    const click = sel => q(sel).click();
    const note = (idx, value) => {
      const field = cards()[idx].querySelector('textarea');
      field.value = value;
      field.dispatchEvent(new Event('input', {bubbles:true}));
    };
    assert(location.protocol === 'file:' && cards().length === Math.min(36, expected), 'card count');
    const image = q('main img');
    image.loading = 'eager';
    await image.decode();
    assert(image.naturalWidth > 0 && image.naturalHeight > 0 && Math.max(image.naturalWidth, image.naturalHeight) <= 384, 'thumbnail');
    click('main .zoom');
    assert(q('dialog').open && q('#back').disabled, 'zoom');
    click('#pin');
    await q('#reference').decode();
    assert(!q('#reference').hidden && q('#reference').src.endsWith('/previews/1.jpg') && q('#large').src.endsWith('/previews/2.jpg'), 'comparison');
    click('#pin'); click('#back'); click('#forward');
    await q('#large').decode();
    assert(q('#large').src.endsWith('/previews/2.jpg'), 'zoom forward');
    click('#back'); click('#close');
    assert(!q('dialog').open, 'zoom close');
    const choice = mark === 1 ? '.pick' : '.reject';
    click(choice); click(choice);
    assert(q(choice).getAttribute('aria-pressed') === 'false', 'mark toggle');
    click(choice);
    note(0,'Crop'); note(1,'Note only');
    const lang = document.documentElement.lang;
    click('#language');
    assert(document.documentElement.lang !== lang, 'language');
    if (expected > 36) {
      click('#next');
      assert(q('main strong').textContent === '#037', 'page two');
      click('.reject'); click('#prev');
    }
    assert(q(choice).getAttribute('aria-pressed') === 'true' && q('main textarea').value === 'Crop', 'selection persistence');
    assert([...document.images].every(img => !img.src || img.src.startsWith('file:')), 'remote image');
    assert(!performance.getEntriesByType('resource').some(r => /^(?:https?|wss?|ftp):/i.test(r.name)), 'external resource');
    assert(window.probeViolations.length === 0, window.probeViolations.join(','));
    click('#save');
    return true;
    """#
    web.callAsyncJavaScript(script, arguments: ["expected": count, "mark": mark], in: nil, in: .page) { result in
        switch result {
        case .success: driver.scriptFinished = true
        case .failure(let error):
            driver.failure = CustomerBrowserFailure("page script: \((error as NSError).userInfo)")
        }
    }
    try await driver.waitFor("script") { driver.scriptFinished }
    try await driver.waitFor("download") { driver.finished }
    let output = try Data(contentsOf: destination)
    var choices: [[String: Any]] = [
        ["number": 1, "mark": mark, "note": "Crop"], ["number": 2, "mark": 0, "note": "Note only"]
    ]
    if count > 36 { choices.append(["number": 37, "mark": 2, "note": ""]) }
    let expected: NSDictionary = ["schema": "trove-review-1", "package": token, "choices": choices]
    guard let result = try JSONSerialization.jsonObject(with: output) as? NSDictionary, result == expected else {
        throw CustomerBrowserFailure("download contains unexpected fields, choices or notes")
    }
}
