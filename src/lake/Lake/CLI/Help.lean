/-
Copyright (c) 2017 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Gabriel Ebner, Sebastian Ullrich, Mac Malone
-/
module

prelude
public import Init.Data.ToString
import Lake.Version

namespace Lake

public def usage :=
uiVersionString ++ "

USAGE:
  lake [OPTIONS] <COMMAND>

COMMANDS:
  new <name> <temp>     create a Lean package in a new directory
  init <name> <temp>    create a Lean package in the current directory
  build <targets>...    build targets
  query <targets>...    build targets and output results
  exe <exe> <args>...   build an exe and run it in Lake's environment
  samply <exe>          profile an exe with samply and demangle Lean names
  check-build           check if any default build targets are configured
  test                  test the package using the configured test driver
  check-test            check if there is a properly configured test driver
  lint                  lint the package
  check-lint            check if there is a properly configured lint driver
  clean                 remove build outputs
  shake                 minimize imports in source files
  comparator            judge a solution against a challenge
  check                 check this project against external checker(s)
  env <cmd> <args>...   execute a command in Lake's environment
  lean <file>           elaborate a Lean file in Lake's context
  update                update dependencies and save them to the manifest
  pack                  pack build artifacts into an archive for distribution
  unpack                unpack build artifacts from an distributed archive
  upload <tag>          upload build artifacts to a GitHub release
  cache                 manage the Lake cache
  script                manage and run workspace scripts
  scripts               shorthand for `lake script list`
  run <script>          shorthand for `lake script run`
  translate-config      change language of the package configuration
  serve                 start the Lean language server

BASIC OPTIONS:
  --version             print version and exit
  --help, -h            print help of the program or a command and exit
  --dir, -d=file        use the package configuration in a specific directory
  --file, -f=file       use a specific file for the package configuration
  -K key[=value]        set the configuration file option named key
  --old                 only rebuild modified modules (ignore transitive deps)
  --rehash, -H          hash all files for traces (do not trust `.hash` files)
  --update              update dependencies on load (e.g., before a build)
  --packages=file       JSON file of package entries that override the manifest
  --reconfigure, -R     elaborate configuration files instead of using OLeans
  --keep-toolchain      do not update toolchain on workspace update
  --allow-empty         accept bare builds with no default targets configured
  --no-build            exit immediately if a build target is not up-to-date
  --fail-fast           stop scheduling new build jobs after the first required failure
  --no-cache            build packages locally; do not download build caches
  --try-cache           attempt to download build caches for supported packages
  --json, -J            output JSON-formatted results (in `lake query`)
  --text                output results as plain text (in `lake query`)

OUTPUT OPTIONS:
  --quiet, -q           hide informational logs and the progress indicator
  --verbose, -v         show trace logs (command invocations) and built targets
  --ansi, --no-ansi     toggle the use of ANSI escape codes to prettify output
  --log-level=lv        minimum log level to output on success
                        (levels: trace, info, warning, error)
  --fail-level=lv       minimum log level to fail a build (default: error)
  --iofail              fail build if any I/O or other info is logged
                        (same as --fail-level=info)
  --wfail               fail build if warnings are logged
                        (same as --fail-level=warning)


See `lake help <command>` for more information on a specific command."

def newInitHelp :=
s!"If you are using Lake through Elan (which is standard), you can create a
package with a specific Lean version via the `+` option.

The initial configuration and starter files are based on the template:

  std                   library and executable; default
  exe                   executable only
  lib                   library only
  math-lax              library only with a Mathlib dependency
  math                  library with Mathlib standards for linting and workflows

Templates can be suffixed with `.lean` or `.toml` to produce a Lean or TOML
version of the configuration file, respectively. The default is TOML."

def helpNew :=
s!"Create a Lean package in a new directory

USAGE:
  lake [+<lean-version>] new <name> [<template>][.<language>]

{newInitHelp}"

def helpInit :=
s!"Create a Lean package in the current directory

USAGE:
  lake [+<lean-version>] init [<name>] [<template>][.<language>]

{newInitHelp}

You can create a package with current directory's name via `lake init .`
or a bare `lake init`."

def helpBuild :=
"Build targets

USAGE:
  lake build [<targets>...] [-o <mappings>] [--package <name>]

A target is specified with a string of the form:

  [@[<package>]/][<target>|[+]<module>][:<facet>]

You can also use the source path of a module as a target. For example,

  lake build Foo/Bar.lean:o

will build the Lean module (within the workspace) whose source file is
`Foo/Bar.lean` and compile the generated C file into a native object file.

The `@` and `+` markers can be used to disambiguate packages and modules
from file paths or other kinds of targets (e.g., executables or libraries).

LIBRARY FACETS:         build the library's ...
  elabArts              elaboration artifacts (*.olean, *.ilean files)
  irArts (default)      compilation artifacts (*.ir, *.ir.sig, *.c files)
  static                static artifact (*.a file)
  shared                shared artifact (*.so, *.dll, or *.dylib file)

MODULE FACETS:          build the module's ...
  deps                  dependencies (e.g., imports, shared libraries, etc.)
  elabArts              elaboration artifacts (*.olean, *.ilean files)
  irArts (default)      compilation artifacts (*.ir, *.ir.sig, *.c files)
  olean                 OLean (binary blob of Lean data for importers)
  ilean                 ILean (binary blob of metadata for the Lean LSP server)
  c                     compiled C file
  bc                    compiled LLVM bitcode file
  c.o                   compiled object file (of its C file)
  bc.o                  compiled object file (of its LLVM bitcode file)
  o                     compiled object file (of its configured backend)
  dynlib                shared library (e.g., for `--load-dynlib`)

TARGET EXAMPLES:        build the ...
  a                     default facet(s) of target `a`
  @a                    default target(s) of package `a`
  +A                    default facet(s) of module `A`
  @/a                   default facet(s) of target `a` of the root package
  @a/b                  default facet(s) of target `b` of package `a`
  @a/+A:c               C file of module `A` of package `a`
  :foo                  facet `foo` of the root package

A bare `lake build` command will build the default target(s) of the root
package. Package dependencies are not updated during a build.

With the Lake cache enabled, Lake can track the targets the build covers
(both those up-to-date and those newly built) and write the input-to-outputs
mappings of each to a file specified by the `-o` option. By default, with `-o`,
Lake will track the targets of the root package, use `--package` to select a
different one. These mappings can then be used to upload the build artifacts
to a remote cache with `lake cache put`. This will only include the artifacts
from the covered targets. Other targets in the package will not be tracked.

ENVIRONMENT:
  LAKE_NO_BUILD_LOCK    if true (e.g., `1`), take neither the workspace's
                        `.lake/build.lock` nor the input lock

  The artifact cache is writable for a package that sets
  `enableArtifactCache = true`, or that leaves it unset in a workspace that
  enables the cache (e.g., `LAKE_ARTIFACT_CACHE=true`). Then two Lake
  processes that must build the same module input build it only once: one
  builds it, holding a lock file in the cache's `locks` directory, and the
  other waits for it and then restores the outputs from the cache. The lock
  is held until the outputs are in the cache, except while the kept-module
  checker checks the module (then another process may compile that module
  during the check) and while the build waits for another build's claim of
  the input in the remote cache. A package with
  `enableArtifactCache = false` takes no lock.

