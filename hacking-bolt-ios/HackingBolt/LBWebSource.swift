import SwiftUI
import WebKit
import os

let hbLog = Logger(subsystem: "com.nvdberg.hackingbolt", category: "harvest")

/// Owns a single WKWebView. The user logs in on Lightning Bolt's real page (we never see the password);
/// afterwards we drive the same web view (its session cookies persist) to read window.LbsAppData —
/// exactly the object the scraper reads. No token handling, no server.
@MainActor
final class LBWebSource: NSObject, ObservableObject {

    static let sharedPool = WKProcessPool()           // share the live session with the accept web view
    let webView: WKWebView = {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()            // persist the session between launches
        cfg.processPool = LBWebSource.sharedPool
        // Capture the session Bearer the SPA sends to lbapi (into window.__lbAuth, never leaves the web
        // view) so we can call schedule/range?only_pending — the complete cross-department open-offer list.
        let hook = WKUserScript(source: LBWebSource.tokenCaptureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        cfg.userContentController.addUserScript(hook)
        return WKWebView(frame: .zero, configuration: cfg)
    }()

    static let loginURL = URL(string: "https://lblite.lightning-bolt.com/dashboard/")!
    /// LB's sign-in page: the old /login path, or (since Dec 2026) the s2.lightning-bolt.com sign-in host.
    /// A plain lblite address with no app script on it (LB answers 404): somewhere to send the saved login from
    /// that won't redirect to the s2 sign-in host mid-request.
    static let quietURL = URL(string: "https://lblite.lightning-bolt.com/robots.txt")!
    /// Hosts whose sign-in form we read a hand-typed login from: lblite, and LB's s2 sign-in host.
    static let signInHosts: Set<String> = ["lblite.lightning-bolt.com", "s2.lightning-bolt.com"]
    static func onSignInPage(_ u: URL?) -> Bool {
        guard let u else { return false }
        return u.path.lowercased().contains("login") || (u.host?.lowercased().hasPrefix("s2.") ?? false)
    }
    static func viewerURL(_ dt: String) -> URL { URL(string: "https://lblite.lightning-bolt.com/viewer/?dt=\(dt)")! }

    override init() {
        super.init()
        webView.navigationDelegate = self
        let ucc = webView.configuration.userContentController
        ucc.addUserScript(WKUserScript(source: Self.typedLoginJS, injectionTime: .atDocumentEnd,
                                       forMainFrameOnly: true, in: .defaultClient))
        ucc.add(TypedLoginRelay(self), contentWorld: .defaultClient, name: "lbLogin")
        // The login LB itself accepted (its own POST /api/v1/login answered 200), seen by the page-world hook in
        // tokenCaptureJS — works however the form was filled or sent (Apple Passwords, Enter, a new login screen).
        ucc.add(TypedLoginRelay(self), contentWorld: .page, name: "lbLoginOK")
    }

    func loadLogin() { webView.load(URLRequest(url: Self.loginURL)) }

    /// How an automatic sign-in went.
    /// `rejected` = LB says the password is wrong (401). `blocked` = LB turned the request away for some other reason
    /// (403): not proof of a wrong password, but not something to keep resending either. `noAnswer` = the request
    /// never got an answer. `failed` = LB answered with something else (its own trouble).
    enum SignInResult { case ok, rejected(String), blocked(String), noAnswer, failed(Int) }

    /// Opt-in auto sign-in: send the saved login straight to LB's own sign-in endpoint (`POST /api/v1/login`,
    /// exactly what its LOGIN button does), then open the page LB points to. Filling the form failed whenever
    /// another screen was up ("Your session has expired", a slow splash); this works from any lblite page and LB
    /// answers plainly — 200 signed in, 401 the saved password was refused. The password goes in as a call
    /// argument in the app's own script world (never into the page's source) and only to lblite.
    func autoSignIn(username: String, password: String) async -> SignInResult {
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        await waitForPage()                                  // a page still loading would kill the request
        if webView.url?.host != Self.loginURL.host { await load(Self.loginURL) }
        // Dec 2026: signed out, LB sends you to its s2 sign-in form, and that form is now the only way in — fill it
        // the way a person does (the saved login goes only into LB's own form on s2, never anywhere else).
        for _ in 0..<16 where webView.url?.host?.lowercased().hasPrefix("s2.") != true {   // the dashboard's hop to s2 (up to ~8 s)
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if webView.url?.host?.lowercased().hasPrefix("s2.") == true { return await signInOnS2(username: username, password: password) }
        // Signed out, LB's dashboard now hops to its s2 sign-in host (Dec 2026). Send the login from a plain lblite
        // page that has no app script to redirect it, and never from anywhere but lblite.
        if webView.url?.host != Self.loginURL.host || Self.onSignInPage(webView.url) { await load(Self.quietURL) }
        guard webView.url?.host == Self.loginURL.host else { hbLog.log("autoSignIn: not on lblite"); return .noAnswer }
        let js = """
        try {
          const c = new AbortController(); setTimeout(() => c.abort(), 30000);
          const r = await fetch('/api/v1/login', {method: 'POST', credentials: 'include', signal: c.signal,
            headers: {'Accept': 'application/json', 'Content-Type': 'application/json'},
            body: JSON.stringify({login_name: u, login_pwd: p})});
          let j = {}; try { j = await r.json(); } catch (e) {}
          const m = (j && typeof j.message === 'string') ? j.message.slice(0, 160) : '';
          return JSON.stringify({status: r.status, url: (j && j.url) || '', msg: m});
        } catch (e) { return JSON.stringify({status: 0, url: '', msg: ''}); }
        """
        let raw = (try? await webView.callAsyncJavaScript(js, arguments: ["u": username, "p": password],
                                                          in: nil, contentWorld: .defaultClient)) as? String
        struct Answer: Decodable { let status: Int; let url: String; let msg: String? }
        guard let d = raw?.data(using: .utf8), let r = try? JSONDecoder().decode(Answer.self, from: d) else {
            hbLog.log("autoSignIn: no answer"); return .noAnswer
        }
        hbLog.log("autoSignIn: status \(r.status, privacy: .public)")
        switch r.status {
        case 200:
            let next = URL(string: r.url, relativeTo: Self.loginURL)?.absoluteURL
            await load(next.flatMap { $0.host?.hasSuffix("lightning-bolt.com") == true ? $0 : nil } ?? Self.loginURL)
            return .ok
        case 401: return .rejected(r.msg ?? "")
        case 403: return .blocked(r.msg ?? "")
        case 0:   return .noAnswer
        default:  return .failed(r.status)
        }
    }

    /// Keep me signed in on LB's s2 sign-in form: fill and submit it in the app's own script world, then see where
    /// LB sends us. Off the form (to lblite, or s2's own pages → hand over) = signed in. Still on the form with
    /// LB's message = refused (never resent without a tap).
    var autoSubmitting = false
    private func signInOnS2(username: String, password: String) async -> SignInResult {
        await waitForPage()
        let fill = """
        const u = document.querySelector('input[name=txtUserName]'), p = document.querySelector('input[name=txtUserPass]');
        const f = document.getElementById('Login') || (p && p.form);
        if (!u || !p || !f) return 'noform';
        u.value = user; p.value = pass;
        const b = f.querySelector('input[type=submit]');
        if (b) b.click(); else f.submit();
        return 'sent';
        """
        autoSubmitting = true; defer { autoSubmitting = false }
        let r = (try? await webView.callAsyncJavaScript(fill, arguments: ["user": username, "pass": password],
                                                        in: nil, contentWorld: .defaultClient)) as? String
        hbLog.log("autoSignIn (s2): \(r ?? "nil", privacy: .public)")
        guard r == "sent" else { return .noAnswer }
        for _ in 0..<40 {                                       // up to ~20 s for LB to answer and move on
            try? await Task.sleep(nanoseconds: 500_000_000)
            if webView.isLoading { continue }
            let host = webView.url?.host?.lowercased() ?? ""
            if host == Self.loginURL.host { hbLog.log("autoSignIn (s2): on lblite"); return .ok }
            guard host.hasPrefix("s2.") else { continue }
            let onForm = ((try? await eval("!!document.querySelector('input[name=txtUserPass]')")) as? Bool) ?? true
            if !onForm { _ = await handOverFromS2(); hbLog.log("autoSignIn (s2): signed in on s2"); return .ok }
            let msg = ((try? await eval("""
              (function(){ var t = Array.from(document.querySelectorAll('.error, .validation-summary-errors, [id*=rror], [class*=rror], span[style*=red], font[color=red]'))
                .map(function(e){ return (e.innerText || '').trim(); }).filter(Boolean).join(' '); return t.slice(0, 160); })()
              """)) as? String) ?? ""
            if !msg.isEmpty { hbLog.log("autoSignIn (s2): refused"); return .rejected(msg) }
        }
        hbLog.log("autoSignIn (s2): no answer"); return .noAnswer
    }

    /// Wait (up to 10 s) for a page that's still loading to settle.
    func waitForPage() async {
        for _ in 0..<40 where webView.isLoading { try? await Task.sleep(nanoseconds: 250_000_000) }
    }

    /// Is a session Bearer captured in the page right now? (No token after a harvest = LB signed us out.)
    func hasToken() async -> Bool {
        ((try? await eval("window.__lbAuth || ''")) as? String).map { !$0.isEmpty } ?? false
    }

    /// A login typed by hand on LB's sign-in page (username, password) — the app keeps the saved login current
    /// with it once the sign-in succeeds (only when Keep me signed in is on; see AppModel.commitTypedLogin).
    var onTypedLogin: ((String, String) -> Void)?

    /// Runs in the app's own script world, so the page can't see the bridge: when LOGIN is tapped (or Enter
    /// pressed) on LB's form, hand the two field values to the app.
    static let typedLoginJS = """
    (function(){
      function grab(){ try {
        var u = document.getElementById('login_name') || document.querySelector('input[name=txtUserName]'),
            p = document.getElementById('login_pwd') || document.querySelector('input[name=txtUserPass]');   // s2 form
        if (u && p && u.value && p.value && u.value !== 'Username') window.webkit.messageHandlers.lbLogin.postMessage({u: u.value, p: p.value});
      } catch(e){} }
      document.addEventListener('click', function(e){ var t = e.target;
        if (t && t.closest && t.closest('#submit_button, .login-button, button[type=submit], input[type=submit]')) grab(); }, true);
      document.addEventListener('submit', function(){ grab(); }, true);
      document.addEventListener('keydown', function(e){ var t = e.target;
        if (e.key === 'Enter' && t && (t.id === 'login_pwd' || t.id === 'login_name' || t.name === 'txtUserPass' || t.name === 'txtUserName')) grab(); }, true);
    })();
    """

    /// Clear the Lightning Bolt session (cookies + storage + captured token) so the login screen returns
    /// for a fresh user — used by Sign out (e.g. to let a colleague log in and load their own data).
    func signOut() {
        let store = webView.configuration.websiteDataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { records in
            store.removeData(ofTypes: types, for: records) {}
        }
        webView.evaluateJavaScript("try{window.__lbAuth='';}catch(e){}", completionHandler: nil)
    }

    /// Signed in on LB's s2 host but left on its own schedule pages (not handed over to lblite, where the app reads):
    /// ask s2 to hand over to the app. Returns true if it did (Dec 2026: after a hand sign-in on s2 the web view could
    /// stay on s2's day list). Never on the s2 sign-in form itself.
    func handOverFromS2() async -> Bool {
        guard let u = webView.url, u.host?.lowercased().hasPrefix("s2.") == true, !webView.isLoading else { return false }
        let onForm = ((try? await eval("!!document.querySelector('input[name=txtUserPass]')")) as? Bool) ?? true
        hbLog.log("s2 page \(u.path, privacy: .public) form=\(onForm, privacy: .public)")
        guard !onForm else { return false }
        await load(Self.s2HandOverURL)
        return true
    }
    static let s2HandOverURL = URL(string: "https://s2.lightning-bolt.com/?source=access&dest=app")!

    /// True once the dashboard/app shows a logged-in state (not the sign-in screen).
    func isLoggedIn() async -> Bool {
        let js = "/SWAPORTUNITY|Sign out/i.test(document.body.innerText) && !/Sign in to access/i.test(document.body.innerText)"
        return (try? await eval(js)) as? Bool ?? false
    }

    // MARK: - Harvest

    /// Load the viewer ONCE (which fires the SPA's authed lbapi call, captured into window.__lbAuth), then
    /// read the live window entirely from the fast per-year API paths: my roster via `fetchMyShifts`, the
    /// complete cross-department open-offer pool via `fetchOpenOffers`. Identity (emp_id + name) comes straight
    /// from LbsAppData. No week-by-week SPA paging, no 56 navigations, no per-week timeouts — one navigation
    /// plus two API reads. The whole-group backfill (Who's On + colleague roster) is handled separately by
    /// `loadGroupHistory`, so harvest stays light and fast.
    func harvest() async throws -> HarvestResult {
        await load(Self.viewerURL(Self.currentMonthDt()))       // start at the 1st of the current month
        if Self.onSignInPage(webView.url) {   // LB sent us to its sign-in page: signed out, say so now (not ~17 s later)
            hbLog.log("harvest: landed on the sign-in page")
            return HarvestResult(pending: [], mine: [], me: "", emp: nil, offersOK: false)
        }
        _ = await waitForSlots()                                // the viewer's data load fires the authed lbapi fetch…
        _ = await waitForToken()                                // …which the documentStart hook captures into __lbAuth
        // identity straight from LbsAppData (no paging, no network)
        var me = "", emp: String? = nil
        if let j = (try? await evalAsync(Self.identityJS)) as? String, let d = j.data(using: .utf8),
           let id = try? JSONDecoder().decode(Identity.self, from: d) {
            me = id.me; if !id.emp.isEmpty { emp = id.emp }
        }
        // the live window: my shifts (this year + next) + the complete open-offer pool, both via the fast API —
        // the two reads are independent, so they run side by side.
        // requireAll: a partial read (e.g. next year's request failed) must not replace the whole window
        async let mineRead = fetchMyShifts(since: Self.currentYearDt(), requireAll: true)
        async let offersRead = fetchOpenOffers()
        let mine = await mineRead ?? []
        let offers = await offersRead
        let pending = offers ?? []
        if emp == nil { emp = mine.first?.emp }                 // fallbacks if LbsAppData.User was sparse
        if me.isEmpty { me = mine.first?.offerer ?? "" }
        hbLog.log("harvest DONE (api): pending=\(pending.count, privacy: .public) mine=\(mine.count, privacy: .public) me='\(me, privacy: .public)'")
        return HarvestResult(pending: pending, mine: mine, me: me, emp: emp, offersOK: offers != nil)
    }

    // POSIX + Gregorian: on a phone set to a Buddhist/Japanese calendar a plain DateFormatter writes that
    // calendar's year (2569 / 0008), which pointed every read at the wrong year.
    private static func reginaStamp(_ pattern: String) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = pattern; f.timeZone = TimeZone(identifier: "America/Regina")
        return f.string(from: Date())
    }
    static func currentMonthDt() -> String { reginaStamp("yyyyMM'01'") }
    /// Jan 1 of the current year (America/Regina) — the start of harvest's live my-shifts window
    /// (fetchMyShifts serves whole years, start-year → next year, so this covers this year + next).
    static func currentYearDt() -> String { reginaStamp("yyyy'0101'") }

    private struct Identity: Decodable { let emp: String; let me: String }
    // Reads my emp_id + display name directly from LbsAppData (no paging). Run via evalAsync (allows `return`).
    private static let identityJS = """
    const D = window.LbsAppData;
    function emp(){ try {
      if (D.User && D.User.emp_id) return D.User.emp_id;
      if (D.User && D.User.attributes && D.User.attributes.emp_id) return D.User.attributes.emp_id;
      if (D.MyPersonnel && D.MyPersonnel.models && D.MyPersonnel.models[0]) return D.MyPersonnel.models[0].attributes.emp_id;
    } catch(e){} return null; }
    function nm(){ try {
      if (D.MyPersonnel && D.MyPersonnel.models && D.MyPersonnel.models[0]){ var a=D.MyPersonnel.models[0].attributes; return a.display_name || ((a.first_name||'')+' '+(a.last_name||'')).trim(); }
      if (D.User && D.User.attributes && D.User.attributes.display_name) return D.User.attributes.display_name;
    } catch(e){} return ''; }
    var e = emp();
    return JSON.stringify({ emp: (e!=null?(''+e):''), me: nm() });
    """

    // MARK: - Complete open-offer list (lbapi schedule/range?only_pending — cross-department, all slot_ids)

    // Injected at documentStart: wrap XHR/fetch so the Bearer the SPA sends to lbapi is captured into
    // window.__lbAuth. That lets us call the same only_pending endpoint the "posted shifts" widget uses,
    // which lists EVERY open swaportunity — Rapid Response included — each with its slot_id. Never leaves
    // the web view; used only to read the user's own authorised data.
    static let tokenCaptureJS = """
    (function(){
      if (window.__lbAuthHook) return; window.__lbAuthHook = 1; window.__lbAuth = '';
      // LB's own sign-in (POST /api/v1/login): when LB answers 200, hand the login it accepted to the app, so
      // Keep me signed in always holds the password that works — however the form was filled (Apple Passwords).
      var LOGIN = /\\/api\\/v1\\/login(\\?|$)/;
      function creds(b){ try {
        var u = '', p = '';
        if (typeof b === 'string') {
          try { var j = JSON.parse(b); u = j.login_name; p = j.login_pwd; }
          catch(e){ var q = new URLSearchParams(b); u = q.get('login_name'); p = q.get('login_pwd'); }
        } else if (b && b.get) { u = b.get('login_name'); p = b.get('login_pwd'); }
        return (u && p) ? {u: String(u), p: String(p)} : null;
      } catch(e){ return null; } }
      function tell(c){ try { if (c && window.webkit && window.webkit.messageHandlers.lbLoginOK) window.webkit.messageHandlers.lbLoginOK.postMessage(c); } catch(e){} }
      try {
        var os = XMLHttpRequest.prototype.setRequestHeader, oo = XMLHttpRequest.prototype.open, osd = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.setRequestHeader = function(k, v){
          try { if (/^authorization$/i.test(k) && /bearer/i.test(v)) window.__lbAuth = v; } catch(e){}
          return os.apply(this, arguments);
        };
        XMLHttpRequest.prototype.open = function(m, u){ try { this.__hbM = String(m || ''); this.__hbU = String(u || ''); } catch(e){} return oo.apply(this, arguments); };
        XMLHttpRequest.prototype.send = function(b){
          try { if (/^post$/i.test(this.__hbM || '') && LOGIN.test(this.__hbU || '')) { var c = creds(b);
            if (c) this.addEventListener('load', function(){ if (this.status === 200) tell(c); }); } } catch(e){}
          return osd.apply(this, arguments);
        };
        if (window.fetch) { var of = window.fetch; window.fetch = function(input, init){
          var c = null;
          try { var h = init && init.headers; if (h){ var a=(h.get&&h.get('authorization'))||h['Authorization']||h['authorization']; if(a && /bearer/i.test(a)) window.__lbAuth=a; } } catch(e){}
          try { var url = typeof input === 'string' ? input : ((input && input.url) || '');
                var m = (init && init.method) || (input && input.method) || 'GET';
                if (/^post$/i.test(m) && LOGIN.test(url)) c = creds(init && init.body); } catch(e){}
          var pr = of.apply(this, arguments);
          if (c) { try { pr.then(function(r){ if (r && r.status === 200) tell(c); }, function(){}); } catch(e){} }
          return pr;
        }; }
      } catch(e){}
    })();
    """

    private struct OpenOffersResult: Decodable { let ok: Bool; let pending: [RawSlot]; let missing: [String]? }
    /// Months ("YYYY-MM") the last open-offer read couldn't get even after a retry — empty when it was complete.
    private(set) var offersMissing: [String] = []

    /// The complete open-offer list from lbapi schedule/range?only_pending — every live swaportunity
    /// (all units, whole roster) already carrying its slot_id. Needs the captured Bearer + logged-in emp_id.
    /// Returns nil if either isn't ready yet, so the caller keeps the LbsAppData scan as a fallback.
    /// `trace` (owner-only): slot ids whose full LB record is returned too, to study how a swap moves through LB.
    func fetchOpenOffers(trace: [Int]? = nil) async -> [RawSlot]? {
        let js = Self.openOffersJS.replacingOccurrences(of: "__TRACE__", with: trace.map { "[\($0.map(String.init).joined(separator: ","))]" } ?? "null")
            .replacingOccurrences(of: "__YM__", with: String(Self.currentMonthDt().prefix(6)))
        guard let json = (try? await evalAsync(js)) as? String,
              let data = json.data(using: .utf8),
              let r = try? JSONDecoder().decode(OpenOffersResult.self, from: data), r.ok else {
            hbLog.log("openOffers: unavailable (token/emp not ready) — keeping LbsAppData scan")
            offersMissing = []
            return nil
        }
        offersMissing = r.missing ?? []
        if !offersMissing.isEmpty { hbLog.log("openOffers: partial — missing \(self.offersMissing.joined(separator: ","), privacy: .public)") }
        hbLog.log("openOffers: \(r.pending.count, privacy: .public) live pending (cross-department)")
        return r.pending
    }

    // A few requests in flight at once (results kept in order) — 14 one-after-another month reads were the
    // slowest part of every pool refresh.
    private static let poolJS = """
    async function inPool(n, items, fn){ const res = new Array(items.length); let next = 0;
      async function worker(){ while (next < items.length){ const k = next++; res[k] = await fn(items[k]); } }
      await Promise.all(Array.from({ length: Math.min(n, items.length) }, worker)); return res; }
    async function getRows1(url, auth){ try {
        const c = new AbortController(); const t = setTimeout(() => c.abort(), 20000);
        const r = await fetch(url, { headers: { Authorization: auth }, signal: c.signal }); clearTimeout(t); if (!r.ok) return null;
        const j = await r.json(); return Array.isArray(j) ? j : (j.data || j.slots || []);
      } catch(e){ return null; } }
    // getRows = one retry. (Keep comments on their own line: poolJS is glued in front of other scripts, so a
    // trailing comment here would swallow their first line — build 123 lost `const D = window.LbsAppData` that way.)
    async function getRows(url, auth){ const a = await getRows1(url, auth); return a !== null ? a : await getRows1(url, auth); }

    """

    // One fetch per month across the roster; dedup by slot_id. Same query the human-icon widget makes.
    // Starts at the current REGINA month (__YM__ from Swift) — a UTC month skipped this month after 6 pm on its last day.
    private static let openOffersJS = poolJS + """
    const D = window.LbsAppData;
    let emp = '';
    try { emp = (D && D.User && (D.User.emp_id || (D.User.attributes && D.User.attributes.emp_id))) || ''; } catch(e){}
    const auth = window.__lbAuth || '';
    if (!emp || !auth) return JSON.stringify({ ok:false, pending:[], missing:[] });
    const W = __TRACE__;   // null = no trace; else my own pending slots + these ids carry their full record
    function endOf(y,m){ return new Date(Date.UTC(y, m, 0)).getUTCDate(); }
    const out = [], seen = {};
    let anyOk = false;   // did ANY request succeed? if not (e.g. expired token → all 401), report failure so the pool isn't wiped
    const S = '__YM__';
    let y = parseInt(S.slice(0,4), 10), m = parseInt(S.slice(4,6), 10);
    if (!(y > 2000) || !(m >= 1 && m <= 12)) { const now = new Date(); y = now.getUTCFullYear(); m = now.getUTCMonth()+1; }
    const months = [];
    for (let i=0;i<14;i++){ months.push([y, m]); m++; if (m>12){ m=1; y++; } }
    const pages = await inPool(4, months, function(ym){
      const mm = ('0'+ym[1]).slice(-2), dd = ('0'+endOf(ym[0],ym[1])).slice(-2);
      return getRows('https://lbapi.lightning-bolt.com/schedule/range/?start_date='+ym[0]+mm+'01&end_date='+ym[0]+mm+dd+'&listed=true&emp_id='+emp+'&only_pending=true', auth);
    });
    const missing = [];   // months whose read still failed after a retry: the caller keeps what it had for them
    for (let p=0;p<pages.length;p++){ const arr = pages[p];
      if (!arr) { missing.push(months[p][0]+'-'+('0'+months[p][1]).slice(-2)); continue; }
      anyOk = true;
      for (let k=0;k<arr.length;k++){ const a = arr[k];
        if (a && a.is_pending && a.slot_id && !seen[a.slot_id]) { seen[a.slot_id]=1;
          out.push({ slot_id:a.slot_id, date:a.slot_date, start:a.start_time, stop:a.stop_time,
                     unit:a.assign_display_name||a.assign_compact_name||'', offerer:a.display_name||'',
                     emp:(a.emp_id!=null?(''+a.emp_id):''),
                     pending_emp:(a.pending_emp_id!=null?(''+a.pending_emp_id):null), pending_name:(a.pending_display_name||null),
                     raw:(W && ((''+a.emp_id)===(''+emp) || W.indexOf(a.slot_id)>=0)) ? JSON.stringify(a).slice(0,2500) : null }); } }
    }
    return JSON.stringify({ ok: anyOk, pending: out, missing: missing });
    """

    // MARK: - Directory (lbapi /personnel) — emp_id → cell/email, for the Swap Finder "text them" action.

    private struct DirectoryResult: Decodable { let ok: Bool; let people: [RawPerson] }

    /// The group directory (name, cell, email per emp_id) from lbapi /personnel, via the captured Bearer.
    /// Returns nil if the token isn't ready. Used only to let the user text a colleague to propose a swap.
    func fetchDirectory() async -> [RawPerson]? {
        guard let json = (try? await evalAsync(Self.directoryJS)) as? String,
              let data = json.data(using: .utf8),
              let r = try? JSONDecoder().decode(DirectoryResult.self, from: data), r.ok else {
            hbLog.log("directory: unavailable (token not ready)"); return nil
        }
        hbLog.log("directory: \(r.people.count, privacy: .public) people")
        return r.people
    }

    // One authed call to /personnel; map each person → emp_id + name + cell + email (robust field fallbacks).
    private static let directoryJS = """
    const auth = window.__lbAuth || '';
    if (!auth) return JSON.stringify({ ok:false, people:[] });
    const out = [];
    try {
      const r = await fetch('https://lbapi.lightning-bolt.com/personnel/', { headers: { Authorization: auth } });
      if (!r.ok) return JSON.stringify({ ok:false, people:[] });
      const j = await r.json();
      const arr = Array.isArray(j) ? j : (j.data || j.personnel || j.people || []);
      for (let i=0;i<arr.length;i++){ const a = arr[i]; if (!a || a.emp_id==null) continue;
        const nm = a.display_name || ((a.first_name||'')+' '+(a.last_name||'')).trim() || '';
        const cell = a.phone_cell || a.cell || a.phone_mobile || a.mobile || a.phone || '';
        out.push({ emp:(''+a.emp_id), name:nm, cell:(''+cell), email:(a.email||'') }); }
      return JSON.stringify({ ok:true, people: out });
    } catch(e){ return JSON.stringify({ ok:false, people:[] }); }
    """

    // MARK: - My shift history (for stats) — schedule/range WITHOUT only_pending = my own roster

    private struct MyShiftsResult: Decodable { let ok: Bool; let all: Bool?; let shifts: [RawSlot] }

    /// My own worked/scheduled shifts from `sinceYYYYMM01` through the current month, via the same
    /// schedule/range endpoint (no only_pending → my roster), filtered to my emp_id. One call per month.
    /// Cached by the caller; the future half comes from the live harvest, so the log stays dynamic.
    func fetchMyShifts(since sinceYYYYMM01: String, requireAll: Bool = false) async -> [RawSlot]? {
        let endY = (Int(Self.currentYearDt().prefix(4)) ?? 0) + 1           // Regina year + 1 (next year's roster)
        let js = Self.myShiftsJS.replacingOccurrences(of: "__SINCE__", with: sinceYYYYMM01).replacingOccurrences(of: "__ENDY__", with: "\(endY)")
        guard let json = (try? await evalAsync(js)) as? String,
              let data = json.data(using: .utf8),
              let r = try? JSONDecoder().decode(MyShiftsResult.self, from: data), r.ok else {
            hbLog.log("myShifts history: unavailable (token/emp not ready)"); return nil
        }
        if requireAll && r.all == false { hbLog.log("myShifts: a year failed — partial read discarded"); return nil }
        hbLog.log("myShifts history: \(r.shifts.count, privacy: .public) slots since \(sinceYYYYMM01, privacy: .public)")
        return r.shifts
    }

    // ONE call per year (the endpoint serves a whole year at once), start-year → next year (to catch the
    // future roster). Fast even over several years.
    private static let myShiftsJS = poolJS + """
    const D = window.LbsAppData;
    let emp = '';
    try { emp = (D && D.User && (D.User.emp_id || (D.User.attributes && D.User.attributes.emp_id))) || ''; } catch(e){}
    const auth = window.__lbAuth || '';
    if (!emp || !auth) return JSON.stringify({ ok:false, shifts:[] });
    const startY = parseInt('__SINCE__'.slice(0,4), 10);
    let endY = parseInt('__ENDY__', 10);
    if (!(endY > 2000)) endY = new Date().getUTCFullYear() + 1;
    const out = [], seen = {}, years = [];
    for (let y = startY; y <= endY; y++) years.push(y);
    let anyOk = false, allOk = true;
    const pages = await inPool(3, years, function(y){
      return getRows('https://lbapi.lightning-bolt.com/schedule/range/?start_date='+y+'0101&end_date='+y+'1231&listed=true&emp_id='+emp, auth);
    });
    for (let p=0;p<pages.length;p++){ const arr = pages[p];
      if (!arr) { allOk = false; continue; }
      anyOk = true;
      for (let k=0;k<arr.length;k++){ const a = arr[k];
        if (a && a.slot_id && (''+a.emp_id) === (''+emp) && !seen[a.slot_id]) { seen[a.slot_id]=1;
          out.push({ slot_id:a.slot_id, date:a.slot_date, start:a.start_time, stop:a.stop_time,
                     unit:a.assign_display_name||a.assign_compact_name||'', offerer:a.display_name||'',
                     emp:(''+a.emp_id) }); } }
    }
    return JSON.stringify({ ok: anyOk, all: allOk, shifts: out });
    """

    // MARK: - Group history (admin) — the WHOLE group's shifts via schedule/range with NO emp filter.
    // (Confirmed: dropping emp_id returns every doctor, all units, cross-department, back to Jan 2025.)
    // One fast API call per month — replaces the slow, unreliable viewer paging.

    private struct GroupShiftsResult: Decodable { let ok: Bool; let shifts: [RawSlot]; let swaps: [RawSwap] }

    /// The whole group's roster + every changed-hands slot (Shift-pickups). Fetched ONE YEAR AT A TIME and merged
    /// in Swift — the whole-group year payload is ~9 MB, so pulling all years in a single JS call (~30 MB held in
    /// the web view + one giant bridge return) overflowed on device and silently failed, leaving Who's On / Crew /
    /// Stats on stale cache. Per-year keeps each call small and lets a partial result still land.
    func fetchGroupShifts(years: [Int]) async -> (shifts: [RawSlot], swaps: [RawSwap], failedYears: Set<Int>)? {
        var shifts: [RawSlot] = [], swaps: [RawSwap] = []
        var seen = Set<Int>(), swapSeen = Set<Int>()
        var anyOK = false, failed = Set<Int>()
        for y in years {
            guard let r = await fetchGroupYear(y), r.ok else { failed.insert(y); continue }
            anyOK = true
            for s in r.shifts { if let id = s.slot_id, seen.insert(id).inserted { shifts.append(s) } }
            for sw in r.swaps { if let id = sw.slot_id, swapSeen.insert(id).inserted { swaps.append(sw) } }
        }
        guard anyOK else { hbLog.log("group shifts: every year failed (token not ready?)"); return nil }
        hbLog.log("group shifts (chunked): \(shifts.count, privacy: .public) slots, \(swaps.count, privacy: .public) swaps")
        return (shifts, swaps, failed)
    }

    private func fetchGroupYear(_ y: Int) async -> GroupShiftsResult? {
        await fetchGroupRanges([("\(y)0101", "\(y)1231")], label: "group year \(y)")
    }

    /// The whole group between two Regina dates ("yyyy-MM-dd", inclusive) — the "next 3 months" catch-up on
    /// reopening the app. Split at New Year (the endpoint is otherwise always read a year at a time).
    /// nil unless every part read cleanly — the caller then falls back to the full read.
    func fetchGroupRange(from lo: String, to hi: String) async -> (shifts: [RawSlot], swaps: [RawSwap])? {
        guard let ly = Int(lo.prefix(4)), let hy = Int(hi.prefix(4)), hy >= ly, hy - ly <= 1 else { return nil }
        let compact: (String) -> String = { $0.replacingOccurrences(of: "-", with: "") }
        let parts = (ly...hy).map { y in (y == ly ? compact(lo) : "\(y)0101", y == hy ? compact(hi) : "\(y)1231") }
        guard let r = await fetchGroupRanges(parts, label: "group window \(lo)…\(hi)"), r.ok else { return nil }
        hbLog.log("group window: \(r.shifts.count, privacy: .public) slots, \(r.swaps.count, privacy: .public) swaps")
        return (r.shifts, r.swaps)
    }

    private func fetchGroupRanges(_ parts: [(String, String)], label: String) async -> GroupShiftsResult? {
        let ranges = "[" + parts.map { "[\"\($0.0)\",\"\($0.1)\"]" }.joined(separator: ",") + "]"
        let js = Self.groupRangeJS.replacingOccurrences(of: "__RANGES__", with: ranges)
        guard let json = (try? await evalAsync(js)) as? String else {
            hbLog.log("\(label, privacy: .public): fetch failed"); return nil
        }
        // A year is ~9 MB of JSON — decode it off the main thread so the UI doesn't hitch while it lands.
        let r = await Task.detached(priority: .userInitiated) { () -> GroupShiftsResult? in
            guard let data = json.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(GroupShiftsResult.self, from: data)
        }.value
        if r == nil { hbLog.log("\(label, privacy: .public): decode failed") }
        return r
    }

    // The whole group (no emp filter) over date ranges (__RANGES__ = [[startYYYYMMDD, endYYYYMMDD], …] — one
    // whole year, or the near window): slots + changed-hands swaps, giver resolved within what was read.
    // ok only when EVERY range read and parsed — a half-read must never replace cached history.
    private static let groupRangeJS = """
    const auth = window.__lbAuth || '';
    if (!auth) return JSON.stringify({ ok:false, shifts:[], swaps:[] });
    const R = __RANGES__;
    const out = [], seen = {}, empName = {}, swapSeen = {}, swaps = [];
    const pages = await Promise.all(R.map(async function(p){ try {
        const r = await fetch('https://lbapi.lightning-bolt.com/schedule/range/?start_date='+p[0]+'&end_date='+p[1]+'&listed=true', { headers: { Authorization: auth } });
        if (!r.ok) return null;
        const j = await r.json(); return Array.isArray(j) ? j : (j.data || j.slots || []);
      } catch(e){ return null; } }));
    const ok = pages.length > 0 && pages.every(function(a){ return a !== null; });
    if (ok) {
      for (let p=0;p<pages.length;p++){ const arr = pages[p];
        for (let k=0;k<arr.length;k++){ const a = arr[k];
          if (!a || !a.slot_id) continue;
          if (a.emp_id!=null && a.display_name) empName[''+a.emp_id] = a.display_name;
          if (!seen[a.slot_id]) { seen[a.slot_id]=1;
            out.push({ slot_id:a.slot_id, date:a.slot_date, start:a.start_time, stop:a.stop_time,
                       unit:a.assign_display_name||a.assign_compact_name||'', offerer:a.display_name||'',
                       emp:(a.emp_id!=null?(''+a.emp_id):''),
                       note:(/buddy/i.test(a.assign_display_name||'') && a.note ? (''+a.note) : null) }); }
          if (a.original_emp_id!=null && a.emp_id!=null && (''+a.original_emp_id)!==(''+a.emp_id) && !swapSeen[a.slot_id]) {
            swapSeen[a.slot_id]=1;
            const h = (a.slot_history && a.slot_history[0] && a.slot_history[0].text) || '';
            swaps.push({ slot_id:a.slot_id, date:a.slot_date, start:a.start_time, stop:a.stop_time,
                         unit:a.assign_display_name||a.assign_compact_name||'', toName:a.display_name||'',
                         toEmp:(''+a.emp_id), fromEmp:(''+a.original_emp_id), when:a.modified_date||'', hist:h,
                         hists:(a.slot_history||[]).map(function(x){ return { t:(x&&x.text)||'', at:(x&&x.timestamp!=null)?(''+x.timestamp):'' }; }) }); }
        }
      }
    }
    for (let i=0;i<swaps.length;i++){ swaps[i].fromName = empName[swaps[i].fromEmp] || ''; }
    return JSON.stringify({ ok: ok, shifts: out, swaps: swaps });
    """

    // MARK: - Give-away writes (REAL schedule mutations — payloads captured 2026-07-30, see LB-giveaway-investigation.md)
    // These POST to Lightning Bolt using the app's own logged-in web-view token (window.__lbAuth) — no stored creds.
    // NOT wired to any UI yet; the give-away wizard will call these ONLY behind an explicit in-app confirm, and
    // owner-only until reviewed. Every offer is reversible via cancelOffer(). Nothing here runs unless called.

    private struct WriteResult: Decodable { let ok: Bool; let status: Int; let body: String? }
    /// Result of a give-away write. `ok` is TRUE only when LB actually applied it — a 200 can carry a `warnings`
    /// array (e.g. "Matt Butz - Assignment 'MICU' is incompatible with 'Rapid Response RGH'") meaning the offer
    /// was declined. `message` is LB's own explanation, shown to the user.
    struct WriteOutcome { let ok: Bool; let message: String?; var partial = false }   // partial: something DID change
    /// Diagnostic: LB's raw status + response body from the last write. Surfaced owner-only in the give-away result.
    @MainActor var lastWriteInfo = ""

    /// Pull the first human message out of LB's `errors`/`warnings` (object or array-of-objects response).
    private static func lbMessage(from body: String?) -> String? {
        guard let body, let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let dict = (obj as? [String: Any]) ?? (obj as? [[String: Any]])?.first
        func firstMsg(_ any: Any?) -> String? {
            (any as? [[String: Any]])?.compactMap { $0["message"] as? String }.first { !$0.isEmpty }
        }
        return firstMsg(dict?["errors"]) ?? firstMsg(dict?["warnings"])
    }

    /// POST `payload` to an lbapi endpoint with the captured Bearer, and interpret LB's response.
    /// No token in the web view (it was mid-reload, or iOS dropped the page in the background) or a 401 means LB
    /// accepted nothing, so the session is re-captured once and the write retried. A failed eval is NOT retried —
    /// the POST may have gone out.
    private func lbPost(_ url: String, _ payload: Any) async -> WriteOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let body = String(data: data, encoding: .utf8) else { return WriteOutcome(ok: false, message: "Couldn't build the request.") }
        var result = await postOnce(url, body)
        if let r = result, r.status == 0 || r.status == 401 {
            hbLog.log("LB write \(url, privacy: .public): status=\(r.status, privacy: .public) → re-capturing the session, retrying once")
            if await recaptureToken() { result = await postOnce(url, body) }
        }
        guard let r = result else {
            hbLog.log("LB write \(url, privacy: .public): failed (token/eval)")
            lastWriteInfo = "eval failed (no token?)"
            return WriteOutcome(ok: false, message: "Couldn't reach Lightning Bolt. Try again in the app.")
        }
        hbLog.log("LB write \(url, privacy: .public): ok=\(r.ok, privacy: .public) status=\(r.status, privacy: .public)")
        lastWriteInfo = "status \(r.status) · \(r.body ?? "")"
        if r.status == 0 || r.status == 401 {
            return WriteOutcome(ok: false, message: "Couldn't reconnect to Lightning Bolt, so nothing was sent. Open My Shifts and pull down to refresh (sign in if asked), then try again.")
        }
        // A 200 can still carry a warning/error meaning LB declined it → real success is HTTP-ok AND no message.
        let msg = Self.lbMessage(from: r.body)
        return WriteOutcome(ok: r.ok && msg == nil, message: r.ok ? msg : (msg ?? "Lightning Bolt rejected it (status \(r.status))."))
    }

