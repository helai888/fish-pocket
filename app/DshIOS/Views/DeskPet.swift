import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum PetActivity: Int, CaseIterable {
    case resting, thinking, playing, coding, searching, celebrating, waitingForApproval, standby

    var title: LocalizedStringKey {
        switch self {
        case .resting: "休闲"
        case .standby: "待机动作"
        case .thinking: "思考"
        case .celebrating: "完成"
        case .waitingForApproval: "等你确认"
        case .playing: "娱乐"
        case .coding: "敲代码"
        case .searching: "搜索"
        }
    }

    init(call: ToolCall) {
        if ImageGenCard.tools.contains(call.displayName) || call.displayName == "send_voice_message" {
            self = .playing
            return
        }
        switch StepKind(tool: call.name) {
        case .webSearch, .webFetch, .search: self = .searching
        case .commands, .code, .edit, .write: self = .coding
        default: self = .resting
        }
    }
}

enum DeskPetStyle: Equatable {
    case dafeiyu, custom(StoredDeskPet)

    static let builtIn: [Self] = [.dafeiyu]

    var id: String {
        switch self {
        case .dafeiyu: "dafeiyu"
        case .custom(let pet): pet.id.uuidString
        }
    }

    @MainActor
    init?(id: String, library: DeskPetLibrary) {
        let styles = library.styles
        guard let selected = styles.first(where: { $0.id == id }) ?? styles.first else { return nil }
        self = selected
    }

    func dimensions(for side: CGFloat) -> CGSize {
        // The converted clips share one 288x336 canvas; the long edge is the height.
        if case .dafeiyu = self { return CGSize(width: side * 288 / 336, height: side) }
        guard case .custom(let pet) = self else { return CGSize(width: side, height: side) }
        let edge = CGFloat(max(pet.width, pet.height))
        return CGSize(width: side * CGFloat(pet.width) / edge, height: side * CGFloat(pet.height) / edge)
    }

    var title: Text {
        switch self {
        case .dafeiyu: Text("大肥鱼")
        case .custom(let pet): Text(verbatim: pet.name)
        }
    }

    @MainActor @ViewBuilder
    var thumbnail: some View {
        switch self {
        case .dafeiyu:
            DafeiyuPoster()
        case .custom(let pet):
            CustomDeskPet(pet: pet, thumbnail: true).id(pet.id)
        }
    }

    @MainActor @ViewBuilder
    func sprite(activity: PetActivity, dragPosition: CGPoint? = nil,
                poke: Int = 0, impact: Int = 0) -> some View {
        switch self {
        case .dafeiyu:
            DafeiyuPet(activity: activity, dragPosition: dragPosition, poke: poke, impact: impact)
                .transition(.identity)
        case .custom(let pet):
            CustomDeskPet(pet: pet, standby: activity == .standby).id(pet.id).transition(.identity)
        }
    }
}

enum PetDefaults {
    static let style = "dsh.deskPet.style"
    static let enabled = "dsh.deskPet.enabled"
    static let standby = "dsh.deskPet.standby"
    static let initialStyle = "dafeiyu"
    /// On until the person turns it off in 探索 → 桌宠.
    static let initiallyEnabled = true
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabled) as? Bool ?? initiallyEnabled }
    @MainActor
    static var dafeiyuSelected: Bool {
        let selected = UserDefaults.standard.string(forKey: style) ?? initialStyle
        return DeskPetStyle(id: selected, library: .shared) == .dafeiyu
    }

    @MainActor
    static var dafeiyuEnabled: Bool {
        isEnabled && dafeiyuSelected
    }
    static let size = "dsh.deskPet.size"
    static let x = "dsh.deskPet.x"
    static let y = "dsh.deskPet.y"
    static let sizes = 44.0...176.0
    static let initialSize = 112.0
}

struct DeskPetObstacles: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func deskPetObstacle() -> some View {
        anchorPreference(key: DeskPetObstacles.self, value: .bounds) { [$0] }
    }
}

/// Persist a fraction of the travel, and project it onto the nearest clear spot.
private struct PetBounds {
    let area: CGSize
    let dimensions: CGSize
    let obstacles: [CGRect]
    let footprint: CGRect
    private let inset: CGFloat = 8
    private var left: CGFloat { inset + dimensions.width / 2 }
    private var top: CGFloat { inset + dimensions.height / 2 }
    private var dx: CGFloat { max(0, area.width - 2 * left) }
    private var dy: CGFloat { max(0, area.height - 2 * top) }

