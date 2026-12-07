# Lists and removes installed .NET SDKs, runtimes and packs under
# /usr/local/share/dotnet on macOS, and clears the NuGet caches.

use ../ui [step done clear-status has-command]

const TYPES = [sdk runtime packs]

# ─── paths ──────────────────────────────────────────────────────────────────

def dotnet-root [] {
    $env.DOTNET_INSTALL_DIR? | default "/usr/local/share/dotnet"
}

# ─── version parsing ────────────────────────────────────────────────────────

def parse-version [v: string] {
    let parts = ($v | split row -n 2 "-")
    let base = $parts.0
    let suffix = if ($parts | length) > 1 { $parts.1 } else { "" }
    let nums = ($base | split row ".")
    if ($nums | length) != 3 { return null }
    try {
        let mj = ($nums.0 | into int)
        let mn = ($nums.1 | into int)
        let pt = ($nums.2 | into int)
        {
            raw: $v
            major: $mj
            minor: $mn
            patch: $pt
            preview: ($suffix | is-not-empty)
            suffix: $suffix
            band: ((($pt / 100) | math floor | into int) * 100)
        }
    } catch { null }
}

def pad [] {
    $in | into string | fill --alignment right --character "0" --width 10
}

# Sortable text: numbers are padded so rc.10 follows rc.2, and a release follows its previews.
def version-key [p: record] {
    let suffix = if $p.preview {
        $p.suffix | split row "." | each {|s| if $s =~ '^\d+$' { $s | pad } else { $s } } | str join "."
    } else { "~" }
    [($p.major | pad) ($p.minor | pad) ($p.patch | pad) $suffix] | str join "."
}

def newest-first [] {
    $in | sort-by {|i| version-key $i.parsed } | reverse
}

# ─── bundle discovery ──────────────────────────────────────────────────────

def scan-versions [dir: path] {
    if not ($dir | path exists) { return [] }
    ls $dir | where type == "dir" | each {|e|
        let name = ($e.name | path basename)
        let parsed = (parse-version $name)
        if $parsed == null { null } else {
            {version: $name, parsed: $parsed, path: $e.name}
        }
    } | compact
}

def detect-arch [bundle_path: path] {
    if ($bundle_path | str contains "/x64/") { return "x64" }
    let rid_file = ($bundle_path | path join "NETCoreSdkRuntimeIdentifierChain.txt")
    if ($rid_file | path exists) {
        let txt = (try { open --raw $rid_file } catch { "" })
        if ($txt | str contains "osx-arm64") { return "arm64" }
        if ($txt | str contains "osx-x64") { return "x64" }
    }
    if $nu.os-info.arch == "aarch64" { "arm64" } else { "x64" }
}

def group-versions [type: string] {
    $in | group-by version --to-table | each {|g|
        let first = ($g.items | first)
        {
            type: $type
            version: $first.version
            parsed: $first.parsed
            arch: (detect-arch $first.path)
            paths: ($g.items | get path)
        }
    }
}

# Every install as {type, version, parsed, arch, paths}. A runtime is the shared
# frameworks plus host/fxr of one version; packs are the .NET packs plus templates.
def discover-installs [] {
    let root = (dotnet-root)
    [$root ($root | path join "x64")] | where {|r| $r | path exists } | each {|r|
        let packs_dir = ($r | path join "packs")
        let packs = if ($packs_dir | path exists) {
            ls $packs_dir | get name | where {|n|
                ($n | path basename) =~ '^Microsoft\.(NETCore\.App\.(Ref|Host\..+)|AspNetCore\.App\.Ref)$'
            }
        } else { [] }

        let sdks = (scan-versions ($r | path join "sdk") | group-versions sdk)
        let runtimes = (
            ["shared/Microsoft.NETCore.App" "shared/Microsoft.AspNetCore.App" "shared/Microsoft.AspNetCore.All" "host/fxr"]
            | each {|d| scan-versions ($r | path join $d) } | flatten | group-versions runtime
        )
        let packs = (
            $packs | append ($r | path join "templates")
            | each {|d| scan-versions $d } | flatten | group-versions packs
        )
        $sdks | append $runtimes | append $packs
    } | flatten
}

# ─── global.json detection ─────────────────────────────────────────────────

def find-global-json [] {
    mut dir = $env.PWD
    loop {
        let candidate = ($dir | path join "global.json")
        if ($candidate | path exists) { return $candidate }
        let parent = ($dir | path dirname)
        if $parent == $dir { return null }
        $dir = $parent
    }
}

# True when the `dotnet` binary is on PATH.
def dotnet-available [] {
    (has-command dotnet)
}

# The SDK `dotnet` resolves in this folder.
def cwd-active-sdk [] {
    if not (dotnet-available) { return null }
    let r = (^dotnet --version | complete)
    if $r.exit_code == 0 { $r.stdout | str trim } else { null }
}

# ─── selection ─────────────────────────────────────────────────────────────

def in-version [target: string] {
    let parts = ($target | split row ".")
    $in | where {|i|
        match ($parts | length) {
            1 => ($"($i.parsed.major)" == $target)
            2 => ($"($i.parsed.major).($i.parsed.minor)" == $target)
            _ => ($i.version == $target)
        }
    }
}

