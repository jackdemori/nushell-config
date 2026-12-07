# Lists and removes installed .NET SDKs, runtimes and packs under
# /usr/local/share/dotnet on macOS, with their Homebrew casks, and clears the NuGet caches.

use ../ui [done with-spinner has-command]

const TYPES = [sdk runtime packs]
const LABELS = {sdk: "SDK", runtime: "Runtime", packs: "Packs"}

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

# ─── Homebrew casks ────────────────────────────────────────────────────────

# Casks install to the default root only, so another DOTNET_INSTALL_DIR has none unless it names its own Caskroom.
def caskroom [] {
    if $env.DOTNET_CASKROOM? != null { return $env.DOTNET_CASKROOM }
    if $env.DOTNET_INSTALL_DIR? != null { return null }
    [/opt/homebrew/Caskroom /usr/local/Caskroom] | where {|d| $d | path exists } | get --optional 0
}

# The versioned SDK casks (dotnet-sdk10, dotnet-sdk10-0-400) as {name, version, parsed, size, paths}.
def discover-casks [] {
    let room = (caskroom)
    if $room == null or not (has-command brew) { return [] }
    ls $room | where {|e| $e.type == "dir" and ($e.name | path basename) =~ '^dotnet-sdk\d' } | each {|e|
        ls $e.name | where type == "dir" | each {|v|
            let version = ($v.name | path basename | split row "," | first)
            let parsed = (parse-version $version)
            if $parsed == null { null } else {
                {name: ($e.name | path basename), version: $version, parsed: $parsed, size: (dir-size $v.name | into filesize), paths: [$v.name]}
            }
        } | compact
    } | flatten
}

# Gives each SDK row the casks that installed it, so they go together.
def attach-casks [casks: list] {
    $in | each {|r|
        let own = if $r.contents !~ 'SDK' or $r.version =~ 'x64' { [] } else { $casks | where version == $r.parsed.raw }
        $r | insert casks ($own | each {|c| $c.name }) | update size ($r.size + ($own | each {|c| $c.size } | append 0B | math sum))
    }
}

# Rows for the casks whose SDK is no longer on disk.
def stale-cask-rows [casks: list, versions: list<string>] {
    let sdks = (discover-installs | where type == "sdk" | each {|i| $i.version })
    let stale = ($casks | where {|c| $c.version not-in $sdks })
    let shown = if ($versions | is-empty) { $stale } else {
        $versions | each {|v| $stale | in-version $v } | flatten | uniq
    }
    $shown | each {|c|
        {
            kind: "cask"
            major: $c.parsed.major
            action: "remove"
            version: ($c.version | short-version)
            parsed: $c.parsed
            contents: $"Homebrew ($c.name)"
            note: ""
            size: $c.size
            paths: $c.paths
            casks: [$c.name]
        }
    }
}

