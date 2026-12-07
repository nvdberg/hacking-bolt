import SwiftUI
import WebKit

struct PoolView: View {
    @EnvironmentObject var model: AppModel
    private enum PoolTab: Hashable { case all, forMe, mine }
    @State private var tab: PoolTab = .all      // All posted shifts (default) / For me / My posts
    @AppStorage("hb_pool_forme") private var poolForMeDefault = false   // Advanced: open the Pool on "For me"
    @AppStorage("hb_week_start") private var weekStartRaw = 0            // 0 = Sunday, 1 = Monday (mini-calendars)
    private var mondayFirst: Bool { weekStartRaw == 1 }
    @State private var appliedPoolDefault = false
    private var pickable: Int { model.poolShifts.filter(model.isPickable).count }
    private var shownShifts: [OpenShift] { tab == .forMe ? model.poolShifts.filter(model.isPickable) : model.poolShifts }
    private var myPostsPending: Int { model.myPosts.filter { $0.status == .pending }.count }
    // Fall back to "All" if the My-posts segment vanished (posts cleared) while it was selected.
    private var effectiveTab: PoolTab { (tab == .mine && !model.showMyPostsTab) ? .all : tab }

    // Mini-calendar data, precomputed once per data change (was recomputed for every month on every render).
    private struct MonthMap {
        let y: Int, mo: Int
        let fill: [Int: Color], post: [Int: Color], open: Set<Int>
        let today: Int?, fuseStart: Set<Int>, fuseEnd: Set<Int>
    }
    @State private var monthKeys: [String] = []
    @State private var monthMaps: [String: MonthMap] = [:]
    @State private var monthSig = ""
    // The accept sheet lives HERE, not on the row: a pool refresh drops a just-taken shift's row, which used to
    // tear the sheet (and its "no longer available" banner) down mid-read.
    @State private var accepting: AcceptTarget?
    @State private var lastAccept: AcceptTarget?      // remembered past dismissal so an incoming swap can finish
    @State private var swapMsg: String?
    // Full roster (2022 → next-year), same source the My Shifts calendar uses — so future months populate.
    // Falls back to the live window until the durable log has loaded.
    private var mySched: [MyShift] { model.shiftLog.isEmpty ? model.myShifts : model.shiftLog }
    private var poolDataSig: String { "\(model.openVersion)|\(model.mineVersion)|\(AppModel.todayRegina())|\(weekStartRaw)" }
    private func rebuildMonths() {
        guard monthSig != poolDataSig else { return }
        let keys = computeCalMonths()
        monthKeys = keys; monthMaps = computeMonthMaps(keys); monthSig = poolDataSig
    }