    var fits: Bool { area.width >= 2 * left && area.height >= 2 * top }

    func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(left + dx, max(left, point.x)), y: min(top + dy, max(top, point.y)))
    }

    func center(x: Double, y: Double) -> CGPoint? {
        nearest(CGPoint(x: left + dx * CGFloat(x.isFinite ? x : 0),
                        y: top + dy * CGFloat(y.isFinite ? y : 1)))
    }

    func nearest(_ point: CGPoint) -> CGPoint? {
        let desired = clamp(point)
        let blocked = obstacles.filter { !$0.isEmpty }.map { obstacle in
            let gap: CGFloat = 2
            return CGRect(x: obstacle.minX - footprint.maxX * dimensions.width - gap,
                          y: obstacle.minY - footprint.maxY * dimensions.height - gap,
                          width: obstacle.width + footprint.width * dimensions.width + 2 * gap,
                          height: obstacle.height + footprint.height * dimensions.height + 2 * gap)
        }
        func isClear(_ point: CGPoint) -> Bool {
            !blocked.contains { point.x > $0.minX && point.x < $0.maxX && point.y > $0.minY && point.y < $0.maxY }
        }
        if isClear(desired) { return desired }
        let xs = [desired.x, left, left + dx] + blocked.flatMap { [$0.minX, $0.maxX] }
        let ys = [desired.y, top, top + dy] + blocked.flatMap { [$0.minY, $0.maxY] }
        func distance(_ point: CGPoint) -> CGFloat {
            let x = point.x - desired.x
            let y = point.y - desired.y
            return x * x + y * y
        }
        return xs.flatMap { x in ys.map { y in clamp(CGPoint(x: x, y: y)) } }
            .filter(isClear).min { distance($0) < distance($1) }
    }

    func fractions(at center: CGPoint, x: Double, y: Double) -> (Double, Double) {
        (dx > 0 ? Double((center.x - left) / dx) : x,
         dy > 0 ? Double((center.y - top) / dy) : y)
    }
}

private struct PetHitArea: Shape {
    let footprint: CGRect

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.midX + footprint.minX * rect.width,
                    y: rect.midY + footprint.minY * rect.height,
                    width: footprint.width * rect.width,
                    height: footprint.height * rect.height))
    }
}

struct DeskPetLayer: View {
    let model: SessionModel
    let obstacles: [Anchor<CGRect>]
    let covered: Bool
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PetDefaults.enabled) private var enabled = PetDefaults.initiallyEnabled
    @AppStorage(PetDefaults.style) private var style = PetDefaults.initialStyle

    var body: some View {
        if enabled && scenePhase == .active && !covered,
           let selected = DeskPetStyle(id: style, library: .shared) {
            ActiveDeskPet(model: model, obstacles: obstacles, style: selected)
        }
    }
}

private struct ActiveDeskPet: View {
    let model: SessionModel
    let obstacles: [Anchor<CGRect>]
    let style: DeskPetStyle
    @Environment(AppModel.self) private var app
    @Environment(\.botTimeline) private var bot
    @AppStorage(PetDefaults.size) private var size = PetDefaults.initialSize
    @AppStorage(PetDefaults.x) private var x = 0.0
    @AppStorage(PetDefaults.y) private var y = 1.0
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var canvas
    @GestureState private var drag: Drag? = nil
    @State private var celebrating: Int?
    @State private var pokeCount = 0
    @State private var impactCount = 0

    private struct Drag {
        let origin: CGPoint
        let translation: CGSize

        var target: CGPoint {
            CGPoint(x: origin.x + translation.width, y: origin.y + translation.height)
        }
    }

    private var waitingForUser: Bool {
        app.isWaiting(model.sessionId)
    }

    private var roomRelays: [RoomRelay] {
        guard bot?.room == true else { return [] }
        return model.items.compactMap { item in
            guard case .assistant(let turn, let blocks, _, _) = item,
                  let relay = RoomRelay(blocks: blocks) else { return nil }
            if let end = model.forkBoundary(turn: turn), end <= model.deskPetLiveAfter {
                // A round can still be speaking when its enclosing session is reopened.
                guard app.botTeam.relayRows[relay.call.id]?["active"].bool == true ||
                      app.botTeam.round(relay.call.id) != nil else { return nil }
            }
            return relay
        }
    }

