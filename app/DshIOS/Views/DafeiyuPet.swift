import SwiftUI
import UIKit

/// 大肥鱼，the whale-girl mascot from the open-source desk-pet project dsh-pet
/// (PC2005-cloud/dsh-pet): character 「溟月」 by 上善无形， maid whale-girl design by
/// ZipZipPipe, artwork CC BY-NC-SA 4.0. All 115 of dsh-pet's animation clips are
/// bundled under DafeiyuAssets/ as transparent animated WebPs; clips.json mirrors
/// dsh-pet's own category config and drives the state mapping in DafeiyuBrain.
enum DafeiyuClips {
    struct Clip: Decodable, Equatable {
        let file: String
        let name: String
        let pool: String
        let duration: Double
    }

    struct Manifest: Decodable {
        let clips: [Clip]
    }

    static let folder = "DafeiyuAssets"

    static let all: [Clip] = {
        guard let url = Bundle.main.url(forResource: "clips", withExtension: "json",
                                        subdirectory: folder),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
        else { return [] }
        return manifest.clips
    }()

    static func pool(_ name: String) -> [Clip] { all.filter { $0.pool == name } }

    static func url(for clip: Clip) -> URL? {
        Bundle.main.url(forResource: (clip.file as NSString).deletingPathExtension,
                        withExtension: (clip.file as NSString).pathExtension,
                        subdirectory: folder)
    }

    static var posterURL: URL? {
        Bundle.main.url(forResource: "poster", withExtension: "png", subdirectory: folder)
    }
}

/// Decoded-clip cache: one animated WebP costs ~30 MB of frames, so only a few are kept.
@MainActor
final class DafeiyuPlayer {
    static let shared = DafeiyuPlayer()
    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    init() { cache.totalCostLimit = 180 * 1024 * 1024 }

    func image(for clip: DafeiyuClips.Clip) async -> UIImage? {
        let key = clip.file as NSString
        if let cached = cache.object(forKey: key) { return cached }
        if let task = inFlight[clip.file] { return await task.value }
        guard let url = DafeiyuClips.url(for: clip) else { return nil }
        // Decoding 80 frames is real work; keep it off the main actor.
        let task = Task.detached(priority: .userInitiated) { AnimatedPicture.decode(url, longEdge: 400) }
        inFlight[clip.file] = task
        let image = await task.value
        inFlight[clip.file] = nil
        if let image { cache.setObject(image, forKey: key, cost: AnimatedPicture.cost(image)) }
        return image
    }
}

/// The pet's behaviour: Fish's PetActivity signals pick the looping state clips, taps and
/// flings play one-shot responses, and while resting she fires a random clip from the big
/// random pool every so often, like dsh-pet itself does.
@MainActor
@Observable
final class DafeiyuBrain {
    private(set) var current: DafeiyuClips.Clip?
    private(set) var currentIsLoop = true

    private var activity: PetActivity = .resting
    private var dragging = false
    private var onceEndsAt: Date?
    private var onceThenSleep = false
    private var sleeping = false
    private var celebrated = false
    private var nextRandomAt = Date().addingTimeInterval(20)
    private var lastRandomFile: String?

    // MARK: inputs

    func setActivity(_ new: PetActivity) {
        let old = activity
        activity = new
        if new == .celebrating {
            if !celebrated {
                celebrated = true
                playOnce(pool: "workSuccess", thenSleep: false)
            }
            return
        }
        celebrated = false
        if !currentIsLoop, new != .resting, new != .standby {
            // Real work starting cuts a random/click one-shot short.
            currentIsLoop = true
            onceEndsAt = nil
            onceThenSleep = false
        }
        if new != .standby && sleeping && old == .standby {
            // Waking up: play the get-up clip once, then fall through to the base loop.
            sleeping = false
            playOnce(pool: "sleepEnd", thenSleep: false)
            return
        }
        refresh()
    }

    func setDragging(_ active: Bool) {
        guard active != dragging else { return }
        dragging = active
        if active {
            playLoop(pool: "drag")
        } else {
            refresh()
        }
    }

    func poke() {
        guard !dragging else { return }
        if sleeping {
            playOnce(pool: "clicks", thenSleep: true)
        } else if activity == .resting {
            playOnce(pool: "clicks", thenSleep: false)
        }
    }

    func impact() {
        guard !dragging, activity == .resting, !sleeping else { return }
        playOnce(pool: "impacts", thenSleep: false)
    }