BUILD SERVICE:          compile Lean modules and their native code on a shared service
  LAKE_REMOTE_EXEC            service endpoint (grpc://host:port or grpcs://host:port), which turns
                              service mode on
  LAKE_REMOTE_EXEC_TOOLCHAIN  sha256:<hex> of the toolchain image (required in service mode)
  LAKE_REMOTE_EXEC_SYSROOT    Lean sysroot inside the image (default: the real path of the local
                              sysroot)
  LAKE_REMOTE_EXEC_CC         C compiler and linker of the native actions (default: /usr/bin/cc)
  LAKE_REMOTE_EXEC_PATH       PATH of the native actions
                              (default: /theorem/llvm-bin:/usr/local/bin:/usr/bin:/bin)
  LAKE_REMOTE_EXEC_TIMEOUT    longest time that one action can run, in seconds: 1 to 21600
                              (default: 3600)
  LAKE_REMOTE_EXEC_INSTANCE   service instance name (default: lean)
  LAKE_REMOTE_EXEC_CLIENT     the `lean-remote` executable (default: lean-remote)
  LAKE_REMOTE_EXEC_SOCKET     daemon socket passed to the bridge
  LAKE_REMOTE_EXEC_REPO       repository name, sent as `repo` in the `hello` (default: none)
  LAKE_REMOTE_EXEC_SKIP_CACHE 1 sends `skipCache: true` in the `hello` (default: unset, false)
  LAKE_REMOTE_EXEC_FALLBACK   local (default), wait or fail: what to do when the service does not
                              answer (below)
  LAKE_REMOTE_EXEC_LOG        append one JSON line for each module, and for each C object and shared
                              library of a native action whose inputs were built (results below)
  LEAN_REMOTE_CLIENT_LABEL    overrides the client label reported to the service
  LAKE_USAGE_CUTOFF           record usage and skip compiles when no used constant changed
  LAKE_USAGE_CUTOFF_KEEP      false records usage but disables cutoff keeps, usage-index restores,
                              aliases and kept-module checks (default: true)

Below, a target is a Lean module, or a C object or shared library of a native action. Lake refuses a
service that does not verify that its toolchain runs this Lake's Lean, or that it cannot use
(lean-remote does not run, or the daemon refuses the protocol). Then each target that needs a build
fails, unless only a re-probe of `local` found the refusal, and a build with such a failure exits
with code 1. When the service does not answer (its `hello` finds it unreachable, or a request still
answers UNAVAILABLE after the daemon's own retries), LAKE_REMOTE_EXEC_FALLBACK decides:
  local   build here, publish nothing; later targets too, until a probe finds the service usable
  wait    build nothing here; ask again after 1, 2, 4 … 30 s, saying so on standard error
  fail    fail the target with the code UNAVAILABLE
Once the service runs another Lean, each later target that needs a build builds here as
toolchain-mismatch under `local`, and fails under `wait` and `fail`. Under `wait` and `fail`, the
build exits with code 75 when all its failures are UNAVAILABLE or mismatches. When the first `hello`
of `lake build` finds the refusal, or the mismatch under `wait` or `fail`, it exits with code 1 or
75 also with no failure. A compile that failed on the service, OOM, TIMEOUT or DISK_LIMIT is the
target's result, never a reason to fall back. In service mode nothing is queued for
LAKE_REMOTE_CACHE.

The usage cutoff applies to local and service compiles. With the cutoff on, Lake can keep a module
before sending its action. The `result` of a line of LAKE_REMOTE_EXEC_LOG is cached, executed,
local-cache, stamp, kept, local, toolchain-mismatch, bucket, import-failed, timeout, oom,
disk-limit or error.

Unless -q is set, the build ends with `lake: remote: <state>; <c> cached (<m> from manifest),
<e> executed, <l> local; other actions: …` (C objects and shared libraries). `cached` and
`executed` count, with the exceptions that README lists, the targets whose action the service
answered, from its cache or by running it for this build, compiles that failed there included;
`<m>` is always 0; `local` counts the targets that the fallback built here successfully; `<state>`
is ok, unreachable, off: <reason>, or idle.
The next line is `lake: usage cutoff: <on|off>, keep <on|off>; <e> executed, <c> cached,
<l> local, <k> kept`. These counts are for Lean modules; `<k>` counts the `kept` rows.

The section \"Build-Service Mode\" of Lake's README (src/lake/README.md) states the rules: the
fallback and its re-probe, the end-of-build line, the log's fields and results, promotion, the
archive mark, the usage cutoff and the native links.

RESIDENT PROCESS:       keep one Lake process for each workspace across `lake build` calls
  LAKE_RESIDENT               0 turns the resident process off for that client (default: 1)
  LAKE_RESIDENT_DIR           directory of the process's non-secret files (default:
                              $XDG_RUNTIME_DIR/lake-resident, else /tmp/lake-resident-<uid>);
                              used only under /home, /root, /run/user or /tmp (second guard;
                              cookies live at /tmp/lake-resident-<uid>/secrets), and only where
                              it, the secrets directory and its parent are the user's own, of
                              mode 0700 and not links; else the build runs in its client
  LAKE_RESIDENT_IDLE          seconds from the last build's end before exit (default: 1799);
                              running builds, terminal sends and queued clients are protected
  LAKE_RESIDENT_POD_MAX       resident processes the pod may hold (default: 1)
  LAKE_RESIDENT_MAX_BUILDS    builds a process serves, its first included, before it exits at the end
                              of the last one's keep; the next build starts a new process (default: 81)
  LAKE_RESIDENT_POD_DIR       directory of the pod's count, `pod.lock` and `pod/<id>.json`
                              (default: /tmp/lake-resident-<uid>); used only under a covered path,
                              and only where it and its `pod` are the user's own, of mode 0700
                              and not links
  LAKE_RESIDENT_MEMORY_SHARE  percent of the memory limit at which the process exits (default: unset)
  LAKE_RESIDENT_GUARD_PERCENT memory guard's line, percent of the limit (default: 75)
  LAKE_RESIDENT_MEMORY_MARGIN bytes below the guard's line for the default share (default: 1 GiB)
  LAKE_RESIDENT_MEMINFO       file read for MemTotal and AnonPages (default: /proc/meminfo)
  LAKE_RESIDENT_MEMINFO_DELAY_MS test setting: milliseconds waited after each memory read (default: 0)
  LAKE_RESIDENT_MEMLIMIT      file read for the memory limit (default: cgroup limit file)
  LAKE_RESIDENT_LOG           client log file (default: <directory>/clients.log)
  LAKE_RESIDENT_START_TIMEOUT seconds a client waits for a new process's record (default: 10)
  LAKE_RESIDENT_START_DELAY_MS milliseconds a new process waits before its first record (default: 0)
  LAKE_RESIDENT_HASH_PIECE_DELAY_MS test setting: milliseconds the hash of the Lake build's files
                              sleeps after each piece of 64 KiB (default: 0)
  LAKE_RESIDENT_TURN_DELAY_MS test setting: milliseconds a build waits once it holds the process's
                              turn, before it starts (default: 0)
  LAKE_RESIDENT_IDLE_LOG test setting: file to which the process appends a line at each exit that it
                              decides: its reason (idle, cap, orphaned, memory, sigterm, changed,
                              stores, configImport, configImports or failed), the detail where the
                              reason has one, and the idle deadline's origin and period and the
                              decision's time, by the monotonic clock
  LAKE_RESIDENT_HOLD_LOAD test setting, read from each build's environment and left out of the key: a
                              build that loads its workspace appends a line to <file>.held once its
                              command line is parsed, then waits until the named file exists; where
                              <file>.import exists, the load also appends a line to <file>.import.held
                              after each import of a lakefile's modules, then waits until
                              <file>.import.go exists
  LAKE_RESIDENT_HOLD_EXIT test setting, read from the environment of the last build and left out of the
                              key: once its decision is in the idle log, an exit that is not decided
                              at the cap, after a second import, on a failure or for an orphaned
                              build waits until the named file exists, an idle exit at most 30 s;
                              the idle deadline still ends a process whose other exit waits
  LAKE_RESIDENT_FAIL_ACCEPT test setting, read from the environment of the last build and left out of
                              the key: once the named file exists, the process fails after the next
                              connection that it accepts, as a failure of its listener would
  LAKE_RESIDENT_ENV_IGNORE    more variable names, comma-separated, left out of the key
  LAKE_RESIDENT_SANDBOX       set by Lake's check sandbox alone: build locally and write no line
  LAKE_RESIDENT_WATCH         0 turns the watch of the workspace and the kept results off (default: 1)
  LAKE_RESIDENT_WATCH_LOG     file that gets one JSON object for each build: the watch's value,
                              the named paths and each module's outcome (default: unset; refused
                              inside a watched directory)
  LAKE_RESIDENT_WATCH_MAX_NAMED paths named since the last build above which the next build checks
                              every module (default: 100000)
  LAKE_RESIDENT_WATCH_DRAIN_HOLD test setting: while the file it names exists, the watch's queue is
                              not read
  LAKE_RESIDENT_WATCH_NO_DTYPE test setting: 1 makes the watch's directory listing report no entry
                              types (DT_UNKNOWN), so that its walk calls lstat on each entry
  LAKE_RESIDENT_WATCH_HOLD_WALK test setting: wait until the named file exists before the walk, or
                              after listing a directory with <file>:<directory>
  LAKE_RESIDENT_WATCH_HOLD_CHECK test setting: wait until the named file exists before the check ends;
                              nostop:<file> keeps waiting after a stop
  LAKE_RESIDENT_WATCH_HOLD_NOTIFY test setting: wait until the named file exists after the walk
                              publishes, before the process writes its record again
  LAKE_RESIDENT_WATCH_HOLD_RETIRED test setting: wait until the named file exists after the walk's
                              first read of the events of the watches that it removed
  LAKE_RESIDENT_WATCH_HOLD_KEEP test setting: <modules|fill|links|publish>:<file> holds the keep until
                              the file exists; builds stop these holds before checking ends
  LAKE_LINK_CARRY_LOG         test setting: file to which each build, with the process on or off,
                              appends one JSON line: whether the link record's check ran, the act
                              that ran it, the check's time and the count of names flushed"