# Uninstalls casks after their files are gone. Homebrew deletes every file on a package's receipt, and SDKs of one
# .NET version share files (dnx, sdk-manifests), so the receipts are forgotten first. Never zap: it deletes the
# dotnet host, ~/.dotnet and ~/.nuget.
def remove-casks [names: list<string>] {
    let on_disk = (discover-installs | each {|i| $i.version } | uniq)
    let receipts = (^pkgutil --pkgs | lines
        | parse --regex '^(?P<id>com\.microsoft\.dotnet\..+?\.(?P<version>\d+\.\d+\.\d+(?:-.+)?)\.component\.osx\.\w+)$'
        | where {|r| $r.version not-in $on_disk } | get id)
    let elevate = (needs-sudo)
    let failed = (with-spinner "Forgetting old package receipts" {
        $receipts | each {|id|
            let r = if $elevate { ^sudo --non-interactive pkgutil --forget $id | complete } else { ^pkgutil --forget $id | complete }
            if $r.exit_code != 0 { $id } else { null }
        } | compact
    })
    if ($failed | is-not-empty) {
        error make --unspanned {msg: $"Homebrew was left alone, because these receipts could not be forgotten: ($failed | str join ', ')"}
    }
    let label = ($names | str join ", ")
    let r = (with-spinner $"Uninstalling (ansi cyan)($label)(ansi reset) from Homebrew" {
        with-env {HOMEBREW_NO_AUTO_UPDATE: "1", HOMEBREW_NO_AUTOREMOVE: "1"} { ^brew uninstall --cask ...$names | complete }
    })
    if $r.exit_code != 0 {
        error make --unspanned {msg: $"Could not uninstall ($label) from Homebrew: ($r.stderr | str trim)"}
    }
    done $"Uninstalled (ansi cyan)($label)(ansi reset) from Homebrew"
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

# ─── display ───────────────────────────────────────────────────────────────

def add-sizes [] {
    let installs = $in
    let sizes = (^du -sk ...($installs | get paths | flatten) | complete | get stdout | lines | parse "{kb}\t{path}")
    let by_path = ($sizes | reduce --fold {} {|s, acc| $acc | insert $s.path ($s.kb | into int) })
    $installs | insert size {|i|
        $i.paths | each {|p| $by_path | get --optional ([$p] | into cell-path) | default 0 } | append 0 | math sum | $in * 1024 | into filesize
    }
}

def load-installs [versions: list<string>, sdk: bool, runtime: bool] {
    let bad = ($versions | where {|v| $v !~ '^\d+(\.\d+(\.\d+(-[\w.-]+)?)?)?$' })
    if ($bad | is-not-empty) {
        error make --unspanned {msg: $"Not a .NET version: ($bad | str join ', ')", help: "For example: dotnet purge 11"}
    }
    let installs = (discover-installs | of-types $sdk $runtime)
    let missing = ($versions | where {|v| $installs | in-version $v | is-empty })
    if ($missing | is-not-empty) {
        error make --unspanned {msg: $"Not installed: ($missing | str join ', ')", help: "Run dotnet purge list to see what is installed."}
    }
    if ($installs | is-empty) { return [] }
    with-spinner "Measuring the installed .NET versions" { $installs | add-sizes }
}

def short-version [] {
    $in | str replace --regex '^([^-]+-[a-z]+\.\d+).*$' '$1'
}

# One row per version: its runtime and packs together, and packs left behind by removed versions as a single row.
def to-rows [] {
    $in | group-by {|i| $i.parsed.major } --to-table | rename major items
    | sort-by {|g| $g.major | into int } --reverse
    | each {|g|
        let versions = ($g.items | group-by {|i| $"($i.action) ($i.version) ($i.arch)" } --to-table | get items
            | each {|items|
                let first = ($items | first)
                let contents = ($TYPES | where {|t| $t in $items.type } | each {|t| $LABELS | get $t } | str join " + ")
                let arch = if $first.arch == "x64" { " (x64)" } else { "" }
                {
                    kind: "install"
                    major: $g.major
                    action: $first.action
                    version: $"($first.version | short-version)($arch)"
                    parsed: $first.parsed
                    contents: $contents
                    note: ($items.note | where {|n| $n | is-not-empty } | get --optional 0 | default "")
                    size: ($items.size | math sum)
                    paths: ($items.paths | flatten)
                }
            })
        let orphans = ($versions | where action == "remove" and contents == "Packs" | newest-first)
        let rest = ($versions | where {|v| $v.action != "remove" or $v.contents != "Packs" } | newest-first)
        let leftover = if ($orphans | length) < 2 { $orphans } else {
            [($orphans | first | merge {
                version: $"($orphans | last | get version) to ($orphans | first | get version)"
                contents: $"Packs × ($orphans | length)"
                size: ($orphans.size | math sum)
                paths: ($orphans.paths | flatten)
            })]
        }
        $rest | where action == "keep" | append ($rest | where action == "remove") | append $leftover
    } | flatten
}

const ICONS = {keep: "✓", remove: "✗", cache: "•"}
const COLOURS = {keep: green, remove: red, cache: blue}

def show-rows [rows: list] {
    let table = ($rows | each {|r|
        let note = if ($r.note | is-empty) { "" } else { $" (ansi dark_gray)\(($r.note)\)(ansi reset)" }
        {
            ".NET": $r.major
            Version: $"(ansi ($COLOURS | get $r.action))($ICONS | get $r.action) ($r.version)(ansi reset)"
            Contents: $"($r.contents)($note)"
            Size: $r.size
        }
    })
    let table = if ($rows | all {|r| $r.kind == "cache" }) { $table | reject ".NET" Contents | rename Cache } else { $table }
    print --stderr ($table | table --index false)
}

# The rows to remove, as picked in an arrow-key menu: the old versions at once, or any row from a checklist.
# Empty when cancelled.
def pick-rows [rows: list, verb: string] {
    if not ((is-terminal --stdin) and (is-terminal --stderr)) {
        error make --unspanned {msg: "Nothing was removed, because there is no terminal to confirm in", help: "Pass --yes to skip the confirmation."}
    }
    let removable = ($rows | where action == "remove")
    let all = if ($rows | length) == 1 { "" } else if ($rows | any {|r| $r.action == "keep" }) { " old versions" } else { " all" }
    let go = $"($verb)($all) and free ($removable.size | append 0B | math sum)"
    let choose = $"Choose what to ($verb | str lowercase)"
    let options = (
        (if ($removable | is-empty) { [] } else { [$go] })
        | append (if ($rows | length) == 1 and ($removable | is-not-empty) { [] } else { [$choose] })
        | append "Cancel"
    )
    let answer = ($options | input list --no-footer)
    if $answer == $go { return $removable }
    if $answer != $choose { return [] }
    let ordered = ([remove cache keep] | each {|a| $rows | where action == $a } | flatten)
    let picked = ($ordered
        | each {|r| {version: $"($ICONS | get $r.action) ($r.version)", contents: $r.contents, size: $r.size} }
        | input list --multi --index $"(ansi dark_gray)Space to select, Enter to ($verb | str lowercase), Esc to cancel(ansi reset)")
    $picked | default [] | each {|i| $ordered | get $i }
}

def cancelled [] {
    print --stderr $"(ansi yellow_bold)⚠(ansi reset) Cancelled, nothing was removed."
}

def delete-rows [all_rows: list] {
    let rows = ($all_rows | where kind == "install")
    let caches = ($all_rows | where kind == "cache")
    let casks = ($all_rows | each {|r| $r.casks? | default [] } | flatten | uniq)
    if (($rows | is-not-empty) or ($casks | is-not-empty)) and (needs-sudo) {
        ^sudo --validate --prompt "🔒 Password to remove .NET files: "
    }
    if ($rows | is-not-empty) { delete-installs $rows }
    if ($casks | is-not-empty) { remove-casks $casks }
    if ($caches | is-not-empty) { clear-caches $caches }
    done $"Freed (ansi cyan)($all_rows.size | math sum)(ansi reset)."
}

def clear-caches [caches: list] {
    for c in $caches {
        let r = (with-spinner $"Clearing (ansi cyan)($c.version)(ansi reset)" { ^dotnet nuget locals $c.version --clear | complete })
        if $r.exit_code != 0 {
            error make --unspanned {msg: $"Could not clear ($c.version): ($r.stderr | str trim)"}
        }
        done $"Cleared (ansi cyan)($c.version)(ansi reset)"
    }
}

def needs-sudo [] {
    (ls --long --directory (dotnet-root) | first | get user) != (^whoami | str trim)
}

def delete-installs [rows: list] {
    let root = (dotnet-root)
    let outside = ($rows.paths | flatten | where {|p| not ($p | str starts-with $"($root)/") })
    if ($outside | is-not-empty) {
        error make --unspanned {msg: $"Refusing to delete paths outside ($root): ($outside | str join ', ')"}
    }
    let elevate = (needs-sudo)

    let total = ($rows | length)
    for it in ($rows | enumerate) {
        let r = $it.item
        let result = (with-spinner $"Removing (ansi cyan)($r.version)(ansi reset) (ansi dark_gray)($it.index + 1) of ($total)(ansi reset)" {
            if $elevate { ^sudo --non-interactive rm -rf ...$r.paths | complete } else { ^rm -rf ...$r.paths | complete }
        })
        if $result.exit_code != 0 {
            error make --unspanned {msg: $"Could not remove ($r.version): ($result.stderr | str trim)"}
        }
        done $"Removed (ansi cyan)($r.version)(ansi reset)"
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

# The NuGet caches that hold anything, as rows.
def cache-rows [] {
    with-spinner "Measuring the NuGet caches" {
        get-nuget-locations | each {|l|
            {
                kind: "cache"
                major: ""
                action: "cache"
                version: $l.name
                contents: "NuGet cache"
                note: ""
                size: (dir-size $l.path | into filesize)
                paths: [$l.path]
            }
        } | where size > 0B
    }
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
# Shows what stays (✓), what goes (✗) and the NuGet caches (•). An SDK's Homebrew cask goes with it. Then remove the old versions, choose from everything, or cancel.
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
]: nothing -> nothing {
    if $all and ($versions | is-empty) {
        error make --unspanned {msg: "--all needs a version", help: "For example: dotnet purge 11 --all"}
    }
    let installs = (load-installs $versions $sdk $runtime)
    let versions_rows = (with-spinner "Finding the latest versions" {
        let casks = if $runtime and not $sdk { [] } else { discover-casks }
        let rows = if ($installs | is-empty) { [] } else { make-plan $installs $versions $all | to-rows | attach-casks $casks }
        $rows | append (stale-cask-rows $casks $versions) | sort-by {|r| 0 - ($r.major | into int) }
    })
    let caches = if $yes or $sdk or $runtime or ($versions | is-not-empty) { [] } else { cache-rows }
    let rows = ($versions_rows | append $caches)
    if ($rows | is-empty) {
        print --stderr $"(ansi yellow_bold)⚠(ansi reset) No .NET versions are installed."
        return
    }

    show-rows $rows
    if $yes and ($rows | where action == "remove" | is-empty) {
        done "Already clean."
        return
    }
    let targets = if $yes { $rows | where action == "remove" } else { pick-rows $rows "Remove" }
    if ($targets | is-empty) { cancelled; return }
    delete-rows $targets
}

# Show the installed .NET SDKs, runtimes, packs and the NuGet caches as a table you can filter and sort.
@example "Every install, largest first" { dotnet purge list | sort-by size --reverse }
@example "How much space .NET 10 takes" { dotnet purge list 10 | get size | math sum }
export def "dotnet purge list" [
    ...versions: string@"nu-complete purge version"  # Only these versions
    --sdk                                            # SDKs and their packs only
    --runtime                                        # Runtimes only
]: nothing -> table {
    let installs = (load-installs $versions $sdk $runtime)
    let shown = if ($versions | is-empty) { $installs } else {
        $versions | each {|v| $installs | in-version $v } | flatten | uniq-by type version arch
    }
    let caches = if $sdk or $runtime or ($versions | is-not-empty) { [] } else {
        cache-rows | each {|c| {type: "nuget", version: $c.version, arch: "", size: $c.size} }
    }
    $TYPES | each {|t| $shown | where type == $t | newest-first } | flatten | select --optional type version arch size | append $caches
}

# Clear the NuGet caches: all of them, or the ones named.
export def "dotnet purge nuget" [
    ...names: string@"nu-complete purge nuget"  # Caches to clear
    --yes(-y)                                   # Skip the confirmation
]: nothing -> nothing {
    let unknown = ($names | where {|n| $n not-in (nuget-resource-names | get value) })
    if ($unknown | is-not-empty) {
        error make --unspanned {msg: $"Not a NuGet cache: ($unknown | str join ', ')", help: $"Choose from: (nuget-resource-names | get value | str join ', ')"}
    }
    if not (dotnet-available) {
        error make --unspanned {msg: "dotnet is not on PATH, so the NuGet caches cannot be cleared"}
    }
    let rows = (cache-rows | where {|c| ($names | is-empty) or $c.version in $names } | update action "remove")
    if ($rows | is-empty) {
        done "Already clean."
        return
    }
    show-rows $rows
    let targets = if $yes { $rows } else { pick-rows $rows "Clear" }
    if ($targets | is-empty) { cancelled; return }
    delete-rows $targets
}
