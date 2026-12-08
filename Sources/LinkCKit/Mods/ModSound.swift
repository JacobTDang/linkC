import Foundation

/// The macOS system sounds a mod may play with `$.sound(name)`: the names `NSSound(named:)` finds in
/// `/System/Library/Sounds`. A fixed list, so a mod cannot make linkC open a file, and a typo is an error
/// that names the choices.
enum ModSounds {
    static let names = [
        "Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink",
    ]
}

/// `$.sound(name)`: needs no permission, like `$.toast`. How often a mod may play one is the host's to hold
/// it to (`ModHost.relay(sound:from:)`).
struct SoundCapability: ModCapability {
    func install(into api: ModAPI) {
        api.define("sound", on: api.root) { arguments in
            try arguments.runtime.requireNotRendering(call: "$.sound")
            let name = try arguments.string(0, call: "$.sound", wants: "a sound name")
            guard ModSounds.names.contains(name) else {
                throw ModAPIError(message: #"$.sound: unknown sound "\#(name)" (use one of: \#(ModSounds.names.joined(separator: ", ")))"#)
            }
            arguments.runtime.play(sound: name)
            return nil
        }
    }
}