def helpQuery :=
"Build targets and output results

USAGE:
  lake query [<targets>...]

Builds a set of targets, reporting progress on standard error and outputting
the results on standard out. Target results are output in the same order they
are listed and end with a newline. If `--json` is set, results are formatted as
JSON. Otherwise, they are printed as raw strings. Targets which do not have
output configured will be printed as an empty string or `null`.

See `lake help build` for information on and examples of targets."

def helpCheckBuild :=
"Check if any default build targets are configured

USAGE:
  lake check-build

Exits with code 0 if the workspace's root package has any
default targets configured. Errors (with code 1) otherwise.

Does NOT verify that the configured default targets are valid.
It merely verifies that some are specified.
"

def helpUpdate :=
"Update dependencies and save them to the manifest

USAGE:
  lake update [<package>...]

ALIAS: lake upgrade

Updates the Lake package manifest (i.e., `lake-manifest.json`),
downloading and upgrading packages as needed. For each new (transitive) git
dependency, the appropriate commit is cloned into a subdirectory of
`packagesDir`. No copy is made of local dependencies.

If a set of packages are specified, said dependencies are upgraded to
the latest version compatible with the package's configuration (or removed if
removed from the configuration). If there are dependencies on multiple versions
of the same package, the version materialized is undefined.

A bare `lake update` will upgrade all dependencies."

def helpTest :=
"Test the workspace's root package using its configured test driver

USAGE:
  lake test [-- <args>...]

A test driver can be configured by either setting the 'testDriver'
package configuration option or by tagging a script, executable, or library
`@[test_driver]`. A definition in a dependency can be used as a test driver
by using the `<pkg>/<name>` syntax for the 'testDriver' configuration option.

A script test driver will be run with the  package configuration's
`testDriverArgs` plus the CLI `args`. An executable test driver will be
built and then run like a script. A library test driver will just be built.
"

def helpCheckTest :=
"Check if there is a properly configured test driver

USAGE:
  lake check-test

Exits with code 0 if the workspace's root package has a properly
configured lint driver. Errors (with code 1) otherwise.

Does NOT verify that the configured test driver actually exists in the
package or its dependencies. It merely verifies that one is specified.
"

def helpLint :=
"Lint the workspace's root package

USAGE:
  lake lint [OPTIONS] [<MODULE>...] [-- <args>...]

By default, runs the package's configured lint driver. If `builtinLint` is
set to `true` in the package configuration, builtin lints also run.

Builtin linting (`--builtin-lint`, `--builtin-only`, `--linters`,
`--lint-only`, or `builtinLint = true` in the package configuration) drives a
build of the targeted modules with the requested linter options enabled.
The lint driver path on its own does not trigger a build.

Which environment linters run on a declaration is determined by the linter
options in effect when that declaration was built (e.g. via `set_option` in
the source, or via `--linters`/`--lint-only` below). Both override those
options for the lint build; `--lint-only` additionally restricts the reported
output to exactly the linters its spec enables.

Positional `MODULE` arguments narrow only the builtin lints; if omitted,
the workspace's default target roots are used. The lint driver is invoked
with `lintDriverArgs` from the package config plus any arguments after
`--`; the `MODULE` list is not passed to it.

OPTIONS:
  --builtin-lint        run builtin environment and text linters
  --builtin-only        run only builtin linters, skip the lint driver
  --linters <spec>      override linter options for the lint build; <spec> is a
                        comma-separated list of linter option names, each
                        optionally prefixed with `-` to disable it. A name
                        beginning with `.` is shorthand for the `linter.`
                        prefix, so `.foo` means `linter.foo`. E.g.
                        `--linters=.foo,-linter.bar`. Repeatable; later
                        entries override earlier ones for the same linter
  --lint-only <spec>    like `--linters`, but report ONLY the linters the spec
                        positively enables, suppressing every other linter
                        (including default-on linters that are not named).
                        Expands `linter.all` and linter sets. Uses the same
                        `<spec>` syntax as `--linters`; switching between
                        `--linters` and `--lint-only` replaces the prior spec
  --record-exceptions   record each linter warning as a
                        `set_option <linter> false in` exception by editing the
                        offending source files in place, silencing the warning
                        for that declaration. Implies `--builtin-lint`.
  --code-quality        records each linter warning as a code quality check result
                        and runs the registered code quality checks.
                        Setting this flag will skip lint driver.
  --checks <mods>       comma-separated list of workspace modules providing
                        package code quality checks; they are imported
                        alongside each linted module (implies --code-quality)

A lint driver can be configured by either setting the `lintDriver` package
configuration option or by tagging a script or executable `@[lint_driver]`.
A definition in a dependency can be used as a lint driver by using the
`<pkg>/<name>` syntax for the 'lintDriver' configuration option.

A script lint driver will be run with the package configuration's
`lintDriverArgs` plus the CLI `args`. An executable lint driver will be
built and then run like a script.
"

