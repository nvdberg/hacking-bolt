import SwiftUI
import UIKit
import UserNotifications
import Network

@main
struct HackingBoltApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(model) }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var openShifts: [OpenShift] = [] { didSet { openVersion &+= 1 } }
    @Published var myShifts: [MyShift] = [] { didSet { mineVersion &+= 1 } }
    /// Offers LB posted to a list that leaves me out (e.g. an admin's split offered to 16 people) — from the shared
    /// poller set. Pool "All" only: kept apart from openShifts so swaps, My posts and the calendar never see them.
    @Published var notOfferedShifts: [OpenShift] = [] { didSet { openVersion &+= 1 } }
    @Published var assignments: [Assignment] = [] { didSet { groupVersion &+= 1 } }   // everyone's shifts (Who's Working)
    @Published var shiftLog: [MyShift] = [] { didSet { mineVersion &+= 1 } }          // durable log: my worked (past) + scheduled (future) shifts
    @Published var groupLog: [Assignment] = [] { didSet { groupVersion &+= 1 } }       // the whole group's history (2022 →), per-device cache
    @Published var swapLog: [SwapEvent] = [] { didSet { swapVersion &+= 1 } }         // owner-only: shifts that changed hands (Shift pickups card)
    /// Bumped on every change to the matching data — views fold these into their memo signatures, so a same-count
    /// edit (one shift swapped for another) still recomputes instead of showing the stale cached result.
    private(set) var openVersion = 0, mineVersion = 0, groupVersion = 0, swapVersion = 0, whoVersion = 0, rosterVersion = 0
    @Published var demoPosts: [MyPost] = []          // sample "My Posts" entries for the no-login preview only
    @Published var recentlyTaken: [RecentTake] = []   // Brian's ask: shifts that left the pool in the last 2 days (+ who took them)
    @Published var pickedUp: [MyPost] = []           // my posted shifts that got picked up (shared backend; all crew)
    @Published var myPostNotes: [Int: String] = [:]  // slot_id → my offer note (labels a pending post as a swap)
    @Published var poolShowMine = false              // a "picked up" push asks the Pool to open on My Posts
    @Published var swapDebug = ""                    // owner-only diagnostic shown when the pickups list is empty
    @Published var groupScanning = false             // the group-history fetch is running (background)
    @Published var roster: [Int: String] = [:] { didSet { rosterVersion &+= 1 } }   // emp_id → display name (colleagues, for the give-away recipient picker)
    @Published var whoByDay: [String: [Assignment]] = [:] { didSet { whoVersion &+= 1 } }   // Who's On / Crew source, grouped (precomputed for scroll perf)
    @Published var whoDays: [String] = []                   // contiguous day list across the full history range
    /// Buddy shifts (a new CCA learning alongside a unit), kept apart from the clinical log so they never count as
    /// worked shifts (stats, swaps, SICU eligibility); Who's On shows them under their unit. buddyLog is the cache.
    @Published var buddyByDay: [String: [Assignment]] = [:] { didSet { whoVersion &+= 1 } }
    var buddyLog: [Assignment] = []
    /// Non-clinical roster entries (time off / vacation / admin) → date → doctorName → the raw LB label.
    /// Powers the Swap Finder's ⚠️ "requested off" flag; built alongside the group history.
    @Published var offByDay: [String: [String: String]] = [:]
    /// Diagnostic: distinct non-clinical roster labels seen (label → count), so we can lock onto the exact
    /// string Lightning Bolt uses for a "requested time off" entry.
    @Published var offRosterLabels: [String: Int] = [:]
    /// emp_id → contact (cell/email) from LB's /personnel, loaded lazily for the Swap Finder "text" action.
    @Published var directory: [Int: Contact] = [:]
    /// Owner-only diagnostic for the Swap Finder (why a search returned what it did).
    @Published var swapFindDebug = ""
    @Published var groupFetchDebug = ""
    var whoData: [Assignment] { groupLog.isEmpty ? assignments : groupLog }  // full history if loaded, else the live window
    private var groupYearsMemo: (version: Int, years: Set<Int>)?
    /// The years present in the group log (Stats year chips) — memoised per data change.
    var groupLogYears: Set<Int> {
        if let m = groupYearsMemo, m.version == groupVersion { return m.years }
        let ys = Set(groupLog.compactMap { Int($0.date.prefix(4)) })
        groupYearsMemo = (groupVersion, ys); return ys
    }
    @Published var userName = ""
    @Published var loggedIn = false
    @Published var loading = false
    @Published var syncing = false            // a harvest is running (first-run shows the setup screen)
    @Published var lastUpdated: Date?
    @Published var showLogin = false          // reveal Lightning Bolt's login web view
    /// Keep me signed in is signing you back in right now — the banner says so instead of asking you to tap.
    @Published var autoSigningIn = false
    /// Face ID was dismissed: don't keep re-asking while the app stays open (asked again next time it opens).
    private var bioDeclined = false
    /// Why the last automatic sign-in didn't work ("rejected" / "missing" / "failed"), nil when it did — shown on
    /// More → Keep me signed in, and "rejected" also on the login screen. Persisted so it survives a relaunch.
    @Published var signInIssue: String? = UserDefaults.standard.string(forKey: AppModel.signInIssueKey) {
        didSet { UserDefaults.standard.set(signInIssue, forKey: Self.signInIssueKey) }
    }
    static let signInIssueKey = "hb_autologin_issue"
    static let lastAutoSignInKey = "hb_autologin_last"
    /// The last few sign-ins and how they went ("<unix time>|<plain words>", newest first; this phone only, never any
    /// name or password) — shown on More → Keep me signed in so a sign-out can be explained instead of guessed at.
    @Published var signInLog: [String] = UserDefaults.standard.stringArray(forKey: AppModel.signInLogKey) ?? []
    static let signInLogKey = "hb_signin_log"
    private func noteSignIn(_ what: String) {
        hbLog.log("sign-in: \(what, privacy: .public)")
        if let last = signInLog.first?.split(separator: "|", maxSplits: 1).last, String(last) == what { signInLog.removeFirst() }   // a repeat: keep just the latest
        signInLog = Array(([String(Int(Date().timeIntervalSince1970)) + "|" + what] + signInLog).prefix(12))
        UserDefaults.standard.set(signInLog, forKey: Self.signInLogKey)
    }
    private var keepOn: Bool {
        UserDefaults.standard.bool(forKey: "hb_faceid_login") || UserDefaults.standard.bool(forKey: "hb_keep_signed_in")
    }
    /// Signed in by hand with a username other than the saved one: ask before saving it (a colleague may be using this phone).
    @Published var offerToSaveLogin: String?
    private var heldLogin: (String, String)?
    func answerSaveLogin(_ yes: Bool) {
        defer { heldLogin = nil; offerToSaveLogin = nil }
        guard yes, let (u, p) = heldLogin else { return }
        saveTyped(u, p)
    }
    private func saveTyped(_ u: String, _ p: String) {
        if let e = LBCreds.save(username: u, password: p, biometric: UserDefaults.standard.bool(forKey: "hb_faceid_login")) {
            noteSignIn("Signed in by hand; the login couldn't be saved. \(e)")
        } else {
            signInIssue = nil
            noteSignIn("Signed in by hand; login saved")
        }
    }
    @Published var isOwner = false            // only Nicolaas (emp 20147) gets the witty-line editor
    @Published var demo = false               // no-login "Explore with sample data" mode (for reviewers / previews)
    @Published var selectedTab = 0            // drives the TabView, so a calendar tap can jump to the Pool
    @Published var poolJumpDate: String?      // when set, the Pool scrolls to the open shift on this date
    @Published var myRequests: [TimeOffRequest] = []   // my time-off / night-off requests (LB /request/range), cached
    /// Pieter's ask: days I've marked busy myself (STARS, a course…) — date → short note. Kept on this phone only
    /// (never sent anywhere); the Pool treats them like a soft clash.
    @Published var busyDays: [String: String] = (UserDefaults.standard.dictionary(forKey: "hb_busy_days") as? [String: String]) ?? [:] {
        didSet { UserDefaults.standard.set(busyDays, forKey: "hb_busy_days") }
    }
    @Published var requestsLoading = false
    /// Owner-only colleague notes (CoverNotes.swift) — cached here, master copy in a private Supabase table.
    @Published var coverNotes: [Supabase.SupaCoverNote] = {
        guard let d = UserDefaults.standard.data(forKey: AppModel.coverNotesKey) else { return [] }
        return (try? JSONDecoder().decode([Supabase.SupaCoverNote].self, from: d)) ?? []
    }() {
        didSet {
            coverNotesVersion &+= 1
            if let d = try? JSONEncoder().encode(coverNotes) { UserDefaults.standard.set(d, forKey: Self.coverNotesKey) }
        }
    }
    @Published var coverNotesStatus: String?
    var coverNotesVersion = 0
    var coverNotesMemo: (key: String, map: [String: Supabase.SupaCoverNote])?

    static let ownerEmpID = "20147"

    let source = LBWebSource()
    private var started = false

    var hasData: Bool { !openShifts.isEmpty || !myShifts.isEmpty }

    // MARK: Connection
    /// No (or too weak a) connection to reach Lightning Bolt: the app keeps showing what it saved, keeps the
    /// session, and updates by itself once LB answers again. Before this, a failed read with no signal looked
    /// like "LB signed you out" — so you were asked to sign in and the app re-read everything like a fresh install.
    @Published var offline = false { didSet { if offline && !oldValue { startOfflineRetry() } } }
    /// While "No connection" shows but the phone has a network, check again every 20 s instead of waiting for the
    /// network to change (on steady Wi-Fi it never does, so the banner stayed up although LB was reachable).
    private var offlineRetry: Task<Void, Never>?
    private func startOfflineRetry() {
        guard offlineRetry == nil, !demo else { return }
        offlineRetry = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.offline else { self.offlineRetry = nil; return }
                if self.pathUp && UIApplication.shared.applicationState == .active { await self.reconnect() }
            }
        }
    }
    /// Signed in by hand while the saved login is marked as refused, and the app couldn't pick up the new one:
    /// ask for it once, so Keep me signed in works again (otherwise it stays off without saying so).
    @Published var askLoginAgain = false
    private var launchCheckPending = true
    private var pathUp = true
    private let pathMonitor = NWPathMonitor()
    private func startNetMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] p in
            let up = p.status == .satisfied
            Task { @MainActor in self?.netChanged(up) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "hb.net"))
    }
    private func netChanged(_ up: Bool) {
        let was = pathUp; pathUp = up
        if !up { offline = true; return }
        if !was || offline { Task { await reconnect() } }
    }
    /// Can we reach LB at all? Any HTTP answer = yes (the network is fine); a timeout / no route = no.
    /// Two tries (HEAD, then GET) — one slow answer used to mean "No connection". A check that was cancelled
    /// (the app moved on) proves nothing, so it doesn't count as offline either.
    static func lbReachable() async -> Bool {
        for method in ["HEAD", "GET"] {
            var r = URLRequest(url: URL(string: "https://lblite.lightning-bolt.com/")!, timeoutInterval: 10)
            r.httpMethod = method
            do { _ = try await URLSession.shared.data(for: r); return true }
            catch let e as URLError where e.code == .cancelled { return true }
            catch is CancellationError { return true }
            catch { if Task.isCancelled { return true } }
        }
        return false
    }
    /// Back online: pick up where we left off — a light refresh if still signed in, else restore the session.
    private var reconnecting = false
    func reconnect() async {
        guard !demo else { offline = false; return }
        guard !reconnecting else { return }                  // one check at a time (a second caller used to clear the banner unchecked)
        reconnecting = true; defer { reconnecting = false }
        let up = await Self.lbReachable()
        if Task.isCancelled { return }                        // the app moved on (e.g. went to the background): proves nothing — keep the banner as it was
        guard up else { offline = true; return }
        offline = false
        hbLog.log("back online")
        if loggedIn {
            let ok = await refreshOpenShifts()
            if !ok || isStale { await refresh() }
        } else {
            lastAutoTry = nil
            source.loadLogin()                                   // an LB session that's still valid shows up here…
            Task { await detectLoginLoop() }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !loggedIn { _ = await autoSignInIfDue() }         // …else Keep me signed in (if on)
        }
    }

    private(set) var userEmp = ""              // the logged-in person's emp_id — the log/stats belong to them

    init() { loadCache(); loadRequestsCache(); loadLog(); loadSwapLog(); rebuildWho(); loadGroupLog() }   // show last-known data + durable logs instantly (big group log decodes off-main)

    /// Runs once when the UI appears: cached data is already on screen; log in + refresh in the background.
    func start() async {
        guard !started else { return }
        started = true
        #if DEBUG
        // Test hook: launch with `-testSignOut` to sign out the normal way (shows LB's sign-in page). Inert in Release.
        if CommandLine.arguments.contains("-testSignOut") { started = false; signOut(); return }
        // Test hook: `-testDropSession` = LB ended the session (cookies gone, saved login kept) → Keep me signed in runs.
        if CommandLine.arguments.contains("-testDropSession") { source.signOut(); try? await Task.sleep(nanoseconds: 1_500_000_000) }
        // Screenshot/preview hook: launch with `-demoShot` (+ optional DEMO_TAB env) to drop straight
        // into sample-data mode on a chosen tab. Inert in Release; the arg is never passed in production.
        if CommandLine.arguments.contains("-demoShot") {
            enterDemo()
            if ProcessInfo.processInfo.environment["DEMO_OWNER"] == "1" { isOwner = true }   // preview the admin-only cards
            if ProcessInfo.processInfo.environment["DEMO_NOTES"] == "1" {                   // preview the owner's colleague notes
                coverNotes = [.init(name: "Sarah Chen", tags: ["locum"], note: nil), .init(name: "Raj", tags: ["retired"], note: nil),
                              .init(name: "James Okafor", tags: ["ed"], note: nil), .init(name: "Tom Wright", tags: ["notstarted"], note: nil),
                              .init(name: "Maria Santos", tags: ["nonights", "hospitalist"], note: "Prefers no nights")]
            }
            if ProcessInfo.processInfo.environment["DEMO_SPLIT"] == "1",                     // preview a split day (Matt's SICU)
               let s = myShifts.first(where: { $0.date > Self.addDays(Self.todayRegina(), 1) }) {
                let mid = s.overnight ? "20:00" : "12:00"
                let a2 = MyShift(date: s.date, unit: s.unit, start: mid, end: s.end, overnight: s.overnight, slotID: (s.slotID ?? 0) + 5, templateID: 6)
                let a1 = MyShift(date: s.date, unit: s.unit, start: s.start, end: mid, overnight: false, slotID: s.slotID, templateID: 6)
                myShifts = (myShifts.filter { $0.id != s.id } + [a1, a2]).sorted { $0.date < $1.date }; shiftLog = myShifts
                groupLog = groupLog.filter { !($0.isMe && $0.date == s.date) } + [a1, a2].map {
                    Assignment(date: $0.date, unit: $0.unit, doc: DemoData.me, start: $0.start, end: $0.end, overnight: $0.overnight, isMe: true) }
                assignments = groupLog; rebuildWho()
            }
            if let t = ProcessInfo.processInfo.environment["DEMO_TAB"], let n = Int(t) { selectedTab = n }
            if let w = ProcessInfo.processInfo.environment["DEMO_WEEK"], let n = Int(w) { UserDefaults.standard.set(n, forKey: "hb_week_start") }
            if ProcessInfo.processInfo.environment["DEMO_BUSY"] == "1", let o = openShifts.first(where: { !$0.conflict }) {
                busyDays = [o.iso: "STARS"]                                 // preview Pieter's busy day
            }
            if ProcessInfo.processInfo.environment["DEMO_RESTFLAG"] == "1", let o = openShifts.first {   // preview a red-flag (post-call) card
                openShifts[0] = OpenShift(id: o.id, iso: o.iso, unit: o.unit, offerer: o.offerer, hoursLabel: o.hoursLabel,
                                          flag: "Post-call · off MICU", conflict: true, acceptURL: URL(string: "https://example.invalid/demo"),
                                          hasDirect: o.hasDirect, isSplit: o.isSplit)
            }
            if ProcessInfo.processInfo.environment["DEMO_TAKEN"] == "1" {    // preview Brian's "Recently taken"
                let t = Self.todayRegina()
                recentlyTaken = [RecentTake(id: 1, iso: ConflictEngine.addDay(ConflictEngine.addDay(t)), unit: .MICU, when: Date().addingTimeInterval(-25 * 60), taker: "Alex Demo"),
                                 RecentTake(id: 2, iso: ConflictEngine.addDay(t), unit: .CCU, when: Date().addingTimeInterval(-3 * 3600), taker: "you"),
                                 RecentTake(id: 3, iso: ConflictEngine.addDay(ConflictEngine.addDay(ConflictEngine.addDay(t))), unit: .PRR, when: Date().addingTimeInterval(-27 * 3600), taker: "Sam Sample")]
            }
            return
        }
        #endif
        source.onTypedLogin = { [weak self] u, p in self?.typedLogin = (u, p) }
        startNetMonitor()
        source.loadLogin()
        await detectLoginLoop()
    }

    /// Poll the hidden web view for a live session; refresh when found. If not signed in and there's no
    /// cached data, reveal the login screen. (With a persisted session this flips to logged-in in ~1–2s.)
    private func detectLoginLoop() async {
        guard !watchingLogin else { return }            // one watcher at a time (a lost session restarts it)
        watchingLogin = true; defer { watchingLogin = false }
        var i = 0
        while !Task.isCancelled {               // keep watching for sign-in as long as the app is open (never give up)
            if demo { return }                  // in sample-data mode there's no session to wait for
            if await source.isLoggedIn() {
                loggedIn = true
                launchCheckPending = false
                if showLogin && typedLogin == nil && keepOn {
                    noteSignIn("Signed in on Lightning Bolt's page; that login wasn't saved")
                    if signInIssue == "rejected" { askLoginAgain = true }
                }
                showLogin = false
                if let i = signInIssue, ["failed", "bio", "blocked"].contains(i) { signInIssue = nil }   // whatever it was, it's over
                commitTypedLogin()                       // signed in by hand → keep the saved login current (before the sign-out flag clears)
                UserDefaults.standard.set(false, forKey: "hb_signed_out")
                await refresh()
                // Preload the per-year API backfills so the full roster + the whole-group data (Who's On, Crew,
                // give-away roster) are ready before those tabs are opened. `refresh()` now harvests only the
                // personal live window, so `loadGroupHistory()` is what populates `groupLog`/`assignments`/roster.
                Task { await loadHistory() }
                Task { await loadGroupHistory() }
                return
            }
            if i == 6 && (!pathUp || offline) {           // no connection: nothing to sign in to — wait for reconnect()
                offline = true
                if !hasData { showLogin = true }          // first run offline: the login page says what's wrong
            } else if i == 6 {                            // ~3s and still not signed in
                if launchCheckPending && keepOn { noteSignIn("Opened the app signed out") }
                launchCheckPending = false
                if await autoSignInIfDue() { return }     // Keep me signed in (opt-in)
                if !hasData { showLogin = true }          // nothing cached and no auto-login → must sign in manually
            }
            if i % 6 == 3, await source.handOverFromS2() { hbLog.log("s2 → handed over to the app") }   // signed in on s2, stuck on its pages
            i += 1
            // Poll fast (0.5s) while auto-restoring a session; once the login screen is up (waiting on the user),
            // back off to 2.5s so we're not evaluating JS in the web view twice a second forever (battery).
            try? await Task.sleep(nanoseconds: (showLogin || i > 20) ? 2_500_000_000 : 500_000_000)   // fast for ~10 s, then easy on the battery
        }
    }

    private var watchingLogin = false
    /// A login typed by hand on LB's page, held until the sign-in is seen to work (see commitTypedLogin).
    private var typedLogin: (String, String)?

    /// Automatic attempts (not a tap on "sign in"): at most one every 2 min, never after an explicit sign-out.
    private var lastAutoTry: Date?
    private func autoSignInIfDue() async -> Bool {
        if UserDefaults.standard.bool(forKey: "hb_signed_out") { return false }
        if let t = lastAutoTry, Date().timeIntervalSince(t) < 120 { return false }
        if signInIssue == "blocked" { return false }         // LB turned it away: only a tap tries again
        lastAutoTry = Date()
        return await autoLoginAndLoad()
    }

    /// Keep me signed in (opt-in, credentials in the device Keychain — see LBCreds), with or without Face ID.
    /// Sends the saved login to LB's sign-in endpoint, waits for the session, loads data. Returns true if signed
    /// in. Once LB has refused the saved password it is never sent again (repeated wrong passwords can lock the
    /// account) until a new one is saved — typed by hand on LB's page, or in More → Keep me signed in.
    func autoLoginAndLoad() async -> Bool {
        guard !demo, !autoSigningIn else { return false }   // one at a time
        let d = UserDefaults.standard
        let wantsBio = d.bool(forKey: "hb_faceid_login")
        let bio = wantsBio && LBCreds.biometricsAvailable
        // After an explicit sign-out (persisted across relaunch), silent "keep me signed in" must not log the previous
        // person back in on a shared phone — only a Face ID match (tapped "Sign in") may.
        let plain = d.bool(forKey: "hb_keep_signed_in") && !d.bool(forKey: "hb_signed_out")
        guard signInIssue != "rejected" else {
            if keepOn { noteSignIn("Not tried: the saved password was refused before — sign in once by hand") }
            return false
        }
        if wantsBio && !bio && !plain {                   // e.g. locked out after too many tries: say so, don't just fall through
            signInIssue = "bio"; noteSignIn("\(LBCreds.biometryName) wasn't available"); return false
        }
        guard bio || plain else { return false }
        autoSigningIn = true; defer { autoSigningIn = false }
        hbLog.log("auto sign-in: start")
        await waitForWebViewIdle()                        // don't navigate under a running refresh
        await source.waitForPage()
        if await source.isLoggedIn() { lastAutoTry = nil; return false }   // a slow page that was signed in after all: the watcher takes it from here
        for _ in 0..<40 where UIApplication.shared.applicationState != .active { try? await Task.sleep(nanoseconds: 250_000_000) }
        guard UIApplication.shared.applicationState == .active else { lastAutoTry = nil; return false }   // not in front: ask when it is
        switch await LBCreds.load(reason: "Sign in to Lightning Bolt with \(LBCreds.biometryName)") {
        case .cancelled(let closed):                      // asked again next time the app opens
            bioDeclined = true
            noteSignIn(closed ? "\(LBCreds.biometryName) was closed" : "\(LBCreds.biometryName) didn't match"); return false
        case .notReady: lastAutoTry = nil; noteSignIn("The phone wasn't ready to ask"); return false
        case .unreadable(let code):                       // keep it saved; the next try reads it again
            signInIssue = "failed"; noteSignIn("The saved login couldn't be read (\(code))"); return false
        case .missing:                                    // new phone / Face ID changed → the toggle must show off
            d.set(false, forKey: "hb_faceid_login"); d.set(false, forKey: "hb_keep_signed_in"); LBCreds.clear()
            signInIssue = "missing"; noteSignIn("No saved login on this phone"); return false
        case .creds(let user, let pass):
            if LBCreds.savedUsername == nil { UserDefaults.standard.set(user, forKey: LBCreds.userKey) }   // saved before 118
            var answer = await source.autoSignIn(username: user, password: pass)
            if case .noAnswer = answer {                  // nothing came back: once more (never after LB has answered)
                if !(await Self.lbReachable()) { offline = true; return false }   // no signal, not a sign-in problem
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await source.waitForPage()
                if !(await source.isLoggedIn()) { answer = await source.autoSignIn(username: user, password: pass) } else { answer = .ok }
            }
            switch answer {
            case .rejected(let why):
                signInIssue = "rejected"; noteSignIn("Lightning Bolt refused the saved password" + Self.lbSaid(why)); showLogin = true; return false
            case .blocked(let why):                       // turned away, reason unknown: not resent until you tap
                signInIssue = "blocked"; noteSignIn("Lightning Bolt turned the sign-in away" + Self.lbSaid(why)); return false
            case .noAnswer:
                if !(await Self.lbReachable()) { offline = true; return false }
                signInIssue = "failed"; noteSignIn("No answer from Lightning Bolt"); return false
            case .failed(let code):
                signInIssue = "failed"; noteSignIn("Lightning Bolt had a problem (\(code))"); return false
            case .ok: break
            }
        }
        for _ in 0..<15 {                                 // wait up to ~15s for the session to show
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if await source.isLoggedIn() {
                noteSignIn("Signed back in automatically")
                loggedIn = true; showLogin = false; signInIssue = nil
                d.set(Date().timeIntervalSince1970, forKey: Self.lastAutoSignInKey)
                d.set(false, forKey: "hb_signed_out")
                await refresh(); Task { await loadHistory() }; Task { await loadGroupHistory() }
                return true
            }
        }
        noteSignIn("Signed in, but Lightning Bolt's page didn't open")
        signInIssue = "failed"
        return false
    }

    /// LB's own explanation, when it gave one (never anything we sent).
    private static func lbSaid(_ m: String) -> String {
        let t = m.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "" : " (it said: \u{201C}\(t.prefix(120))\u{201D})"
    }
    /// The login was saved again from More → Keep me signed in (or the ask after a hand sign-in).
    func loginSavedAgain() { signInIssue = nil; askLoginAgain = false; noteSignIn("Login saved") }

    /// Signed in by hand while Keep me signed in is on: save what was typed, so a password changed on the LB
    /// website (or a refused one) is updated without a trip to settings. Only the same username — a colleague
    /// signing in on this phone never replaces the owner's saved login — and never after an explicit sign-out.
    private func commitTypedLogin() {
        defer { typedLogin = nil }
        guard let (u, p) = typedLogin, !UserDefaults.standard.bool(forKey: "hb_signed_out") else { return }
        guard keepOn else { return }
        if let saved = LBCreds.savedUsername, saved.lowercased() != u.lowercased() {
            noteSignIn("Signed in by hand with another username")
            heldLogin = (u, p); offerToSaveLogin = u          // ask; never replaced without a yes
            return
        }
        saveTyped(u, p)
    }

    /// The session ended while the app was running (a harvest came back with no token): flip to signed-out so
    /// the banner shows, and sign straight back in if Keep me signed in is on.
    private func sessionLost() {
        guard loggedIn, !demo else { return }
        guard pathUp, !offline else { return }                  // no connection ≠ signed out: keep the session
        hbLog.log("session lost — signing back in")
        if keepOn { noteSignIn("Lightning Bolt signed you out") }
        loggedIn = false
        source.loadLogin()
        Task { await detectLoginLoop() }
    }

    /// Tapped "sign in" (or the session expired mid-use): try Face ID auto-login first; else reveal LB's login.
    func signIn() {
        Task {
            if offline { await reconnect(); if offline { return } }
            if autoSigningIn { return }                                 // already on it
            if signInIssue == "rejected" { showLogin = true; return }   // LB refused it → sign in by hand (saves the new one)
            if await autoLoginAndLoad() { return }
            if offline || loggedIn { return }
            showLogin = true
        }
    }

    /// Enter the no-login preview: fill every screen with deterministic sample data and drop straight into
    /// the app. Nothing hits the network (refresh/history all bail while `demo` is set), so the sample data
    /// stays put. Used by App Review (no hospital credentials) and for quick demos.
    func enterDemo() {
        let data = DemoData.build(today: Self.todayRegina())
        demo = true
        userName = DemoData.me
        userEmp = "demo"
        isOwner = false
        shiftLog = data.mine
        myShifts = data.mine
        groupLog = data.group
        assignments = data.group
        buddyLog = DemoData.buddies(today: Self.todayRegina())
        openShifts = data.open
        demoPosts = DemoData.posts(today: Self.todayRegina())        // sample My Posts entries for the preview
        myRequests = DemoData.requests(today: Self.todayRegina())    // sample time-off requests
        roster = DemoData.roster()                                   // the Swap Finder / give-away picker needs a roster
        directory = Dictionary(uniqueKeysWithValues: DemoData.roster().map { ($0.key, Contact(cell: "", email: "")) })
        lastUpdated = Date()
        loggedIn = false
        syncing = false
        showLogin = false
        // Pre-seed the Crew tab with a few colleagues so it's not an empty prompt in the preview.
        if UserDefaults.standard.string(forKey: "hb_selectedDocs")?.isEmpty ?? true {
            UserDefaults.standard.set(DemoData.others.prefix(4).joined(separator: "\n"), forKey: "hb_selectedDocs")
        }
        rebuildWho()
    }

    // MARK: - My Posts (shifts I've put up for pickup / swap)

    /// Every shift I've posted: still-pending offers from the open pool (mine), plus completed ones that
    /// changed hands (from the owner-only history today; the backend poller will feed everyone in Phase 2).
    /// In demo mode it's the deterministic sample set so the whole tab can be previewed without posting.
    var myPosts: [MyPost] {
        if demo { return demoPosts }
        var out: [MyPost] = []
        if let me = Int(userEmp) {
            for o in openShifts where o.offererEmp == me {
                let sid = Int(o.id)
                let note = sid.flatMap { myPostNotes[$0] }
                var isSwap = note?.lowercased().contains("swap") ?? false   // app writes swap notes ("Swap? …")
                var label = note
                // Aimed at one person (e.g. a swap sent on LB itself): their shift offered back to me makes it a swap.
                if let to = o.directedTo {
                    let who = o.pendingName ?? "a colleague"
                    if let back = openShifts.first(where: { $0.offererEmp == to && $0.directedTo == me }) {
                        isSwap = true
                        if label == nil { label = "Swap with \(who) for \(back.unit.rawValue) \(fmt(back.iso, "MMM d")) — waiting for a reply" }
                    } else if label == nil { label = "Offered to \(who) — waiting for a reply" }
                }
                out.append(MyPost(id: "p-\(o.id)", iso: o.iso, unit: o.unit, hoursLabel: o.hoursLabel,
                                  kind: isSwap ? .swap : .giveaway, status: .pending,
                                  counterparty: nil, when: nil, slotID: sid, note: label))
            }
        }
        out.append(contentsOf: pickedUp)              // completed: from the shared backend (works for everyone)
        return out
    }

    /// Refresh the "picked up" list from the shared backend — the poller records every shift that changed
    /// hands, so this works for all crew, not just the owner (whose group-history scan powers the admin card).
    func loadPickups() async {
        await loadRecentlyTaken()
        guard !demo, let me = Int(userEmp) else { return }
        guard let rows = await Supabase.pickups(giverEmp: me) else { return }
        pickedUp = rows.map { r in
            MyPost(id: "u-\(r.slot_id)", iso: r.date ?? "",
                   unit: UnitKey(rawValue: r.unit ?? "") ?? .MICU, hoursLabel: "",
                   kind: (r.kind == "swap") ? .swap : .giveaway, status: .completed,
                   counterparty: r.taker, when: r.picked_up_at)
        }
    }

    /// Shifts that changed hands in the last 48 h (still upcoming) — reassurance that the pool is live.
    func loadRecentlyTaken() async {
        guard !demo else { return }
        let since = Date().addingTimeInterval(-48 * 3600)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "America/Regina")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        guard let rows = await Supabase.recentPickups(sinceLocal: f.string(from: since)) else { return }
        let today = Self.todayRegina(), me = Int(userEmp)
        // A shift I took (in this app OR straight in Lightning Bolt) that isn't on My Shifts yet → keep
        // re-reading my roster until it lands, and keep it out of "Not offered to you" meanwhile.
        if let me {
            for r in rows where r.taker_emp == me && (r.date ?? "") >= today && !pickupLanded(r.slot_id)
                && !requestedPickups.contains(r.slot_id) { markPickupRequested(r.slot_id) }
        }
        var seen = Set<String>()                                  // a Pasqua Rapid+MSU pair → one row
        recentlyTaken = rows.compactMap { r in
            guard let d = r.date, d >= today, let u = UnitKey(rawValue: r.unit ?? ""), let at = r.picked_up_at,
                  let when = f.date(from: String(at.prefix(19))) else { return nil }
            let key = "\(d)|\(u == .MSU || u == .PRR ? "PASQ" : u.rawValue)"
            guard seen.insert(key).inserted else { return nil }
            return RecentTake(id: r.slot_id, iso: d, unit: u, when: when, swap: r.kind == "swap",
                              mine: me != nil && (r.giver_emp == me || r.taker_emp == me),
                              taker: (me != nil && r.taker_emp == me) ? "you" : r.taker)
        }
    }

    /// Load my offer notes so a pending post shows as a swap (with its note) vs a plain give-away.
    func loadMyPostNotes() async {
        guard !demo, let me = Int(userEmp) else { return }
        if let notes = await Supabase.myOfferNotes(byEmp: me) { myPostNotes = notes }
    }

    // Remember who I offered a slot to (local, per-device) so My Posts can cancel it — the open pool doesn't
    // carry the target, and LB's "delete swap" needs it (same emp the give-away flow passes).
    private func rememberOfferTarget(slot: Int, toEmp: Int) {
        var m = (UserDefaults.standard.dictionary(forKey: "hb_offer_targets") as? [String: Int]) ?? [:]
        m[String(slot)] = toEmp
        UserDefaults.standard.set(m, forKey: "hb_offer_targets")
    }
    private func offerTarget(slot: Int) -> Int? {
        (UserDefaults.standard.dictionary(forKey: "hb_offer_targets") as? [String: Int])?[String(slot)]
    }

    /// Cancel one of my pending posts (give-away or swap) — withdraws the LB offer, then refreshes so it clears.
    func cancelPost(_ post: MyPost) async -> Bool {
        guard !demo, let sid = post.slotID else { return false }
        let toEmp = offerTarget(slot: sid) ?? Int(userEmp) ?? 0      // stored target, else owner as a fallback
        let ok = await cancelGiveAway(slotID: sid, toEmp: toEmp)
        if ok { await refreshWhenIdle(); await loadMyPostNotes() }           // slot leaves the pool → entry disappears
        return ok
    }

    /// A shift-alert push was tapped: the alerted shift may be newer than the pool on screen. refreshOpenShifts()
    /// returns at once (without reading) while another refresh is running, so wait (≤20s) for that to finish
    /// first — otherwise the jump ran against the old pool and missed the new shift.
    func refreshPoolForJump() async {
        var tries = 0
        while (loading || groupScanning || poolRefreshing) && tries < 40 { try? await Task.sleep(nanoseconds: 500_000_000); tries += 1 }
        if !(await refreshOpenShifts()) { await refresh() }
    }

    /// refresh() silently no-ops while a pool refresh / group scan holds the web view — after a WRITE we need
    /// the re-read to actually happen, so wait (≤30s) for the web view to go idle first.
    /// A pool read that missed some months (even after a retry): keep what we had for those months instead of
    /// dropping them — a failed December read used to empty December while "Updated" looked fresh.
    private func keepingMissingMonths(_ built: [OpenShift]) -> [OpenShift] {
        let miss = Set(source.offersMissing)
        guard !miss.isEmpty else { return built }
        let have = Set(built.map(\.id)), today = Self.todayRegina()
        return (built + openShifts.filter { miss.contains(String($0.iso.prefix(7))) && !have.contains($0.id) && $0.iso >= today })
            .sorted { $0.iso == $1.iso ? $0.hoursLabel < $1.hoursLabel : $0.iso < $1.iso }
    }

    /// "Updated" moves when the next three months were all read: a far month that keeps failing (past the published
    /// roster) must not keep the app on the heavy path forever, but a missing near month must never look fresh.
    private var offersCompleteEnough: Bool {
        let t = Self.todayRegina()
        guard let y = Int(t.prefix(4)), let m = Int(t.dropFirst(5).prefix(2)) else { return source.offersMissing.isEmpty }
        let near = (0..<3).map { i -> String in let k = (m - 1 + i); return String(format: "%04d-%02d", y + k / 12, k % 12 + 1) }
        return Set(near).isDisjoint(with: source.offersMissing)
    }

    /// Slots Lightning Bolt itself listed as offered BY me (kept ~4 months, this phone only): proof that a swap note
    /// claiming "I offered this" is about a shift I really held, after it has left My Shifts.
    private static let myOffersKey = "hb_my_offered_slots"
    static func myOfferedSlots() -> Set<Int> {
        Set(((UserDefaults.standard.dictionary(forKey: myOffersKey) as? [String: Double]) ?? [:]).keys.compactMap(Int.init))
    }
    private func noteMyOffers() {
        guard let me = Int(userEmp) else { return }
        let mine = openShifts.filter { $0.offererEmp == me }.map(\.id)
        guard !mine.isEmpty else { return }
        var m = (UserDefaults.standard.dictionary(forKey: Self.myOffersKey) as? [String: Double]) ?? [:]
        let now = Date().timeIntervalSince1970, cutoff = now - 120 * 86400
        m = m.filter { $0.value > cutoff }
        for id in mine where m[id] == nil { m[id] = now }
        UserDefaults.standard.set(m, forKey: Self.myOffersKey)
    }

    func refreshWhenIdle() async {
        var tries = 0
        while (loading || groupScanning || poolRefreshing) && tries < 60 { try? await Task.sleep(nanoseconds: 500_000_000); tries += 1 }
        await refresh()
    }

    /// Days with a shift anyone can pick up — the amber calendar marker. My own posts (violet marker instead) and
    /// offers aimed at one person (swaps) aren't "open".
    /// What the Pool lists: shifts open to everyone, plus offers aimed at ME. An offer/swap aimed at one other
    /// person stays private (LB's pending list carries it to every phone); my own aimed offers live in My posts.
    var poolShifts: [OpenShift] {
        let me = Int(userEmp)
        let own = openSlotIDs
        return (openShifts.filter { $0.directedTo == nil || (me != nil && $0.directedTo == me) }
                + notOfferedShifts.filter { !own.contains(Int($0.id) ?? -1) && (me == nil || $0.offererEmp != me) })
            .sorted { $0.iso == $1.iso ? $0.hoursLabel < $1.hoursLabel : $0.iso < $1.iso }
    }

    /// Pull the shared open set and keep whatever my own LB read doesn't carry. A failed read keeps the last list.
    func loadNotOffered() async {
        guard !demo, let rows = await Supabase.openShifts() else { return }
        let own = openSlotIDs, taken = requestedPickups, today = Self.todayRegina()
        var built: [OpenShift] = []
        for r in rows where !own.contains(r.slot_id) && !taken.contains(r.slot_id) {
            guard let u = r.unit, let k = Self.sharedUnitKey(u), let st = r.start_time, let sp = r.stop_time,
                  let h = OpenShiftBuilder.hours(start: st, stop: sp), h.iso >= today else { continue }
            built.append(OpenShift(id: String(r.slot_id), iso: h.iso, unit: k, offerer: r.offerer ?? "—", hoursLabel: h.label,
                                   flag: "Not offered to you", conflict: true, acceptURL: nil, hasDirect: false, isSplit: false,
                                   offererEmp: r.offerer_emp, notOffered: true))
        }
        built.sort { $0.iso == $1.iso ? $0.hoursLabel < $1.hoursLabel : $0.iso < $1.iso }
        if built != notOfferedShifts { notOfferedShifts = built }
    }
    /// The poller stores its short label ("RR", "Pasqua RR", "Pasqua-MSU", "PHICU"…).
    private static func sharedUnitKey(_ u: String) -> UnitKey? {
        if let k = UnitKey(rawValue: u) { return k }
        switch u { case "Pasqua RR", "Pasqua-Rapid": return .PRR; case "Pasqua-MSU": return .MSU; case "PICU": return .PHICU
        default: return Units.key(fromRaw: u) }
    }
    var openForAllDates: Set<String> {
        let me = Int(userEmp)
        return Set(openShifts.filter { $0.directedTo == nil && (me == nil || $0.offererEmp != me) }.map(\.iso))
    }

    /// Days with a shift I've posted that's still waiting for pickup — drives the violet My Shifts marker.
    /// Why I'm not free on a day outside my roster: a day I marked busy, or a pending/approved LB time-off request.
    func busyNote(_ iso: String) -> String? {
        if let n = busyDays[iso] { return n.isEmpty ? "Busy" : n }
        let r = myRequests.first { $0.date == iso && ["pending", "approved"].contains($0.status.lowercased()) }
        return r?.kind
    }
    /// Shown under "For me": no roster clash and not a day I'm busy.
    func isPickable(_ o: OpenShift) -> Bool {
        // Offered to ME by name → always under For me, even when it touches my own shift (e.g. a half-hour at the
        // start of my day): someone chose me, so I must see it. Its flag still shows the clash.
        if let me = Int(userEmp), o.directedTo == me { return true }
        return o.notOffered != true && !o.conflict && busyNote(o.iso) == nil
    }
    /// "Recently taken" under For me: only shifts I could have picked up — a pool give-away (not a swap, not mine)
    /// on a day I'm free (no roster clash at the unit's usual hours, not busy).
    var recentlyTakenForMe: [RecentTake] {
        let schedule = MyScheduleModel(myShifts)
        return recentlyTaken.filter { !$0.swap && !$0.mine && schedule.flag(iso: $0.iso, unit: $0.unit) == nil && busyNote($0.iso) == nil }
    }

    var postedPendingDates: Set<String> { Set(myPosts.filter { $0.status == .pending }.map(\.iso)) }

    /// Whether the Pool's "My posts" segment shows, per the Advanced setting (hb_myposts_mode):
    /// auto = when I have any posts · always = pinned on · pending = only while something's awaiting pickup.
    var showMyPostsTab: Bool {
        switch UserDefaults.standard.string(forKey: "hb_myposts_mode") ?? "auto" {
        case "always":  return true
        case "pending": return myPosts.contains { $0.status == .pending }
        default:        return !myPosts.isEmpty
        }
    }

    /// Sign out of Lightning Bolt and wipe this device's cached data, so the next person to log in gets
    /// their own roster/stats loaded fresh (handy for demos on a shared phone).
    func signOut() {
        source.signOut()
        signInLog = []; UserDefaults.standard.removeObject(forKey: Self.signInLogKey); heldLogin = nil; offerToSaveLogin = nil
        UserDefaults.standard.set(true, forKey: "hb_signed_out")   // …nor on the next launch (cleared by the next real sign-in)
        periodic?.cancel(); periodic = nil
        shiftLog = []; groupLog = []; swapLog = []; myShifts = []; openShifts = []; notOfferedShifts = []; assignments = []
        whoByDay = [:]; whoDays = []; buddyByDay = [:]; buddyLog = []
        roster = [:]; rosterLatest = [:]; directory = [:]; directoryLoadedAt = nil; offByDay = [:]; offRosterLabels = [:]
        pickedUp = []; myPostNotes = [:]; demoPosts = []; swapDebug = ""; swapFindDebug = ""; groupFetchDebug = ""
        UserDefaults.standard.removeObject(forKey: "hb_offer_targets")
        UserDefaults.standard.removeObject(forKey: "hb_selectedDocs")
        userName = ""; userEmp = ""; isOwner = false; demo = false
        historyLoadedAt = nil; groupLoadedAt = nil; lastUpdated = nil; rosterReadAt = nil; awaitingPickup = nil
        myRequests = []; requestsLoadedAt = nil
        coverNotes = []; coverNotesStatus = nil
        try? FileManager.default.removeItem(at: cacheURL)
        try? FileManager.default.removeItem(at: requestsURL)
        try? FileManager.default.removeItem(at: logURL)
        try? FileManager.default.removeItem(at: groupLogURL)
        try? FileManager.default.removeItem(at: swapLogURL)
        loggedIn = false; showLogin = true
        startPeriodic()                          // idle until the next person signs in (it checks loggedIn)
        source.loadLogin()
        Task { await detectLoginLoop() }   // watch for the next sign-in and load their data
    }

    // MARK: - Keeping data current (foreground + periodic)

    private var didFirstActivate = false
    private var periodic: Task<Void, Never>?

    /// Called when the app comes to the foreground. The very first activation is handled by start();
    /// after that, re-scrape when the data is stale so the pool is current whenever you open the app.
    func onForeground() {
        if !didFirstActivate { didFirstActivate = true; startPeriodic(); return }
        if offline && !demo { startOfflineRetry(); Task { await reconnect() } }   // back in front: check again now
        if !loggedIn && !demo && started { Task { _ = await autoSignInIfDue() } }   // signed out while away → back in
        if loggedIn {
            Task {
                await loadRecentlyTaken()                  // a shift I took elsewhere → pickupPending re-reads my roster
                if isStale {
                    // Been away long enough that the ~1h LB token may have expired: proactively re-capture the
                    // session AND refresh the group data (Who's On / Crew / pickups) BEFORE any tab is opened, so
                    // you never land on a stale screen. This is the prevention for the "opened it and nothing showed".
                    await refresh()                        // reloads the web view → fresh token + pool + my shifts
                    // who's-on / crew / shift-pickups, current: while the full history is still within its normal
                    // age, re-read just the next 3 months (a fraction of the ~18 MB two-year read); otherwise re-read it all.
                    var windowOK = false
                    if let t = groupLoadedAt, Date().timeIntervalSince(t) < groupMaxAge { windowOK = await refreshGroupWindow() }
                    if !windowOK { await loadGroupHistory(force: true) }
                } else if rosterStale || awaitingPickup != nil || pickupPending {
                    await refresh()                        // pool is fresh but MY roster isn't (or a pickup is due) → re-read it
                } else {
                    let ok = await refreshOpenShifts()      // recently active: just a light pool refresh
                    if !ok { await refresh() }              // …unless it failed (token expired) → full re-capture
                }
            }
        }
        startPeriodic()
    }
    func onBackground() {
        periodic?.cancel(); periodic = nil
        offlineRetry?.cancel(); offlineRetry = nil
        bioDeclined = false                                // reopened → Face ID may be asked again (the Face ID sheet itself doesn't count as leaving)
    }

    private var isStale: Bool {
        guard let t = lastUpdated else { return true }
        // The light pool fetch on every foreground keeps open shifts current; only escalate to the heavy full
        // harvest (roster + who's on) when the data is genuinely old, so reopening the app stays snappy.
        return Date().timeIntervalSince(t) > 20 * 60   // older than 20 min
    }
    /// `lastUpdated` moves on every light pool refresh, so it can't tell whether MY roster is current — a shift
    /// picked up in LB stayed missing from My Shifts until a restart. Track the last full harvest separately.
    private var rosterReadAt: Date?
    /// Opening My Shifts re-reads my roster if it's more than ~2 min old. Its pull-to-refresh only works from the
    /// very top (January), and the calendar opens on this month, so in practice there was no way to pull.
    func refreshRosterIfOld() async {
        if rosterReadAt.map({ Date().timeIntervalSince($0) > 120 }) ?? true { await refreshWhenIdle() }
    }
    private var rosterStale: Bool { rosterReadAt.map { Date().timeIntervalSince($0) > 15 * 60 } ?? true }
    /// A shift I just took that LB hasn't put on my roster yet (approval lags) → re-read it each tick, ≤20 min.
    private var awaitingPickup: (slot: Int, since: Date)?
    private func pickupLanded(_ slot: Int) -> Bool { myShifts.contains { $0.slotID == slot || $0.slotID2 == slot } }
    /// Shifts I've taken that aren't on my roster yet (the giver still has to confirm in LB — can take hours).
    /// LB stops listing them as open to me at once, but the shared open set still carries them until the poller's
    /// next run, so without this they flashed back into All as "Not offered to you". Kept ≤3 days, per device.
    private static let takenKey = "hb_pickups_requested"
    /// Still waiting on the giver after the quick 20-min follow-up → keep re-reading my roster every ~5 min
    /// (not every 30), so it shows soon after they approve.
    private var pickupPending: Bool {
        !requestedPickups.isEmpty && (rosterReadAt.map { Date().timeIntervalSince($0) > 5 * 60 } ?? true)
    }
    private var requestedPickups: Set<Int> {
        let m = (UserDefaults.standard.dictionary(forKey: Self.takenKey) as? [String: Double]) ?? [:]
        let cutoff = Date().addingTimeInterval(-3 * 86400).timeIntervalSince1970
        return Set(m.filter { $0.value > cutoff }.compactMap { Int($0.key) })
    }
    private func markPickupRequested(_ slot: Int, landed: Bool = false) {
        var m = (UserDefaults.standard.dictionary(forKey: Self.takenKey) as? [String: Double]) ?? [:]
        let cutoff = Date().addingTimeInterval(-3 * 86400).timeIntervalSince1970
        m = m.filter { $0.value > cutoff }
        m[String(slot)] = landed ? nil : Date().timeIntervalSince1970
        UserDefaults.standard.set(m, forKey: Self.takenKey)
    }

    /// While the app is open: a LIGHT pool refresh every 2 min (so newly-posted shifts appear quickly),
    /// and a FULL harvest every ~30 min (roster + who's on) — the light fetch covers the pool between them.
    private func startPeriodic() {
        guard periodic == nil else { return }
        periodic = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2 * 60 * 1_000_000_000)   // 2 min
                if Task.isCancelled { break }
                guard let self else { break }
                if self.loggedIn {
                    let ok = await self.refreshOpenShifts()
                    await self.loadRecentlyTaken()          // also spots a shift I took that My Shifts lacks
                    if let w = self.awaitingPickup, Date().timeIntervalSince(w.since) > 20 * 60 { self.awaitingPickup = nil }
                    // full harvest when my roster is ~30 min old (timed from the last harvest, so reopening the app
                    // doesn't restart the count), right away if the pool fetch failed (recover the expired token),
                    // or while a shift I just took is still missing from My Shifts.
                    let rosterOld = self.rosterReadAt.map { Date().timeIntervalSince($0) > 30 * 60 } ?? true
                    if !ok || rosterOld || self.awaitingPickup != nil || self.pickupPending { await self.refresh() }
                } else if !self.demo && self.started && !self.showLogin && !self.offline && !self.bioDeclined {
                    // Still signed out while the app is open (a try failed, or was skipped as too soon after the
                    // last): Keep me signed in tries again — at most once every 2 min — instead of waiting for the
                    // next time the app is opened. A refused password is never resent (autoLoginAndLoad).
                    _ = await self.autoSignInIfDue()
                }
            }
        }
    }

    /// Runs in its own task: a pull or a tab's `.task` being cancelled mid-read made every wait return at once,
    /// so the read came back empty and looked like "signed out" / "no connection".
    func refresh() async { await Task { await self.refreshNow() }.value }
    private func refreshNow() async {
        guard !demo else { return }                                    // sample-data mode: never overwrite with a live fetch
        guard !loading, !groupScanning, !poolRefreshing else { return }   // don't fight a pool refresh / deep scan for the web view
        guard pathUp else { offline = true; return }                   // no connection: keep what we have, retry on reconnect
        loading = true; syncing = true; defer { loading = false; syncing = false }
        hbLog.log("refresh: begin")
        guard let raw = try? await source.harvest() else {             // one-shot AJAX paging (viewer loaded once, no per-week nav)
            if !(await Self.lbReachable()) { offline = true }
            return
        }
        // don't wipe good cached data if a read came back empty (e.g. session dropped mid-harvest)
        guard !raw.mine.isEmpty || !raw.pending.isEmpty else {
            hbLog.log("refresh: empty — keeping cache")
            if !(await source.hasToken()) {
                // No token: LB signed us out — OR the page never loaded (no / weak signal). Only the first is a sign-out.
                if await Self.lbReachable(), !Task.isCancelled { offline = false; sessionLost() }   // a cancelled check proves nothing
                else { offline = true; hbLog.log("refresh: can't reach LB — offline, keeping session + cache") }
            }
            return
        }
        offline = false
        if !raw.me.isEmpty { userName = raw.me }
        if let e = raw.emp, !e.isEmpty {
            if !userEmp.isEmpty && userEmp != e { shiftLog = []; historyLoadedAt = nil; groupLog = []; buddyLog = []; swapLog = []; groupLoadedAt = nil }   // different person → fresh logs
            userEmp = e
            isOwner = (e == Self.ownerEmpID)
            if isOwner && coverNotes.isEmpty { Task { await loadCoverNotes() } }   // first run: pull the private notes
        }
        let newMine = OpenShiftBuilder.roster(from: raw.mine)
        // harvest's `mine` deterministically covers Jan 1 this year → Dec 31 next year (the fetchMyShifts
        // window). REPLACE that whole window with the fresh result — so a shift you gave away / that was
        // withdrawn disappears — but KEEP everything outside it (past years: historical, never change).
        // Guard on a non-empty read so a transient empty harvest (token not captured yet) never wipes the window.
        if !raw.mine.isEmpty {
            let lo = Self.currentYearStartISO, hi = Self.nextYearEndISO
            myShifts = (myShifts.filter { $0.date < lo || $0.date > hi } + newMine)
                .sorted { $0.date < $1.date }
        }
        mergeFuture(myShifts)                                    // refresh the durable log's present+future (past is kept)
        // Who's On assignments + the colleague roster now come from the group backfill (loadGroupHistory,
        // preloaded after login); harvest no longer scrapes the whole group, so refresh only maintains the
        // personal window here. `assignments` stays as the cached pre-backfill fallback (whoData prefers groupLog).
        if groupLog.isEmpty { rebuildWho() }                     // until the group backfill lands, Who's On uses cached assignments
        let schedule = MyScheduleModel(myShifts)
        // raw.pending is now the COMPLETE open-offer list (schedule/range?only_pending — every unit, whole
        // roster, each already carrying its slot_id), so build the pool straight from it. No stale feed:
        // the dashboard SWAPORTUNITY feed lagged (listing offers already taken) and missed Rapid Response.
        if raw.offersOK != false {                               // a failed offers read keeps the cached pool
            openShifts = keepingMissingMonths(OpenShiftBuilder.build(pending: raw.pending, schedule: schedule, today: Self.todayRegina()))
            noteMyOffers()
        }
        await loadNotOffered()
        if raw.offersOK == true && offersCompleteEnough { lastUpdated = Date() }   // "Updated" = the pool was read (see offersCompleteEnough)
        if !raw.mine.isEmpty { rosterReadAt = Date() }            // a failed roster read mustn't look fresh
        if let w = awaitingPickup, pickupLanded(w.slot) { awaitingPickup = nil }
        for slot in requestedPickups where pickupLanded(slot) { markPickupRequested(slot, landed: true) }
        saveCache()
        enablePush()   // once we know who's logged in, register this device for shift-alert push
        hbLog.log("refresh DONE: open=\(self.openShifts.count, privacy: .public) mine=\(self.myShifts.count, privacy: .public)")
    }

    // MARK: Push registration (Option 2 — new-open-shift alerts)
    private var pushRequested = false
    /// Ask for notification permission (once), register for APNs, and upsert this device to Supabase so the
    /// poller can alert it. Safe to call repeatedly — guards keep it a no-op after the first grant.
    func enablePush() {
        guard !demo, !userEmp.isEmpty else { return }
        PushCenter.shared.onToken = { [weak self] in Task { @MainActor in self?.syncDevice() } }
        if PushCenter.shared.deviceTokenHex != nil { syncDevice() }   // token already in hand → just (re)upsert
        guard !pushRequested else { return }
        pushRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
        }
    }

    /// Upsert this device's APNs token + emp_id into Supabase (keyed on the token). Needs both a token and a
    /// known emp_id; skipped in demo mode.
    private func syncDevice() {
        guard !demo, let token = PushCenter.shared.deviceTokenHex, !userEmp.isEmpty else { return }
        let emp = Int(userEmp)
        Task { _ = await Supabase.registerDevice(empID: emp, token: token) }
    }

    // MARK: Give-away (Option 3) — real schedule mutation, behind an explicit confirm; reversible via cancel.
    /// Colleagues available as give-away recipients (emp_id → name), excluding me, sorted by name.
    private var rosterLatest: [Int: String] = [:]   // emp_id → latest shift date seen → drop former/inactive docs
    private var colleaguesMemo: (key: String, list: [(emp: Int, name: String)])?
    var colleagues: [(emp: Int, name: String)] {
        let mine = Int(userEmp)
        // Active = has a clinical shift THIS YEAR. Former docs (Herman Barnard, Jaco Slabbert…) only have old
        // shifts; the EMPTY vacancy (emp 4) and non-doctors drop out. "Active this year" comes from the cached
        // calendar (whoData, matched by name) — reliable — OR rosterLatest when the live group fetch succeeded.
        let cutoff = Self.currentYearStartISO
        // Scans the whole group log, and views read it per render → memoised on the data it depends on.
        let key = "\(groupVersion)|\(rosterVersion)|\(cutoff)|\(userEmp)|\(coverNotesVersion)|\(isOwner)"
        if let m = colleaguesMemo, m.key == key { return m.list }
        let activeNames = Set(whoData.filter { $0.date >= cutoff }.map { $0.doc })
        let list = roster.filter { $0.key != mine && $0.key != 4 && !$0.value.isEmpty
                               && (activeNames.contains($0.value) || (rosterLatest[$0.key] ?? "") >= cutoff)
                               && !isRetired($0.value) }          // owner's notes: retired / moved → not a pickup/swap option
            .map { (emp: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        colleaguesMemo = (key, list)
        return list
    }
    /// Colleague names + latest shift date from a fetch — pure, so it runs off the main actor with the big parse.
    /// Only people who work a CLINICAL unit — keeps non-physician/other-dept entries out. Track each doc's
    /// latest shift date (for the active filter) and skip LB's "EMPTY" vacancy placeholder (emp 4).
    nonisolated static func rosterEntries(_ slots: [RawSlot]) -> (names: [Int: String], latest: [Int: String]) {
        var names: [Int: String] = [:], latest: [Int: String] = [:]
        for s in slots where Units.key(fromRaw: s.unit ?? "") != nil {
            guard let e = s.emp.flatMap({ Int($0) }), e != 4, let n = s.offerer, !n.isEmpty else { continue }
            names[e] = n
            if let d = s.date, d > (latest[e] ?? "") { latest[e] = d }
        }
        return (names, latest)
    }
    /// Fold a fetch's colleagues into the roster — one publish instead of one per slot.
    private func mergeRoster(_ r: (names: [Int: String], latest: [Int: String])) {
        rosterLatest.merge(r.latest) { max($0, $1) }
        var all = roster; all.merge(r.names) { $1 }
        if all != roster { roster = all }
    }

    // MARK: - Swap Finder (Robin's ask): find who could trade a shift with me

    /// Non-clinical roster entries = a doctor is on the schedule that day but NOT doing clinical work — time
    /// off / vacation / admin. LB shows these right on the roster; we filter them out of the clinical pipelines,
    /// so here we capture them separately (date → name → the raw LB label) to flag "requested off" candidates,
    /// plus a label histogram so we can see exactly what LB calls a time-off entry.
    nonisolated static func offRoster(_ slots: [RawSlot]) -> (off: [String: [String: String]], labels: [String: Int]) {
        var off: [String: [String: String]] = [:]
        var labels: [String: Int] = [:]
        for s in slots {
            guard let raw = s.unit, !raw.isEmpty, Units.key(fromRaw: raw) == nil else { continue }   // non-clinical only
            if Units.isBuddy(raw) { continue }                       // a buddy shift is work, not time off (Who's On shows it)
            guard let name = s.offerer, !name.isEmpty, let d = s.date, !d.isEmpty else { continue }
            if let e = s.emp.flatMap({ Int($0) }), e == 4 { continue }                                // skip EMPTY vacancy
            off[d, default: [:]][name] = raw
            labels[raw, default: 0] += 1
        }
        return (off, labels)
    }

    private var directoryLoadedAt: Date?
    /// Pull the group directory (cell/email per emp) from LB /personnel — lazily, cached a day. Powers the
    /// Swap Finder "text them" action. Best-effort: if the token isn't ready the text buttons just stay disabled.
    func loadDirectory() async {
        guard loggedIn, !demo else { return }
        if let t = directoryLoadedAt, Date().timeIntervalSince(t) < 24 * 3600, !directory.isEmpty { return }
        var people = await source.fetchDirectory()
        if people?.isEmpty ?? true {                    // /personnel came back empty → the ~1h LB token likely expired;
            await refresh()                             // a full refresh reloads the web view + re-captures a fresh token,
            people = await source.fetchDirectory()      // then retry — so the roster self-heals without a manual re-login.
        }
        guard let ppl = people, !ppl.isEmpty else { return }
        var d: [Int: Contact] = [:], names = roster
        for p in ppl { if let e = Int(p.emp) {
            d[e] = Contact(cell: p.cell, email: p.email)
            if !p.name.isEmpty { names[e] = p.name }    // emp→name from /personnel — small + reliable, unlike the
        } }                                             // multi-year group fetch (9 MB/yr) which is too big to load on device
        if names != roster { roster = names }           // one publish, not one per person
        directory = d
        directoryLoadedAt = Date()
    }

    /// Everyone who has worked a SICU shift before `today` (SICU competency). Scanning the whole group log is the
    /// costly part of every Swap Finder / give-away search, so it's memoised on the group data + day.
    private var sicuMemo: (key: String, docs: Set<String>)?
    /// Who's on a buddy shift that day — at work, so not free to take or cover anything.
    func buddyDocs(_ d: String) -> [String] { (buddyByDay[d] ?? []).map(\.doc) }

    func sicuDoctors(before today: String) -> Set<String> {
        let key = "\(groupVersion)|\(today)|\(coverNotesVersion)|\(isOwner)"
        if let m = sicuMemo, m.key == key { return m.docs }
        // Owner's notes: "No longer does SICU" drops someone even though they've done it before.
        let docs = Set(whoData.filter { $0.unit == .SICU && $0.date < today }.map { $0.doc })
            .filter { !(isOwner && coverTags($0).contains(.nosicu)) }
        sicuMemo = (key, docs); return docs
    }

    /// The Swap Finder engine. Given a shift I want to trade away, return every viable swap OPTION — a colleague's
    /// FUTURE shift (today onward) that I could take, where BOTH sides genuinely work:
    ///   • THEY can take my shift: free that day, not pre/post-call, and have worked my shift's unit before
    ///   • I can take THEIR shift: free that day, not pre/post-call, and have worked their unit before
    /// Time off on my date is a soft ⚠️ flag (they could still work), not a hard exclusion.
    func swapOptions(for shift: MyShift) -> [SwapOption] {
        let myDate = shift.date, myUnit = shift.unit
        let today = Self.todayRegina()
        // --- can THEY take my shift? ---
        let postCall = Set((whoByDay[Self.addDays(myDate, -1)] ?? []).filter { $0.overnight }.map { $0.doc })  // 24h call day before → post-call
        let preCall  = Set((whoByDay[Self.addDays(myDate,  1)] ?? []).filter { $0.overnight }.map { $0.doc })  // 24h call day after → pre-call
        // If MY shift is a 24h/night (runs into the next morning), whoever takes it can't already work the next day.
        let takerBusyNextDay = shift.overnight ? Set((whoByDay[Self.addDays(myDate, 1)] ?? []).map { $0.doc }) : Set<String>()
        let offMyDate = offByDay[myDate] ?? [:]
        // Competency ONLY matters for SICU — everyone works the other units. A doctor "does SICU" once they've
        // actually worked a SICU shift before today: self-updating, covers the no-SICU docs (Aivars/Ishaan/Jane/
        // Berto) AND new CCAs who become eligible the day after their first oriented SICU lands — no hardcoded lists.
        let sicuDocs = sicuDoctors(before: today)
        let iDoSICU = sicuDocs.contains(userName)
        // A colleague can take MY shift (rest-wise): not post/pre-call, not already working the next day if mine
        // runs overnight, and SICU competency if mine is SICU. (busyMyDate is handled per-path below.)
        func theyCanTakeMine(_ name: String) -> Bool {
            if postCall.contains(name) || preCall.contains(name) || takerBusyNextDay.contains(name) { return false }
            if myUnit == .SICU && !sicuDocs.contains(name) { return false }
            return true
        }
        // --- what can I take? ---
        let myBusy = Set(myShifts.map { $0.date })                                   // every day I already work (any shift)
        let myNights = Set(myShifts.filter { $0.overnight }.map { $0.date })         // my 24h/20:00-night shifts (run into the next morning)
        // Shifted once up front (instead of two date parses per candidate shift): d is post-call when my night
        // was on d-1 (⇔ d ∈ myNights+1), pre-call when my night is on d+1 (⇔ d ∈ myNights-1), and an overnight on
        // d clashes when I work d+1 (⇔ d ∈ myBusy-1).
        let postCallDays = Set(myNights.map { Self.addDays($0, 1) })
        let preCallDays  = Set(myNights.map { Self.addDays($0, -1) })
        let busyDayBefore = Set(myBusy.map { Self.addDays($0, -1) })
        // Can I take a colleague's shift `a`? Free that day, not post/pre-call, AND — if the shift is a 24h/night
        // that runs into the next morning — I can't already be working the next day at all (Nicolaas's rule).
        func iCanTake(_ a: Assignment) -> Bool {
            let d = a.date
            if myBusy.contains(d) { return false }                                   // I already work that day
            if postCallDays.contains(d) { return false }                             // post-call: my 24h/night the day before runs into d
            if preCallDays.contains(d) { return false }                              // pre-call: my 24h/night the next day
            if a.overnight && busyDayBefore.contains(d) { return false }             // a 24h/night shift runs into d+1 → can't if I work d+1
            return true
        }
        let cols = colleagues                                                        // computed property — build it once
        let empByName = Dictionary(cols.map { ($0.name, $0.emp) }, uniquingKeysWith: { a, _ in a })
        var out: [SwapOption] = []
        func add(_ name: String, _ rs: Assignment, _ status: SwapStatus) {
            guard let emp = empByName[name] else { return }
            out.append(SwapOption(emp: emp, name: name, cell: directory[emp]?.cell, statusOnMyDate: status, returnShift: rs))
        }

        // ── SAME-DAY swaps: colleagues working a DIFFERENT unit on my own shift's date — we trade units for the day.
        // They're already scheduled on myDate (so free/rested there); I just need to be able to take THEIR unit and
        // they need to be able to take MINE. Pasqua Rapid+MSU worked together = one 24h "Pasqua" shift.
        for rs in Self.mergePasqua(whoByDay[myDate] ?? []) where rs.doc != userName && rs.unit != myUnit {
            guard rs.unit != .SICU || iDoSICU else { continue }                       // I can only take SICU if I do SICU
            if myNights.contains(Self.addDays(myDate, -1)) { continue }               // I'm post-call into myDate from a real prior night
            if myNights.contains(Self.addDays(myDate,  1)) { continue }               // pre-call: my night the next day
            if rs.overnight && myBusy.contains(Self.addDays(myDate, 1)) { continue }  // their 24h runs into myDate+1 and I work it
            guard theyCanTakeMine(rs.doc) else { continue }
            add(rs.doc, rs, .free)                                                     // scheduled that day ⇒ clearly available
        }

        // ── DIFFERENT-DAY swaps: I take a colleague's shift on another day (they take mine on myDate).
        let busyMyDate = Set((whoByDay[myDate] ?? []).map { $0.doc } + buddyDocs(myDate))
        let nowHM = Self.reginaHMFmt.string(from: Date())                         // notStarted, hoisted out of the 14k-row loop
        let future = Self.mergePasqua(whoData.filter { $0.date > today || ($0.date == today && $0.start > nowHM) }).filter { iCanTake($0) }
        let byDoc = Dictionary(grouping: future) { $0.doc }
        for c in cols where !busyMyDate.contains(c.name) && theyCanTakeMine(c.name) {
            guard let theirs = byDoc[c.name] else { continue }
            let status: SwapStatus = offMyDate[c.name].map { .off($0) } ?? .free
            for rs in theirs where (rs.unit != .SICU || iDoSICU) { add(c.name, rs, status) }  // I can only take a SICU shift if I do SICU
        }
        swapFindDebug = "whoData \(whoData.count) · cols \(cols.count) · options \(out.count)"
        return out.sorted { $0.returnShift.date < $1.returnShift.date }
    }

    /// Collapse a day's assignments so a Pasqua Rapid Response (day) + Pasqua-MSU (night) worked by the SAME doctor
    /// become ONE 24h "Pasqua" shift (08:00→08:00, overnight) — mirrors the Stats/MonthGrid combo rule. A doctor
    /// doing only one half keeps that half as-is.
    static func mergePasqua(_ asgs: [Assignment]) -> [Assignment] {
        var out: [Assignment] = []
        for (_, g) in Dictionary(grouping: asgs, by: { "\($0.doc)|\($0.date)" }) {
            if let p = g.first(where: { $0.unit == .PRR }), let m = g.first(where: { $0.unit == .MSU }) {
                out.append(Assignment(date: p.date, unit: .PRR, doc: p.doc, start: p.start, end: m.end, overnight: true, isMe: p.isMe,
                                      slotID: p.slotID, slotID2: m.slotID))
                out.append(contentsOf: g.filter { $0.unit != .PRR && $0.unit != .MSU })
            } else {
                out.append(contentsOf: g)
            }
        }
        return out
    }

    /// Offer one of my shifts to a colleague, with a note. Writes the note to LB (its own field) AND to Supabase
    /// (so it shows in the Pool even for LB flows that drop notes). Returns true on success.
    func giveAway(shift: MyShift, toEmp: Int, note: String, reason: String?) async -> LBWebSource.WriteOutcome {
        guard !demo else { return .init(ok: false, message: "Sample data — nothing is posted in the preview.") }
        guard let slot = shift.slotID else { return .init(ok: false, message: "This shift has no id — pull to refresh and retry.") }
        let out = await source.offerToPerson(slotID: slot, empID: toEmp, note: note, templateID: shift.templateID ?? 6)
        if out.ok {
            rememberOfferTarget(slot: slot, toEmp: toEmp)   // so My Posts can cancel it later
            if !note.isEmpty { _ = await Supabase.putOfferNote(slotID: slot, note: note, reason: reason, byEmp: Int(userEmp)) }
        }
        // Pasqua Rapid+MSU trade as one 24h shift → move the second half too.
        if out.ok, let slot2 = shift.slotID2 {
            let out2 = await source.offerToPerson(slotID: slot2, empID: toEmp, note: note, templateID: shift.templateID ?? 6)
            if !out2.ok {
                await refreshWhenIdle()        // the Rapid half IS posted → surface it in My Posts so it can be cancelled
                return .init(ok: false, message: "Only the Rapid half was offered — the MSU half failed (\(out2.message ?? "no reason given")). Cancel the Rapid half from My Posts, then try again.", partial: true)
            }
            rememberOfferTarget(slot: slot2, toEmp: toEmp)
        }
        return out
    }

    // MARK: - Two-way swaps (offer route + pairing tag)
    //
    // LB's own Exchange can't be finished by the person who sends it (their incoming half only offers Cancel —
    // tested live 2026-10-01), so a swap goes as two plain offers, paired through the offer note's `reason`:
    //   "swap:<toEmp>:<slots I get back>"       on the shift I offer them
    //   "swapback:<toEmp>:<slots they took>"    on the shift they send back
    // Sending a swap is the sender's approval of exactly that trade (user-approved 2026-10-01), so the returning
    // half — only it, from that person, while it still matches — is taken for them.

    struct SwapTag: Equatable { let back: Bool; let toEmp: Int; let slots: [Int] }
    static func swapTagString(back: Bool, toEmp: Int, slots: [Int]) -> String {
        "\(back ? "swapback" : "swap"):\(toEmp):" + slots.map(String.init).joined(separator: ",")
    }
    static func parseSwapTag(_ s: String?) -> SwapTag? {
        guard let p = s?.split(separator: ":"), p.count == 3, p[0] == "swap" || p[0] == "swapback",
              let to = Int(p[1]) else { return nil }
        let slots = p[2].split(separator: ",").compactMap { Int($0) }
        return slots.isEmpty ? nil : SwapTag(back: p[0] == "swapback", toEmp: to, slots: slots)
    }

    /// Someone offered me a swap: they give their shift (slot `slot`, still open, or already taken by me) for my `mine`.
    struct IncomingSwap: Identifiable {
        var id: Int { slot }
        let slot: Int, fromEmp: Int, from: String
        let theirsDate: String, theirsUnit: UnitKey
        let mine: MyShift
        let taken: Bool              // I already took theirs (e.g. on the LB website) — mine still has to go back
        let acceptURL: URL?
    }

    /// Swap-tagged offer notes (shared backend) — refreshed with the pool.
    @Published var swapNotes: [Supabase.SupaOfferNote] = []
    func loadSwapNotes() async {
        guard !demo, let rows = await Supabase.swapNotes() else { return }   // failed read → keep what we have
        swapNotes = rows
    }

    // MARK: Accept capture (owner-only) — what Lightning Bolt's own accept page sends, recorded watch-only so the
    // return half of a swap can later be taken through the same call. Never records login/token traffic.
    nonisolated static let acceptCaptureKey = "hb_accept_captures"
    nonisolated static let swapTraceKey = "hb_swap_trace"     // kept apart so a chatty trace can never push out an accept capture
    func recordAcceptCapture(_ line: String, key: String = AppModel.acceptCaptureKey) {
        guard isOwner, !demo else { return }
        var all = UserDefaults.standard.stringArray(forKey: key) ?? []
        all.append("\(ISO8601DateFormatter().string(from: Date())) \(line)")
        UserDefaults.standard.set(Array(all.suffix(80)), forKey: key)
    }

    /// Owner-only swap trace: log LB's full record for my pending offers + swap slots whenever it changes, and
    /// when one leaves the pending list — shows how LB represents offered / accepted / declined.
    private var traceLast: [Int: String] = [:]
    private func traceSwapSlots(_ pending: [RawSlot]) {
        guard isOwner else { return }
        var seen = Set<Int>()
        for s in pending {
            guard let id = s.slot_id, let raw = s.raw else { continue }
            seen.insert(id)
            if traceLast[id] != raw { traceLast[id] = raw; recordAcceptCapture("trace pending \(id) \(raw)", key: Self.swapTraceKey) }
        }
        for id in Array(traceLast.keys) where !seen.contains(id) {
            traceLast[id] = nil; recordAcceptCapture("trace gone \(id) (left the pending list)", key: Self.swapTraceKey)
        }
    }

    // MARK: Swaps I sent that fell through (declined by them, or cancelled) — my shift is still mine.
    struct DeclinedSwap: Identifiable { let slot: Int; let mine: MyShift; let to: String; var id: Int { slot } }
    /// My swap offers seen pending / seen to leave the pool (with the roster re-read since) / dismissed by me.
    @Published private var swapSeenPending = Set(UserDefaults.standard.array(forKey: "hb_swap_seen") as? [Int] ?? [])
    @Published private var swapSettled = Set(UserDefaults.standard.array(forKey: "hb_swap_settled") as? [Int] ?? [])
    @Published private var swapDismissed = Set(UserDefaults.standard.array(forKey: "hb_swap_dismissed") as? [Int] ?? [])
    private func saveSwapSets() {
        UserDefaults.standard.set(Array(swapSeenPending), forKey: "hb_swap_seen")
        UserDefaults.standard.set(Array(swapSettled), forKey: "hb_swap_settled")
        UserDefaults.standard.set(Array(swapDismissed), forKey: "hb_swap_dismissed")
    }
    private var mySwapProposals: [(slot: Int, tag: SwapTag)] {
        guard let me = Int(userEmp) else { return [] }
        return swapNotes.filter { $0.by_emp == me }.compactMap { n in
            Self.parseSwapTag(n.reason).flatMap { $0.back ? nil : (n.slot_id, $0) } }
    }
    var declinedSwaps: [DeclinedSwap] {
        let open = openSlotIDs
        let current = Set(myShifts.flatMap { [$0.slotID, $0.slotID2].compactMap { $0 } })
        return mySwapProposals.compactMap { p in
            guard swapSeenPending.contains(p.slot), swapSettled.contains(p.slot), !swapDismissed.contains(p.slot),
                  !open.contains(p.slot), current.contains(p.slot), !p.tag.slots.contains(where: current.contains),
                  let m = myShifts.first(where: { $0.slotID == p.slot || $0.slotID2 == p.slot }),
                  Self.notStarted(m.date, m.start) else { return nil }
            return DeclinedSwap(slot: p.slot, mine: m, to: roster[p.tag.toEmp] ?? "your colleague")
        }
    }
    func dismissDeclinedSwap(_ slot: Int) { swapDismissed.insert(slot); saveSwapSets() }

    private var mySlotIDs: Set<Int> {
        Set((shiftLog + myShifts).flatMap { [$0.slotID, $0.slotID2].compactMap { $0 } })
    }
    private func myShift(slot: Int) -> MyShift? {
        myShifts.first { $0.slotID == slot } ?? shiftLog.first { $0.slotID == slot }
    }
    private var openSlotIDs: Set<Int> { Set(openShifts.compactMap { Int($0.id) }) }

    /// Swaps offered TO me that still need something from me.
    var incomingSwaps: [IncomingSwap] {
        #if DEBUG
        if demo, ProcessInfo.processInfo.environment["DEMO_OFFER"] == "1", let m = myShifts.first(where: { $0.date >= Self.todayRegina() }),
           let o = openShifts.dropFirst().first {
            return [IncomingSwap(slot: 2, fromEmp: 2, from: o.offerer, theirsDate: o.iso, theirsUnit: o.unit, mine: m, taken: false,
                                 acceptURL: OpenShiftBuilder.acceptURL(slotID: 2))]
        }
        #endif
        guard let me = Int(userEmp) else { return [] }
        let open = openSlotIDs, mine = mySlotIDs
        let sentBack = Set(swapNotes.filter { Self.parseSwapTag($0.reason)?.back == true }.map(\.slot_id))
        var out: [IncomingSwap] = []
        for n in swapNotes {
            guard let tag = Self.parseSwapTag(n.reason), !tag.back, tag.toEmp == me, let from = n.by_emp, from != me,
                  let ret = myShift(slot: tag.slots[0]), let rid = ret.slotID, Self.notStarted(ret.date, ret.start) else { continue }
            let name = roster[from] ?? "A colleague"
            if let o = openShifts.first(where: { Int($0.id) == n.slot_id }), o.offererEmp == from, o.directedTo == me {   // LB says it's offered to ME
                out.append(IncomingSwap(slot: n.slot_id, fromEmp: from, from: name, theirsDate: o.iso, theirsUnit: o.unit,
                                        mine: ret, taken: false, acceptURL: o.acceptURL))
            } else if mine.contains(n.slot_id), !sentBack.contains(rid), !open.contains(rid), let t = myShift(slot: n.slot_id) {
                out.append(IncomingSwap(slot: n.slot_id, fromEmp: from, from: name, theirsDate: t.date, theirsUnit: t.unit,
                                        mine: ret, taken: true, acceptURL: nil))
            }
        }
        return out.sorted { $0.theirsDate < $1.theirsDate }
    }

    /// Return halves of MY swaps: they took my shift and sent theirs back, exactly as I proposed.
    var swapReturnsForMe: [OpenShift] {
        guard let me = Int(userEmp) else { return [] }
        let open = openSlotIDs, mine = mySlotIDs
        let everMine = Set(shiftLog.flatMap { [$0.slotID, $0.slotID2].compactMap { $0 } } + myShifts.flatMap { [$0.slotID, $0.slotID2].compactMap { $0 } })
            .union(Self.myOfferedSlots())                  // a shift I gave away has left both lists — LB showed it as offered by me
        let myProposals = swapNotes.filter { $0.by_emp == me && everMine.contains($0.slot_id) }   // a shift I really held
            .compactMap { n in Self.parseSwapTag(n.reason).map { (n.slot_id, $0) } }
        // The return needs no tag of its own (the colleague may accept and send back on Lightning Bolt itself):
        // it's the shift I asked for, offered by the person I asked, once the shift I gave has left my hands.
        return openShifts.filter { o in
            guard let r = Int(o.id), let giver = o.offererEmp, o.directedTo == me else { return false }   // offered to ME in LB
            return myProposals.contains { (s, t) in
                !t.back && t.toEmp == giver && t.slots.contains(r) && !open.contains(s) && !mine.contains(s)
            }
        }
    }

    /// Offer my shift to a colleague as a two-way swap: their `theirs` comes back to me once they take mine.
    func requestSwap(mine: MyShift, theirs: Assignment, toEmp: Int, note: String) async -> LBWebSource.WriteOutcome {
        guard !demo else { return .init(ok: false, message: "Sample data — nothing is sent in the preview.") }
        guard let t1 = theirs.slotID else { return .init(ok: false, message: "Their shift has no id yet — pull to refresh and retry.") }
        let tag = Self.swapTagString(back: false, toEmp: toEmp, slots: [t1, theirs.slotID2].compactMap { $0 })
        let out = await giveAway(shift: mine, toEmp: toEmp, note: note, reason: tag)
        if out.ok { await loadSwapNotes(); await refreshWhenIdle() }
        return out
    }

    /// My half of a swap someone offered me: send my shift back to them (tagged so their app takes it).
    func sendSwapBack(_ s: IncomingSwap) async -> LBWebSource.WriteOutcome {
        guard !demo else { return .init(ok: false, message: "Sample data — nothing is sent in the preview.") }
        let tag = Self.swapTagString(back: true, toEmp: s.fromEmp, slots: [s.slot])
        let note = "Swap: my \(unitShort(s.mine.unit)) on \(swapPretty(s.mine.date)) for your \(unitShort(s.theirsUnit)) on \(swapPretty(s.theirsDate))."
        let out = await giveAway(shift: s.mine, toEmp: s.fromEmp, note: note, reason: tag)
        if out.ok { await loadSwapNotes(); await refreshWhenIdle() }
        return out
    }

    /// After LB's accept page closes on an incoming swap: if I now hold their shift, send mine back right away
    /// (the "Accept swap" confirmation covered both halves).
    /// The accept page just closed: reconcile the pool, and if that shift left it (I took it, or it was withdrawn)
    /// re-read my roster right away instead of waiting for the ~30-min full harvest.
    func afterAcceptAttempt(url: URL) async {
        let slot = url.absoluteString.components(separatedBy: "swop/").last?.components(separatedBy: "/").first.flatMap(Int.init)
        let wasOpen = slot.map { openSlotIDs.contains($0) } ?? false
        var tries = 0
        while (poolRefreshing || loading || groupScanning) && tries < 60 { try? await Task.sleep(nanoseconds: 500_000_000); tries += 1 }   // a busy app used to skip the read
        let ok = await refreshOpenShifts()
        guard wasOpen, let slot, !(ok && openSlotIDs.contains(slot)) else { return }   // still open → nothing taken
        markPickupRequested(slot)                              // before the re-read, so it can't flash back as "Not offered"
        await refreshWhenIdle()                                // it left the pool → re-read my roster now
        if pickupLanded(slot) { markPickupRequested(slot, landed: true) } else { awaitingPickup = (slot, Date()) }   // LB lags → keep re-reading until it shows
    }

    /// After LB's Deny screen closes: just re-read the pool + swap notes so a declined offer drops off.
    /// (Never treat it like a pickup — the shift leaving the pool doesn't mean it's mine.)
    func afterDeclineAttempt() async {
        var tries = 0
        while (poolRefreshing || loading || groupScanning) && tries < 60 { try? await Task.sleep(nanoseconds: 500_000_000); tries += 1 }   // a busy app used to skip the read
        _ = await refreshOpenShifts()
        await loadSwapNotes()
    }

    /// After LB's own schedule page closes (a swap or an offer to me): either answer is possible there, so never
    /// mark a pickup — re-read the pool, and if the offer left it, re-read my roster so a taken shift shows up.
    func afterScheduleVisit(url: URL) async {
        let slot = url.absoluteString.components(separatedBy: "swop/").last?.components(separatedBy: "/").first.flatMap(Int.init)
        let wasOpen = slot.map { openSlotIDs.contains($0) } ?? false
        var tries = 0
        while (poolRefreshing || loading || groupScanning) && tries < 60 { try? await Task.sleep(nanoseconds: 500_000_000); tries += 1 }   // a busy app used to skip the read
        let ok = await refreshOpenShifts()
        await loadSwapNotes()
        if wasOpen, let slot, ok, !openSlotIDs.contains(slot) { await refreshWhenIdle() }
    }

    func finishIncomingSwap(slot: Int) async -> LBWebSource.WriteOutcome? {
        await refreshWhenIdle(); await loadSwapNotes()
        guard let s = incomingSwaps.first(where: { $0.slot == slot && $0.taken }) else { return nil }
        return await sendSwapBack(s)
    }

    /// Post a shift to the pool for several colleagues (whoever's eligible can grab it). LB carries no note on a
    /// group offer, so the note lives only in Supabase (shown in the Pool).
    func giveAwayToGroup(shift: MyShift, toEmps: [Int], note: String, reason: String?) async -> LBWebSource.WriteOutcome {
        guard !demo else { return .init(ok: false, message: "Sample data — nothing is posted in the preview.") }
        guard let slot = shift.slotID, !toEmps.isEmpty else { return .init(ok: false, message: "No one is free to take this shift.") }
        let out = await source.offerToGroup(slotID: slot, empIDs: toEmps)
        if out.ok {
            rememberOfferTarget(slot: slot, toEmp: toEmps.first ?? -1)   // best-effort target for a My Posts cancel
            if !note.isEmpty { _ = await Supabase.putOfferNote(slotID: slot, note: note, reason: reason, byEmp: Int(userEmp)) }
        }
        // Pasqua Rapid+MSU posted as one 24h shift → post the second half too.
        if out.ok, let slot2 = shift.slotID2 {
            let out2 = await source.offerToGroup(slotID: slot2, empIDs: toEmps)
            if !out2.ok {
                await refreshWhenIdle()
                return .init(ok: false, message: "Only the Rapid half was posted — the MSU half failed (\(out2.message ?? "no reason given")). Cancel the Rapid half from My Posts, then try again.", partial: true)
            }
            rememberOfferTarget(slot: slot2, toEmp: toEmps.first ?? -1)
        }
        return out
    }

    /// yyyy-MM-dd + n days (UTC, date-only) — for building overnight-shift timestamps.
    static func addDays(_ iso: String, _ n: Int) -> String {
        guard let d = utcDayFmt.date(from: iso) else { return iso }
        return utcDayFmt.string(from: utcCal.date(byAdding: .day, value: n, to: d) ?? d)
    }
    // Built once — addDays runs per-colleague per-day in the eligibility / swap engines.
    private static let utcDayFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; f.timeZone = TimeZone(identifier: "UTC"); return f
    }()
    private static let utcCal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()

    /// Give away PART of ANY shift (day or 24h/overnight). LB has no one-step partial give-away, so: split the shift
    /// into segments (all stay MINE), re-harvest to get the give-segment's fresh slot_id, then offer just that
    /// segment. `giveStartISO`/`giveEndISO` = full "yyyy-MM-ddTHH:mm:00" timestamps of the portion to hand off.
    func giveAwayPart(shift: MyShift, giveStartISO: String, giveEndISO: String, toEmp: Int?, everyone: Bool, everyoneEmps: [Int] = [], note: String) async -> LBWebSource.WriteOutcome {
        guard !demo else { return .init(ok: false, message: "Sample data — nothing is posted in the preview.") }
        guard let slot = shift.slotID, let myEmp = Int(userEmp) else { return .init(ok: false, message: "This shift has no id — pull to refresh and retry.") }
        let shiftStartISO = "\(shift.date)T\(shift.start):00"
        let shiftEndISO   = "\(shift.overnight ? Self.addDays(shift.date, 1) : shift.date)T\(shift.end):00"
        guard giveStartISO >= shiftStartISO, giveEndISO <= shiftEndISO, giveStartISO < giveEndISO else {
            return .init(ok: false, message: "Pick a time range inside your shift.")
        }
        var parts: [(start: String, end: String, empID: Int)] = []
        if giveStartISO > shiftStartISO { parts.append((shiftStartISO, giveStartISO, myEmp)) }   // keep the earlier bit
        parts.append((giveStartISO, giveEndISO, myEmp))                                           // the part to give away
        if giveEndISO < shiftEndISO { parts.append((giveEndISO, shiftEndISO, myEmp)) }            // keep the later bit
        let splitOut = await source.splitShift(slotID: slot, parts: parts, note: note)
        guard splitOut.ok else { return .init(ok: false, message: splitOut.message ?? "Couldn't split the shift.") }
        try? await Task.sleep(nanoseconds: 1_500_000_000)                                         // let LB apply the split
        await refreshWhenIdle()                                                                         // re-harvest → new segments get slot_ids
        let gDate = String(giveStartISO.prefix(10)), gStart = String(giveStartISO.dropFirst(11).prefix(5)), gEnd = String(giveEndISO.dropFirst(11).prefix(5))
        guard let part = myShifts.first(where: { ($0.date == gDate || $0.date == shift.date) && $0.start == gStart && $0.end == gEnd && $0.slotID != nil }) else {
            return .init(ok: false, message: "The shift was split, but I couldn't find the new part to offer — give that part away from My Shifts.")
        }
        // "Everyone" = exactly the people the wizard showed as free for these hours (worked out around the shift's own
        // day). Re-working it out for the new part would shift it a day for a part after midnight (Fable review, 126).
        if everyone { return await giveAwayToGroup(shift: part, toEmps: everyoneEmps, note: note, reason: nil) }
        if let emp = toEmp { return await giveAway(shift: part, toEmp: emp, note: note, reason: nil) }
        return .init(ok: false, message: "No recipient chosen.")
    }

    /// Withdraw a pending offer I made (before the colleague accepts).
    func cancelGiveAway(slotID: Int, toEmp: Int) async -> Bool {
        guard !demo else { return false }
        return await source.cancelOffer(slotID: slotID, empID: toEmp).ok
    }

    /// Owner diagnostic: LB's raw status + response body from the last give-away write.
    var lastGiveAwayInfo: String { source.lastWriteInfo }

    // MARK: - Time-off requests (Matt's ask) — my own requests only: list, submit, cancel. Never approve/deny.

    /// Re-read my requests (60 days back → 18 months ahead). A failed read keeps the cached list.
    func loadRequests() async {
        guard !demo, loggedIn, !requestsLoading else { return }
        requestsLoading = true; defer { requestsLoading = false }
        await waitForWebViewIdle()
        let (from, to) = Self.requestWindow()
        guard let raw = await source.fetchMyRequests(startYYYYMMDD: from, endYYYYMMDD: to) else { return }
        myRequests = raw.map { TimeOffRequest(id: $0.id, date: $0.date, status: $0.status ?? "pending", kind: $0.kind ?? "Time Off",
                                              note: $0.note ?? "", submitted: $0.submitted, decision: $0.decision) }
                        .sorted { $0.date < $1.date }
        requestsLoadedAt = Date()
        saveRequests()
    }
    private(set) var requestsLoadedAt: Date?

    /// Wait out live web-view work (a harvest / pool / group read reloads or drives the page), up to ~15s.
    private func waitForWebViewIdle() async {
        var tries = 0
        while (loading || poolRefreshing || groupScanning) && tries < 30 { try? await Task.sleep(nanoseconds: 500_000_000); tries += 1 }
    }

    private static func requestWindow() -> (String, String) {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "America/Regina")!
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = cal; f.timeZone = cal.timeZone
        f.dateFormat = "yyyyMMdd"
        let now = Date()
        return (f.string(from: cal.date(byAdding: .day, value: -60, to: now) ?? now),
                f.string(from: cal.date(byAdding: .month, value: 18, to: now) ?? now))
    }

    /// Submit a request for `dates` (YYYY-MM-DD, one LB element per day). Only for me; re-reads the list after.
    func submitTimeOff(kind: LBWebSource.RequestKind, dates: [String], note: String) async -> LBWebSource.WriteOutcome {
        guard !demo else { return .init(ok: false, message: "Sample data — nothing is sent in the preview.") }
        guard let emp = Int(userEmp) else { return .init(ok: false, message: "Still signing you in — try again in a moment.") }
        let days = Array(Set(dates)).sorted()
        guard !days.isEmpty else { return .init(ok: false, message: "No dates chosen.") }
        guard days.first! >= Self.todayRegina() else { return .init(ok: false, message: "Requests can only be for today or later.") }
        await waitForWebViewIdle()    // a refresh reloading the web view mid-submit left it with no token ("status 0")
        let out = await source.submitRequests(kind: kind, dates: days, note: note, empID: emp)
        await loadRequests()          // show exactly what LB now has (also surfaces a half-applied multi-day submit)
        return out
    }

    /// Cancel my own request days by request_id. Only ids from my own list are ever sent.
    func cancelRequests(ids: [Int]) async -> LBWebSource.WriteOutcome {
        guard !demo else { return .init(ok: false, message: "Sample data — nothing is sent in the preview.") }
        let mine = Set(myRequests.filter(\.isPending).map(\.id))       // my own, still-pending days only
        let send = ids.filter { mine.contains($0) }
        guard !send.isEmpty else { return .init(ok: false, message: "That request isn't in your list — pull to refresh.") }
        await waitForWebViewIdle()
        let out = await source.deleteRequests(ids: send)
        await loadRequests()
        return out
    }

    private var requestsURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("hb_requests.json")
    }
    private func loadRequestsCache() {
        guard let d = try? Data(contentsOf: requestsURL), let r = try? JSONDecoder().decode([TimeOffRequest].self, from: d) else { return }
        myRequests = r
    }
    private func saveRequests() {
        let r = myRequests, url = requestsURL
        Task.detached(priority: .utility) { if let d = try? JSONEncoder().encode(r) { try? d.write(to: url, options: .atomic) } }
    }

    /// Colleagues who can genuinely take `shift` — the SAME rest/competency rules as the Swap engine's "they can
    /// take mine" side (CJ's ask: only surface people who are actually free to pick it up): not already scheduled
    /// that day, not post-call (24h/night the day before), not pre-call (24h/night the day after), not already
    /// working the next day if this shift is a 24h/night, and SICU competency when it's a SICU shift.
    /// A split shift (two of my shifts in the same unit on one day) makes "SICU · Oct 31" ambiguous (Matt) —
    /// return " 08:00–17:00" for the part in question, "" otherwise.
    func splitTimes(_ s: MyShift) -> String {
        myShifts.filter { $0.date == s.date && $0.unit == s.unit }.count > 1 ? " \(s.start)–\(s.end)" : ""
    }

    /// Someone who could take (part of) my shift. `flags` = the rest rules it would break (post-call, on call the
    /// next day, working the next morning, another shift or a buddy shift that day). Rest rules are a red flag the
    /// giver acknowledges, not a block (the owner, 2026-12-07: a colleague post-call / on call the next day wanted to
    /// cover a few hours). Working at the SAME time, or SICU without SICU experience, still leaves them out.
    struct GiveCandidate: Identifiable { let emp: Int; let name: String; let flags: [String]; var id: Int { emp } }

    /// Minute interval for a give-away part given as "yyyy-MM-ddTHH:mm:00" timestamps.
    static func isoWindow(_ a: String, _ b: String) -> MinInterval? {
        guard a.count >= 16, b.count >= 16, a < b else { return nil }
        func m(_ x: String) -> Int { ConflictEngine.ordinal(String(x.prefix(10))) * 1440 + ConflictEngine.toMin(String(x.dropFirst(11).prefix(5))) }
        return MinInterval(s: m(a), e: m(b))
    }

    /// Everyone who could take `shift` (or just `window` of it), with any rest-rule flags. Unflagged first-class
    /// candidates are exactly the old eligible list (the Pool / "Everyone" offer still uses only those).
    func giveCandidates(for shift: MyShift, window w: MinInterval? = nil) -> [GiveCandidate] {
        let d = shift.date
        let win = w ?? ConflictEngine.interval(d, shift.start, shift.end, overnight: shift.overnight)
        let prev = whoByDay[Self.addDays(d, -1)] ?? [], same = whoByDay[d] ?? [], next = whoByDay[Self.addDays(d, 1)] ?? []
        let buddies = Set(buddyDocs(d))
        let intoNextDay = win.e > (ConflictEngine.ordinal(d) + 1) * 1440      // the part runs past midnight
        let sicuDocs = sicuDoctors(before: Self.todayRegina())
        func short(_ u: UnitKey) -> String { Units.info[u]?.short ?? u.rawValue }
        func overlaps(_ a: Assignment) -> Bool {
            let iv = ConflictEngine.interval(a.date, a.start, a.end, overnight: a.overnight); return iv.s < win.e && iv.e > win.s
        }
        var out: [GiveCandidate] = []
        for c in colleagues {
            let theirs = (prev + same + next).filter { $0.doc == c.name }
            if theirs.contains(where: overlaps) { continue }                          // on another shift at the same time
            if shift.unit == .SICU && !sicuDocs.contains(c.name) { continue }         // SICU needs prior SICU experience
            var f: [String] = []
            if let p = prev.first(where: { $0.doc == c.name && $0.overnight }) { f.append("Post-call (\(short(p.unit)) the day before)") }
            for s in same where s.doc == c.name { f.append("Also on \(short(s.unit)) \(s.start)–\(s.end)") }
            if buddies.contains(c.name) { f.append("Buddy shift that day") }
            if let n = next.first(where: { $0.doc == c.name && $0.overnight }) { f.append("On call the next day (\(short(n.unit)))") }
            else if intoNextDay, let n = next.first(where: { $0.doc == c.name }) { f.append("Works the next morning (\(short(n.unit)))") }
            out.append(GiveCandidate(emp: c.emp, name: c.name, flags: f))
        }
        return out
    }

    /// The clean list: free that day and no rest rule broken (the old rule set — used for pool / "Everyone" offers).
    func eligibleColleagues(for shift: MyShift) -> [(emp: Int, name: String)] {
        giveCandidates(for: shift).filter { $0.flags.isEmpty }.map { (emp: $0.emp, name: $0.name) }
    }

    /// A fast, lightweight pool refresh: re-fetch ONLY the open-offer list (one light API call — no full
    /// roster harvest) and rebuild the pool. Runs on foreground / Pool-tab / a short timer so a newly-posted
    /// shift shows up quickly, without the cost of the full harvest.
    private var poolRefreshing = false
    /// Light pool-only refresh. Returns false when the live fetch FAILED (e.g. the ~1h token expired and every
    /// request 401'd) — the caller then triggers a full `refresh()`, which reloads the web view and re-captures a
    /// fresh token. On failure we keep the current pool (never wipe it to empty). Returns true when there's nothing
    /// to recover (busy / not logged in) or the fetch succeeded (even with genuinely zero open shifts).
    @discardableResult
    func refreshOpenShifts() async -> Bool {
        guard !demo, loggedIn, !loading, !groupScanning, !poolRefreshing else { return true }
        guard pathUp else { offline = true; return true }      // offline: nothing to fetch (true = don't escalate)
        poolRefreshing = true; defer { poolRefreshing = false }
        let traceIDs: [Int]? = isOwner ? Array(Set(swapNotes.flatMap { n -> [Int] in
            guard let t = Self.parseSwapTag(n.reason), t.toEmp == Int(userEmp) || n.by_emp == Int(userEmp) else { return [] }
            return [n.slot_id] + t.slots })) : nil
        guard let pending = await source.fetchOpenOffers(trace: traceIDs) else {
            hbLog.log("pool refresh: live fetch failed (token expired?) — keeping pool, will recover via full refresh")
            return false
        }
        // Offers I'm part of (mine, or swaps with me): if one leaves the pool it just changed hands → re-read my
        // roster now instead of waiting for the ~30-min full harvest.
        let me = Int(userEmp)
        let swapSlots = Set(swapNotes.compactMap { n -> Int? in
            guard let t = Self.parseSwapTag(n.reason), t.toEmp == me || n.by_emp == me else { return nil }; return n.slot_id })
        let watched = Set(openShifts.filter { $0.offererEmp == me }.compactMap { Int($0.id) }).union(swapSlots).intersection(openSlotIDs)
        let schedule = MyScheduleModel(myShifts)
        let built = keepingMissingMonths(OpenShiftBuilder.build(pending: pending, schedule: schedule, today: Self.todayRegina()))
        offline = false
        if built != openShifts { openShifts = built; noteMyOffers() }   // unchanged pool (most 2-min ticks) → no Pool/calendar rebuild
        await loadNotOffered()
        if offersCompleteEnough { lastUpdated = Date() }   // a partial read of the coming months doesn't count as "Updated"
        saveCache()
        hbLog.log("pool refresh: \(self.openShifts.count, privacy: .public) open")
        traceSwapSlots(pending)
        // Track my own swap offers: seen pending → later left the pool (settled once the roster is re-read).
        let nowOpen = openSlotIDs, mySwaps = Set(mySwapProposals.map(\.slot))
        let back = mySwaps.intersection(nowOpen)                       // (re)offered → pending again
        if !back.isSubset(of: swapSeenPending) || !back.isDisjoint(with: swapSettled.union(swapDismissed)) {
            swapSeenPending.formUnion(back); swapSettled.subtract(back); swapDismissed.subtract(back); saveSwapSets()
        }
        let left = mySwaps.intersection(swapSeenPending).subtracting(nowOpen).subtracting(swapSettled)
        if !watched.subtracting(nowOpen).isEmpty || !left.isEmpty {
            Task { await refreshWhenIdle(); if !left.isEmpty { swapSettled.formUnion(left); saveSwapSets() } }
        }
        Task { await loadSwapNotes() }
        return true
    }

    // MARK: - Disk cache (so startup shows the previous data immediately)

    // NOTE: new fields must be Optional so older cached snapshots still decode (a non-optional
    // addition makes the whole cache fail to load and bounces the app to the login screen).
    private struct Snapshot: Codable { var open: [OpenShift]; var mine: [MyShift]; var me: String; var updated: Date; var owner: Bool?; var assigns: [Assignment]? }
    private var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("hb_cache.json")
    }
    private func loadCache() {
        guard let d = try? Data(contentsOf: cacheURL), let s = try? JSONDecoder().decode(Snapshot.self, from: d) else { return }
        openShifts = s.open; myShifts = s.mine; userName = s.me; lastUpdated = s.updated; isOwner = s.owner ?? false
        assignments = s.assigns ?? []
    }
    private func saveCache() {
        // Snapshot the values on the main actor, then encode + write off-thread so the recurring 2-min pool
        // refresh never stalls the UI re-encoding the (large) all-doctor `assignments` array.
        let s = Snapshot(open: openShifts, mine: myShifts, me: userName, updated: lastUpdated ?? Date(), owner: isOwner, assigns: assignments)
        let url = cacheURL
        Task.detached(priority: .utility) {
            if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) }
        }
    }

    // MARK: - Durable shift log (the on-file record of shifts the logged-in person has worked / will work)
    //
    // The log accumulates: PAST shifts (date < today) are kept forever — even if Lightning Bolt later
    // stops returning old data — while today + future are refreshed live each harvest, so a shift you give
    // away disappears and one you pick up appears. Stored in Application Support (not the purgeable cache).

    private var historyLoadedAt: Date?
    static let historyStart = "20220101"        // the group's data on Lightning Bolt begins in 2022
    static let firstYear = 2022

    private func logKey(_ s: MyShift) -> String { "\(s.date)|\(s.unit.rawValue)|\(s.start)" }

    /// Refresh the present+future of the log from the live roster; the recorded past is never touched.
    private func mergeFuture(_ fresh: [MyShift]) {
        guard !fresh.isEmpty else { return }
        let today = Self.todayRegina()
        var byKey: [String: MyShift] = [:]
        for s in shiftLog where s.date < today { byKey[logKey(s)] = s }   // keep the past, always
        for s in fresh { byKey[logKey(s)] = s }                           // fresh owns today + future (dynamic)
        shiftLog = byKey.values.sorted { $0.date < $1.date }
        saveLog()
    }

    /// Union freshly-fetched history into the log — the past is authoritative and permanent.
    private func mergePast(_ history: [MyShift]) {
        guard !history.isEmpty else { return }
        var byKey: [String: MyShift] = [:]
        for s in shiftLog  { byKey[logKey(s)] = s }     // everything already on file stays
        for s in history   { byKey[logKey(s)] = s }     // add anything new
        shiftLog = byKey.values.sorted { $0.date < $1.date }
        saveLog()
    }

    /// Backfill the log from 2022 → today (once, then cached). Called lazily when My Stats / My Shifts opens.
    func loadHistory(force: Bool = false) async {
        if !force, let t = historyLoadedAt, Date().timeIntervalSince(t) < 12 * 3600, !shiftLog.isEmpty { return }
        guard loggedIn else { return }
        var tries = 0                                                        // wait out any live web-view work first
        while (loading || poolRefreshing || groupScanning) && tries < 30 { try? await Task.sleep(nanoseconds: 500_000_000); tries += 1 }
        guard !loading, !poolRefreshing, !groupScanning else { return }
        // require a non-empty result before marking it done, so a partial/early fetch keeps retrying next open
        guard let raw = await source.fetchMyShifts(since: Self.historyStart), !raw.isEmpty else { return }
        mergePast(OpenShiftBuilder.roster(from: raw))
        historyLoadedAt = Date()
        saveLog()
    }

    private struct LogSnapshot: Codable { var shifts: [MyShift]; var owner: String; var historyAt: Date?; var startUsed: String? }
    private var logURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("hb_shiftlog.json")
    }
    private func loadLog() {
        guard let d = try? Data(contentsOf: logURL), let s = try? JSONDecoder().decode(LogSnapshot.self, from: d) else { return }
        shiftLog = s.shifts; userEmp = s.owner
        historyLoadedAt = (s.startUsed == Self.historyStart) ? s.historyAt : nil   // start changed → force a re-backfill
    }
    private func saveLog() {
        let s = LogSnapshot(shifts: shiftLog, owner: userEmp, historyAt: historyLoadedAt, startUsed: Self.historyStart)
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: logURL, options: .atomic) }
    }

    // MARK: - Admin group log (owner-only): the whole group's shifts, backfilled ONCE then cumulative.
    // Deep-scanned back to Jan 2025 a single time (in the background), written to file; thereafter each
    // normal refresh just replaces the recent window and the stored past stays put — never re-scanned.

    private var groupLoadedAt: Date?
    /// Who's On / Crew history (all users) rarely changes for past days → cache 12h. But the owner's
    /// Shift-pickups card must stay current as shifts change hands → re-scan hourly for the owner.
    private var groupMaxAge: TimeInterval { isOwner ? 3600 : 12 * 3600 }

    /// Coming back to the app after a while: re-read only the group roster from a week ago to 3 months ahead —
    /// where swaps and pickups actually happen — and splice it into the cached history. The full two-year read
    /// stays on its normal schedule (groupMaxAge). Only lands on a complete, non-empty read; anything else
    /// returns false so the caller falls back to the full read. Never touches entries outside the window.
    func refreshGroupWindow() async -> Bool {
        guard loggedIn, !demo, !groupLog.isEmpty, !roster.isEmpty, !loading, !groupScanning else { return false }
        groupScanning = true; defer { groupScanning = false }
        let today = Self.todayRegina(), lo = Self.addDays(today, -7), hi = Self.addDays(today, 90)
        guard let res = await source.fetchGroupRange(from: lo, to: hi), !res.shifts.isEmpty else {
            groupFetchDebug = "window \(lo)…\(hi) failed → full read"; return false
        }
        let owner = isOwner, myEmp = userEmp, shifts = res.shifts, names = roster
        // A giver with no shift inside the window can't be named from the window alone → use the roster.
        let rawSwaps = res.swaps.map { w -> RawSwap in
            guard (w.fromName ?? "").isEmpty, let n = w.fromEmp.flatMap({ Int($0) }).flatMap({ names[$0] }) else { return w }
            return RawSwap(slot_id: w.slot_id, date: w.date, start: w.start, stop: w.stop, unit: w.unit, toName: w.toName,
                           toEmp: w.toEmp, fromEmp: w.fromEmp, fromName: n, when: w.when, hist: w.hist, hists: w.hists)
        }
        let (asgs, swaps, ros, off, buds) = await Task.detached(priority: .userInitiated) {
            () -> ([Assignment], [SwapEvent], (names: [Int: String], latest: [Int: String]), [String: [String: String]], [Assignment]) in
            let a = OpenShiftBuilder.assignments(from: shifts, myEmp: myEmp).sorted { $0.date < $1.date }
            let r = Self.rosterEntries(shifts)
            let s = owner ? SwapBuilder.build(from: rawSwaps, myEmp: myEmp, names: r.names.merging(names) { a, _ in a }) : []
            return (a, s, r, Self.offRoster(shifts).off, OpenShiftBuilder.buddies(from: shifts, clinical: a, myEmp: myEmp))
        }.value
        guard !asgs.isEmpty else { return false }
        let inWindow: (String) -> Bool = { $0 >= lo && $0 <= hi }
        groupLog = (asgs + groupLog.filter { !inWindow($0.date) }).sorted { $0.date < $1.date }
        buddyLog = (buds + buddyLog.filter { !inWindow($0.date) }).sorted { $0.date < $1.date }
        saveGroupLog()
        mergeRoster(ros)
        var o = offByDay.filter { !inWindow($0.key) }; o.merge(off) { $1 }; offByDay = o
        if owner {
            func key(_ e: SwapEvent) -> String { e.when.isEmpty ? e.date + "T00:00:00" : e.when }   // SwapBuilder's order
            swapLog = (swaps + swapLog.filter { !inWindow($0.date) }).sorted { key($0) > key($1) }
            saveSwapLog()
        }
        groupFetchDebug = "window \(lo)…\(hi) · \(shifts.count) slots"
        rebuildWho()
        return true
    }

    /// Backfill the whole group's history (Jan 2025 → now) via schedule/range with no emp filter — a few
    /// fast API calls. Cached; re-runs only if the log doesn't reach Jan 2025 or it's >12h stale.
    func loadGroupHistory(force: Bool = false) async {
        guard loggedIn else { return }                       // available to everyone — powers Who's On / Crew history
        // Skip the re-fetch only if the roster is fresh AND (for the owner) the swap log is already built —
        // otherwise a returning owner whose swapLog is empty (e.g. first launch after a swap-feature update)
        // would never backfill it.
        let swapsReady = !isOwner || !swapLog.isEmpty
        // roster/offByDay aren't persisted — they only fill from a fetch, so an empty roster always fetches.
        if !force, let t = groupLoadedAt, Date().timeIntervalSince(t) < groupMaxAge, !groupLog.isEmpty, !roster.isEmpty, swapsReady { return }
        // WAIT for any in-flight harvest/refresh to finish rather than bailing — bailing here left the colleague
        // roster empty (build 39 stopped rebuilding it during harvest, so this is now the ONLY thing that fills it).
        var tries = 0
        while (loading || groupScanning) && tries < 60 { try? await Task.sleep(nanoseconds: 500_000_000); tries += 1 }
        guard !groupScanning else { groupFetchDebug = "bail · another group scan running"; return }
        groupScanning = true; defer { groupScanning = false }
        // Past years never change → once they're on file, re-fetch only the live years (current + next, plus last
        // year during January). A missing year (first run / a previous failed read) is always fetched in full.
        func yearsToFetch() -> [Int] {
            let thisY = Int(Self.todayRegina().prefix(4)) ?? 2026
            var haveYears = Set(groupLog.compactMap { Int($0.date.prefix(4)) })
            if isOwner && swapLog.isEmpty { haveYears = [] }       // owner's pickups log is missing → rebuild every year
            let liveFrom = Self.todayRegina().dropFirst(5).hasPrefix("01") ? thisY - 1 : thisY
            return (Self.firstYear...(thisY + 1)).filter { $0 >= liveFrom || !haveYears.contains($0) }
        }
        var years = yearsToFetch()
        var res = await source.fetchGroupShifts(years: years)
        if res == nil || (res?.shifts.isEmpty ?? true) {
            // Fetch came back empty → the ~1h Lightning Bolt token likely expired, leaving Who's On / Crew stuck on
            // stale data (today missing from the range). Re-capture the token and retry once, so it self-heals
            // without a manual sign-out/in (matches loadDirectory).
            groupScanning = false                               // release so refresh() (which guards on it) can run
            await refresh()
            groupScanning = true
            years = yearsToFetch()                              // refresh may have switched user → logs emptied → fetch all
            res = await source.fetchGroupShifts(years: years)
        }
        guard let res, !res.shifts.isEmpty else {
            groupFetchDebug = "fetch failed even after refresh — token not ready?"; return
        }
        let owner = isOwner, myEmp = userEmp, shifts = res.shifts, rawSwaps = res.swaps, names = roster
        // The heavy parse — 31k slots → ~14k assignments (+ owner swap events), the colleague roster and the
        // time-off map — all off the main actor, then published in one go.
        let (asgs, swaps, ros, off, buds) = await Task.detached(priority: .userInitiated) {
            () -> ([Assignment], [SwapEvent], (names: [Int: String], latest: [Int: String]), (off: [String: [String: String]], labels: [String: Int]), [Assignment]) in
            let a = OpenShiftBuilder.assignments(from: shifts, myEmp: myEmp).sorted { $0.date < $1.date }
            let r = Self.rosterEntries(shifts)
            let s = owner ? SwapBuilder.build(from: rawSwaps, myEmp: myEmp, names: r.names.merging(names) { a, _ in a }) : []
            return (a, s, r, Self.offRoster(shifts), OpenShiftBuilder.buddies(from: shifts, clinical: a, myEmp: myEmp))
        }.value
        mergeRoster(ros)                                         // colleagues emp_id → name, for the give-away picker
        offByDay = off.off; offRosterLabels = off.labels         // non-clinical entries (time off) → offByDay + label diagnostic
        groupFetchDebug = "ok · \(res.shifts.count) slots → roster \(roster.count)"
        if !asgs.isEmpty {                                   // fresh full history (2022 → next-year roster) → replace
            // A year that failed to load keeps its cached entries (never wipe good history on a partial read),
            // and the load isn't stamped fresh so the next open retries it.
            // Years not re-fetched this time (settled past years) keep their cached entries too.
            let failed = res.failedYears
            let fetched = Set(years).subtracting(failed)
            let keep: (String) -> Bool = { !fetched.contains(Int($0.prefix(4)) ?? 0) }
            groupLog = (asgs + groupLog.filter { keep($0.date) }).sorted { $0.date < $1.date }
            buddyLog = (buds + buddyLog.filter { keep($0.date) }).sorted { $0.date < $1.date }
            if failed.isEmpty { groupLoadedAt = Date() }
            saveGroupLog()
            if owner {                                       // the Shift-pickups card is owner-only
                swapLog = swaps + swapLog.filter { keep($0.date) }
                swapDebug = "roster changed-hands \(rawSwaps.count) · kept \(swaps.count) · pickups \(swaps.filter { $0.isPickup }.count)"
                saveSwapLog()
            }
            rebuildWho()
        }
    }

    private struct GroupSnapshot: Codable { var assigns: [Assignment]; var owner: String; var loadedAt: Date?; var buddies: [Assignment]? }
    private var groupLogURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("hb_grouplog.json")
    }
    private func loadGroupLog() {
        // ~14k entries → decode off the main thread so launch isn't held up; only lands if nothing fresher arrived.
        let url = groupLogURL
        Task.detached(priority: .userInitiated) {
            guard let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(GroupSnapshot.self, from: d) else { return }
            await MainActor.run {
                guard self.groupLog.isEmpty, self.userEmp.isEmpty || s.owner == self.userEmp else { return }
                self.groupLog = s.assigns
                if self.buddyLog.isEmpty { self.buddyLog = s.buddies ?? [] }
                if self.groupLoadedAt == nil { self.groupLoadedAt = s.loadedAt }
                self.rebuildWho()
            }
        }
    }
    private func saveGroupLog() {
        let s = GroupSnapshot(assigns: groupLog, owner: userEmp, loadedAt: groupLoadedAt, buddies: buddyLog); let url = groupLogURL
        Task.detached(priority: .utility) { if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) } }   // encode 14k off-main
    }

    // v2 (build 98): giver read from LB's history line, not original_emp_id. An older snapshot (v nil) is dropped
    // once so every year rebuilds with the right names — it's derived data, re-read from LB on the next scan.
    private struct SwapSnapshot: Codable { var swaps: [SwapEvent]; var owner: String; var v: Int? = nil }
    private static let swapSnapshotVersion = 3   // 3: SwapEvent.orig
    private var swapLogURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("hb_swaplog.json")
    }
    private func loadSwapLog() {
        guard let d = try? Data(contentsOf: swapLogURL), let s = try? JSONDecoder().decode(SwapSnapshot.self, from: d) else { return }
        guard s.v == Self.swapSnapshotVersion else { return }
        if userEmp.isEmpty || s.owner == userEmp { swapLog = s.swaps }
    }
    private func saveSwapLog() {
        let s = SwapSnapshot(swaps: swapLog, owner: userEmp, v: Self.swapSnapshotVersion); let url = swapLogURL
        Task.detached(priority: .utility) { if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) } }
    }

    /// Recompute the grouped Who's On / Crew data ONCE per data change (not per view render — keeps
    /// scrolling smooth over 4+ years of history).
    private var whoGen = 0
    func rebuildWho() {
        let src = whoData, buds = buddyLog
        whoGen &+= 1; let gen = whoGen
        // Grouping the full history (14k+ assignments) + walking the day range is enough to hitch the UI the moment
        // group data lands — do it off the main actor, then publish the results back.
        Task.detached(priority: .userInitiated) {
            let byDay = Dictionary(grouping: src) { $0.date }
            let buddyByDay = Dictionary(grouping: buds) { $0.date }
            var days: [String] = []
            if let lo = byDay.keys.min(), let hi = byDay.keys.max() {
                // Walk the whole span (2022 → next year's roster is ~2,200 days and grows a year at a time — the
                // old 3,000-day cap would have cut the newest days off around 2030). 40,000 is just a runaway guard.
                var d = lo, g = 0
                while d <= hi && g < 40_000 { days.append(d); let n = nextISODay(d); if n <= d { break }; d = n; g += 1 }
            }
            await MainActor.run {
                guard gen == self.whoGen else { return }     // a newer rebuild started meanwhile → let it publish
                self.whoByDay = byDay; self.whoDays = days; self.buddyByDay = buddyByDay
            }
        }
    }

    // MARK: - helpers
    private static let reginaDayFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian)   // Gregorian year even on a Japanese/Buddhist-calendar phone
        f.dateFormat = "yyyy-MM-dd"; f.timeZone = TimeZone(identifier: "America/Regina"); return f
    }()
    static func todayRegina() -> String { reginaDayFmt.string(from: Date()) }
    private static let reginaHMFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "HH:mm"; f.timeZone = TimeZone(identifier: "America/Regina"); return f
    }()
    /// A shift (Regina date + "HH:MM" start) that hasn't begun yet — today's shift stops being tradeable once it starts.
    static func notStarted(_ date: String, _ start: String) -> Bool {
        let today = todayRegina()
        return date > today || (date == today && start > reginaHMFmt.string(from: Date()))
    }
    // The deterministic window harvest's my-shifts fetch covers (Jan 1 this year → Dec 31 next year) —
    // used by refresh() to replace exactly that span so given-away shifts clear without wiping past years.
    static var currentYearStartISO: String { String(todayRegina().prefix(4)) + "-01-01" }
    static var nextYearEndISO: String { (Int(todayRegina().prefix(4)).map { String($0 + 1) } ?? "9999") + "-12-31" }
    static func weeks(fromToday count: Int) -> [String] {
        var cal = Calendar(identifier: .iso8601); cal.timeZone = TimeZone(identifier: "America/Regina")!
        // Start at the Monday of the week containing the 1st of THIS month, so the current month is complete
        // (Lightning Bolt often doesn't populate the current partial week, and early-month days would be missed).
        let firstOfMonth = cal.date(from: cal.dateComponents([.year, .month], from: Date())) ?? Date()
        let start = cal.date(from: cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: firstOfMonth)) ?? firstOfMonth
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian)   // a Buddhist/Japanese-calendar phone asked LB for year 2569
        f.dateFormat = "yyyyMMdd"; f.timeZone = cal.timeZone
        return (0..<count).compactMap { i in cal.date(byAdding: .day, value: i * 7, to: start).map { f.string(from: $0) } }
    }
}