    private var working: Bool {
        model.deskPetWorking || roomRelays.contains { relay in
            if let rows = app.botTeam.relayRows[relay.call.id] { return rows["active"].bool == true }
            return !relay.settled && app.botTeam.round(relay.call.id) != nil
        }
    }

    private var completion: Int? {
        guard !working, let seq = model.deskPetCompletion else { return nil }
        guard bot?.room == true else { return seq }
        guard let last = roomRelays.last, last.settled, !last.call.isError, !last.broken else { return nil }
        let replies = app.botTeam.replies(of: last)
        let incomplete = ["failed", "stopped", "missed", "cut"]
        guard replies.contains(where: { $0["kind"].isNull }),
              !replies.contains(where: { incomplete.contains($0["kind"].string ?? "") }) else { return nil }
        return seq
    }

    private var activity: PetActivity {
        if waitingForUser { return .waitingForApproval }
        guard working else {
            return celebrating != nil && celebrating == completion && drag == nil ? .celebrating : .resting
        }
        var calls: [AssistantBlock] = []
        if case .assistant(_, let blocks, _, nil)? = model.items.last(where: {
            if case .assistant = $0 { return true }
            return false
        }) { calls = blocks }
        return (calls + model.live).reduce(.thinking) { state, block in
            guard case .tool(let call) = block, !call.finished else { return state }
            let activity = PetActivity(call: call)
            return activity.rawValue > state.rawValue ? activity : state
        }
    }

    private func placement(in geometry: GeometryProxy, x: Double) -> (PetBounds, CGPoint)? {
        let unit = style.dimensions(for: 1)
        let available = min((geometry.size.width - 16) / unit.width, (geometry.size.height - 16) / unit.height)
        let preferred = size.isFinite ? min(max(size, PetDefaults.sizes.lowerBound), PetDefaults.sizes.upperBound) : PetDefaults.initialSize
        let side = min(available, CGFloat(preferred))
        let minimumSide: CGFloat = 28
        guard side >= minimumSide else { return nil }
        let blocked = obstacles.map { geometry[$0] }

        // The converted clips are bottom-anchored on a shared canvas; she stands in
        // roughly the middle 80% of it, feet at the bottom edge.
        let footprint = style == .dafeiyu
            ? CGRect(x: -0.40, y: -0.36, width: 0.80, height: 0.86)
            : CGRect(x: -0.5, y: -0.5, width: 1, height: 1)
        let candidates = [side] + Array(stride(from: (side / 4).rounded(.down) * 4, through: minimumSide, by: -4))
        for candidate in candidates {
            let bounds = PetBounds(area: geometry.size, dimensions: style.dimensions(for: candidate), obstacles: blocked, footprint: footprint)
            if bounds.fits, let center = bounds.center(x: x, y: y) {
                return (bounds, center)
            }
        }
        return nil
    }

