import Foundation

extension MCPServer {
    static let modPostToolName = "linkc_mod_post"

    /// `linkc_mod_post`'s definition.
    static var modPostToolDefinition: [String: Any] {
        [
            "name": modPostToolName,
            "description": "Send data, and optionally a picture, to a linkC mod: a panel the owner has in linkC (a progress tab, say) that shows what you send. `mod` is the mod's name: linkC looks among this project's mods first, then among the owner's own. `data` is any JSON value up to \(ModPosts.maxData / 1024) KB. `image` is a PNG or JPEG, a path relative to this project or absolute, up to \(ModPosts.maxImage / 1_048_576) MB; linkC copies it. `video` is an MP4, MOV or M4V the same way, up to \(ModPosts.maxVideo / 1_048_576) MB, and `audio` an MP3, WAV, M4A, AAC or FLAC, up to \(ModPosts.maxAudio / 1_048_576) MB; linkC copies them too. The mod must be running (the owner has trusted it) and declare the `data` permission, or the call fails with the reason. linkC keeps the newest \(ModPosts.keep) posts of each mod.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "mod": ["type": "string", "description": "The mod's name."],
                    "data": ["description": "Any JSON value, at most \(ModPosts.maxData / 1024) KB as JSON."],
                    "image": ["type": "string", "description": "Optional. A PNG or JPEG file: a path relative to this project, or absolute."],
                    "video": ["type": "string", "description": "Optional. An MP4, MOV or M4V file (H.264 or HEVC): a path relative to this project, or absolute."],
                    "audio": ["type": "string", "description": "Optional. An MP3, WAV, M4A, AAC or FLAC file: a path relative to this project, or absolute."],
                ],
                "required": ["mod", "data"],
            ] as [String: Any],
        ]
    }

    /// Posts `data` to the mod `args["mod"]`, as this caller. Every refusal is an `isError` result that says
    /// why, in words the agent can act on.
    func modPostResult(id: Any?, caller: MCPCaller, args: [String: Any]) -> Data? {
        func refuse(_ text: String) -> Data? { toolResultResponse(id: id, text: "Error: \(text)", isError: true) }

        guard let rawMod = args["mod"], !(rawMod is NSNull) else { return refuse("Missing required argument 'mod'.") }
        guard let name = rawMod as? String else { return refuse("mod must be a mod's name.") }
        guard !name.isEmpty else { return refuse("Missing required argument 'mod'.") }
        guard let rawData = args["data"] else { return refuse("Missing required argument 'data'.") }
        let data: JSONValue
        do {
            let wrapped = try JSONSerialization.data(withJSONObject: [rawData])
            guard let value = try JSONDecoder().decode([JSONValue].self, from: wrapped).first else { return refuse("data must be JSON.") }
            data = value
        } catch {
            return refuse("data must be JSON.")
        }
        /// An optional file argument: a path relative to the project, or absolute. `refusal` names what it must be
        /// when it is there but is not a path.
        func file(_ key: String, mustBe: String) -> (url: URL?, refusal: String?) {
            guard let raw = args[key], !(raw is NSNull) else { return (nil, nil) }
            guard let path = raw as? String, !path.isEmpty else { return (nil, "\(key) must be a path to \(mustBe).") }
            let absolute = path.hasPrefix("/") ? path : (workspaceRoot as NSString).appendingPathComponent(path)
            return (URL(fileURLWithPath: (absolute as NSString).standardizingPath), nil)
        }
        let image = file("image", mustBe: "a PNG or JPEG file")
        let video = file("video", mustBe: "an MP4, MOV or M4V file")
        let audio = file("audio", mustBe: "an MP3, WAV, M4A, AAC or FLAC file")
        if let why = image.refusal ?? video.refusal ?? audio.refusal { return refuse(why) }

        let project = ProjectPath.canonical(workspaceRoot)
        let published: [PublishedMod]
        do { published = try ModPublication.read(from: modPosts.location) } catch {
            return refuse(error.localizedDescription)
        }
        guard let mod = ModPublication.resolve(name, project: project, in: published) else {
            let here = published.filter { $0.scope == "user" || $0.project.map(ProjectPath.canonical) == project }
                .sorted { ($0.scope, $0.name) < ($1.scope, $1.name) }
                .map { "\($0.name) (\($0.scope))" }
            let listing = here.isEmpty ? "linkC lists no mods for this project." : "Mods linkC lists for this project: \(here.joined(separator: ", "))."
            return refuse(#"no mod named "\#(name)" runs for this project or among linkC's user mods. \#(listing)"#)
        }
        switch mod.state {
        case "on": break
        case "declined":
            return refuse(#"mod "\#(name)" is not trusted yet. The owner can trust it in Settings > Mods; until then linkC does not run it."#)
        case "off":
            return refuse(#"mod "\#(name)" is off. The owner can turn it on in Settings > Mods."#)
        case "error":
            return refuse(#"mod "\#(name)" has failed and is off. Its last error is in Settings > Mods."#)
        default:
            return refuse(#"mod "\#(name)" is not running (it is "\#(mod.state)")."#)
        }
        guard mod.data else {
            return refuse(#"mod "\#(name)" does not declare the "data" permission in its mod.json, so it cannot receive posts."#)
        }

        do {
            let receipt = try modPosts.post(
                to: mod.id, data: data, image: image.url, video: video.url, audio: audio.url,
                from: ModPost.Sender(agent: caller.agent.rawValue, sessionId: callerSessionId()))
            var text = #"Posted to the \#(mod.scope) mod "\#(name)" (\#(receipt.file.lastPathComponent)). linkC hands it to the mod as it arrives."#
            if let problem = receipt.pruneProblem { text += " Warning: older posts were not all removed: \(problem)." }
            return toolResultResponse(id: id, text: text)
        } catch {
            return refuse(error.localizedDescription)
        }
    }
}