def is-exact [target: string] {
    ($target | split row "." | length) > 2
}

def of-types [sdk: bool, runtime: bool] {
    let installs = $in
    if $sdk == $runtime { return $installs }
    let types = if $sdk { [sdk packs] } else { [runtime] }
    $installs | where type in $types
}

def label-latest [pinned: any] {
    $in
    | group-by {|i| $"($i.type) ($i.arch) ($i.parsed.major)" } --to-table
    | each {|g|
        let sorted = ($g.items | newest-first)
        let usable = ($sorted | where {|i| $i.type != "runtime" or ($i.paths | any {|p| $p =~ '/Microsoft\.NETCore\.App/' }) })
        let latest = ($usable | append $sorted | first | get version)
        $sorted | each {|i|
            let is_pinned = ($i.type == "sdk" and $i.version == $pinned)
            $i | insert action (if $i.version == $latest or $is_pinned { "keep" } else { "remove" })
               | insert note (if $is_pinned { "used by global.json here" } else { "" })
        }
    }
    | flatten
}

def make-plan [installs: list, targets: list<string>, all: bool] {
    let pinned = if (find-global-json) == null { null } else { cwd-active-sdk }
    let labelled = ($installs | label-latest $pinned)
    if ($targets | is-empty) { return $labelled }

    let removed = ($targets | where {|t| $all or (is-exact $t) } | each {|t| $labelled | in-version $t } | flatten
        | update action "remove" | update note "")
    let cleaned = ($targets | where {|t| not ($all or (is-exact $t)) } | each {|t| $labelled | in-version $t } | flatten)
    $removed | append $cleaned | uniq-by type version arch
}

def show-plan [plan: list] {
    let groups = ($plan | group-by {|i| $i.parsed.major } --to-table | rename major items
        | sort-by {|g| $g.major | into int } --reverse)
    for g in $groups {
        print --stderr ""
        print --stderr $"(ansi default_bold).NET ($g.major)(ansi reset)"
        for action in [keep remove] {
            for type in $TYPES {
                for i in ($g.items | where action == $action and type == $type | newest-first) {
                    let colour = if $action == "keep" { ansi green } else { ansi red }
                    let arch = if $i.arch == "x64" { " x64" } else { "" }
                    let note = if ($i.note | is-empty) { "" } else { $"  (ansi dark_gray)($i.note)(ansi reset)" }
                    print --stderr $"  ($colour)($action | fill --width 6)(ansi reset)  ($type | fill --width 7)  (ansi cyan)($i.version)(ansi reset)($arch)($note)"
                }
            }
        }
    }
    print --stderr ""
}

def confirm [question: string, yes: bool] {
    if $yes { return true }
    let reply = (input $"(ansi yellow)($question) [y/N] (ansi reset)")
    let ok = (($reply | str trim | str lowercase) in ["y" "yes"])
    if not $ok { print --stderr "Nothing removed." }
    $ok
}

def delete-paths [paths: list<string>] {
    let root = (dotnet-root)
    let outside = ($paths | where {|p| not ($p | str starts-with $"($root)/") })
    if ($outside | is-not-empty) {
        error make --unspanned {msg: $"Refusing to delete paths outside ($root): ($outside | str join ', ')"}
    }
    let owner = (ls --long --directory $root | first | get user)
    if $owner == (^whoami | str trim) { ^rm -rf ...$paths } else { ^sudo rm -rf ...$paths }
    let left = ($paths | where {|p| $p | path exists })
    if ($left | is-not-empty) {
        error make --unspanned {msg: $"Could not remove: ($left | str join ', ')"}
    }
}

# ─── nuget locals ──────────────────────────────────────────────────────────

# Parse `dotnet nuget locals all --list` output into [{name, path}].
# Returns [] if dotnet isn't available or the call fails.
def get-nuget-locations [] {
    if not (dotnet-available) { return [] }
    let r = (^dotnet nuget locals all --list | complete)
    if $r.exit_code != 0 { return [] }
    $r.stdout
    | lines
    | each {|line| $line | parse --regex '^(?:info : )?(?P<name>[\w-]+): (?P<path>.+)$' }
    | flatten
}

def dir-size [path: path] {
    if not ($path | path exists) { return 0 }
    let r = (^du -sk $path | complete)
    if $r.exit_code != 0 { return 0 }
    let kb = ($r.stdout | str trim | split row "\t" | first | into int)
    $kb * 1024
}

def discover-nuget [] {
    step --tick 0 "Reading the NuGet caches"
    let found = (get-nuget-locations | enumerate | each {|it|
        step --tick ($it.index + 1) $"Measuring NuGet (ansi cyan)($it.item.name)(ansi reset)"
        {name: $it.item.name, size: (dir-size $it.item.path | into filesize), path: $it.item.path}
    })
    clear-status
    $found
}

# ─── completers ────────────────────────────────────────────────────────────