    var body: some View {
        GeometryReader { geometry in
            let physicalX = layoutDirection == .rightToLeft ? 1 - x : x
            if let (bounds, origin) = placement(in: geometry, x: physicalX) {
                let current = activity
                let center = drag.map { bounds.clamp($0.target) } ?? origin
                let dragPosition = drag.map { gesture in
                    CGPoint(x: (center.x - gesture.origin.x) / bounds.dimensions.width,
                            y: (center.y - gesture.origin.y) / bounds.dimensions.height)
                }
                LiveDeskPet(style: style, activity: current, composer: model.composer,
                            dragPosition: dragPosition, poke: pokeCount, impact: impactCount)
                    .frame(width: bounds.dimensions.width, height: bounds.dimensions.height)
                    .contentShape(PetHitArea(footprint: bounds.footprint))
                    .onTapGesture { pokeCount += 1 }
                    .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .named(canvas))
                        .updating($drag) { value, state, transaction in
                            transaction.animation = nil
                            state = Drag(origin: state?.origin ?? origin, translation: value.translation)
                        }
                        .onEnded { value in
                            if hypot(value.translation.width, value.translation.height) > 110 {
                                impactCount += 1
                            }
                            let released = Drag(origin: drag?.origin ?? origin, translation: value.translation)
                            let fingerCenter = bounds.clamp(released.target)
                            guard let end = bounds.nearest(fingerCenter) else { return }
                            let (nextX, nextY) = bounds.fractions(at: end, x: physicalX, y: y)
                            withAnimation(reduceMotion || end == fingerCenter ? nil : .easeOut(duration: 0.18)) {
                                x = layoutDirection == .rightToLeft ? 1 - nextX : nextX
                                y = nextY
                            }
                        })
                    .accessibilityLabel(Text("桌宠"))
                    .accessibilityValue(Text(current.title))
                    .position(center)
            }
        }
        .coordinateSpace(name: canvas)
        .task(id: celebrationCandidate) {
            guard let seq = celebrationCandidate else { return }
            let inputRevision = model.composer.deskPetInputRevision
            // Allow queued work, approvals and typing to take precedence over the celebration.
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard !Task.isCancelled, celebrationCandidate == seq, model.consumeDeskPetCompletion(seq),
                  inputRevision == model.composer.deskPetInputRevision else { return }
            celebrating = seq
            do { try await Task.sleep(for: .seconds(1.05)) } catch { return }
            if celebrating == seq { celebrating = nil }
        }
        .onChange(of: celebrationCandidate) { _, candidate in
            if candidate != celebrating { celebrating = nil }
        }
        .onChange(of: model.composer.deskPetInputRevision) {
            celebrating = nil
        }
    }

    private var celebrationCandidate: Int? {
        guard !waitingForUser, drag == nil else { return nil }
        return completion
    }
}

private struct CustomDeskPet: View {
    let pet: StoredDeskPet
    var thumbnail = false
    var standby = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: UIImage?

    var body: some View {
        Color.clear.overlay {
            if let image {
                let breathing = standby && !reduceMotion
                TimelineView(.animation(minimumInterval: 1.0 / 8, paused: !breathing)) { tick in
                    let breath = breathing ? 0.98 + 0.02 * cos(tick.date.timeIntervalSinceReferenceDate * 2) : 1
                    Picture(image: image, contentMode: .fit).scaleEffect(x: 1, y: CGFloat(breath), anchor: .bottom)
                }
            }
        }
        .task(id: pet.imageRevision ?? pet.id) {
            let url = DeskPetLibrary.shared.imageURL(for: pet)
            let preview = thumbnail
            let picture = await Task.detached(priority: .userInitiated) {
                DeskPetLibrary.picture(at: url, thumbnail: preview)
            }.value
            if !Task.isCancelled { image = picture }
        }
    }
}

/// The timer belongs to the visible pet. Its identity changes whenever it must wake or rearm.
private struct LiveDeskPet: View {
    private struct IdleInput: Equatable {
        let style: String
        let touch: Int
        let input: Int
    }

    let style: DeskPetStyle
    let activity: PetActivity
    let composer: ComposerModel
    var dragPosition: CGPoint?
    var poke: Int = 0
    var impact: Int = 0
    @Environment(\.deskPetTouches) private var touches
    @AppStorage(PetDefaults.standby) private var standbyEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var standingBy: IdleInput?

    private var idleInput: IdleInput? {
        guard standbyEnabled, !reduceMotion, scenePhase == .active,
              activity == .resting, dragPosition == nil, touches?.pressed != true else { return nil }
        return IdleInput(style: style.id, touch: touches?.revision ?? 0, input: composer.deskPetInputRevision)
    }

    var body: some View {
        let input = idleInput
        let current = input != nil && standingBy == input ? PetActivity.standby : activity
        style.sprite(activity: current, dragPosition: dragPosition, poke: poke, impact: impact)
            .task(id: input) {
                guard !Task.isCancelled else { return }
                standingBy = nil
                guard let input else { return }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard !Task.isCancelled, idleInput == input else { return }
                standingBy = input
            }
    }
}

struct DraftDeskPet: View {
    let composer: ComposerModel
    @AppStorage(PetDefaults.enabled) private var enabled = PetDefaults.initiallyEnabled
    @AppStorage(PetDefaults.style) private var style = PetDefaults.initialStyle
    @AppStorage(PetDefaults.size) private var size = PetDefaults.initialSize

    var body: some View {
        if enabled, let selected = DeskPetStyle(id: style, library: .shared) {
            LiveDeskPet(style: selected, activity: .resting, composer: composer)
                .frame(width: CGFloat(min(size, 72)), height: CGFloat(min(size, 72)))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 12)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }
}