    private func postOnce(_ url: String, _ body: String) async -> WriteResult? {
        let js = """
        const auth = window.__lbAuth || '';
        if (!auth) return JSON.stringify({ ok:false, status:0, body:'no-auth' });
        try {
          const r = await fetch(url, { method:'POST', headers:{ 'Authorization': auth, 'Content-Type':'application/json' }, body: body });
          const t = await r.text();
          return JSON.stringify({ ok: r.ok, status: r.status, body: t.slice(0,400) });
        } catch(e) { return JSON.stringify({ ok:false, status:-1, body: String(e) }); }
        """
        guard let json = (try? await webView.callAsyncJavaScript(js, arguments: ["url": url, "body": body], in: nil, contentWorld: .page)) as? String,
              let d = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WriteResult.self, from: d)
    }

    /// Reload the viewer so the SPA re-sends its authed call → a fresh Bearer in window.__lbAuth.
    private func recaptureToken() async -> Bool {
        await load(Self.viewerURL(Self.currentMonthDt()))
        _ = await waitForSlots()
        return await waitForToken()
    }

    /// Split a shift into parts (each `emp_ids` = who keeps that part). `POST /schedule/split`.
    func splitShift(slotID: Int, parts: [(start: String, end: String, empID: Int)], note: String) async -> WriteOutcome {
        let splits = parts.map { ["start_time": $0.start, "end_time": $0.end, "emp_ids": [$0.empID]] as [String: Any] }
        return await lbPost("https://lbapi.lightning-bolt.com/schedule/split",
                            ["slot_id": slotID, "splits": splits, "note": note] as [String: Any])
    }

    /// Offer a shift to ONE person (a pending replace; carries a note; reversible until accepted). `POST /schedule/update`.
    /// `templateID` = the slot's own LB schedule/template (RR is template 6, same as ICU — confirmed working).
    func offerToPerson(slotID: Int, empID: Int, note: String, templateID: Int) async -> WriteOutcome {
        await lbPost("https://lbapi.lightning-bolt.com/schedule/update",
                     [["slot_id": slotID, "emp_id": empID, "note": note, "template_id": templateID, "type": "replace personnel"]])
    }

    /// Offer a shift to everyone eligible (classic swaportunity broadcast; LB carries NO note here). `POST /schedule/preswap`.
    func offerToGroup(slotID: Int, empIDs: [Int]) async -> WriteOutcome {
        await lbPost("https://lbapi.lightning-bolt.com/schedule/preswap",
                     [["slot_id": slotID, "emp_ids": empIDs, "type": "preswap_create"]])
    }

    /// Withdraw/cancel a pending offer. `POST /schedule/update` with "delete swap".
    func cancelOffer(slotID: Int, empID: Int) async -> WriteOutcome {
        await lbPost("https://lbapi.lightning-bolt.com/schedule/update",
                     [["type": "delete swap", "slot_id": slotID, "emp_id": empID, "decision_note": NSNull()]])
    }

    // MARK: - Time-off requests (Matt's ask) — the signed-in user's OWN requests only; never approve/deny.
    // Shapes captured 2026-09-29 by a send-blocked dry-run (see LB-timeoff-requests.md).

    /// One day of a request as LB lists it (`GET /request/range/`). Times are Regina local, no zone.
    struct RawRequest: Decodable {
        let id: Int
        let date: String            // "YYYY-MM-DD"
        let status: String?         // "pending" / approved / denied …
        let kind: String?           // assign_display_name ("Time Off" / "Night Off")
        let note: String?           // message
        let submitted: String?      // timestamp
        let decision: String?       // decision_msg or denial_reason_name
    }
    private struct RequestsResult: Decodable { let ok: Bool; let requests: [RawRequest] }

    /// My requests between two YYYYMMDD dates. nil = the read failed (no token / every call errored) → the
    /// caller keeps its cached list. Tries the whole span in one call, falls back to month-by-month (the LB UI pages by month).
    func fetchMyRequests(startYYYYMMDD: String, endYYYYMMDD: String) async -> [RawRequest]? {
        if !(await waitForToken()) { _ = await recaptureToken() }   // no token → the read would fail and keep a stale list
        guard let json = (try? await webView.callAsyncJavaScript(Self.requestsJS, arguments: ["s": startYYYYMMDD, "e": endYYYYMMDD],
                                                                 in: nil, contentWorld: .page)) as? String,
              let data = json.data(using: .utf8),
              let r = try? JSONDecoder().decode(RequestsResult.self, from: data), r.ok else {
            hbLog.log("requests: unavailable (token/emp not ready or all calls failed)")
            return nil
        }
        hbLog.log("requests: \(r.requests.count, privacy: .public) of mine")
        return r.requests
    }

    private static let requestsJS = """
    const D = window.LbsAppData;
    let emp = '';
    try { emp = (D && D.User && (D.User.emp_id || (D.User.attributes && D.User.attributes.emp_id))) || ''; } catch(e){}
    const auth = window.__lbAuth || '';
    if (!emp || !auth) return JSON.stringify({ ok:false, requests:[] });
    const out = [], seen = {};
    function take(j){
      const arr = Array.isArray(j) ? j : (j.data || []);
      for (let k=0;k<arr.length;k++){ const a = arr[k];
        if (!a || a.request_id == null || seen[a.request_id]) continue;
        if (a.emp_id != null && (''+a.emp_id) !== (''+emp)) continue;          // mine only
        seen[a.request_id] = 1;
        out.push({ id:a.request_id, date:(a.request_date||'').slice(0,10), status:a.status||null,
                   kind:a.assign_display_name||null, note:a.message||null, submitted:a.timestamp||null,
                   decision:a.decision_msg||a.denial_reason_name||null });
      }
    }
    async function get(a,b){
      const url = 'https://lbapi.lightning-bolt.com/request/range/?start_date='+a+'&end_date='+b+'&listed=true&emp_id='+emp;
      try { const r = await fetch(url, { headers:{ Authorization: auth } }); if (!r.ok) return false; take(await r.json()); return true; }
      catch(e){ return false; }
    }
    if (await get(s, e)) return JSON.stringify({ ok:true, requests: out });
    // fallback: month by month (the LB UI's own paging)
    let y = +s.slice(0,4), m = +s.slice(4,6); const ey = +e.slice(0,4), em = +e.slice(4,6);
    let anyOk = false, g = 0;
    while ((y < ey || (y === ey && m <= em)) && g < 36) {
      const mm = ('0'+m).slice(-2), last = ('0'+new Date(Date.UTC(y, m, 0)).getUTCDate()).slice(-2);
      if (await get(''+y+mm+'01', ''+y+mm+last)) anyOk = true;
      m++; if (m>12){ m=1; y++; } g++;
    }
    return JSON.stringify({ ok:anyOk, requests: out });
    """

    /// LB's request type ids (template 6 = Critical Care). "Default" time only — custom times weren't captured.
    enum RequestKind: String, CaseIterable, Codable {
        case timeOff = "Time Off", nightOff = "Night Off"
        var assignID: Int { self == .timeOff ? 20248 : 20251 }
        var structureID: Int { self == .timeOff ? 343 : 346 }
    }

    /// Submit a time-off / night-off request — one element per day, exactly as LB's own UI sends. `POST /request`.
    /// `dates` are "YYYY-MM-DD". Reversible with deleteRequests while pending.
    func submitRequests(kind: RequestKind, dates: [String], note: String, empID: Int) async -> WriteOutcome {
        guard !dates.isEmpty else { return WriteOutcome(ok: false, message: "No dates chosen.") }
        let items: [[String: Any]] = dates.map { d in
            ["type": "new", "emp_id": empID, "date": d + "T00:00:00",
             "assign_id": kind.assignID, "assign_structure_id": kind.structureID, "assign_name": kind.rawValue,
             "template_id": 6, "command_type": 0, "note": note, "start_date": NSNull(), "end_date": NSNull()]
        }
        return await lbPost("https://lbapi.lightning-bolt.com/request", items)
    }

    /// Cancel my own request days (one request_id per day). `POST /request` with type "delete".
    func deleteRequests(ids: [Int]) async -> WriteOutcome {
        guard !ids.isEmpty else { return WriteOutcome(ok: false, message: "Nothing to cancel.") }
        return await lbPost("https://lbapi.lightning-bolt.com/request",
                            ids.map { ["type": "delete", "request_id": $0, "decision_note": NSNull()] as [String: Any] })
    }

    // MARK: - WKWebView helpers

    private func load(_ url: URL) async {
        let older = navDone; navDone = nil; older?()         // a newer load takes over: the earlier wait ends, never hangs
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var done = false
            let finish = { if !done { done = true; c.resume() } }
            navDone = finish
            webView.load(URLRequest(url: url))
            Task { @MainActor in                             // safety net: no page load is waited for longer than 45 s
                try? await Task.sleep(nanoseconds: 45_000_000_000); finish()
            }
        }
    }

    /// Poll until LbsAppData.Slots is populated (the viewer's data load is async), up to ~15s.
    /// Waits for the week's data. Returns as soon as the Slots collection has models (has data) OR is a
    /// stable empty array (the week loaded but nobody's scheduled — e.g. past the roster end). An empty
    /// week resolves in ~2s instead of timing out, so the look-ahead can detect the roster's end quickly.
    private func waitForSlots() async -> Bool {
        let js = "(window.LbsAppData && window.LbsAppData.Slots && Array.isArray(window.LbsAppData.Slots.models)) ? window.LbsAppData.Slots.models.length : -1"
        var emptyStable = 0
        for i in 0..<14 {                                   // up to ~7s (real weeks load in <2s)
            let n = (try? await eval(js)) as? Int ?? -1
            if n > 0 { return true }                        // has shifts
            if n == 0 { emptyStable += 1; if emptyStable >= 2 && i >= 2 { return false } }   // loaded, empty → resolve fast
            else { emptyStable = 0 }                        // -1: not loaded yet, keep waiting
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    /// Poll until the SPA's Bearer has been captured into window.__lbAuth (up to ~3s), so the API reads
    /// (fetchMyShifts / fetchOpenOffers) have a token to use. The viewer's own data load triggers the
    /// capture; this just waits for it to land before we call lbapi.
    private func waitForToken() async -> Bool {
        for _ in 0..<40 {                                   // up to ~10s (a slow LB page was read as "signed out")
            if let t = (try? await eval("window.__lbAuth || ''")) as? String, !t.isEmpty { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    private func eval(_ js: String) async throws -> Any? {
        try await withCheckedThrowingContinuation { c in
            webView.evaluateJavaScript(js) { result, error in
                if let error { c.resume(throwing: error) } else { c.resume(returning: result) }
            }
        }
    }

    /// Runs `js` as an async function body and awaits its returned promise (needed for the paging loop).
    private func evalAsync(_ js: String) async throws -> Any? {
        try await webView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
    }

    // navigation gate
    fileprivate var navDone: (() -> Void)?
}

extension LBWebSource: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in let cb = self.navDone; self.navDone = nil; cb?() }
    }
    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }
    /// A page that fails before anything arrives (no signal, server down) — nobody was told, so the wait never ended.
    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }
    nonisolated private func loadFailed(_ error: Error) {
        let e = error as NSError
        // "cancelled" / "interrupted" = another page took its place; that page's own finish ends the wait.
        if (e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }
        Task { @MainActor in let cb = self.navDone; self.navDone = nil; cb?() }
    }
    /// iOS dropped the hidden page (memory): end any wait and bring the page back so sign-in has something to work with.
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            hbLog.log("web page dropped by iOS")
            let cb = self.navDone; self.navDone = nil; cb?()
            if UIApplication.shared.applicationState == .active { self.loadLogin() }
        }
    }
}