def helpCheckLint :=
"Check if there is a properly configured lint driver

USAGE:
  lake check-lint

Exits with code 0 if the workspace's root package has a properly
configured lint driver. Errors (with code 1) otherwise.

Does NOT verify that the configured lint driver actually exists in the
package or its dependencies. It merely verifies that one is specified.
"

def helpPack :=
"Pack build artifacts into an archive for distribution

USAGE:
  lake pack [<file.tgz>]

Packs the root package's `buildDir` into a gzip tar archive using `tar`.
If a path for the archive is not specified, creates an archive in the package's
Lake directory (`.lake`) named according to its `buildArchive` setting.

Does NOT build any artifacts. It just packs the existing ones."

def helpUnpack :=
"Unpack build artifacts from a distributed archive

USAGE:
  lake unpack [<file.tgz>]

Unpack build artifacts from the gzip tar archive `file.tgz` into the root
package's `buildDir`. If a path for the archive is not specified, uses the
the package's `buildArchive` in its Lake directory (`.lake`)."

def helpUpload :=
"Upload build artifacts to a GitHub release

USAGE:
  lake upload <tag>

Packs the root package's `buildDir` into a `tar.gz` archive using `tar` and
then uploads the asset to the pre-existing GitHub release `tag` using `gh`."

def helpClean :=
"Remove build outputs

USAGE:
  lake clean [<package>...]

If no package is specified, deletes the build directories of every package in
the workspace. Otherwise, just deletes those of the specified packages."

def helpShake :=
"Minimize imports in Lean source files

USAGE:
  lake shake [OPTIONS] [<MODULE>...]

Checks the current project for unused imports by analyzing generated `.olean`
files to deduce required imports and ensuring that every import contributes
some constant or other elaboration dependency.

ARGUMENTS:
  <MODULE>              A module path like `Mathlib`. All files transitively
                        reachable from the provided module(s) will be checked.
                        If not specified, uses the package's default targets.

OPTIONS:
  --force               Skip the `lake build --no-build` sanity check
  --keep-implied        Preserve imports implied by other imports
  --keep-prefix         Prefer parent module imports over specific submodules
  --keep-public         Preserve all `public` imports for API stability
  --add-public          Add new imports as `public` if they were in the
                        original public closure
  --add-downstream <MODULE>
                        Add the module as an `import` to every checked
                        module that does not reach it yet, except where
                        that would create an import cycle
  --add-public-downstream <MODULE>
                        Like `--add-downstream`, but add the module as a
                        `public import` wherever it is not reached through
                        public imports yet. As these are passed on to
                        importing modules, this adds far fewer imports.
                        Only one of these two options can be used, once
  --explain             Show which constants require each import
  --fix                 Apply suggested fixes directly to source files
  --gh-style            Output in GitHub problem matcher format

ANNOTATIONS:
  Source files can contain special comments to control shake behavior:

  * `module -- shake: keep-downstream`
    Preserves this module in all downstream modules

  * `module -- shake: keep-all`
    Preserves all existing imports in this module

  * `import X -- shake: keep`
    Preserves this specific import"

def helpComparator :=
"Judge a solution against a challenge

USAGE:
  lake comparator [--config <FILE>] [--challenge-from-export <FILE>]
                  [--solution-from-export <FILE>] [--paranoid]
                  [--inadvisably-no-sandbox]

Establishes that every named theorem in the solution proves the same statement
as the challenge, uses no axiom outside the permitted list, and is accepted by
the kernel.

The project is untrusted input: its configuration is evaluated, and its code
built and exported, inside a `bwrap` sandbox, and none of its `.olean` files
is ever loaded into Lake's own address space. `bubblewrap` is required, and
needs either unprivileged user namespaces or to be installed setuid root.

The project has to carry a `lake-manifest.json`, because dependencies are
resolved inside the sandbox and it cannot write to the project directory.
Building the project once, before distributing it, is enough to write one.

OPTIONS:
  --config=<file>            JSON file describing the challenge (see below)
                             (default: `comparator.json` in the current
                             directory)
  --challenge-from-export=<file>
                             judge this export as the challenge, instead of
                             building and exporting `challenge_module`
  --solution-from-export=<file>
                             judge this export as the solution, instead of
                             building and exporting `solution_module`
  --paranoid                 also run all external checkers bundled with Lean
                             besides Lean's own kernel: `leanchecker-paranoid`,
                             `lean4lean`, `nanoda`, `con-leche` and `con-ron`
  --inadvisably-no-sandbox   disable the built-in sandbox. This can compromise
                             the result fully and is only advised for expert
                             users.

CONFIGURATION:
  The challenge author writes the file and distributes it with the project, so
  that a solver need only point `lake comparator` at it:

  {
    \"challenge_module\": \"Challenge\",
    \"solution_module\": \"Solution\",
    \"theorem_names\": [\"imo2024_p1\"],
    \"definition_names\": [],
    \"permitted_axioms\": [\"propext\", \"Quot.sound\", \"Classical.choice\"],
    \"external_kernels\": {\"nanoda\": [\"nanoda_bin\"]}
  }

  `challenge_module`, `solution_module`, `theorem_names` and
  `permitted_axioms` are required; the rest may be omitted.
  `definition_names` lists the challenge's definition holes.
  `permitted_axioms` is deliberately not defaulted: it is what the verdict
  means, so the challenge author states it. The three above are the ones
  `#print axioms` treats as a clean proof.

  `external_kernels` names additional checkers to run over the export, each as
  the command to execute; the solution must satisfy every one of them as well
  as Lean's own kernel. `enable_nanoda: true` is still accepted and is
  equivalent to a \"nanoda\" entry of [\"nanoda_bin\"]; name the command in
  `external_kernels` instead to run it from elsewhere.

EXIT CODES:
  0                     accepted
  1                     rejected: statement mismatch, forbidden axiom, kernel
                        rejection, or a build that did not succeed
  2                     could not start: `bwrap` or the manifest is missing,
                        or the configuration is missing, unreadable or
                        malformed

EXPORTS:
  The `--*-from-export` options take an NDJSON export as generated by
  `leanexport` instead of building and exporting either the challenge or the
  solution. Note that this option does not check that the provided export
  matches the challenge or solution in the project this command is being run
  in. This is useful for several scenarios:
  - Using export files built in virtual machines for extra isolation.
  - Using export files built by third parties, e.g. because they require
    extensive computational resources to generate.
  - Using export files generated through means other than a standard
    `lake build`.

ENVIRONMENT:
  COMPARATOR_BWRAP      sandbox executable (default: `bwrap` on PATH)

  The exporter is always the `leanexport` of this toolchain, and deliberately
  not configurable: the export format has to match the compiler that produced
  the `.olean` files being exported.

HARDENING:
  `comparator` uses `bwrap` for sandboxing. `/` is bound read-only and the home directories are then
  covered, so the code being judged builds against the system it expects and reads none of the
  invoking user's files. Only `.lake` is writable. Only dependency resolution has a network, because
  it has to fetch git dependencies; the build, the export and any external kernels run in an empty
  network namespace."

def helpCheck :=
"Check this project against external checker(s)

USAGE:
  lake check [--from-export <FILE>] [--paranoid] [--inadvisably-no-sandbox]

Builds the default build targets, exports them, and replays the result through
the kernel, erroring on any use of non-standard axioms.

The project is untrusted input: its configuration is evaluated, and its code
built and exported, inside a `bwrap` sandbox, and none of its `.olean` files
is ever loaded into Lake's own address space. `bubblewrap` is required, and
needs either unprivileged user namespaces or to be installed setuid root.