    /// Continuous "YYYY-MM" months from the current month through the last month with an open shift.
    private func computeCalMonths() -> [String] {
        let cur = String(AppModel.todayRegina().prefix(7))
        let all = model.poolShifts.map { String($0.iso.prefix(7)) } + mySched.map { String($0.date.prefix(7)) }
        let hi = all.max() ?? cur
        var out: [String] = []
        var (y, m) = ym(min(cur, hi)); let (ey, em) = ym(max(cur, hi)); var guardN = 0
        while (y < ey || (y == ey && m <= em)) && guardN < 24 {
            out.append(String(format: "%04d-%02d", y, m)); m += 1; if m > 12 { m = 1; y += 1 }; guardN += 1
        }
        return out
    }
    private func ym(_ k: String) -> (Int, Int) {
        let p = k.split(separator: "-").compactMap { Int($0) }; return (p.first ?? 2026, p.count > 1 ? p[1] : 1)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let landscape = geo.size.width > geo.size.height
                VStack(spacing: 0) {
                    if model.offline && !model.demo { OfflineBanner() } else if !model.loggedIn && model.hasData { signInBanner }
                    if landscape { landscapeLayout } else { portraitLayout }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Theme.bg.ignoresSafeArea())
            }
            .navigationTitle("Shift Pool")
            .navigationBarTitleDisplayMode(.inline)
            .overlay {
                if model.loading && !model.hasData {
                    ProgressView("Reading your roster…").tint(Theme.accent)
                }
            }
            .onAppear {
                rebuildMonths()
                if !appliedPoolDefault { appliedPoolDefault = true; if poolForMeDefault { tab = .forMe } }
                #if DEBUG
                if ProcessInfo.processInfo.environment["DEMO_POOL"] == "mine" { tab = .mine }   // screenshot hook
                #endif
                if model.poolShowMine { tab = .mine; model.poolShowMine = false }   // cold-launched from a pickup push
            }
            .onChange(of: poolDataSig) { _, _ in rebuildMonths() }
            .sheet(item: $accepting, onDismiss: finishSwapAccept) { AcceptSheet(url: $0.url, decline: $0.decline, iso: $0.iso, hint: $0.hint) }
            .onChange(of: accepting?.id) { _, _ in if let a = accepting { lastAccept = a } }
            .onChange(of: model.poolShowMine) { _, show in if show { tab = .mine; model.poolShowMine = false } }
            .task { await model.loadHistory() }   // backfill the full roster so the mini-calendar shows future months
            .task { await model.loadPickups() }   // My Posts → "picked up" (shared backend)
            .task { await model.loadMyPostNotes() }   // label pending posts as swaps (their notes)
            .task { await model.loadSwapNotes() }     // pair the halves of two-way swaps (Swaps card)
        }
    }

    // Portrait: calendars in a horizontal strip on top, list scrolling below.
    @ViewBuilder private var portraitLayout: some View {
        if !monthKeys.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) { ForEach(monthKeys, id: \.self) { miniMonth($0) } }
                    .padding(.horizontal, 14).padding(.vertical, 10)
            }
            legend
            Divider().overlay(Theme.line)
        }
        shiftList
    }

    // Landscape: calendars in a left panel (scrolls vertically), list on the right — independent scrolls.
    @ViewBuilder private var landscapeLayout: some View {
        HStack(spacing: 0) {
            if !monthKeys.isEmpty {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 12) {
                        ForEach(monthKeys, id: \.self) { miniMonth($0) }
                        legend.padding(.top, 2)
                    }
                    .padding(.vertical, 12).padding(.horizontal, 10)
                }
                .frame(width: 200)
                Divider().overlay(Theme.line)
            }
            shiftList
        }
    }

    @ViewBuilder private func miniMonth(_ key: String) -> some View {
        if let d = monthMaps[key] {
            MiniMonth(year: d.y, month: d.mo, fill: d.fill, post: d.post, open: d.open,
                      todayDay: d.today, fuseStart: d.fuseStart, fuseEnd: d.fuseEnd)
        }
    }

    private var shiftList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    if !model.poolShifts.isEmpty || model.showMyPostsTab {
                        HStack(spacing: 8) {
                            Picker("", selection: $tab) {
                                Text("All \(model.poolShifts.count)").tag(PoolTab.all)
                                Text("For me \(pickable)").tag(PoolTab.forMe)
                                if model.showMyPostsTab {
                                    Text(myPostsPending > 0 ? "My posts \(myPostsPending)" : "My posts").tag(PoolTab.mine)
                                }
                            }
                            .pickerStyle(.segmented)
                            if let t = model.lastUpdated {
                                VStack(alignment: .trailing, spacing: 0) {
                                    Text("Updated").font(.system(size: 9)).foregroundStyle(Theme.muted)
                                    Text(poolUpdatedLabel(t)).font(.caption2).foregroundStyle(Theme.muted)
                                }
                            }
                        }.padding(.horizontal, 2).padding(.bottom, 2)
                    }
                    SwapCards(accepting: $accepting, swapMsg: $swapMsg)
                    #if DEBUG
                    if ProcessInfo.processInfo.environment["DEMO_TAKEN"] == "1" { RecentlyTakenList(items: model.recentlyTaken) }   // screenshot: show it on screen
                    #endif
                    if effectiveTab == .mine {
                        MyPostsList(posts: model.myPosts)
                    } else {
                        ForEach(shownShifts) { s in
                            // Offered to me alone → LB's own schedule page (tap the request there), like a swap.
                            let direct = declineURL(s) != nil
                            OpenShiftCard(shift: s, busy: model.busyNote(s.iso), declineURL: declineURL(s),
                                          onDecline: { accepting = AcceptTarget(url: $0, decline: true, iso: s.iso, hint: requestHint(s, deny: true)) }) {
                                accepting = direct ? AcceptTarget(url: $0, iso: s.iso, hint: requestHint(s, deny: false)) : AcceptTarget(url: $0)
                            }.id(s.id)
                        }
                        if shownShifts.isEmpty && !model.loading {
                            Text(effectiveTab == .forMe ? "Nothing open for you to pick up right now." : "No open shifts right now. 🎉")
                                .foregroundStyle(Theme.muted).padding(.top, 40)
                        }
                        let taken = effectiveTab == .forMe ? model.recentlyTakenForMe : model.recentlyTaken
                        if !taken.isEmpty { RecentlyTakenList(items: taken, forMe: effectiveTab == .forMe).padding(.top, 6) }
                    }
                }
                .padding(14)
            }
            // its own task: SwiftUI can cancel a pull's task mid-way, which made the read look like "no connection";
            // and wait for a busy web view instead of silently doing nothing
            .refreshable { await Task { await model.refreshWhenIdle(); await model.loadRecentlyTaken() }.value }
            .onChange(of: model.poolJumpDate) { _, date in jumpToDate(proxy, date) }
            .onAppear { jumpToDate(proxy, model.poolJumpDate) }
            .modifier(HardBottomEdge())
        }
    }

    /// An incoming swap's accept page just closed: if I now hold their shift, send mine back (the "Accept swap"
    /// confirmation covered both halves).
    /// LB's Deny link for a shift offered to me alone (a trade / direct offer); nil for ordinary pool offers.
    private func declineURL(_ s: OpenShift) -> URL? {
        #if DEBUG
        if model.demo, ProcessInfo.processInfo.environment["DEMO_OFFER"] == "1", s.id == "demo-0" { return OpenShiftBuilder.declineURL(slotID: 1) }
        #endif
        guard s.hasDirect, s.directedTo.map({ String($0) == model.userEmp }) == true, let slot = Int(s.id) else { return nil }
        return OpenShiftBuilder.declineURL(slotID: slot)
    }

    private func requestHint(_ s: OpenShift, deny: Bool) -> String {
        "Tap \(s.offerer)'s \(unitShort(s.unit)) on \(swapPretty(s.iso)) → " + (deny ? "Deny → add a note → Submit" : "Accept → Submit")
    }

    private func finishSwapAccept() {
        guard let slot = lastAccept?.swapSlot else { return }
        lastAccept = nil
        Task {
            swapMsg = "Checking the swap…"
            if let out = await model.finishIncomingSwap(slot: slot) {
                swapMsg = out.ok ? "✅ Swap done on your side — your shift went back to them." : (out.message ?? "Couldn't send your shift back — tap Send it back below.")
            } else { swapMsg = nil }
        }
    }

    // Arriving from a My Shifts calendar tap: show all shifts, then scroll to the open shift on that date.
    private func jumpToDate(_ proxy: ScrollViewProxy, _ date: String?) {
        guard let date else { return }
        tab = .all                                             // ensure it's visible (not filtered out)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if let target = model.poolShifts.first(where: { $0.iso == date }) {
                withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(target.id, anchor: .top) }
            }
            model.poolJumpDate = nil                           // consume the signal
        }
    }

    // Show the time for a same-day update, but include the date when it's older — so a stale snapshot
    // (e.g. last night's) reads as stale instead of looking current.
    private static let updatedTimeF: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()
    private static let updatedDayF: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MMM d, HH:mm"; return f }()
    private func poolUpdatedLabel(_ t: Date) -> String {
        (Calendar.current.isDateInToday(t) ? Self.updatedTimeF : Self.updatedDayF).string(from: t)
    }

    /// Says why you're signed out when the app knows (Keep me signed in).
    private var signInBannerText: String {
        switch model.signInIssue {
        case "rejected": return "Lightning Bolt refused the saved password — tap to sign in"
        case "blocked":  return "Lightning Bolt turned the sign-in away — tap to try again"
        case "failed":   return "Couldn't sign you back in — tap to try again"
        case "bio":      return "\(LBCreds.biometryName) isn't available right now — tap to try again"
        case "missing":  return "No saved login on this phone — tap to sign in"
        default:         return "Showing saved shifts — tap to sign in and update"
        }
    }

    @ViewBuilder private var signInBanner: some View {
        if model.autoSigningIn {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(Theme.accent)
                Text("Signing you back in…").font(.caption.weight(.semibold))
                Spacer()
            }
            .foregroundStyle(Theme.accent).padding(.horizontal, 14).padding(.vertical, 9)
            .background(Theme.accent.opacity(0.10))
        } else {
        Button { model.signIn() } label: {
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                Text(signInBannerText).font(.caption.weight(.semibold)).multilineTextAlignment(.leading)
                Spacer()
            }
            .foregroundStyle(Theme.accent).padding(.horizontal, 14).padding(.vertical, 9)
            .background(Theme.accent.opacity(0.10))
        }
        }
    }

    /// The units actually present in the current data — keeps the key short and relevant.
    private var legendUnits: [UnitKey] {
        var seen = Set<UnitKey>(); var out: [UnitKey] = []
        for u in mySched.map(\.unit) + model.poolShifts.map(\.unit) where seen.insert(u).inserted { out.append(u) }
        return out.sorted { $0.rawValue < $1.rawValue }
    }

    private var legend: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 70), spacing: 10)], alignment: .leading, spacing: 4) {
            ForEach(legendUnits, id: \.self) { u in
                if let i = Units.info[u] {
                    HStack(spacing: 4) {
                        Circle().fill(i.color).frame(width: 7, height: 7)
                        Text(i.short).font(.system(size: 9.5)).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                }
            }
            HStack(spacing: 4) {                                     // the open-shift marker used on the calendars
                Circle().strokeBorder(Theme.available, lineWidth: 1.5).frame(width: 7, height: 7)
                Text("Open").font(.system(size: 9.5)).foregroundStyle(Theme.muted)
            }
            if !model.postedPendingDates.isEmpty {                   // a shift I've posted, still waiting (My Shifts marker)
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(Theme.posted).frame(width: 7, height: 7)
                    Text("Posted").font(.system(size: 9.5)).foregroundStyle(Theme.muted)
                }
            }
        }
        .padding(.horizontal, 14).padding(.top, 5).padding(.bottom, 3)
    }

    /// Every mini-calendar's marks in ONE pass over the roster (it used to re-walk the whole 2022 → roster,
    /// with a date parse per overnight shift, once for every month shown).
    private func computeMonthMaps(_ keys: [String]) -> [String: MonthMap] {
        let wanted = Set(keys)
        var fill: [String: [Int: Color]] = [:], post: [String: [Int: Color]] = [:], open: [String: Set<Int>] = [:]
        var fuseStart: [String: Set<Int>] = [:], fuseEnd: [String: Set<Int>] = [:]
        func day(_ iso: String) -> Int? { Int(iso.suffix(2)) }
        for s in mySched {
            let k = String(s.date.prefix(7)), c = Units.info[s.unit]?.color
            if wanted.contains(k), let d = day(s.date), let c { fill[k, default: [:]][d] = c }
            guard s.overnight else { continue }
            let nd = ConflictEngine.addDay(s.date), nk = String(nd.prefix(7))
            if wanted.contains(nk), let d = day(nd), let c { post[nk, default: [:]][d] = c }
            // fuse the on-call day into its post-call next day, unless the call is the last column of a week row
            if wanted.contains(k), nk == k, let cd = day(s.date), let nday = day(nd) {
                let wd = isoWeekday0(s.date) ?? 0
                let wcol = mondayFirst ? (wd + 6) % 7 : wd
                if wcol < 6 { fuseStart[k, default: []].insert(cd); fuseEnd[k, default: []].insert(nday) }
            }
        }
        for iso in model.openForAllDates {
            let k = String(iso.prefix(7))
            if wanted.contains(k), let d = day(iso) { open[k, default: []].insert(d) }
        }
        let todayIso = AppModel.todayRegina()
        var maps: [String: MonthMap] = [:]
        for key in keys {
            let (y, mo) = ym(key)
            maps[key] = MonthMap(y: y, mo: mo, fill: fill[key] ?? [:], post: post[key] ?? [:], open: open[key] ?? [],
                                 today: todayIso.hasPrefix(key) ? day(todayIso) : nil,
                                 fuseStart: fuseStart[key] ?? [], fuseEnd: fuseEnd[key] ?? [])
        }
        return maps
    }
}