def nuget-resource-names [] {
    [
        {value: "http-cache",      description: "Cached HTTP responses from NuGet feeds"}
        {value: "global-packages", description: "Extracted packages (slow to rebuild)"}
        {value: "temp",            description: "Scratch files during install/restore"}
        {value: "plugins-cache",   description: "Auth plugin response cache"}
    ]
}

def "nu-complete purge nuget" [] { nuget-resource-names }

def "nu-complete purge version" [] {
    let installs = (try { discover-installs | newest-first } catch { [] })
    let majors = ($installs | get parsed.major | uniq | each {|m| {value: $"($m)", description: $"Clean up .NET ($m), keeping its latest"} })
    let exact = ($installs | group-by version --to-table | each {|g|
        {value: $g.version, description: ($g.items | get type | uniq | str join ", ")}
    })
    {options: {sort: false}, completions: ($majors | append $exact)}
}

# ─── commands ──────────────────────────────────────────────────────────────

# Clean up installed .NET versions, keeping the latest SDK, runtime and packs of each.
#
# Shows what stays and what goes, then asks before removing anything.
@example "Clean up every .NET version, keeping the latest of each" { dotnet purge }
@example "Clean up .NET 11, keeping its latest" { dotnet purge 11 }
@example "Clean up .NET 10 and .NET 11" { dotnet purge 10 11 }
@example "Clean up the .NET 11 runtimes only" { dotnet purge 11 --runtime }
@example "Remove .NET 11 entirely" { dotnet purge 11 --all }
@example "Remove exactly one version" { dotnet purge 10.0.12 }
export def "dotnet purge" [
    ...versions: string@"nu-complete purge version"  # .NET versions (11, 11.0) or exact versions (10.0.12)
    --sdk                                            # SDKs and their packs only
    --runtime                                        # Runtimes only
    --all                                            # Remove the given versions entirely, the latest included
    --yes(-y)                                        # Skip the confirmation
] {
    if $all and ($versions | is-empty) {
        error make --unspanned {msg: "--all needs a version", help: "For example: dotnet purge 11 --all"}
    }
    let bad = ($versions | where {|v| $v !~ '^\d+(\.\d+(\.\d+(-[\w.-]+)?)?)?$' })
    if ($bad | is-not-empty) {
        error make --unspanned {msg: $"Not a .NET version: ($bad | str join ', ')", help: "For example: dotnet purge 11"}
    }

    let installs = (discover-installs | of-types $sdk $runtime)
    let missing = ($versions | where {|v| $installs | in-version $v | is-empty })
    if ($missing | is-not-empty) {
        error make --unspanned {msg: $"Not installed: ($missing | str join ', ')", help: "Run dotnet purge list to see what is installed."}
    }

    let plan = (make-plan $installs $versions $all)
    if ($plan | is-empty) {
        print --stderr "No .NET versions are installed."
        return
    }

    show-plan $plan
    let targets = ($plan | where action == "remove")
    let count = ($targets | length)
    if $count == 0 {
        print --stderr "Nothing to remove."
        return
    }
    if not (confirm $"Remove ($count)?" $yes) { return }

    delete-paths ($targets | get paths | flatten)
    done $"Removed ($count)."
}

# Show the installed .NET SDKs, runtimes and packs.
export def "dotnet purge list" [
    ...versions: string@"nu-complete purge version"  # Only these versions
    --sdk                                            # SDKs and their packs only
    --runtime                                        # Runtimes only
] {
    let installs = (discover-installs | of-types $sdk $runtime)
    let shown = if ($versions | is-empty) { $installs } else {
        $versions | each {|v| $installs | in-version $v } | flatten | uniq
    }
    $TYPES | each {|t| $shown | where type == $t | newest-first } | flatten | select type version arch paths
}

# Clear the NuGet caches: all of them, or the ones named.
export def "dotnet purge nuget" [
    ...names: string@"nu-complete purge nuget"  # Caches to clear
    --yes(-y)                                   # Skip the confirmation
] {
    let unknown = ($names | where {|n| $n not-in (nuget-resource-names | get value) })
    if ($unknown | is-not-empty) {
        error make --unspanned {msg: $"Not a NuGet cache: ($unknown | str join ', ')", help: $"Choose from: (nuget-resource-names | get value | str join ', ')"}
    }
    if not (dotnet-available) {
        error make --unspanned {msg: "dotnet is not on PATH, so the NuGet caches cannot be cleared"}
    }
    let found = (discover-nuget)
    let targets = if ($names | is-empty) { $found } else { $found | where name in $names }
    if ($targets | is-empty) {
        error make --unspanned {msg: "dotnet did not report any NuGet caches"}
    }

    print --stderr ""
    for t in $targets {
        print --stderr $"  (ansi red)clear(ansi reset)  ($t.name | fill --width 15)  (ansi cyan)($t.size)(ansi reset)"
    }
    print --stderr ""
    if not (confirm $"Clear ($targets | length)?" $yes) { return }

    for t in $targets {
        let r = (^dotnet nuget locals $t.name --clear | complete)
        if $r.exit_code != 0 {
            error make --unspanned {msg: $"Could not clear ($t.name): ($r.stderr | str trim)"}
        }
    }
    done $"Cleared ($targets | length)."
}