The project has to carry a `lake-manifest.json`, because dependencies are
resolved inside the sandbox and it cannot write to the project directory.
Building the project once is enough to write one.

OPTIONS:
  --from-export=<file>       check this export, instead of building and
                             exporting the project (see below)
  --paranoid                 also run all external checkers bundled with Lean
                             besides Lean's own kernel: `leanchecker-paranoid`,
                             `lean4lean`, `nanoda`, `con-leche` and `con-ron`
  --inadvisably-no-sandbox   disable the built-in sandbox. This can compromise
                             the result fully and is only advised for expert
                             users.

EXPORTS:
  The `--from-export` option takes an NDJSON export as generated by
  `leanexport` instead of building and exporting the entire project. Note that
  using this option only establishes that the export file is accepted and
  nothing about the project this command is being run in. This is useful for
  several scenarios:
  - Using export files built in virtual machines for extra isolation.
  - Using export files built by third parties, e.g. because they require
    extensive computational resources to generate.
  - Using export files generated through means other than a standard
    `lake build`.

EXIT CODES:
  0                     every selected checker accepts the project and it uses
                        only the permitted axioms
  1                     a checker rejects it, an axiom is not permitted, or a
                        build did not succeed
  2                     could not start: `bwrap` is missing, the project has
                        no `lake-manifest.json`, or it has no default targets

ENVIRONMENT:
  COMPARATOR_BWRAP      sandbox executable (default: `bwrap` on PATH)

  The exporter is always the `leanexport` of this toolchain, and deliberately
  not configurable: the export format has to match the compiler that produced
  the `.olean` files being exported.

HARDENING:
  The sandbox bounds writes and the network exactly as `lake comparator`'s
  does, and its limits apply here too. See the HARDENING section of
  `lake help comparator`.

See `lake help comparator` to judge a solution against a challenge instead."

def helpCacheCli :=
"Manage the Lake cache

USAGE:
  lake cache <COMMAND>

COMMANDS:
  get [<mappings>]      download build outputs into the local Lake cache
  put <mappings>        upload build outputs to a remote cache
  push                  upload the outputs that builds queued for the remote cache
  add <mappings>        add input-to-output mappings to the Lake cache
  clean                 removes ALL from the local Lake cache
  services              print configured remote cache services

STAGING COMMANDS:
  stage <map> <dir>     copy build outputs from the cache to a directory
  unstage <dir>         cache build outputs from a staging directory
  put-staged <dir>      upload build outputs from a staging directory

See `lake cache help <command>` for more information on a specific command."

def helpCacheGet :=
"Download build outputs from a remote service into the Lake cache

USAGE:
  lake cache get [<mappings>]

OPTIONS:
  --max-revs=<n>                  backtrack up to n revisions (default: 100)
  --rev=<commit-hash>             lookup artifacts only for set revision
  --package=<name>                fetch outputs for set package
  --service=<name>                fetch outputs from set cache service
  --repo=<github-repo>            GitHub repository of the package or its fork
  --platform=<target-triple>      with Reservoir or --repo, set the platform
  --toolchain=<name>              with Reservoir or --repo, set the toolchain
  --scope=<remote-scope>          verbatim scope for a custom endpoint
  --mappings-only                 only download mappings, delay artifacts
  --force-download                redownload existing files

Downloads build outputs for packages in the workspace from a remote cache
service. The cache service used can be specified via the `--service` option.
Otherwise, Lake will use the configured default or, if none, Reservoir. See
`lake cache services` for more information on how to configure services.

By default, Lake will use Reservoir to download outputs for each
dependency in the workspace (in order). Non-Reservoir dependencies will be
skipped. If instead an input-to-outputs mappings file, `--scope`, or `--repo`
is provided, Lake will default to downloading build outputs for the root
package. In either case, if `--package` is specified, Lake will switch to
only downloading outputs for it.

To determine what to download, Lake searches for input-to-output mappings for
a given build of a package via the cache service. This mapping is identified
by a Git revision and prefixed with a scope derived from the package's name,
GitHub repository, Lean toolchain, and current platform. The exact configuration
can be customized using options.

For Reservoir, setting `--repo` will cause Lake to lookup outputs for the
package by a repository name, rather than the package's. This can be used to
download outputs for a fork of the Reservoir package (if such artifacts are
available). The `--platform` and `--toolchain` options can be used to download
artifacts for a different platform/toolchain configuration than Lake detects.
For a custom endpoint, the full prefix Lake uses can be set via `--scope`.

If `--rev` is not set, Lake uses the package's current revision to lookup
artifacts. If no mappings are found, Lake will backtrack the Git history up to
`--max-revs`, looking for a revision with mappings. If `--max-revs` is 0, Lake
will search the repository's entire history (or as far as Git will allow).

By default, Lake will download both the input-to-output mappings and the
output artifacts for a package. By using `--mappings-only`, Lake will only
download the mappings and delay downloading artifacts until they are needed.

If a download for an artifact fails or the download process for a whole
package fails, Lake will report this and continue on to the next. Once done,
if any download failed, Lake will exit with a nonzero status code."

def helpCachePut :=
"Upload build outputs from the Lake cache to a remote service

USAGE:
  lake cache put <mappings>

OPTIONS:
  --package=<name>                upload for set package
  --service=<name>                upload to set cache service
  --scope=<remote-scope>          upload under set scope verbatim
  --repo=<github-repo>            scope w/ repository + toolchain & platform
  --toolchain=<name>              with --repo, sets the toolchain
  --platform=<target-triple>      with --repo, sets the platform

Uploads the input-to-output mappings contained in the specified file along
with the corresponding output artifacts to a remote cache. The cache service
used can be specified via the `--service` option. If not specified, Lake will
use the system default, or error if none is configured. See the help page of
`lake cache services` for more information on how to configure services.

Files are uploaded using the AWS Signature Version 4 authentication protocol
via `curl`. Thus, the service should generally be an S3-compatible bucket.
The authentication key is set via the `LAKE_CACHE_KEY` environment variable.

A service that accepts only OAuth bearer tokens (e.g., a Cloud Storage bucket
without HMAC keys) is instead named by `LAKE_REMOTE_CACHE`, with a command
that prints a token in `LAKE_CACHE_TOKEN_CMD` (see `lake cache services`).
Uploads to it need no key, and they only create objects: an object that is
already present is left as it is, which is not an error.

Since Lake does not currently use cryptographically secure hashes for
artifacts and outputs, uploads to the cache are prefixed with a scope to
avoid clashes. This is controlled by `--scope` or `--repo`. With `--repo`,
Lake will produce a scope by augmenting the repository with toolchain and
platform information as it deems necessary. With `--scope`, Lake will use
the specified scope verbatim.

Artifacts are uploaded to the artifact endpoint with a file name derived
from their Lake content hash (and prefixed by the repository or scope).
The mappings file is uploaded to the revision endpoint with a file name
derived from the package's current Git revision (and prefixed by the
full scope). As such, the command will warn if the work tree currently
has changes."

def helpCacheAdd :=
"Add input-to-output mappings to the Lake cache

USAGE:
  lake cache add <mappings>

OPTIONS:
  --package=<name>                add mappings to set package
  --service=<name>                cache service to fetch from on demand
  --scope=<remote-scope>          the prefix of artifacts within the service
  --repo=<github-repo>            for Reservoir, a GitHub repository scope
  --no-overwrite                  do not overwrite existing mappings