struct AcceptTarget: Identifiable {
    let id = UUID(); let url: URL; var swapSlot: Int? = nil; var decline = false
    var iso: String? = nil      // set → open LB's own schedule on that day (swaps / offers to me) instead of the swop link
    var hint: String? = nil     // what to tap there
}

/// Two-way swaps that need me: offers to swap with me, my half still to send back, and returns of my own swaps.
struct SwapCards: View {
    @EnvironmentObject var model: AppModel
    @Binding var accepting: AcceptTarget?
    @Binding var swapMsg: String?
    @State private var confirm: AppModel.IncomingSwap?
    @State private var confirmDecline: AppModel.IncomingSwap?
    @State private var busy = false
    var body: some View {
        let incoming = model.incomingSwaps, returns = model.swapReturnsForMe, declined = model.declinedSwaps
        if !incoming.isEmpty || !returns.isEmpty || !declined.isEmpty || swapMsg != nil {
            VStack(alignment: .leading, spacing: 10) {
                Label("Swaps", systemImage: "arrow.left.arrow.right").font(.subheadline.weight(.semibold))
                ForEach(returns) { o in
                    card(title: "\(o.offerer) sent their \(unitShort(o.unit)) on \(swapPretty(o.iso)) back",
                         detail: "The return half of your swap. Take it to finish.",
                         button: "Take it") {
                        if let u = o.acceptURL {
                            accepting = AcceptTarget(url: u, iso: o.iso, hint: "Tap \(o.offerer)'s \(unitShort(o.unit)) on \(swapPretty(o.iso)) → Accept → Submit")
                        }
                    }
                }
                ForEach(incoming) { s in
                    if s.taken {
                        card(title: "You took \(s.from)'s \(unitShort(s.theirsUnit)) on \(swapPretty(s.theirsDate))",
                             detail: "Your \(unitShort(s.mine.unit)) on \(swapPretty(s.mine.date)) still has to go back to finish the swap.",
                             button: "Send it back") { sendBack(s) }
                    } else {
                        card(title: "\(s.from) wants to swap",
                             detail: "You take their \(unitShort(s.theirsUnit)) on \(swapPretty(s.theirsDate)); your \(unitShort(s.mine.unit)) on \(swapPretty(s.mine.date)) goes to them.",
                             button: "Accept swap", secondary: ("Decline", { confirmDecline = s })) { confirm = s }
                    }
                }
                ForEach(declined) { d in
                    card(title: "Swap with \(d.to) didn't go through",
                         detail: "It was declined or cancelled. Your \(unitShort(d.mine.unit)) on \(swapPretty(d.mine.date)) is still yours.",
                         button: "OK") { model.dismissDeclinedSwap(d.slot) }
                }
                if let swapMsg { Text(swapMsg).font(.caption).foregroundStyle(Theme.muted) }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .confirmationDialog("Accept this swap?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                                titleVisibility: .visible, presenting: confirm) { s in
                Button("Accept swap") {
                    if let u = s.acceptURL {
                        accepting = AcceptTarget(url: u, swapSlot: s.slot, iso: s.theirsDate,
                                                 hint: "Tap \(s.from)'s \(unitShort(s.theirsUnit)) on \(swapPretty(s.theirsDate)) → Accept → Submit")
                    }
                }
                Button("Not now", role: .cancel) {}
            } message: { s in
                Text("Lightning Bolt opens on your schedule — tap \(s.from)'s \(unitShort(s.theirsUnit)) on \(swapPretty(s.theirsDate)), then Accept and Submit. Once it's yours, Working-Bolt sends your \(unitShort(s.mine.unit)) on \(swapPretty(s.mine.date)) back to \(s.from).")
            }
            .confirmationDialog("Decline this swap?", isPresented: Binding(get: { confirmDecline != nil }, set: { if !$0 { confirmDecline = nil } }),
                                titleVisibility: .visible, presenting: confirmDecline) { s in
                Button("Decline", role: .destructive) {
                    if let u = OpenShiftBuilder.declineURL(slotID: s.slot) {
                        accepting = AcceptTarget(url: u, decline: true, iso: s.theirsDate,
                                                 hint: "Tap \(s.from)'s \(unitShort(s.theirsUnit)) on \(swapPretty(s.theirsDate)) → Deny → add a note → Submit")
                    }
                }
                Button("Not now", role: .cancel) {}
            } message: { s in
                Text("Lightning Bolt opens on your schedule — tap \(s.from)'s \(unitShort(s.theirsUnit)) on \(swapPretty(s.theirsDate)), then Deny. Add a note for \(s.from) if you like, then tap Submit there — nothing is declined until you do.")
            }
        }
    }
    private func card(title: String, detail: String, button: String, secondary: (String, () -> Void)? = nil,
                      action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 6) {
                Button(button, action: action).buttonStyle(.borderedProminent).controlSize(.small).disabled(busy)
                if let secondary {
                    Button(secondary.0, role: .destructive, action: secondary.1).buttonStyle(.bordered).controlSize(.small).disabled(busy)
                }
            }
        }
    }
    private func sendBack(_ s: AppModel.IncomingSwap) {
        busy = true
        Task {
            let out = await model.sendSwapBack(s)
            busy = false
            swapMsg = out.ok ? "✅ Sent your \(unitShort(s.mine.unit)) on \(swapPretty(s.mine.date)) back to \(s.from)." : (out.message ?? "Couldn't send it — pull to refresh and try again.")
        }
    }
}

