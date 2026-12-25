import XCTest
@testable import LinkCKit

/// Which commands that delete linkC may accept: only those whose every path it can work out, inside the project or a
/// temporary folder. Nothing here is run; the commands are only read.
final class SafeRemovalTests: XCTestCase {
    nonisolated(unsafe) private var base: URL!
    private var project: String { base.path + "/work/app" }
    private var home: String { base.path }

    override func setUpWithError() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-removal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: ProjectPath.canonical(folder.path))
        for path in ["work/app/build/x", "work/app/.git", "work/app/sub dir", "work/app/trees/one", "work/other/src", "tmp/claude-501/s/1"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try Data("gitdir: x".utf8).write(to: base.appendingPathComponent("work/app/trees/one/.git"))
        try FileManager.default.createSymbolicLink(atPath: project + "/away", withDestinationPath: base.path + "/work/other")
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: base) }

    private func allows(_ command: String, cwd: String?? = nil, roots: [String]? = nil) -> Bool {
        SafeRemoval(cwd: cwd ?? project, roots: roots ?? [project], home: home, temporary: [base.path + "/tmp"]).allows(command)
    }

    func testDeletesInsideTheProjectAreAccepted() {
        for command in [
            "rm -rf build", "rm -f build/x 2>/dev/null", "/bin/rm -- build/x", "rmdir build/x && echo ok", "unlink notes.txt", "rm -rf build/*",
            "rm -f *.log", "rm -rf 'sub dir'", "rm -rf \"sub dir/a\"", "rm -rf ./build", "[ -d build ] && rm -rf build",
            "rm -rf \(base.path)/work/app/build", "rm -rf ~/work/app/build", "rm -rf \"$HOME/work/app/build\"",
            "F=\(base.path)/work/app/build; rm -rf $F/orig $F/new $F/*.sh; ls $F", "F=build\nrm -rf ${F}/a \"$F/b\"",
            "R=\(base.path)/work/app; F=$R/build; rm -rf $F/{orig,new}", "export F=build; rm -rf $F/a",
            "cd build && F=x && rm -rf $F/a", "cd build; rm -rf x", "if [ -d build ]; then rm -rf build; fi", "(cd build && rm -rf x)",
            "rm -rf build # don't keep it", "python3 - <<'E'\nprint(\"it's\")\nE\nrm -rf build", "rm -rf build > out.txt 2>&1; tail -1 out.txt",
            "for i in 1 2; do rm -rf build; done", "set -e\nid=$(cat a | head -1); rm -rf build; echo \"$id: $(date)\"",
        ] {
            XCTAssertTrue(allows(command), command)
        }
    }

    /// Every value a loop's variable takes, and every folder the command may be in by then, has to be safe.
    func testLoopsAndTheFolderItRunsIn() {
        for command in [
            "for d in one two; do rm -rf build/$d/tree; done", "for d in one two; do [ -d \"build/$d\" ] && rm -rf \"build/$d\"; done",
            "for f in build/*.log; do rm \"$f\"; done", "F=$PWD/build; rm -rf $F/a $F/*.sh", "cd build; F=$PWD/x; rm -rf $F/a", "rm -rf \"$PWD/build\"",
            "T=/usr/bin/env; $T x; $PWD/tool y; rm -rf build", "O=build/s; awk -v o=$O '{print}' x; rm -f $O/*.txt",
        ] {
            XCTAssertTrue(allows(command), command)
        }
        for command in [
            "for d in one ..; do rm -rf build/$d; done", "for d in build /etc; do rm -rf $d; done", "for d in $(ls); do rm -rf build/$d; done",
            "for d in one two; do true; done; rm -rf build/$d/x; d=..", "for d in 'a /etc'; do rm -rf $d; done", "for d; do rm -rf build/$d; done",
            "for d in one; do d=..; rm -rf build/$d; done", "for d in *; do rm -rf $d; done", "for d in trees build; do rm -rf $d; done",
            "cd /etc; rm -rf $PWD/x", "cd .git; rm -rf refs", "cd .git && rm -rf $PWD/refs", "cd trees; rm -rf one", "C='cd /etc'; $C; rm -rf build",
            "builtin cd /etc; rm -rf build", "cd() { true; }; cd build; rm -rf x", "IFS=/; F=a/b; rm -rf $F",
        ] {
            XCTAssertFalse(allows(command), command)
        }
    }

    /// A pattern is what it matches now, and what it could match.
    func testAPatternThatReachesSomethingThatMattersIsTheUsers() {
        for command in ["rm -rf tre*", "rm -rf .g*", "rm -rf aw*/src", "rm -rf */src", "rm -rf build/**", "rm -rf [t]rees", "rm -rf [a-zA-Z]*", "rm -rf ../oth*"] {
            XCTAssertFalse(allows(command), command)
        }
        XCTAssertTrue(allows("rm -rf bu*"))
        XCTAssertTrue(allows("rm -rf bu*/x*"))
    }

    /// Git knows where a repo's worktrees are, however deep: `rm -rf .claude` would take every agent's.
    func testAFolderWithAWorktreeDeepInsideIsTheUsers() throws {
        let deep = project + "/.agents/trees/one", entry = project + "/.git/worktrees/one"
        for folder in [deep, project + "/.agents/notes", entry] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        try "\(deep)/.git\n".write(toFile: entry + "/gitdir", atomically: true, encoding: .utf8)
        for command in ["rm -rf .agents", "rm -rf .agents/", "rm -rf .ag*", "rm -rf .agents/{notes,trees}"] { XCTAssertFalse(allows(command), command) }
        XCTAssertTrue(allows("rm -rf .agents/notes"))
        XCTAssertFalse(allows("rm -rf .agents", cwd: project, roots: [project + "/.agents", project]))

        // From another worktree of the repo, and as newer versions of git may write it.
        try "gitdir: \(entry)\n".write(toFile: deep + "/.git", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: deep + "/a/b/two", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: project + "/.git/worktrees/two", withIntermediateDirectories: true)
        try "../../../.agents/trees/one/a/b/two/.git".write(toFile: project + "/.git/worktrees/two/gitdir", atomically: true, encoding: .utf8)
        XCTAssertFalse(allows("rm -rf a", cwd: deep, roots: [deep]))
        XCTAssertTrue(allows("rm -rf b", cwd: deep, roots: [deep]))
    }

    /// Braces are the names they stand for, each looked at on its own.
    func testBracesAreEachOfTheirNames() {
        XCTAssertTrue(allows("rm -rf build/{x,y}/{a,b} {one,two}.txt; for d in build/{x,y}; do rm -rf $d; done"))
        for command in [
            "rm -rf trees/{one,x}", "rm -rf {build,trees}", "D=trees; rm -rf $D/{x,one}", "for d in trees/{one,x}; do rm -rf $d; done", "rm -rf .{git,build}",
            "rm -rf \(base.path)/tmp/claude-{501,502}", "rm -rf \(base.path)/tmp/claude-501/{s,x}", "rm -rf build/{1..3}", "F={a,b}; rm -rf $F",
            "OUT=build/run; rm -rf $OUT{1,2}/logs",
        ] {
            XCTAssertFalse(allows(command), command)
        }
    }

    /// A loop comes round again, and a function runs where it is called: what comes later in the text counts too.
    func testWhatRunsAgainOrLater() {
        for command in [
            "for d in a b; do cd $d; rm -rf out; cd ..; done", "clean() { rm -rf out; }\ncd /etc && clean", "clean() { rm -rf \"$PWD/out\"; }\ncd /etc && clean",
            "clean() { for d in \"$PWD\"/{build,dist}; do rm -rf \"$d\"; done; }\ncd /etc\nclean",
            "for i in 1 2; do for d in $PWD/x; do rm -rf $d; done; cd /etc; done", "clean() ( rm -rf out )\npushd /etc; clean", "F=build; clean() { rm -rf $F/x; }; F=/etc clean", "f() F=build; rm -rf $F/x",
            "for d in build; do echo $d; done | while read -r f; do rm -rf $d/cache; done", "for d in build; do true; done & for e in x; do rm -rf $d/x; done",
            "(for d in build; do true; done); (for e in x; do rm -rf $d/x; done)",
        ] {
            XCTAssertFalse(allows(command), command)
        }
        XCTAssertTrue(allows("clean() { rm -rf out; }; clean"))
        XCTAssertTrue(allows("cd build; rm -rf x; cd /etc"), "it ran before the move")
    }

    /// Every way a variable, the folder or the reading of a word may change that is not followed.
    func testWhatIsNotFollowedIsTheUsers() {
        for change in [
            "F+=\"/$X\"", "F[$X]=/etc", "export F+=/$X", "export \"F=/etc\"", "print -v F /etc", "printf -vF /etc", "set -A F /etc", "private F=/etc", "float F=3",
            "zparseopts x=F", ": ${F::=/etc}", "read \"F?dir\" <<< /etc", "for k F in a /etc; do true; done", "true {F}>file", "exec 3>x", "set -o shwordsplit",
            "chdir /etc", "nocorrect cd /etc", "repeat 2 cd ..", "emulate sh -c 'cd /etc'", "time -p cd /etc", "- cd /etc", "command cd /etc",
            "export CDPATH=/; cd etc", "CDPATH=/ cd etc", "CDPATH=/; cd etc", "export IFS=u", "IFS=u; true", "autoload -U x", "echo $((F++))", "echo $((F = 3))", "{ echo a; } always { cd /etc }", "{cd,/etc}", "wait -n -p F", "read IFS < x", "for IFS in u; do true; done", "read CDPATH < x; cd etc", "zmodload zsh/files", "coproc cat",
        ] {
            XCTAssertFalse(allows("F=build; \(change); rm -rf $F build"), change)
        }
        for command in [
            "rm -rf $=F", "F=build; rm -rf $=F", "F=build; rm -rf $~F $^F", "F=build; rm -rf $+F", "rm -rf =ls", "read HOME <<< /etc; rm -rf ~/work/app/build", "read PWD < x; rm -rf $PWD/build", "rm -rf build 12>/dev/null .git", "HOME=/etc; rm -rf ~/work/app/build",
            "for _ in 1 2; do ls -d /etc; rm -rf $_/x; done", "REPLY=build; read <<< /etc; rm -rf $REPLY/x", "rm -rf build -/../../x",
        ] {
            XCTAssertFalse(allows(command), command)
        }
        for harmless in ["set -euo pipefail", "set -e; set +x", "while IFS= read -r l; do echo $l; done < x", "printf '%s\\n' a", "echo $((1 + 2))", "test -v F", "wait"] {
            XCTAssertTrue(allows("F=build; \(harmless); rm -rf $F/a"), harmless)
        }
    }

    /// Text the shell reads otherwise than it looks: a line that goes on, a quote inside something else.
    func testTextThatIsEasyToMisreadIsTheUsers() {
        for command in [
            "rm -rf .git\\\n  build", "rm -rf \"$PWD/\"\\\n  build", "rm -rf .\\\n./other", "cd\\\n  /etc\nrm -rf build", "F=build; rm -rf $F\\\nx",
            "echo \"$(cat <<'E'\nfix: don't drop it\nE\n)\"\ncd /etc\necho \"it's done\"\nrm -rf build",
            "echo $(ls # don't\n)\ncd /etc\necho it\\'s 'x'\nrm -rf build", "echo $(case x in x) echo \"'\";; esac)\ncd /etc; echo \"'\"; rm -rf build",
            "cat <<E\nx \\\nE\nF=build\nE\nrm -rf $F/x", "echo '\u{301}' ; cd /etc; echo '\u{301}'; rm -rf build", "rm -rf build '1'>/dev/null ..",
            "echo a\u{37E} rm -rf build", "rm -rf trees<->", "rm -rf trees<1-9>/x",
        ] {
            XCTAssertFalse(allows(command), command)
        }
        XCTAssertTrue(allows("rm -rf build \\\n  out"))
        XCTAssertTrue(allows("echo \"a \\\n b\"; rm -rf build"))
        XCTAssertTrue(allows("n=$(echo \"$(ls 'x y')\" | wc -l); rm -rf build"))
    }

    /// The disk is looked at before any of the command runs, so what it moves or makes first is not known.
    func testWhatTheCommandItselfPutsThere() {
        for command in ["mv ../other build/x; rm -rf build/x", "ln -s / build/l; rm -rf build/l/etc", "git worktree add build/wt && rm -rf build/wt",
                        "git mv src out/a; rm -rf out", "ls | xargs -I{} mv {} out; rm -rf out", "sudo mv ../other out; rm -rf out",
                        "rsync -a --remove-source-files src/ out/; rm -rf out"] {
            XCTAssertFalse(allows(command), command)
        }
        XCTAssertTrue(allows("rm -rf build; mv out build"), "moved after it")
    }

    func testDeletesInATemporaryFolderAreAccepted() {
        XCTAssertTrue(allows("S=\(base.path)/tmp/claude-501/s/1; rm -rf $S/snap $S/*.log"))
        XCTAssertTrue(allows("rm -rf \(base.path)/tmp/claude-501/s/1/*"))
        for path in ["tmp", "tmp/", "tmp/*", "tmp/claude-501", "tmp/claude-501/s", "tmp/claude-501/s/*",
                     "tmp/CLAUDE-501", "tmp/claude-501/S", "tmp/claude-*", "tmp/claude-501/s/[0-9]*"] {
            XCTAssertFalse(allows("rm -rf \(base.path)/\(path)"), "\(path) holds every session's files")
        }
    }

    /// There too a project is a project, and a worktree a worktree.
    func testAProjectInATemporaryFolderIsStillOne() throws {
        let inside = base.path + "/tmp/app", worktree = base.path + "/tmp/wt", entry = project + "/.git/worktrees/wt"
        for folder in [inside + "/.git", inside + "/build", worktree + "/build", entry] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try "\(worktree)/.git".write(toFile: entry + "/gitdir", atomically: true, encoding: .utf8)
        for command in ["rm -rf .git", "rm -rf ../app", "rm -rf \(inside)", "rm -rf *"] {
            XCTAssertFalse(allows(command, cwd: inside, roots: [inside]), command)
        }
        XCTAssertTrue(allows("rm -rf build", cwd: inside, roots: [inside]))
        XCTAssertFalse(allows("rm -rf \(worktree)"))
        XCTAssertTrue(allows("rm -rf \(worktree)/build"))
    }

    func testAPathThatIsNotCertainIsTheUsers() {
        for command in [
            "rm -rf $F/orig", "rm -rf ${F:-x}/orig", "rm -rf $1", "rm -rf $(pwd)/x", "rm -rf `pwd`/x", "rm -rf \"$TMPDIR/x\"", "rm -rf", "rm -rf ''", "rm -rf $F",
            "rm -rf $F/orig; F=build", "cd nowhere && F=build; rm -rf $F/orig", "[ -d x ] && F=build; rm -rf $F/orig",
            "if true; then F=build; fi; rm -rf $F/a", "(F=build); rm -rf $F/a", "F=build | cat; rm -rf $F/a", "F=build ls; rm -rf $F/a",
            "F=build & rm -rf $F/a", "F=build && true & rm -rf $F/a", "F=build && (true) & rm -rf $F/a", "true && F=build && { true; } & rm -rf $F/a", "F=build; F=/; rm -rf $F/a", "F=build; unset F; rm -rf $F/a", "F=build; read F; rm -rf $F/a",
            "F=$(cat x); rm -rf $F/a", "F=; rm -rf $F/a", "F=\"a b\"; rm -rf $F", "F='*'; rm -rf $F",
            "F=build; eval \"F=\"; rm -rf $F/a", "F=build; . ./env.sh; rm -rf $F/a", "F=build; F+=/..; rm -rf $F", "F=build; printf -v F /; rm -rf $F/a",
            "F=build; for i in 1 2; do rm -rf $F/a; F=/; done", "HOME=/; rm -rf $HOME/work/app/build",
            "cd $X && rm -rf build", "cd .. && rm -rf build", "cd ~ && rm -rf work", "cd /etc; rm -rf build",
            "rm -rf 'unclosed", "rm -rf ~someone/x", "rm -rf $'\\x2f'", "rm -rf {/etc,x}", "rm -rf {a,/etc}", "rm -rf build/{..,x}", "rm -rf build/{,x}",
            "case x in x) rm -rf build;; esac", "rm -rf build\r\nls",
        ] {
            XCTAssertFalse(allows(command), command)
        }
        XCTAssertFalse(allows("rm -rf build", cwd: .some(nil)), "where it runs is not known")
        XCTAssertTrue(allows("rm -rf \(project)/build", cwd: .some(nil)), "a whole path does not need it")
    }

    func testAPathThatMattersIsTheUsers() {
        for path in ["/", "~", "~/work", "/etc/x", ".", "./", "*", "./*", "..", "../other", "build/../..", project, project + "/", project + "/*", ".git",
                     ".git/index.lock", "away/src", "away/", "trees/one", "trees", "trees/*", ".*", "?*"] {
            XCTAssertFalse(allows("rm -rf \(path)"), path)
        }
        XCTAssertTrue(allows("rm away"), "the link, not what it leads to")
        XCTAssertFalse(allows("rm -rf build /etc/x"), "one of them is enough")
        XCTAssertFalse(allows("rm -rf build; rm -rf ../other"))
        for root in ["/", home, base.deletingLastPathComponent().path] {
            XCTAssertFalse(allows("rm -rf work/other", cwd: home, roots: [root]), "\(root) is no project")
        }
    }

    /// Only `rm`, `rmdir` and `unlink` as a command of their own are read. Everything else that deletes is left.
    func testOtherWaysToDeleteAreTheUsers() {
        for command in [
            "sudo rm -rf build", "find build -delete", "ls | xargs rm", "rm -rf build; git clean -fd", "bash -c 'rm -rf build'", "x=$(rm -rf build)",
            "rm -rf build; python3 -c 'import shutil; shutil.rmtree(\"/\")'", "python3 - <<'E'\nimport os\nos.remove('/x')\nE\nrm -rf build",
            "git worktree remove trees/one", "rsync -a --delete a/ b/", "command rm build", "rm() { true; }; rm -rf build", "shred build/x",
            "C='rm -rf'; $C /; rm -rf build",
        ] {
            XCTAssertFalse(allows(command), command)
        }
    }
}