Reads a list of input-to-output mappings from the provided file and adds
them to the local Lake cache. Mappings already in the cache are overwritten
unless `--no-overwrite` is specified. Mappings are added for the root package
unless `--package` is specified.

If `--service` is provided, the output artifacts can then be fetched lazily
from that service during a Lake build. The service must either be `reservoir`
or be configured through the Lake system configuration (see the help page of
`lake cache services` for details).

Since Lake does not currently use cryptographically secure hashes for
artifacts and outputs, artifacts in a cache service are prefixed with a scope
to avoid clashes. For Reservoir, this scope can either be a package (set via
`--scope`) or a repository (set via `--repo`). For S3 services, both options
are synonymous."

def helpCacheStage :=
"Copy build outputs from the cache to a staging directory

USAGE:
  lake cache stage <mappings> <staging-directory> [--force-overwrite]

Creates the staging directory and copies the mappings file to it. Then,
it copies all artifacts described within the mappings file from the cache to
the staging directory. Artifacts in the staging directory are not overwritten
unless `--force-overwrite` is specified. Errors if any of the artifacts
described cannot be found in the cache."

def helpCacheUnstage :=
"Cache build outputs from a staging directory

USAGE:
  lake cache unstage <staging-directory> [--force-overwrite]

Copies the mappings and artifacts stored in staging directory (e.g., via
`lake cache stage`) back into the cache.

Reads the mappings file located at `outputs.jsonl` within the staging
directory and writes the mappings to the Lake cache. Then, it copies the
described artifacts from the staging directory into the cache. Mappings and
artifacts already in the cache are not overwritten unless `--force-overwrite`
is specified. An artifact whose bytes do not have the content hash in its file
name is not copied, and the command fails without writing the mappings. The
same holds where the cache's file system cannot hard-link a new artifact to its
name: a new artifact is published only by a hard link, which never leaves part
of a file under its name or replaces a file. With `--force-overwrite`, an
artifact is renamed into place instead."

def helpCachePutStaged :=
"Upload build outputs from a staging directory to a remote service

USAGE:
  lake cache put-staged <staging-directory>

OPTIONS:
  --rev=<commit-hash>             upload for set revision
  --service=<name>                upload to set cache service
  --scope=<remote-scope>          upload under set scope verbatim
  --repo=<github-repo>            scope w/ repository + toolchain & platform
  --toolchain=<name>              with --repo, set the toolchain
  --platform=<target-triple>      with --repo, set the platform

Works like `lake cache put` but uploads outputs from the staging directory
instead of the Lake cache.

Does not configure the workspace and thus does not execute arbitrary user
code. However, because of this, the package's platform and toolchain settings
will not be automatically detected for `--repo` and must be specified manually
via `--platform` and `--toolchain` (if needed). Similarly, the source revision
the outputs correspond to must be manually specified via `--rev`."

def helpCachePush :=
"Upload the outputs that builds queued for the shared remote cache

USAGE:
  lake cache push [--wait] [--follow <file>]

OPTIONS:
  --wait                          wait for a push that is running, then push
  --follow <file>                 keep pushing what a build queues while it
                                  holds the lock on <file> (builds with the
                                  claim/push mechanism enabled start their
                                  push this way; physical claims still need
                                  `LAKE_CLAIM_SLOTS`)

With `LAKE_REMOTE_CACHE_QUEUE` set to true and `LAKE_REMOTE_CACHE` naming an
`s3` service (see `lake cache services`), a build appends each output that it
compiled (not one it replayed or restored) to the queue `push.jsonl` in the
Lake cache directory. It uploads nothing itself. It queues nothing while
`LEAN_GITHASH` names a Lean other than the one it runs. With
`LAKE_USAGE_CUTOFF` true, a module's entry also names its usage-cutoff records
(one file, `.usepack`, that holds its `.usekey`, `.usage` and `.resolved`), and
with `LAKE_REMOTE_CACHE_ALIASES` true as well, the build also queues an alias
for each module that the cutoff keeps
for a new input: `kept/<inputHash>.json`, the input hash of the compile whose
outputs it kept. An alias names no outputs: a build that reads one restores
that compile and keeps it only if the cutoff's check passes for its own
imports.

This command empties the queue without loading a workspace. For each entry, it
hashes the cache artifacts again. An entry whose artifact is gone, or no longer
matches its hash, is dropped and recorded in `push-dropped.jsonl`, and a
changed artifact is moved to the cache's `quarantine` directory. A module's
outputs are packed into one archive, with its usage-cutoff files. The push
copies the bytes it uploads into `push-staging` in the cache directory,
preparing up to 16 entries at once (one per CPU). Each artifact is uploaded
under its SHA-256, then, once all of its artifacts are present, the entry's
input-to-output mapping (or alias), each only if the object is not present
yet. An entry that fails to be packed or uploaded stays in the queue.

One push runs at a time. Another one exits at once (with status 0), unless
`--wait` is set, and the running one also uploads any entry appended while it
runs. At the end, the push writes its counts to `remote-status-push.json` in the
cache directory. It exits with status 1 if entries remain in the queue.

A build with the queue on claims no input unless `LAKE_CLAIM_SLOTS` is set
(and `LAKE_REMOTE_CACHE_CLAIMS` is not false). It names how many of the
build's compiles must already run before it claims the next input and waits
for other builds; `0` claims every input. Claims let machines that build the
same targets at once compile each one once, but they were measured to cost
wall time on both machines (see `Lake.Build.Claim`), so they are off by
default; a build that claims nothing still queues its outputs and pushes
them. A build with `LAKE_USAGE_CUTOFF` true claims nothing and starts no push:
it decides whether the cutoff keeps a module only after the point where it
would claim it.

A build that claims creates the object `claim/<scope>/<inputHash>` in the
remote cache if no build holds it, and rewrites it while it compiles. With a
worker free it compiles at once, and neither claims nor waits. A build whose
compiles fill its slots and that finds the claim taken waits for the input's
mapping instead of compiling, and takes the claim over when the claim says
that the compile failed, when the claim says that its compile or its upload
still runs but its holder (the build, or the push that uploads its outputs)
is a process of this machine that no longer runs and the build has seen the
claim unchanged for 5 seconds, or when the remote cache has not replaced it
for `LAKE_CLAIM_TAKEOVER_SECS` seconds (600 by default) or the build has seen
it unchanged for that long by its own clock.
Builds that see each other compiling share the inputs out: each gives every
input it is about to compile to one of the builds whose live claim saying
`building` it has read, by the input's hash, claims its own and leaves the
others. It takes an input that its build left unclaimed for
`LAKE_CLAIM_DEFER_SECS` seconds (15 by default, 0 to leave none), and then
leaves that build no more inputs until it sees it compiling again. A build
that has seen no other build compiling claims every input it reaches.
Each send of a claim request ends within 20 seconds, or fails, as does one
whose answer is larger than 64 KiB. A claim request that did not reach the
remote cache is sent again after 1 and 2 seconds, as is a read that timed out
or got a server error. A write that got a server error is sent once more; if
that send finds the claim written, a read tells whether this build wrote it.
A send may first run `LAKE_CACHE_TOKEN_CMD` (when no token is held, or it is
older than 45 minutes), and one that the remote cache refuses for its token
runs it again and is sent once more. Each run may take 60 seconds. So a claim
request takes at most 483 seconds (63 when the command does not run), and a
write that got a server error at most 1,450 (190). After its first queued
output, a build that claims inputs starts this command itself, once, detached,
as
`lake cache push --wait --follow <file>` with a lock file that the build holds
until it ends: the push uploads each output as the build queues it, tries an
upload that failed again every 30 seconds while the build runs, ends after the
build has ended (also when the Lake process goes on, as `lake exe` does), and
marks each claim done once its mapping is uploaded. Its output goes to
`push.log` in the cache directory. A claim that cannot be read or written is a
miss: the build compiles as it would without claims."