struct OpenShiftCard: View {
    let shift: OpenShift
    var busy: String? = nil                           // a day I marked busy / asked off — still takeable, with a reminder
    var declineURL: URL? = nil                        // offered to me alone (a trade / direct offer) → LB's Deny screen
    var onDecline: (URL) -> Void = { _ in }
    var onAccept: (URL) -> Void = { _ in }
    @State private var showConfirm = false            // guard against an accidental tap opening the accept flow
    @State private var showNotOffered = false
    private var info: UnitInfo { Units.info[shift.unit] ?? UnitInfo(short: shift.unit.rawValue, full: "", color: .gray) }
    private var free: Bool { !shift.conflict }
    /// Only a rest rule in the way (post-call / pre-call, not on another shift at the same time) → still takeable
    /// after a red-flag heads-up (the owner, 2026-12-07). "You're on …" (a real overlap) stays untappable.
    private var restOnly: Bool { shift.conflict && (shift.flag.hasPrefix("Post-call") || shift.flag.hasPrefix("Pre-call")) }

    // Cached formatters (allocating a DateFormatter per card render was ~12 allocs/card while scrolling the pool).
    private static let isoF: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian); f.dateFormat = "yyyy-MM-dd"; f.timeZone = TimeZone(identifier: "UTC"); return f }()
    private static let dowF: DateFormatter = { let f = DateFormatter(); f.dateFormat = "EEE"; f.timeZone = TimeZone(identifier: "UTC"); return f }()
    private static let dayF: DateFormatter = { let f = DateFormatter(); f.dateFormat = "d";   f.timeZone = TimeZone(identifier: "UTC"); return f }()
    private static let monF: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MMM"; f.timeZone = TimeZone(identifier: "UTC"); return f }()

    // date parts for the card's date column
    private var dateParts: (dow: String, day: String, mon: String) {
        guard let d = Self.isoF.date(from: shift.iso) else { return ("", "", "") }
        return (Self.dowF.string(from: d), Self.dayF.string(from: d), Self.monF.string(from: d))
    }

    var body: some View {
        let parts = dateParts               // compute once (body reads dow/day/mon)
        return HStack(spacing: 0) {
            Rectangle().fill(info.color).frame(width: 5)
            VStack(spacing: 0) {                      // date column
                Text(parts.dow).font(.caption2).foregroundStyle(Theme.muted)
                Text(parts.day).font(.title3.weight(.heavy)).foregroundStyle(free ? info.color : Theme.muted)
                Text(parts.mon.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.muted)
            }
            .frame(width: 46).padding(.leading, 8)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(info.short).font(.caption2).bold()
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(info.color.opacity(0.16)).foregroundStyle(info.color).clipShape(Capsule())
                    Text(info.full).font(.subheadline.bold()).foregroundStyle(Theme.ink)
                    if shift.isSplit {
                        Text("SPLIT").font(.system(size: 9, weight: .heavy))
                            .foregroundStyle(Theme.muted).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.line).clipShape(Capsule())
                    }
                }
                Text(shift.hoursLabel).font(.caption).foregroundStyle(Theme.muted)
                Text("Offered by \(shift.offerer)").font(.caption).foregroundStyle(Theme.muted)
            }
            .padding(.vertical, 12).padding(.leading, 12)
            Spacer(minLength: 8)
            Group {
                if free, let b = busy {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("You're busy").font(.caption.bold())
                        Text(b).font(.caption2).lineLimit(1)
                    }
                    .foregroundStyle(Theme.muted)
                } else if free {
                    HStack(spacing: 3) { Text("Available"); Image(systemName: "arrow.up.forward") }
                        .font(.caption.bold()).foregroundStyle(Theme.available)
                } else if restOnly {
                    Label { Text(shift.flag) } icon: { Image(systemName: "flag.fill") }
                        .font(.caption2).foregroundStyle(.red).multilineTextAlignment(.trailing)
                } else {
                    Text(shift.flag).font(.caption2).foregroundStyle(Theme.muted).multilineTextAlignment(.trailing)
                }
            }
            .padding(.trailing, 12).frame(maxWidth: 108, alignment: .trailing)
        }
        .background(free ? Theme.panel : info.color.opacity(0.13))   // non-pickable → lighter shade of the unit colour
        .clipShape(RoundedRectangle(cornerRadius: 16))
        // Shadow cast by a plain shape behind the card (cheap) instead of from the rendered card itself (an
        // offscreen pass per card on every scroll frame). A tinted non-pickable card's shadow was ~invisible anyway.
        .background { if free { RoundedRectangle(cornerRadius: 16).fill(Theme.panel).shadow(color: .black.opacity(0.06), radius: 10, y: 4) } }
        .contentShape(Rectangle())
        .onTapGesture {
            if shift.notOffered == true { showNotOffered = true }
            else if ((free || restOnly) && shift.acceptURL != nil) || declineURL != nil { showConfirm = true }
        }
        .alert("Unable to accept", isPresented: $showNotOffered) { Button("OK", role: .cancel) {} } message: {
            Text("Not offered to you — Lightning Bolt sent this one to a set list of people. It's here so you can see what's out there.")
        }
        .confirmationDialog(restOnly && declineURL == nil ? "⚠️ \(shift.flag)" : !free ? "\(shift.offerer) offered you this shift" : busy == nil ? "Pick up this shift?" : "You marked \(fmt(shift.iso, "MMM d")) busy",
                            isPresented: $showConfirm, titleVisibility: .visible) {
            if free || restOnly, let url = shift.acceptURL { Button(busy == nil && free ? "Continue" : "Take it anyway", role: restOnly ? .destructive : nil) { onAccept(url) } }
            else if declineURL != nil, let url = shift.acceptURL { Button("Take it anyway") { onAccept(url) } }   // offered to me alone: LB decides
            if let url = declineURL {
                Button("Decline offer", role: .destructive) { onDecline(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text((busy.map { "\($0)\n\n" } ?? "") + (restOnly ? "That's against the rest rules. Take it only if you're sure.\n\n" : !free ? "\(shift.flag)\n\n" : "") + "\(info.full) · \(fmt(shift.iso, "EEE, MMM d, yyyy")) · \(shift.hoursLabel)\nOffered by \(shift.offerer). You'll still confirm on the scheduler's own screen"
                 + (declineURL != nil ? " — it opens on your schedule: tap the request, then Accept or Deny (add a note) and Submit." : "."))
        }
    }
}

/// Opens a Lightning Bolt accept link INSIDE the app, in a web view that shares the app's already-logged-in
/// session — so there's no external-Safari login bounce (which was dropping the shift and dumping the user on
/// the dashboard). The user still confirms the swap on Lightning Bolt's own screen; the app never accepts for them.
struct AcceptSheet: View {
    let url: URL
    var decline = false                     // opened on LB's Deny screen instead of Accept
    var iso: String? = nil                  // set → LB's own schedule on that day (swaps / offers to me), not the swop link
    var hint: String? = nil                 // what to tap there
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var gone = false        // LB reported the offer no longer exists (withdrawn / taken)
    var body: some View {
        NavigationStack {
            ZStack {
                VStack(spacing: 0) {
                    if let hint {
                        Label(hint, systemImage: "hand.tap").font(.caption.weight(.semibold)).foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.vertical, 8).background(Theme.accent.opacity(0.12))
                    }
                    AuthWebView(url: iso.flatMap { OpenShiftBuilder.myScheduleURL(iso: $0) } ?? url, onGone: handleGone,
                                onCapture: model.isOwner ? { model.recordAcceptCapture($0) } : nil)
                        .ignoresSafeArea(edges: .bottom)
                }
                if gone { goneBanner.transition(.opacity) }
            }
            .navigationTitle(iso != nil ? "Lightning Bolt" : decline ? "Decline offer" : "Pick up shift")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        // Reconcile the pool after any attempt — a taken/withdrawn shift drops off right away.
        .onDisappear { Task {
            if decline { await model.afterDeclineAttempt() }
            else if iso != nil { await model.afterScheduleVisit(url: url) }   // they may have accepted OR denied there
            else { await model.afterAcceptAttempt(url: url) }
        } }
    }

    // LB's own accept page threw "Preswap no longer exists" — swap its scary red error for a calm
    // explanation and refresh the pool so the dead row disappears.
    private func handleGone() {
        guard !gone else { return }
        withAnimation(.easeInOut(duration: 0.25)) { gone = true }
        Task { await model.refreshOpenShifts() }
    }

    private var goneBanner: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 46)).foregroundStyle(Theme.accent)
                Text(decline ? "Offer no longer there" : "Shift no longer available").font(.title3.bold()).foregroundStyle(Theme.ink)
                Text(decline ? "It was already withdrawn or answered — nothing to decline. The pool's been refreshed."
                             : "This one was just withdrawn or picked up by someone else. Nothing changed on your schedule — the pool's been refreshed.")
                    .font(.subheadline).foregroundStyle(Theme.muted)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
                Button { dismiss() } label: {
                    Text("Back to pool").font(.headline)
                        .padding(.horizontal, 24).padding(.vertical, 12)
                        .background(Theme.accent).foregroundStyle(.white).clipShape(Capsule())
                }.padding(.top, 4)
            }
        }
    }
}