    /// Called on a timer by the view: ends one-shots and schedules random idle acts.
    func tick(now: Date = Date()) {
        if !currentIsLoop, let end = onceEndsAt, now >= end {
            currentIsLoop = true
            onceEndsAt = nil
            if onceThenSleep {
                onceThenSleep = false
                playLoop(pool: "sleepLoop")
            } else {
                refresh()
            }
            return
        }
        if activity == .resting, !sleeping, !dragging, currentIsLoop,
           current?.pool == "idle", now >= nextRandomAt {
            fireRandom(now: now)
        }
    }

    func start() {
        if current == nil { refresh() }
    }

    // MARK: state resolution

    private func refresh() {
        guard !dragging else { return }
        if activity == .standby {
            if !sleeping {
                sleeping = true
                playOnce(pool: "sleepStart", thenSleep: true)
            } else if currentIsLoop {
                playLoop(pool: "sleepLoop")
            }
            return
        }
        if !currentIsLoop { return } // a one-shot is running; it re-enters via tick
        switch activity {
        case .resting:
            playLoop(pool: "idle")
        case .thinking:
            playLoop(pool: "workThinking")
        case .coding, .playing:
            playLoop(pool: "workWorking")
        case .searching:
            playLoop(pool: "workResult")
        case .waitingForApproval:
            playLoop(pool: "workWaiting")
        case .celebrating, .standby:
            break
        }
    }

    private func fireRandom(now: Date) {
        nextRandomAt = now.addingTimeInterval(Double.random(in: 16...34))
        // 东张西望 (the "turn" clip) joins the rotation at a small weight.
        if Double.random(in: 0..<1) < 0.15, let turn = DafeiyuClips.pool("turn").first {
            play(turn, loop: false)
            return
        }
        let pool = DafeiyuClips.pool("random").filter { $0.file != lastRandomFile }
        guard let clip = pool.randomElement() else { return }
        lastRandomFile = clip.file
        play(clip, loop: false)
    }

    private func playOnce(pool name: String, thenSleep: Bool) {
        guard let clip = DafeiyuClips.pool(name).randomElement() else { refresh(); return }
        onceThenSleep = thenSleep
        play(clip, loop: false)
    }

    private func playLoop(pool name: String) {
        guard let clip = DafeiyuClips.pool(name).first else { return }
        play(clip, loop: true)
    }

    private func play(_ clip: DafeiyuClips.Clip, loop: Bool) {
        guard current != clip || currentIsLoop != loop else { return }
        current = clip
        currentIsLoop = loop
        onceEndsAt = loop ? nil : Date().addingTimeInterval(min(max(clip.duration, 1), 14))
    }
}

struct DafeiyuPet: View {
    let activity: PetActivity
    var dragPosition: CGPoint? = nil
    var poke: Int = 0
    var impact: Int = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var brain = DafeiyuBrain()
    @State private var image: UIImage?
    @State private var poster: UIImage?

    var body: some View {
        Group {
            if reduceMotion || scenePhase != .active {
                if let poster {
                    Image(uiImage: poster).resizable().scaledToFit()
                } else {
                    Color.clear
                }
            } else if let image {
                Picture(image: image, contentMode: .fit)
            } else {
                Color.clear
            }
        }
        .task {
            if poster == nil, let url = DafeiyuClips.posterURL {
                poster = UIImage(contentsOfFile: url.path)
            }
            brain.setActivity(activity)
            brain.start()
            while !Task.isCancelled {
                brain.tick()
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        .task(id: brain.current?.file) {
            guard let clip = brain.current else { return }
            if let decoded = await DafeiyuPlayer.shared.image(for: clip) {
                image = decoded
            }
        }
        .onChange(of: activity) { _, new in brain.setActivity(new) }
        .onChange(of: dragPosition != nil) { _, active in brain.setDragging(active) }
        .onChange(of: poke) { _, _ in brain.poke() }
        .onChange(of: impact) { _, _ in brain.impact() }
    }
}

/// The settings-gallery thumbnail and reduce-motion still: the bundled poster frame.
struct DafeiyuPoster: View {
    @State private var poster: UIImage?

    var body: some View {
        Group {
            if let poster {
                Image(uiImage: poster).resizable().scaledToFit()
            } else {
                Color.clear
            }
        }
        .task {
            if let url = DafeiyuClips.posterURL {
                poster = UIImage(contentsOfFile: url.path)
            }
        }
    }
}