def helpCacheClean :=
"Removes ALL files from the local Lake cache

USAGE:
  lake cache clean

Deletes the configured Lake cache directory. If a workspace configuration
exists, this will delete the cache directory it uses. Otherwise, it will
delete the default Lake cache directory for the system."

def helpCacheServices :=
"Print configured remote cache services

USAGE:
  lake cache services

Prints the name of each configured remote cache services (one per line).
Additional services can be added by modifying the system Lake configuration.
The exact location of the this configuration file is system dependent and can
be set by `LAKE_CONFIG`, but it is usually located at `~/.lake/config.toml`.

The configuration of the system cache could look something like the following:

  cache.defaultService = \"my-s3\"
  cache.defaultUploadService = \"my-s3\"

  [[cache.service]]
  name = \"my-s3\"
  kind = \"s3\"
  artifactEndpoint = \"https://my-s3.com/a0\"
  revisionEndpoint = \"https://my-s3.com/r0\"

If no `cache.defaultService` is configured, Lake will use Reservoir by default.

Requests to an `s3` service that accepts only OAuth bearer tokens (e.g., a
Cloud Storage bucket without HMAC keys) can carry a token:

  LAKE_REMOTE_CACHE=<name>      the service that receives the token
  LAKE_CACHE_TOKEN_CMD=<cmd>    a shell command that prints the token

The command must print the bare token (not `Bearer <token>` or a JSON
document), which may contain only the characters RFC 6750 allows: letters,
digits, and `-._~+/=`. Lake refuses any other output, without showing it.

Lake runs the command (with `sh -c`) when it first sends such a request, not
at startup. It reuses the token for up to 45 minutes, and it runs the command
again and retries the request once if the service refuses the token (HTTP
401). The command runs in a session of its own, so a Ctrl-C that stops Lake
does not stop it; a command that has not ended after 60 seconds is stopped,
with every process it started, and fails. If the command fails, Lake reports
the same error for 60 seconds without running it again (for 5 minutes if it
was stopped after 60 seconds).

The token goes only to the host of the service's artifact endpoint, as
`Authorization: Bearer <token>`, and only through a temporary file that `curl`
reads: never on a command line. That endpoint must use HTTPS, unless its host
is a loopback address (`localhost`, `127.x.x.x`, `[::1]`). A request that
carries the token follows no redirect (a redirect is an error) and ignores
the user's `.curlrc`. A process Lake starts does not get the token, though
it inherits both variables from Lake's environment.

A build that uploads to such a service (`LAKE_REMOTE_CACHE_QUEUE`; see
`lake cache push`) can also claim an input before it compiles it:

  LAKE_CLAIM_SLOTS=<n>             claim an input, and wait for other builds,
                                   once `n` compiles of this build already run
                                   (unset by default: no input is claimed,
                                   since claims were measured to cost wall
                                   time; 0 claims every input)
  LAKE_REMOTE_CACHE_CLAIMS=false   claim nothing, whatever `LAKE_CLAIM_SLOTS`
                                   says, and do not push in the background
  LAKE_CLAIM_TAKEOVER_SECS=<n>     take a claim over after the remote cache has
                                   not replaced it, or the build has seen it
                                   unchanged, for `n` seconds (600 by
                                   default); the holder rewrites its claims
                                   every 60 seconds, or every `n/4` seconds if
                                   that is less
  LAKE_CLAIM_DEFER_SECS=<n>        claim an input that the build it belongs to
                                   has left unclaimed for `n` seconds (15 by
                                   default; 0 claims every input at once, so
                                   the build that is ahead takes nearly all of
                                   them)
  LAKE_PUSH_SHELL=<path>           the shell that starts the background push,
                                   and the resident Lake process when a
                                   descriptor above 9 is inherited (`/bin/bash`
                                   by default); it must close every descriptor
                                   by number, and where it is missing the push
                                   runs before the build ends

A mapping that a build read from the remote cache stays in the local cache.
Once `LAKE_REMOTE_CACHE` no longer names that service, Lake reads none of its
artifacts from the remote cache: a missing one is compiled again. While it
names one, a local mapping whose artifacts were pruned does not hide the
remote cache: Lake reads the remote mapping instead. A downloaded archive
that does not unpack is a miss: Lake compiles the module and moves the
archive into the cache's `quarantine` directory.

A read of a mapping or an artifact of the remote cache gives up after 3
seconds without a connection or without progress, and is tried once more
after 1 second: such a read of a remote cache that does not answer ends after
about 7 seconds, and is a miss. A read whose connection is refused is a miss
at once, and one whose host name does not resolve after about 1 second (it is
tried once more). After 3 reads in a row fail in any of these ways (a read
that failed once its transfers took 3 seconds or more, or that got no answer
because it could not reach the remote; what a read waits before its transfer,
e.g. behind other reads, does not count) and such reads have gone on for 3
seconds, the build stops reading mappings and artifacts of the remote cache
and compiles its targets (claims, if they are on, are still requested). While
the reads are stopped, at most one probe read every 2 seconds, in place of a
mapping read the build skips and in the background, checks the remote again;
the first that gets an answer resumes the reads. `remote-status-read.json` in
the cache directory says how many times the build stopped, probed and resumed
(`stops`, `probes`, `resumes`), and `stopped` if the build ended stopped. An
upload of `lake cache push` gives up after 30 seconds without progress, or
after 60 seconds and one more for each MiB that its `curl` run uploads, and one
that failed transiently (a timeout, a host that could not be resolved, or HTTP
408, 429, 500, 502, 503, 504, 522 or 524) is tried again up to 3 times. A push
removes the entries it uploaded from the queue as it goes, so a push that is
stopped keeps its progress. A push you run whose first entries reach no
service at all stops there and keeps every entry queued
(`remote-status-push.json` says so); a build's own push tries them again every
30 seconds while the build runs."

def helpScriptCli :=
"Manage Lake scripts

USAGE:
  lake script <COMMAND>

COMMANDS:
  list                  list available scripts
  run <script>          run a script
  doc <script>          print the docstring of a given script

See `lake script help <command>` for more information on a specific command."

def helpScriptList :=
"List available scripts

USAGE:
  lake script list

ALIAS: lake scripts

This command prints the list of all available scripts in the workspace."

def helpScriptRun :=
"Run a script

USAGE:
  lake script run [[<package>/]<script>] [<args>...]

ALIAS: lake run

This command runs the `script` of the workspace (or the specific `package`),
passing `args` to it.

A bare `lake run` command will run the default script(s) of the root package
(with no arguments)."

def helpScriptDoc :=
"Print a script's docstring

USAGE:
  lake script doc [<package>/]<script>

Print the docstring of `script` in the workspace or the specific `package`."

def helpServe :=
"Start the Lean language server

USAGE:
  lake serve [-- <args>...]

Run the language server of the Lean installation (i.e., via `lean --server`)
with the package configuration's `moreServerArgs` field and `args`.
"

def helpResident :=
"Inspect the resident Lake process

USAGE:
  lake resident <COMMAND>