private struct AuthWebView: UIViewRepresentable {
    let url: URL
    var onGone: () -> Void = {}                          // LB rejected the accept: offer no longer exists
    var onCapture: ((String) -> Void)? = nil             // owner-only: watch-only record of what the page sends
    func makeCoordinator() -> Coordinator { Coordinator() }
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "lbcap")
    }

    /// Watch-only recorder: logs each Lightning Bolt API call the accept page makes (method, path, body, status,
    /// start of the reply) and lets it through untouched. Skips token/login calls and never reads headers.
    static let captureJS = """
    (function(){
      if (window.__lbCap) return; window.__lbCap = 1;
      function skip(u){ return !/lbapi/i.test(u) || /token|login|password|auth/i.test(u); }
      function send(o){ try { window.webkit.messageHandlers.lbcap.postMessage(JSON.stringify(o)); } catch(e){} }
      function txt(b){ try { return typeof b === 'string' ? b.slice(0, 4000) : (b ? '[non-text body]' : ''); } catch(e){ return ''; } }
      try {
        var oo = XMLHttpRequest.prototype.open, os = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(m, u){ this.__m = m; this.__u = String(u); return oo.apply(this, arguments); };
        XMLHttpRequest.prototype.send = function(b){
          var x = this, m = String(x.__m || 'GET').toUpperCase(), u = x.__u || '';
          if (!skip(u)) x.addEventListener('loadend', function(){
            var o = { via: 'xhr', m: m, u: u, st: x.status };
            if (m !== 'GET') { o.body = txt(b); try { o.resp = String(x.responseText || '').slice(0, 1500); } catch(e){} }
            send(o);
          });
          return os.apply(this, arguments);
        };
        if (window.fetch) { var of = window.fetch; window.fetch = function(input, init){
          var u = String((input && input.url) || input), m = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
          var p = of.apply(this, arguments);
          if (!skip(u)) p.then(function(r){
            var o = { via: 'fetch', m: m, u: u, st: r.status };
            if (m === 'GET') return send(o);
            o.body = txt(init && init.body);
            r.clone().text().then(function(t){ o.resp = t.slice(0, 1500); send(o); }, function(){ send(o); });
          }, function(){ send({ via: 'fetch', m: m, u: u, st: -1 }); });
          return p;
        }; }
      } catch(e){}
    })();
    """

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        if let onCapture {
            context.coordinator.onCapture = onCapture
            cfg.userContentController.add(context.coordinator, name: "lbcap")
            cfg.userContentController.addUserScript(WKUserScript(source: Self.captureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        cfg.websiteDataStore = .default()               // same cookie store as the harvester
        cfg.processPool = LBWebSource.sharedPool        // + same live session
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.load(URLRequest(url: url))                    // cold-load dashboard/#/swop/<id>/accept → openSwop fires on boot
        context.coordinator.onGone = onGone
        context.coordinator.start(wv, target: url)
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}

    /// Poll the page: surface LB's "Preswap no longer exists" as a friendly banner; once the Accept/Decline modal
    /// is up we keep watching (the error only appears AFTER Submit); if we get stuck on the plain dashboard
    /// (session had expired and login stripped the swop hash), re-load the accept URL once now that we're signed
    /// in. Waits through a manual re-login too.
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var onGone: () -> Void = {}
        var onCapture: ((String) -> Void)?
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            if let line = message.body as? String { onCapture?(line) }
        }
        private var reloaded = false, dashHits = 0, ticks = 0, fired = false
        func start(_ wv: WKWebView, target: URL) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.poll(wv, target: target) }
        }
        private func poll(_ wv: WKWebView, target: URL) {
            guard ticks < 200 else { return }; ticks += 1     // ~100s: covers the read-modal-then-Submit window
            let js = """
            (function(){ var t = document.body.innerText || '';
              if (/no longer exists|REQUEST HAD ERRORS/i.test(t)) return 'gone';
              if (/OPENING SWAPORTUNITY|SUBMIT/i.test(t)) return 'accept';
              if (/Sign in to access|Forgot your password/i.test(t)) return 'login';
              if (/NEXT 3 DAYS|SWAPORTUNITY FEED/i.test(t)) return 'dash';
              return 'wait'; })();
            """
            wv.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self else { return }
                switch result as? String {
                case "gone":                                            // LB: offer already withdrawn/taken
                    if !self.fired { self.fired = true; DispatchQueue.main.async { self.onGone() } }
                    return                                              // stop — the sheet now shows the banner
                case "dash":
                    self.dashHits += 1
                    if self.dashHits >= 4 && !self.reloaded {           // stuck ~2s → login stripped the swop, retry once
                        self.reloaded = true; self.dashHits = 0
                        wv.load(URLRequest(url: target))
                    }
                default: self.dashHits = 0                              // accept modal / login / loading → keep watching
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.poll(wv, target: target) }
            }
        }
    }
}