/// Weak hop for the "lbLogin" message (the content controller retains its handler). Only lblite's own page counts.
private final class TypedLoginRelay: NSObject, WKScriptMessageHandler {
    weak var source: LBWebSource?
    init(_ s: LBWebSource) { source = s }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        // lbLogin (typed on the form) may come from lblite or LB's s2 sign-in host; lbLoginOK (LB's own API answer) from lblite only.
        let host = message.frameInfo.securityOrigin.host
        let allowed = message.name == "lbLogin" ? LBWebSource.signInHosts.contains(host) : host == LBWebSource.loginURL.host
        guard message.frameInfo.isMainFrame, allowed,
              let d = message.body as? [String: Any], let u = d["u"] as? String, let p = d["p"] as? String,
              !u.isEmpty, !p.isEmpty else { return }
        let user = u.trimmingCharacters(in: .whitespacesAndNewlines)
        if source?.autoSubmitting == true { return }            // the app's own Keep-me-signed-in fill, not a hand sign-in
        hbLog.log("login seen (\(message.name, privacy: .public)) on \(host, privacy: .public)")   // never the values
        Task { @MainActor [weak source] in source?.onTypedLogin?(user, p) }
    }
}

/// SwiftUI wrapper to show the login web view.
struct LoginWebView: UIViewRepresentable {
    let source: LBWebSource
    func makeUIView(context: Context) -> WKWebView { source.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