COMMANDS:
  config                print each LAKE_RESIDENT_* setting, its value and its source
  status [--place <file> | --hash]
                        ask the resident process of the workspace in the current
                        directory and of this Lake what it holds of its builds

`lake resident status` prints `jobResults=<n> storeEntries=<n> builds=<n> buildCap=<n>`:
how many jobs of the builds that the process holds have finished, and how many entries
their build stores have; how many builds the process has served, the one it runs
included, and its build cap (`LAKE_RESIDENT_MAX_BUILDS`): the process exits once the keep of
the build that reaches the cap has ended, and its record gives both values too. With the
watch off (`LAKE_RESIDENT_WATCH=0`) the process frees what a build held
just after the build ends, so between two builds both counts are 0 once it has done so;
with it on, they count the kept results, and a second line `watch=<value> named=<n>` gives
the watch's state and the count of paths it named since the last build, each of at most
100 of them on a line `named <path>` after it. The last line is
`memoryReads=<n> memoryReadAtMs=<n> memoryReadMs=<n>`: the number of memory reads since
the process started, the start on the monotonic clock of the read that started last of
those that have ended, and its length, both in milliseconds, all three 0 until the first
read has ended. The process reads once a second between builds and once after a build's
end where no next build has started, so during a build and while the process frees what
the build held they give the last read that started before the build. These live counts and
times are not in the record on disk.
`lake resident status --place <file>` prints instead, for each path of the file (one
to a line), one line: the path, a tab and where
the watch places an event on it: `module <module>`, `key <key>...`, `none <class>
<reason>` or `unplaced <why>`, the fields separated by tabs. Without a process of this
workspace and Lake it prints nothing and exits with 1. It starts, stops and waits for no
process, loads no workspace, and writes no line to the client log.
`lake resident status --hash` prints instead one line `hash=<state> pieces=<n>`: where the
process is in its SHA-256 of each file of its Lake build, which its record gives once
written, and how many reads of at most 64 KiB the hash has made. The hash starts once the
process's first build has ended, and its state is `waiting` before that, `running` while
it reads or its digests wait for their record write, `paused` while a build runs (it
waits before its next read until the process is idle again), `done` once the record write
of its digests has finished (no later write changes them), and `stopped` where that write
failed (a later record write, at the end of a build, gives them). A file whose identity
changed before or during the hash has no digest. Without a process of this workspace and
Lake it prints nothing and exits with 1.
"

def helpEnv :=
"Execute a command in Lake's environment

USAGE:
  lake env [<cmd>] [<args>...]

Spawns a new process executing `cmd` with the given `args` and with
the environment set based on the detected Lean/Lake installations and
the workspace configuration (if it exists).

Specifically, this command sets the following environment variables:

  LAKE                  set to the detected Lake executable
  LAKE_HOME             set to the detected Lake home
  LEAN_SYSROOT          set to the detected Lean toolchain directory
  LEAN_AR               set to the detected Lean `ar` binary
  LEAN_CC               set to the detected `cc` (if not using the bundled one)
  LEAN_PATH             adds Lake's and the workspace's Lean library dirs
  LEAN_SRC_PATH         adds Lake's and the workspace's source dirs
  PATH                  adds Lean's, Lake's, and the workspace's binary dirs
  PATH                  adds Lean's and the workspace's library dirs (Windows)
  DYLD_LIBRARY_PATH     adds Lean's and the workspace's library dirs (MacOS)
  LD_LIBRARY_PATH       adds Lean's and the workspace's library dirs (other)

A bare `lake env` will print out the variables set and their values,
using the form NAME=VALUE like the POSIX `env` command."

def helpExe :=
"Build an executable target and run it in Lake's environment

USAGE:
  lake exe <exe-target> [<args>...]

ALIAS: lake exec

Looks for the executable target in the workspace (see `lake help build` to
learn how to specify targets), builds it if it is out of date, and then runs
it with the given `args` in Lake's environment (see `lake help env` for how
the environment is set up)."

def helpSamply :=
"Profile an executable target with samply and demangle Lean names

USAGE:
  lake samply [OPTIONS] <exe-target> [-- [<samply-args>...] [-- <exe-args>...]]

Builds the executable target, records a CPU profile using samply, symbolicates
the raw addresses, demangles Lean compiler names, and writes a Firefox Profiler
JSON file.

OPTIONS:
  -o FILE               output path (default: ./profile-demangled.json.gz)
  --raw                 save the raw profile without serving (default: ./profile-raw.json.gz)
  --no-serve            write output file and exit without serving it

Anything after `--` is forwarded verbatim to `samply record`. An inner `--`
separates samply's own flags from the profiled executable's arguments, e.g.:

  lake samply mergeSort                          # no samply or exe args
  lake samply mergeSort -- --rate 2000           # only samply args
  lake samply mergeSort -- -- 10                 # only exe args
  lake samply mergeSort -- --rate 2000 -- 10     # both

Run `samply record --help` to see samply's flags.

REQUIREMENTS:
  samply                cargo install samply
  curl, gzip            standard on most Linux/macOS systems

Open the output file in Firefox Profiler at https://profiler.firefox.com/from-file/"

def helpLean :=
"Elaborate a Lean file in the context of the Lake workspace

USAGE:
  lake lean <file> [-- <args>...]

Build the imports of the given file and then runs `lean` on it using
the workspace's root package's additional Lean arguments and the given args
(in that order). The `lean` process is executed in Lake's environment like
`lake env lean` (see `lake help env` for how the environment is set up)."

def helpTranslateConfig :=
"Translate a Lake configuration file into a different language

USAGE:
  lake translate-config <lang> [<out-file>]

Translates the loaded package's configuration into another of
Lake's supported configuration languages (i.e., either `lean` or `toml`).
The produced file is written to `out-file` or, if not provided, the path of
the configuration file with the new language's extension. If the output file
already exists, Lake will error.

Translation is lossy. It does not preserve comments or formatting and
non-declarative configuration will be discarded."

public def helpScript : (cmd : String) → String
| "list"                => helpScriptList
| "run"                 => helpScriptRun
| "doc"                 => helpScriptDoc
| _                     => helpScriptCli

public def helpCache : (cmd : String) → String
| "get"                 => helpCacheGet
| "put"                 => helpCachePut
| "add"                 => helpCacheAdd
| "stage"               => helpCacheStage
| "unstage"             => helpCacheUnstage
| "put-staged"          => helpCachePutStaged
| "clean"               => helpCacheClean
| "push"                => helpCachePush
| "services"            => helpCacheServices
| _                     => helpCacheCli

public def help : (cmd : String) → String
| "new"                 => helpNew
| "init"                => helpInit
| "build"               => helpBuild
| "check-build"         => helpCheckBuild
| "query"               => helpQuery
| "update" | "upgrade"  => helpUpdate
| "pack"                => helpPack
| "unpack"              => helpUnpack
| "upload"              => helpUpload
| "cache"               => helpCacheCli
| "test"                => helpTest
| "check-test"          => helpCheckTest
| "lint"                => helpLint
| "check-lint"          => helpCheckLint
| "clean"               => helpClean
| "shake"               => helpShake
| "comparator"          => helpComparator
| "check"               => helpCheck
| "script"              => helpScriptCli
| "scripts"             => helpScriptList
| "run"                 => helpScriptRun
| "serve"               => helpServe
| "env"                 => helpEnv
| "exe" | "exec"        => helpExe
| "samply"              => helpSamply
| "lean"                => helpLean
| "translate-config"    => helpTranslateConfig
| "resident"            => helpResident
| _                     => usage