/// Brian's ask: shifts that just left the pool because someone took them (and who) — folded away by default.
/// Proof the pool is live: a shift that vanished was taken, not lost.
struct RecentlyTakenList: View {
    let items: [RecentTake]
    var forMe = false
    @State private var open = ProcessInfo.processInfo.environment["DEMO_TAKEN"] == "1"   // screenshot preview only
    @AppStorage("hb_show_recent_taken") private var shown = true   // eye: hide it away (back via the eye, or More → Advanced)
    var body: some View {
        if shown { card } else {
            Button { withAnimation { shown = true } } label: {
                Label("Show recently taken", systemImage: "eye").font(.caption2)
            }
            .buttonStyle(.plain).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle").foregroundStyle(Theme.muted)
                        Text("Recently taken (\(items.count))").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                        Spacer()
                        Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(Theme.muted)
                            .rotationEffect(.degrees(open ? 180 : 0))
                    }
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                Button { withAnimation { shown = false } } label: {
                    Image(systemName: "eye.slash").font(.footnote).padding(.leading, 8)
                }
                .buttonStyle(.plain).foregroundStyle(Theme.muted).accessibilityLabel("Hide recently taken")
            }
            if open {
                ForEach(items) { t in
                    let info = Units.info[t.unit]
                    HStack(spacing: 8) {
                        Text(t.unit == .MSU || t.unit == .PRR ? "Pasqua" : (info?.short ?? t.unit.rawValue))
                            .font(.caption2.bold()).padding(.horizontal, 7).padding(.vertical, 2)
                            .background((info?.color ?? .gray).opacity(0.16)).foregroundStyle(info?.color ?? .gray).clipShape(Capsule())
                        Text(fmt(t.iso, "EEE, MMM d")).font(.caption).foregroundStyle(Theme.ink)
                        Spacer()
                        Text(t.taker.map { "\($0) · \(Self.ago(t.when))" } ?? "taken \(Self.ago(t.when))")
                            .font(.caption2).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                }
                Text(forMe ? "Last 2 days — only ones you could have picked up." : "Last 2 days. Your own pickups show in My Shifts once LB has them.")
                    .font(.caption2).foregroundStyle(Theme.muted)
            }
        }
        .padding(12).background(Theme.panel).clipShape(RoundedRectangle(cornerRadius: 14))
    }
    static func ago(_ d: Date) -> String {
        let m = max(0, Int(Date().timeIntervalSince(d) / 60))
        if m < 60 { return m < 2 ? "just now" : "\(m) min ago" }
        let h = m / 60
        return h < 24 ? "\(h) h ago" : "yesterday"
    }
}

/// No / weak signal: the app is showing what it saved and checks again by itself every 20 s (and on a tap) —
/// it is NOT signed out.
struct OfflineBanner: View {
    @EnvironmentObject var model: AppModel
    @State private var checking = false
    var body: some View {
        if model.offline && !model.demo {
            Button {
                guard !checking else { return }
                checking = true
                Task { await model.reconnect(); checking = false }
            } label: {
                HStack(spacing: 8) {
                    if checking { ProgressView().controlSize(.small) } else { Image(systemName: "wifi.slash") }
                    Text(checking ? "Checking the connection…" : "Can't reach Lightning Bolt — showing saved shifts. Tap to try again.")
                        .font(.caption.weight(.semibold)).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.muted).padding(.horizontal, 14).padding(.vertical, 9)
                .frame(maxWidth: .infinity)
                .background(Theme.muted.opacity(0.10))
            }
            .buttonStyle(.plain)
        }
    }
}

/// iOS 26's glass tab bar bends and mirrors the list scrolling under it (it read as garbled text). A hard
/// scroll edge fades the list out under the bar instead.
struct HardBottomEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) { content.scrollEdgeEffectStyle(.hard, for: .bottom) } else { content }
    }
}
