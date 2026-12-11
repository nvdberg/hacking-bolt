import SwiftUI

/// My Shifts — the web-style month grid (coloured blocks, 24h calls fusing into post-call), via RosterCalendar.
struct CalendarView: View {
    @EnvironmentObject var model: AppModel
    var tabTick: Int = 0                       // MainTabs bumps this when My Shifts is tapped → re-center on current month
    @State private var jumpTick = 0            // "This Month" button
    @State private var targetYM = ""           // year-month picker → jump to that month

    private var log: [MyShift] { model.shiftLog.isEmpty ? model.myShifts : model.shiftLog }
    private let monthNames = ["", "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    @State private var pickGiveAway = false            // show the shift picker
    @State private var pickerShifts: [MyShift] = []    // which shifts the picker offers (a day's, or all upcoming)
    @State private var giveAwayShift: MyShift?         // chosen shift → presents the give-away wizard
    @State private var givePasqua: (rapid: MyShift, msu: MyShift)?   // set when the tapped day is a Pasqua Rapid+MSU pair
    @State private var busyISO: String?                // long-pressed day → busy-note prompt
    @State private var busyText = ""
    @State private var pastAlert = false               // tapped a shift that can't be given away (past / no slot_id)
    @State private var choosing = false                // tap → choose: find a swap, or give away
    @State private var pendingShift: MyShift?          // the tapped shift awaiting that choice
    @State private var pendingPasqua: (rapid: MyShift, msu: MyShift)?
    @State private var swapLaunch: SwapLaunch?               // present the shared Swap/give-away screen on this shift
    @State private var shareItem: ShareItem?            // .ics export → share sheet
    @State private var showRequests = false             // My Requests (time off) — same screen as More → Time Off Requests
    @State private var whoISO: String?                  // double-tapped day → floating Who's On panel
    @State private var panelOffset = CalendarView.lastPanelOffset
    private static var lastPanelOffset: CGSize = .zero  // where the panel was dragged — kept while the app runs
    private var todayISO: String { AppModel.todayRegina() }
    // Upcoming shifts I could give away — from the LIVE harvest (myShifts), which carries the real slot_id
    // (the durable shiftLog's cached entries may predate slot_id tracking).
    private var giveable: [MyShift] {
        model.myShifts.filter { $0.slotID != nil && AppModel.notStarted($0.date, $0.start) }.sorted { $0.date < $1.date }
    }
    // A Pasqua Rapid+MSU pair I work on this day (both givable) → treat as one 24h shift with a half-split option.
    private func pasquaPair(on iso: String) -> (rapid: MyShift, msu: MyShift)? {
        let day = giveable.filter { $0.date == iso }
        guard let r = day.first(where: { $0.unit == .PRR }), let m = day.first(where: { $0.unit == .MSU }) else { return nil }
        return (r, m)
    }
    /// Tapping one of my shift days: offer a choice — find a swap, or give it away. (Several unrelated that day → picker.)
    private func tapMyShift(_ iso: String) {
        guard !model.demo else { return }
        let day = giveable.filter { $0.date == iso }
        if let pair = pasquaPair(on: iso) { pendingPasqua = pair; pendingShift = pair.rapid; choosing = true }
        else if day.count == 1 { pendingPasqua = nil; pendingShift = day.first; choosing = true }
        else if day.count > 1 { pickerShifts = day; pickGiveAway = true }
        else { pastAlert = true }   // that day's shift is past or has no slot_id
    }

    // Months present in the log, grouped by year (both descending) — powers the "jump back" picker.
    private var yearMonths: [(year: Int, months: [Int])] {
        var map: [Int: Set<Int>] = [:]
        for d in log.map(\.date) {
            if let y = Int(d.prefix(4)), let m = Int(d.dropFirst(5).prefix(2)) { map[y, default: []].insert(m) }
        }
        return map.keys.sorted(by: >).map { y in (y, map[y]!.sorted(by: >)) }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                RosterCalendar(shifts: log,
                               userName: model.userName,
                               landscape: geo.size.width > geo.size.height,
                               scrollTick: jumpTick + tabTick,
                               jumpToYM: targetYM,
                               openDates: model.openForAllDates,
                               postedDates: model.postedPendingDates,
                               busyDays: model.busyDays,
                               onBusyEdit: { iso in busyText = model.busyDays[iso] ?? ""; busyISO = iso },
                               onBusyClear: { iso in model.busyDays[iso] = nil },
                               onOpenTap: { iso in model.poolJumpDate = iso; model.selectedTab = 0 },
                               onShiftTap: { iso in tapMyShift(iso) },
                               markedISO: whoISO,
                               pickMode: whoISO != nil,
                               onDayPick: { iso in withAnimation(.snappy(duration: 0.22)) { whoISO = iso } },
                               onRefresh: { await model.refreshWhenIdle() })
                if let iso = whoISO {
                    WhoDayPanel(iso: iso, bounds: geo.size, offset: $panelOffset,
                                onClose: { withAnimation(.snappy(duration: 0.2)) { whoISO = nil } })
                }
                }
            }
            .onChange(of: panelOffset) { _, o in CalendarView.lastPanelOffset = o }
            .onAppear { Task { await model.refreshRosterIfOld() } }
            #if DEBUG
            .onAppear {   // screenshot hook: DEMO_PANEL=1 opens today's panel; DEMO_PANEL_DOCS=0/1 sets its stethoscope;
                          // DEMO_PANEL_Y=-300 places it as if dragged up (clamped like a real drag)
                let env = ProcessInfo.processInfo.environment
                if let d = env["DEMO_PANEL_DOCS"] { UserDefaults.standard.set(d == "1", forKey: "hb_panel_doctors") }
                if let y = env["DEMO_PANEL_Y"].flatMap(Double.init) { panelOffset = CGSize(width: 0, height: y) }
                if env["DEMO_PANEL"] == "1" { whoISO = todayISO }
                // DEMO_GIVE=<n>: open the give-away wizard on my n-th upcoming shift (rest-rule flags preview)
                if let n = env["DEMO_GIVE"].flatMap(Int.init), model.demo, giveable.indices.contains(n) { giveAwayShift = giveable[n] }
            }
            #endif
            .safeAreaInset(edge: .top, spacing: 0) { OfflineBanner() }
            .navigationTitle("My Shifts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        ForEach(yearMonths, id: \.year) { ym in
                            Menu(String(ym.year)) {
                                ForEach(ym.months, id: \.self) { m in
                                    Button("\(monthNames[m]) \(String(ym.year))") {
                                        targetYM = String(format: "%04d-%02d", ym.year, m)
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "calendar.badge.clock")
                    }
                    .tint(Theme.muted)
                    .disabled(log.isEmpty)
                }
                // (Give-away shortcut removed — tap a shift in the grid to swap or give it away.)
                ToolbarItem(placement: .topBarTrailing) {     // My Requests: add, cancel, see pending / approved
                    Button { showRequests = true } label: { Image(systemName: "calendar.badge.minus") }
                        .tint(Theme.muted).accessibilityLabel("My Requests")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { if let url = ICSExporter.writeFile(shifts: log) { shareItem = ShareItem(url: url) } }
                        label: { Image(systemName: "square.and.arrow.up") }
                        .tint(Theme.muted).disabled(log.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("This Month") { jumpTick += 1 }
                        .font(.footnote.weight(.medium)).tint(Theme.muted)
                }
            }
            .sheet(isPresented: $showRequests) {
                NavigationStack {
                    TimeOffView()
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { showRequests = false } } }
                }
            }
            .sheet(isPresented: $pickGiveAway) {
                GiveAwayPicker(shifts: pickerShifts.isEmpty ? giveable : pickerShifts) { s in
                    pickGiveAway = false; giveAwayShift = s
                }
            }
            .alert(busyISO.map { "Busy on \(fmt($0, "EEE, MMM d"))" } ?? "", isPresented: Binding(get: { busyISO != nil }, set: { if !$0 { busyISO = nil } })) {
                TextField("e.g. STARS", text: $busyText)
                Button("Save") { if let d = busyISO { model.busyDays[d] = String(busyText.trimmingCharacters(in: .whitespaces).prefix(24)) } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Shifts in the Pool on this day will remind you before you take one. Only on this phone.") }
            .alert("Can't give this one away", isPresented: $pastAlert) {
                Button("OK", role: .cancel) {}
            } message: { Text(model.myShifts.isEmpty ? "Your live roster is still loading — try again in a moment." : "You can only give away upcoming shifts.") }
            .sheet(item: $giveAwayShift, onDismiss: { givePasqua = nil }) { s in
                GiveAwayWizard(shift: s, pasqua: givePasqua).environmentObject(model)
            }
            .confirmationDialog("What do you want to do with this shift?", isPresented: $choosing, titleVisibility: .visible) {
                Button("Find a swap") { if let s = pendingShift { swapLaunch = SwapLaunch(shift: s, giveAway: false) } }
                Button("Give it away") { if let s = pendingShift { swapLaunch = SwapLaunch(shift: s, giveAway: true) } }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $swapLaunch) { l in
                NavigationStack {
                    SwapView(initialShift: l.shift, initialGiveAway: l.giveAway).environmentObject(model)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { swapLaunch = nil } } }
                }
            }
            .sheet(item: $shareItem) { ActivityView(items: [$0.url]) }   // .ics export → Add to Calendar
            .overlay {
                if model.loading && model.myShifts.isEmpty {
                    ProgressView("Reading your roster…").tint(Theme.accent)
                }
            }
        }
        .task { await model.loadHistory() }        // backfill the full log (2022 →) so the calendar shows history too
    }
}
