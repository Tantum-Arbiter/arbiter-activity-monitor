import SwiftUI
import Charts
import ArbiterCore

/// This Mac and a second Mac side by side. The second Mac is read only from the ComfyUI it already runs,
/// through a tunnel that ends on this Mac's loopback; nothing is installed or run there for this view.
struct MachinesView: View {
    @Bindable var store: MonitorStore
    let width: CGFloat
    @Environment(\.hudSnapshot) private var snapshot
    var body: some View {
        let columns = width >= 900
        VStack(spacing: 12) {
            SideBySide(store: store)
            let layout = columns ? AnyLayout(HStackLayout(alignment: .top, spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
            layout {
                LocalMachineColumn(store: store, columnWidth: columns ? (width - 12) / 2 : width)
                RemoteMachineColumn(store: store)
            }
        }
        .onAppear { if !snapshot { store.startRemotePolling() } }
        .onDisappear { store.stopRemotePolling() }
    }
}

private func machineHeader(detail: String, symbol: String, status: String, color: Color) -> some View {
    HStack(spacing: 8) {
        Image(systemName: symbol).font(.system(size: 16, weight: .light)).foregroundStyle(color)
        Text(detail).font(.system(size: 10)).foregroundStyle(HUD.muted).lineLimit(1)
        Spacer(minLength: 4)
        StatusPill(text: status, color: color)
    }
}

/// The figures both machines can report, next to each other.
private struct SideBySide: View {
    @Bindable var store: MonitorStore
    var body: some View {
        let local = store.latest, remote = store.remoteError == nil ? store.remote : nil
        ReferencePanel(title: "Side by side", subtitle: "Only figures both machines report are compared") {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    Text("").gridColumnAlignment(.leading)
                    Text("This Mac").font(.system(size: 10, weight: .semibold)).foregroundStyle(HUD.cyan)
                    Text(store.remoteName).font(.system(size: 10, weight: .semibold)).foregroundStyle(HUD.magenta)
                }
                row("Memory used", local.map { "\(bytes($0.memoryUsed)) of \(bytes($0.memoryTotal))" }, local?.memoryPercent,
                    remote.map { "\(bytes($0.ramUsed)) of \(bytes($0.ramTotal))" }, remote?.ramPercent)
                row("Memory free", local.map { bytes($0.memoryTotal > $0.memoryUsed ? $0.memoryTotal - $0.memoryUsed : 0) }, nil, remote.map { bytes($0.ramFree) }, nil)
                row("GPU", local.map { "\(percent($0.gpu)) busy" }, local?.gpu, remote.map { $0.sharedMemory ? "Metal · shared memory" : ($0.deviceName ?? "Not reported") }, nil)
                row("AI work", "\(store.sessions.filter(\.isRunning).count) agent session\(store.sessions.filter(\.isRunning).count == 1 ? "" : "s") running", nil,
                    remote.map { "\($0.running) ComfyUI job\($0.running == 1 ? "" : "s") running · \($0.pending) waiting" }, nil)
            }.font(.system(size: 11)).monospacedDigit()
        }
    }
    private func row(_ label: String, _ left: String?, _ leftValue: Double?, _ right: String?, _ rightValue: Double?) -> some View {
        GridRow {
            Text(label).foregroundStyle(HUD.muted)
            cell(left ?? "—", leftValue, HUD.cyan)
            cell(right ?? "Not connected", rightValue, HUD.magenta)
        }
    }
    private func cell(_ text: String, _ value: Double?, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(text).lineLimit(1)
            if let value {
                Capsule().fill(color.opacity(0.12)).frame(height: 4)
                    .overlay(alignment: .leading) { GeometryReader { g in Capsule().fill(color).frame(width: g.size.width * min(1, max(0, value / 100))) } }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LocalMachineColumn: View {
    @Bindable var store: MonitorStore
    let columnWidth: CGFloat
    var body: some View {
        let s = store.latest
        VStack(spacing: 12) {
            ReferencePanel(title: "This Mac", subtitle: hardware()) {
                machineHeader(detail: "Full local telemetry · \(s.map { "sampled " + $0.id.formatted(date: .omitted, time: .standard) } ?? "waiting for first sample")",
                              symbol: "laptopcomputer", status: store.paused ? "Paused" : store.health.rawValue, color: HUD.cyan)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columnWidth >= 560 ? 3 : 1), spacing: 8) {
                    PulseRing(title: "System load", value: s?.cpu, detail: "\(ProcessInfo.processInfo.processorCount) cores", color: HUD.cyan)
                    PulseRing(title: "Unified memory", value: s?.memoryPercent, detail: s.map { "\(bytes($0.memoryUsed)) of \(bytes($0.memoryTotal))" } ?? "Collecting…", color: HUD.purple)
                    PulseRing(title: "GPU", value: s?.gpu, detail: s?.gpu == nil ? "Driver reading unavailable" : "Device utilization", color: HUD.blue)
                }
            }
            ReferenceResourceMatrix(sample: s, history: store.chartHistory, navigate: { store.destination = $0 }, columns: columnWidth >= 560 ? 2 : 1)
            ReferenceProcesses(sample: s, inspect: store.inspect, quit: store.requestQuit, slim: columnWidth < 560).frame(height: 330)
        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
    }
}

private struct RemoteMachineColumn: View {
    @Bindable var store: MonitorStore
    @Environment(\.hudSnapshot) private var snapshot
    private var connected: Bool { store.remoteError == nil && store.remote != nil }
    var body: some View {
        let r = connected ? store.remote : nil
        VStack(spacing: 12) {
            ReferencePanel(title: store.remoteName, subtitle: "Read from ComfyUI on 127.0.0.1:\(String(store.remotePort)) through your tunnel") {
                machineHeader(detail: r.map { "ComfyUI \($0.comfyVersion ?? "?") · PyTorch \($0.pytorchVersion ?? "?") · read \($0.date.formatted(date: .omitted, time: .standard))" } ?? "No reading yet",
                              symbol: "laptopcomputer.and.arrow.down", status: connected ? "Connected" : "Not connected", color: connected ? HUD.magenta : HUD.muted)
                if let r {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        PulseRing(title: "Unified memory", value: r.ramPercent, detail: "\(bytes(r.ramUsed)) of \(bytes(r.ramTotal)) · \(bytes(r.ramFree)) free", color: HUD.magenta)
                        PulseRing(title: "GPU memory", value: r.vramTotal.flatMap { total in r.vramFree.map { total > 0 ? Double(total - min($0, total)) / Double(total) * 100 : 0 } },
                                  detail: r.sharedMemory ? "Metal · same pool as system memory" : (r.deviceName ?? "Device not reported"), color: HUD.purple)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(store.remoteError?.errorDescription ?? "Waiting for the first reading", systemImage: "bolt.horizontal.circle").foregroundStyle(HUD.amber)
                        Text("Start ComfyUI on the \(store.remoteName) and open its tunnel (comfy-tunnel.sh up) so it appears on this Mac at 127.0.0.1:\(String(store.remotePort)). Nothing is installed or run on the \(store.remoteName) for this view.")
                            .foregroundStyle(HUD.muted).fixedSize(horizontal: false, vertical: true)
                    }.font(.system(size: 11))
                }
            }
            ReferencePanel(title: "Memory over time", subtitle: "Readings taken while this page is open · up to 30 minutes") {
                if store.remoteHistory.count < 2 {
                    Text("The chart appears after two readings.").font(.system(size: 10)).foregroundStyle(HUD.muted).frame(height: 120)
                } else {
                    Chart(store.remoteHistory, id: \.date) { reading in
                        if let value = reading.ramPercent {
                            AreaMark(x: .value("Time", reading.date), y: .value("Used %", value)).foregroundStyle(HUD.magenta.opacity(0.18).gradient)
                            LineMark(x: .value("Time", reading.date), y: .value("Used %", value)).foregroundStyle(HUD.magenta)
                        }
                    }.chartYScale(domain: 0...100).chartYAxisLabel("Memory used %").frame(height: 130)
                }
            }
            ReferencePanel(title: "ComfyUI jobs", subtitle: "Counted from the queue by job ID · contents are never read") {
                if let r {
                    HStack(spacing: 18) {
                        stat("Running", String(r.running), HUD.green)
                        stat("Waiting", String(r.pending), HUD.amber)
                        stat("Seen running for", store.remoteCurrentJob.map { duration(Date().timeIntervalSince($0)) } ?? "—", HUD.cyan)
                        stat("Finished here", String(store.remoteJobs.count), HUD.purple)
                    }
                    if !store.remoteJobs.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Recent jobs").font(.system(size: 11, weight: .semibold))
                            ForEach(store.remoteJobs.suffix(6).reversed()) { job in
                                HStack {
                                    Image(systemName: "checkmark.circle").foregroundStyle(HUD.green)
                                    Text("Job \(job.id.prefix(8))")
                                    Spacer()
                                    Text("≈ \(duration(job.seconds))").foregroundStyle(HUD.cyan)
                                    Text(job.finished.formatted(date: .omitted, time: .shortened)).foregroundStyle(HUD.muted)
                                }.font(.system(size: 10)).monospacedDigit()
                            }
                        }
                    }
                    Text("Durations run from when this Mac first saw a job running to when it saw it gone, so they are within about 5 seconds.").font(.system(size: 9)).foregroundStyle(HUD.muted)
                } else {
                    Text("Not connected").font(.system(size: 11)).foregroundStyle(HUD.muted)
                }
            }
            ReferencePanel(title: "Connection", subtitle: "Loopback only · polled every 5 s while this page is open") {
                HStack(spacing: 10) {
                    if snapshot {
                        Text("Name: \(store.remoteName) · Port: \(String(store.remotePort))").font(.system(size: 11))
                    } else {
                        TextField("Name", text: $store.remoteName).textFieldStyle(.roundedBorder).frame(maxWidth: 160)
                        TextField("Port", value: $store.remotePort, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 70)
                        Button("Read now", systemImage: "arrow.clockwise") { Task { await store.sampleRemote() } }
                    }
                }
                Text("Not reported by ComfyUI, so not shown: CPU load, temperatures, battery, disk, network and the process list. ARBITER reads only ComfyUI's /system_stats and /queue; it ignores ComfyUI's command line and never reads workflows or prompts. Quit and Force Quit apply to this Mac only.")
                    .font(.system(size: 9)).foregroundStyle(HUD.muted).fixedSize(horizontal: false, vertical: true)
            }
        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
    }
    private func stat(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 9)).foregroundStyle(HUD.muted)
            Text(value).font(.system(size: 18, weight: .semibold)).foregroundStyle(color).monospacedDigit()
        }
    }
}
