import Foundation

/// `deskpet.*` 的实现：Agent 用 `desk-pet` 命令（`engine/runtime/desk-pet.mjs`）看有哪些桌宠、
/// 换上某一只。内置桌宠是大肥鱼（动画桌宠，不能被替换或删除）；其余都是用户导入的图片桌宠。
/// `caps_deskpet.m` 只是转发壳。
@objc final class DeskPetAgent: NSObject, DshDeskPetProviding {
    @objc static let shared = DeskPetAgent()

    private override init() { super.init() }

    /// 启动时登记，和通话挨着，在引擎起来之前。
    @objc static func install() {
        DshDeskPetSetProvider(shared)
    }

    func performDeskPetOperation(_ op: String, arguments args: [String: Any],
                                 completion done: @escaping ([String: Any]?, String?) -> Void) {
        Task { @MainActor in
            do {
                done(try await Self.perform(op, args), nil)
            } catch let error as Failure {
                done(nil, error.message)
            } catch {
                done(nil, error.localizedDescription)
            }
        }
    }

    private struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    @MainActor
    private static func perform(_ op: String, _ args: [String: Any]) async throws -> [String: Any] {
        let library = DeskPetLibrary.shared
        let session = args["session"] as? String
        switch op {
        case "list":
            let selected = UserDefaults.standard.string(forKey: PetDefaults.style) ?? PetDefaults.initialStyle
            let current = DeskPetStyle(id: selected, library: library)?.id ?? PetDefaults.initialStyle
            var pets: [[String: Any]] = [[
                "id": builtInID, "name": "大肥鱼", "kind": "builtin", "inUse": current == PetDefaults.initialStyle,
            ]]
            for pet in library.pets {
                var entry: [String: Any] = [
                    "id": shortID(pet), "name": pet.name, "kind": kind(of: pet), "inUse": current == pet.id.uuidString,
                ]
                if let origin = pet.creation, origin.sessionId == session { entry["thisConversation"] = true }
                pets.append(entry)
            }
            return ["enabled": PetDefaults.isEnabled, "pets": pets]

        case "add":
            throw Failure("desk-pet add is not supported in this build: the old skin renderer was removed. "
                + "The built-in pet is 大肥鱼； users add their own pets as image files in 探索 → 桌宠.")

        case "use":
            guard let target = args["id"] as? String else { throw Failure("use needs a pet id from list") }
            let style = try find(target)
            UserDefaults.standard.set(style.id, forKey: PetDefaults.style)
            UserDefaults.standard.set(true, forKey: PetDefaults.enabled)
            switch style {
            case .dafeiyu: return ["id": builtInID, "name": "大肥鱼"]
            case .custom(let pet): return ["id": shortID(pet), "name": pet.name]
            }

        case "keyboard":
            throw Failure("keyboard themes were removed together with the old built-in pet; "
                + "the built-in pet is now 大肥鱼 and has no keyboard.")

        default:
            throw Failure("unknown operation \(op)")
        }
    }

    private static let builtInID = "dafeiyu"

    /// 前 8 位就够在一个人的几只桌宠里分清，也好让 Agent 照抄。
    private static func shortID(_ pet: StoredDeskPet) -> String {
        String(pet.id.uuidString.lowercased().prefix(8))
    }

    private static func kind(of pet: StoredDeskPet) -> String {
        pet.creation != nil ? "agent" : "image"
    }

    @MainActor
    private static func find(_ id: String) throws -> DeskPetStyle {
        let key = id.trimmingCharacters(in: .whitespaces).lowercased()
        if key == builtInID { return .dafeiyu }
        let matches = key.count >= 4 ? DeskPetLibrary.shared.pets.filter { $0.id.uuidString.lowercased().hasPrefix(key) } : []
        guard matches.count == 1, let pet = matches.first else {
            throw Failure("no desk pet has the id \(id); run desk-pet list for the ids")
        }
        return .custom(pet)
    }
}
