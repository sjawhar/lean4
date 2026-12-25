# Lake

Lake (Lean Make) is the new build system and package manager for Lean 4.
Lake configurations can be written in Lean or TOML and are conventionally stored in a `lakefile` in the root directory of package.

A Lake configuration file defines the package's basic configuration. It also typically includes build configurations for different targets (e.g., Lean libraries and binary executables) and Lean scripts to run on the command line (via `lake script run`).

***This README provides information about Lake relative to the current commit. If you are looking for documentation for the Lake version shipped with a given Lean release, you should look at the README of that version.***

## Table of Contents

* [Getting Lake](#getting-lake)
* [Creating and Building a Package](#creating-and-building-a-package)
* [Glossary of Terms](#glossary-of-terms)
* [Package Configuration Options](#package-configuration-options)
  + [Metadata](#metadata)
  + [Layout](#layout)
  + [Build & Run](#build--run)
  + [Test & Lint](#test--lint)
  + [Cloud Releases](#cloud-releases)
* [Specifying Targets](#specifying-targets)
* [Defining Targets](#defining-targets)
  + [Lean Libraries](#lean-libraries)
  + [Binary Executables](#binary-executables)
  + [External Libraries](#external-libraries)
  + [Custom Targets](#custom-targets)
* [Defining New Facets](#defining-new-facets)
* [Adding Dependencies](#adding-dependencies)
  + [Lean `require`](#lean-require)
  + [Supported Sources](#supported-sources)
  + [TOML `require`](#toml-require)
* [GitHub Release Builds](#github-release-builds)
* [Artifact Cache: One Build per Input](#artifact-cache-one-build-per-input)
* [The Build's Commit](#the-builds-commit)
* [What a Compile Is Given](#what-a-compile-is-given)
* [Keeping a Module's Earlier Outputs](#keeping-a-modules-earlier-outputs)
* [Writing and Running Scripts](#writing-and-running-scripts)
* [Build-Service Mode](#build-service-mode)
  + [Native Code on the Service](#native-code-on-the-service)
  + [Inputs of Service Actions](#inputs-of-service-actions)
  + [The Timeout](#the-timeout)
  + [When the Service Does Not Answer](#when-the-service-does-not-answer)
  + [Another Lean on the Service](#another-lean-on-the-service)
  + [The Log](#the-log)
  + [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)
  + [The Archive Mark](#the-archive-mark)
* [Building and Running Lake from the Source](#building-and-running-lake-from-the-source)
  + [Building with Nix Flakes](#building-with-nix-flakes)
  + [Augmenting Lake's Search Path](#augmenting-lakes-search-path)

## Getting Lake

Lake is part of the [lean4](https://github.com/leanprover/lean4) repository and is distributed along with its official releases (e.g., as part of the [elan](https://github.com/leanprover/elan) toolchain). So if you have installed a semi-recent Lean 4 nightly, you should already have it! If you want to build the latest version from the source yourself, check out the [build instructions](#building-and-running-lake-from-the-source) at the bottom of this README.

## Creating and Building a Package

To create a new package, either run `lake init` to setup the package in the current directory or `lake new` to create it in a new directory. For example, we could create the package `hello` like so:

```
$ mkdir hello
$ cd hello
$ lake init hello
```

or like so:

```
$ lake new hello
$ cd hello
```

Either way, Lake will create the following template directory structure and initialize a Git repository for the package.

```
.lake/         # Lake output directory
Hello/         # library source files; accessible via `import Hello.*`
  Basic.lean   # an example library module file
  ...          # additional files should be added here
Hello.lean     # library root; imports standard modules from Hello
Main.lean      # main file of the executable (contains `def main`)
lakefile.toml  # Lake package configuration
lean-toolchain # the Lean version used by the package
.gitignore     # excludes system-specific files (e.g. `build`) from Git
```

The example modules files contain the following dummy "Hello World" program.

**Hello/Basic.lean**
```lean
def hello := "world"
```

**Hello.lean**
```lean
-- This module serves as the root of the `Hello` library.
-- Import modules here that should be built as part of the library.
import «Hello».Basic
```

**Main.lean**
```lean
import «Hello»

def main : IO Unit :=
  IO.println s!"Hello, {hello}!"
```

Lake also creates a basic `lakefile.toml` for the package along with a `lean-toolchain` file that contains the name of the Lean toolchain Lake belongs to, which tells [`elan`](https://github.com/leanprover/elan) to use that Lean toolchain for the package.


**lakefile.toml**
```toml
name = "hello"
version = "0.1.0"
defaultTargets = ["hello"]

[[lean_lib]]
name = "Hello"

[[lean_exe]]
name = "hello"
root = "Main"
```

The command `lake build` is used to build the package (and its [dependencies](#adding-dependencies), if it has them) into a native executable. The result will be placed in `.lake/build/bin`. The command `lake clean` deletes `build`.

```
$ lake build
...
$ ./.lake/build/bin/hello
Hello, world!
```

Examples of different package configurations can be found in the [`examples`](examples) folder of this repository. You can also pass a package template tp `lake init` or `lake new` to control what files Lake creates. For example, instead of using a Lean configuration file for this package, one could produce a TOML version via `lake new hello .toml`.

**lakefile.toml**
```toml
name = "hello"
defaultTargets = ["hello"]

[[lean_lib]]
name = "Hello"

[[lean_exe]]
name = "hello"
root = "Main"
```

See `lake help init` or `lake help new` for more details on other template options.

## Glossary of Terms

Lake uses a lot of terms common in software development -- like workspace, package, library, executable, target, etc. -- and some more esoteric ones -- like facet. However, whether common or not, these terms mean different things to different people, so it is important to elucidate how Lake defines these terms:

* A **package** is the **fundamental unit of code distribution in Lake**.  Packages can be sourced from the local file system or downloaded from the web (e.g., via Git). The `package` declaration in package's lakefile names it and [defines its basic properties](#package-configuration-options).

* A **lakefile** is the Lean file that configures a package. It defines how to view, edit, build, and run the code within it, and it specifies what other packages it may require in order to do so.

* If package `B` requires package `A`, then package `A` is a **dependency** of package B and package `B` is its **dependent**. Package `A` is **upstream** of package `B` and package `B` is reversely **downstream** of package `A`. See the [Adding Dependencies section](#adding-dependencies) for details on how to specify dependencies.

* A **workspace** is the **broadest organizational unit in Lake**. It bundles together a package (termed the **root**), its transitive dependencies, and Lake's environment. Every package can operate as the root of a workspace and the workspace will derive its configuration from this root.

* A **module** is the **smallest unit of code visible to Lake's build system**. It is generally represented by a Lean source file and a set of binary libraries (i.e., a Lean `olean` and `ilean` plus a system shared library if `precompileModules` is turned on). Modules can import one another in order to use each other's code and Lake exists primarily to facilitate this process.

* A **Lean library** is a collection of modules that share a single configuration. Its configuration defines a set of **module roots** that determines which modules are part of the library, and a set of **module globs** that selects which modules to build on a `lake build` of the library.  See the [Lean Libraries section](#lean-libraries) for more details.

* A **Lean binary executable** is a binary executable (i.e., a program a user can run on their computer without Lean installed) built from a Lean module termed its **root** (which should have a `main` definition). See the [Binary Executables section](#binary-executables) for more details.

* An **external library** is a native (static) library built from foreign code (e.g., C) that is required by a package's Lean code in order to function (e.g., because it uses `@[extern]` to invoke code written in a foreign language). An `extern_lib` target is used to inform Lake of such a requirement and instruct Lake on how to build requisite library. Lake then automatically links the external library when appropriate to give the Lean code access to the foreign functions (or, more technically, the foreign symbols) it needs. See the [External Libraries section](#external-libraries) for more details.

* A **target** is the **fundamental build unit of Lake**. A package can defining any number of targets. Each target has a name, which is used to instruct Lake to build the target (e.g., through `lake build <target>`) and to keep track internally of a target's build status.  Lake defines a set of builtin target types -- [Lean libraries](#lean-libraries), [binary executables](#binary-executables), and [external libraries](#external-libraries) -- but a user can [define their own custom targets as well](#custom-targets). Complex types (e.g., packages, libraries, modules) have multiple facets, each of which count as separate buildable targets. See the [Defining Build Targets section](#defining-build-targets) for more details.

* A **facet** is an element built from another organizational unit (e.g., a package, module, library, etc.). For instance, Lake produces `olean`, `ilean`, `c`, and `o` files all from a single module. Each of these components are thus termed a *facet* of the module. Similarly, Lake can build both static and shared binaries from a library. Thus, libraries have both `static` and `shared` facets. Lake also allows users to define their own custom facets to build from modules and packages, but this feature is currently experimental and not yet documented.

* A **trace** is a piece of data (generally a hash) which is used to verify whether a given target is up-to-date (i.e., does not need to be rebuilt). If the trace stored with a built target matches the trace computed during build, then a target is considered up-to-date. A target's trace is derived from its various **inputs** (e.g., source file, Lean toolchain, imports, etc.).

## Package Configuration Options

Lake provides a large assortment of configuration options for packages.

### Metadata

These options describe the package. They are used by Lake's package registry, [Reservoir](https://reservoir.lean-lang.org/), to index and display packages. If a field is left out, Reservoir may use information from the package's GitHub repository to fill in details.

* `name`: The name of the package. Set by `package <name>` in Lean configuration files.
* `version`: The version of the package. A 3-point version identifier with an optional `-` suffix.
* `versionTags`: Git tags of this package's repository that should be treated as versions.  Reservoir makes use of this information to determine the Git revisions corresponding to released versions. Defaults to tags that are "version-like". That is, start with a `v` followed by a digit.
* `description`: A short description for the package.
* `keywords`: An `Array` of custom keywords that identify key aspects of the package. Reservoir can make use of these to group packages and make it easier for potential users to discover them.  For example, Lake's keywords could be `devtool`, `cli`, `dsl`,  `package-manager`, and `build-system`.
* `homepage`: A URL to information about the package. Reservoir will already include a link to the package's GitHub repository. Thus, users are advised to specify something else for this.
* `license`: An [SPFX license identifier](https://spdx.org/licenses/) for the package's license. For example, `Apache-2.0` or `MIT`.
* `licenseFiles`: An `Array` of  files that contain license information. For example, `#["LICENSE", "NOTICE"]` for Apache 2.0. Defaults to `#["LICENSE"]`,
* `readmeFile`: The relative path to the package's README. It should be a Markdown file containing an overview of the package. A nonstandard location can be used to provide a different README for Reservoir and GitHub. Defaults to `README.md`.
* `reservoir`:  Whether Reservoir should index the package. Defaults to `true`. Set this to `false` to have Reservoir exclude the package from its index.


### Layout

These options control the top-level directory layout of the package and its build directory. Further paths specified by libraries, executables, and targets within the package are relative to these directories.

* `packagesDir`: The directory to which Lake should download remote dependencies. Defaults to `.lake/packages`.
* `srcDir`: The directory containing the package's Lean source files. Defaults to the package's directory.
* `buildDir`: The directory to which Lake should output the package's build results. Defaults to `build`.
* `leanLibDir`: The build subdirectory to which Lake should output the package's binary Lean libraries (e.g., `.olean`, `.ilean` files). Defaults to `lib`.
* `nativeLibDir`: The build subdirectory to which Lake should output the package's native libraries (e.g., `.a`, `.so`, `.dll` files). Defaults to `lib`.
* `binDir`: The build subdirectory to which Lake should output the package's binary executables. Defaults to `bin`.
* `irDir`: The build subdirectory to which Lake should output the package's intermediary results (e.g., `.c`, `.o` files). Defaults to `ir`.

### Build & Run

These options configure how code is built and run in the package. Libraries, executables, and other targets within a package can further add to parts of this configuration.

* `platformIndependent`: Asserts whether Lake should assume Lean modules are platform-independent. That is, whether lake should include the platform and platform-dependent elements in a module's trace. See the docstring of `Lake.LeanConfig.platformIndependent` for more details. Defaults to `none`.
* `precompileModules`:  Whether to compile each module into a native shared library that is loaded whenever the module is imported. This speeds up the evaluation of metaprograms and enables the interpreter to run functions marked `@[extern]`. Defaults to `false`.
* `moreServerOptions`: An `Array` of additional options to pass to the Lean language server (i.e., `lean --server`) launched by `lake serve`.
* `moreGlobalServerArgs`: An `Array` of additional arguments to pass to `lean --server` which apply both to this package and anything else in the same server session (e.g. when browsing other packages from the same session via go-to-definition)
* `buildType`: The `BuildType` of targets in the package (see [`CMAKE_BUILD_TYPE`](https://stackoverflow.com/a/59314670)). One of `debug`, `relWithDebInfo`, `minSizeRel`, or `release`. Defaults to `release`.
* `leanOptions`: Additional options to pass to both the Lean language server (i.e., `lean --server`) launched by `lake serve` and to `lean` while compiling Lean source files.
* `dynlibs`: An `Array` of `Dynlib` shared library [targets](#specifying-targets) to load during elaboration (e.g., via `lean --load-dynlib`).
* `plugins`: An `Array` of `Dynlib` shared library [targets](#specifying-targets) to load as plugins during elaboration (e.g., via `lean --plugin`). Plugins, unlike `dynlibs`, have an initializer which is executed upon loading the shared library. The initialization function follows the naming convention of a Lean module initializaiter.
* `moreLeanArgs`: An `Array` of additional arguments to pass to `lean` while compiling Lean source files.
* `weakLeanArgs`: An `Array` of additional arguments to pass to `lean` while compiling Lean source files. They come *before* `moreLeanArgs`. Like `moreLeanArgs`, they are part of the trace of the build result, so changing them rebuilds the modules they are passed to: compile-time code reads an option they set (`-D`) through `getOptions`, as it reads any other (see [What a Compile Is Given](#what-a-compile-is-given)).
* `moreLeancArgs`: An `Array` of additional arguments to pass to `leanc` while compiling the C source files generated by `lean`. Lake already passes some flags based on the `buildType`, but you can change this by, for example, adding `-O0` and `-UNDEBUG`. The trace of the compiled object includes these arguments and the identity of the C compiler (its executables, its `--version` output, and the macros it predefines for the arguments of the compile), so a different compiler, or one with a different default target, triggers a rebuild.
* `weakLeancArgs`: An `Array` of additional arguments to pass to `leanc` while compiling the C source files generated by `lean`. They come *before* `moreLeancArgs`. Like `moreLeancArgs`, their text is part of the trace of the build result, so changing them rebuilds the objects they are passed to.
* `moreLinkArgs`: An `Array` of additional arguments to pass to `leanc` when linking (e.g., binary executables or shared libraries). These will come *after* the paths of `extern_lib` targets.
* `weakLinkArgs`: An `Array` of additional arguments to pass to `leanc` when linking (e.g., binary executables or shared libraries). They come *before* `moreLinkArgs`. Like `moreLinkArgs`, they are part of the trace of the build result, so changing them relinks the libraries and executables they are passed to.

  *Changed contract.* Lake used to keep `weakLeanArgs`, `weakLeancArgs` and `weakLinkArgs` out of the trace, so that builds that differ only in them (e.g., flags that do not change outputs) could share caches. A build cannot know that an argument does not change outputs (compile-time code reads `-D` options through `getOptions`, and a C compiler or linker can change its output for any flag), so now every weak argument is part of the trace, as its `more…` counterpart is, and builds share a cache entry only when their weak arguments are equal. The order of arguments is the only remaining difference between the two kinds. machcsl sets no weak arguments, so this costs it no cache sharing.
* `moreLinkObjs`: An `Array` of `FilePath` [targets](#specifying-targets) producing additional native objects (e.g., static libraries or `.o` object files) to statically link to the library.
* `moreLinkLibs`: An `Array` of `Dynlib` [targets](#specifying-targets) to dynamically link to the library.

### Test & Lint

The CLI commands `lake test` and `lake lint` use definitions configured by the workspace's root package to perform testing and linting (this referred to as the test or lint *driver*). In Lean configuration files, these can be specified by applying the `@[test_driver]` or `@[lint_driver]` to a `script`, `lean_exe`, or `lean_lb`. They can also be configured (in Lean or TOML format) via the following options on the package.

* `testDriver`: The name of the script, executable, or library to drive `lake test`.
* `testDriverArgs`: An `Array` of arguments to pass to the package's test driver.
* `lintDriver`: The name of the script or executable used by `lake lint`. Libraries cannot be lint drivers.
* `lintDriverArgs`: An `Array` of arguments to pass to the package's lint driver.

You can specify definition from a dependency as a package's test or lint driver by using the syntax `<pkg>/<name>`. An executable driver will be built and then run, a script driver will just be run, and a library driver will just be built. A script or executable driver is run with any arguments configured by package (e.g., via `testDriverArgs`) followed by any specified on the CLI (e.g., via `lake lint -- <args>...`).

### Cloud Releases

These options define a cloud release for the package. See the section on [GitHub Release Builds](#github-release-builds) for more information.

* `releaseRepo`: The URL of the GitHub repository to upload and download releases of this package.  If `none` (the default), for downloads, Lake uses the URL the package was download from (if it is a dependency) and for uploads, uses `gh`'s default.
* `buildArchive`: The name of the build archive for the GitHub cloud release.
Defaults to `{(pkg-)name}-{System.Platform.target}.tar.gz`.
* `preferReleaseBuild`: Whether to prefer downloading a prebuilt release (from GitHub) rather than building this package from the source when this package is used as a dependency.

## Specifying Targets

Some Lake CLI commands take targets (e.g., `lake build`, `lake query`) and certain Lake configuration options (e.g., `needs`, `plugins`, `moreLinkObjs`) accept targets. In general, targets can be specified with the following syntax.

```
[@[<package>]/][<target>|[+]<module>][:<facet>]
```

| Example     | What It Specifies                                             |
| ------------| --------------------------------------------------------------|
| `a`         | The default facet(s) of target `a`                            |
| `@a`        | the default target(s) of package `a`                          |
| `+A`        | The default facets(s) of module `A`                           |
| `:foo`      | The facet `foo` of the root package                           |
| `@/a`       | The default facet(s) of target `a` of the root package        |
| `@a/b`      | The default facet(s) of target `b` of package `a`             |
| `@a/+A`     | The default facet(s) of module `A` of package `a`             |
| `@a/+A:c`   | The facet `c` of module `A` of package `a` (e.g., its C file) |

On the command line or in a TOML configuration file, targets are specified as strings.

**lakefile.toml**
```toml
name = "example"

[[lean_lib]]
name = "Plugin"

[[lean_exe]]
name = "exe"
plugins = ["Plugin:shared"] # i.e., @example/Plugin:shared
```

```
$ lake build @example/exe
```

In a Lean configuration file, target specifiers are literals that start with
either `` `@ `` or `` `+ ``.

**lakefile.lean**
```lean
package "example"

input_file foo where
  path := "inputs/foo.txt"
  text := true

@[default_target]
lean_exe exe where
  needs := #[`@/foo] -- i.e., `@examole/foo
```

The full literal syntax is:

```
`@[<package>]/[<target>|[+]<module>][:<facet>]
`+<module>[:<facet>]
```

In Lean, targets defined in the same configuration can also be specified by their identifier.

**lakefile.lean**
```lean
input_file foo where
  path := "inputs/foo.txt"
  text := true

lean_exe exe where
  needs := #[foo]
```

## Defining Targets

A Lake package can have many targets, such as different Lean libraries and multiple binary executables. Any number of these declarations can be marked with the `@[default_target]` attribute to tell Lake to build them on a bare `lake build` of the package.

### Lean Libraries

A Lean library target defines a set of Lean modules available to `import` and how to build them.

**Syntax**

```lean
lean_lib «target-name» where
  -- configuration options go here
```

```toml
[[lean_lib]]
name = "«target-name»"
# more configuration options go here
```

**Configuration Options**

* `needs`: An `Array` of [targets](#specifying-targets) to build before the library's modules.
* `srcDir`: The subdirectory of the package's source directory containing the library's source files. Defaults to the package's `srcDir`. (This will be passed to `lean` as the `-R` option.)
* `roots`: An `Array` of root module `Name`(s) of the library. Submodules of these roots (e.g., `Lib.Foo` of `Lib`) are considered part of the library. Defaults to a single root of the target's name.
* `globs`: An `Array` of module `Glob`(s) to build for the library. The term `glob` comes from [file globs](https://en.wikipedia.org/wiki/Glob_(programming)) (e.g., `foo/*`) on Unix. A submodule glob builds every Lean source file within the module's directory (i.e., ``Glob.submodules `Foo`` is essentially equivalent to a theoretical `import Foo.*`). Local imports of glob'ed files (i.e., fellow modules of the workspace) are also recursively built. Defaults to a `Glob.one` of each of the library's  `roots`.
* `libName`: The `String` name of the library. Used as a base for the file names of its static and dynamic binaries. Defaults to the name of the target.
* `defaultFacets`: An `Array` of library facets to build on a bare `lake build` of the library. For example, setting this to `#[LeanLib.sharedFacet]` will build the shared library facet.
* `nativeFacets`: A function `(shouldExport : Bool) → Array` determining the [module facets](#defining-new-facets) to build and combine into the library's static and shared libraries. If `shouldExport` is true, the module facets should export any symbols a user may expect to lookup in the library. For example, the Lean interpreter will use exported symbols in linked libraries. Defaults to a singleton of `Module.oExportFacet` (if `shouldExport`) or `Module.oFacet`. That is, the object files compiled from the Lean sources, potentially with exported Lean symbols.

The following options augment the package's corresponding configuration option.

* `buildType`: Minimum of the two settings — lowest is `debug`, highest is `release`.
* `precompileModules`: `true` if either are `true`.
* `platformIndependent`: Falls back to the package's setting on `none`.
* `leanOptions`, `moreServerOptions`: Merges them and the library's takes precedence.
* `<more|weak><Lean|Leanc|Link><Args|Objs|Libs>`: Appends them after the package's.

### Binary Executables

A Lean executable target builds a binary executable from a Lean module with a `main` function.

**Syntax**

```lean
lean_exe «target-name» where
  -- configuration options go here
```

```toml
[[lean_exe]]
name = "«target-name»"
# more configuration options go here
```

**Configuration Options**

* `needs`: An `Array` of [targets](#specifying-targets) to build before the executable's module.
* `srcDir`: The subdirectory of the package's source directory containing the executable's source file. Defaults to the package's `srcDir`. (This will be passed to `lean` as the `-R` option.)
* `root`: The root module `Name` of the binary executable. Should include a `main` definition that will serve as the entry point of the program. The root is built by recursively building its local imports (i.e., fellow modules of the workspace). Defaults to the name of the target.
* `exeName`: The `String` name of the binary executable. Defaults to the target name with any `.` replaced with a `-`.
* `nativeFacets`: A function `(shouldExport : Bool) → Array` determining the [module facets](#defining-new-facets) to build and link into the executable. If `shouldExport` is true, the module facets should export any symbols a user may expect to lookup in the library. For example, the Lean interpreter will use exported symbols in linked libraries. Defaults to a singleton of `Module.oExportFacet` (if `shouldExport`) or `Module.oFacet`. That is, the object file compiled from the Lean source, potentially with exported Lean symbols.
* `supportInterpreter`: Whether to expose symbols within the executable to the Lean interpreter. This allows the executable to interpret Lean files (e.g., via `Lean.Elab.runFrontend`). Implementation-wise, on Windows, the Lean shared libraries are linked to the executable and, on other systems, the executable is linked with `-rdynamic`. This increases the size of the binary on Linux and, on Windows, requires `libInit_shared.dll` and `libleanshared.dll` to be co-located with the executable or part of `PATH` (e.g., via `lake exe`). Thus, this feature should only be enabled when necessary. Defaults to `false`.

The following options augment the package's corresponding configuration option.

* `buildType`: Minimum of the two settings — lowest is `debug`, highest is `release`.
* `precompileModules`: `true` if either are `true`.
* `platformIndependent`: Falls back to the package's setting on `none`.
* `leanOptions`, `moreServerOptions`: Merges them and the executable's takes precedence.
* `<more|weak><Lean|Leanc|Link><Args|Objs|Libs>`: Appends them after the package's.

### External Libraries

**NOTE: `extern_lib` targets are deprecated. Use a [custom `target`](#custom-targets) in conjunction with `moreLinkObjs` / `moreLinkLibs` instead.**

A external library target is a non-Lean **static** library that will be linked to the binaries of the package and its dependents (e.g., their shared libraries and executables).

**Important:** For the external library to link properly when `precompileModules` is on, the static library produced by an `extern_lib` target must following the platform's naming conventions for libraries (i.e., be named `foo.a` on Windows and `libfoo.a` on Unix). To make this easy, there is the `Lake.nameToStaticLib` utility function to convert a library name into its proper file name for the platform.

**Syntax**

```lean
extern_lib «target-name» (pkg : NPackage _package.name) :=
  -- a build function that produces its static library
```

The declaration is essentially a wrapper around a `System.FilePath` [target](#custom-targets). Like such a target, the `pkg` parameter and its type specifier are optional and body should be a term of type `FetchM (Job System.FilePath)` function that builds the static library. The `pkg` parameter is of type `NPackage _package.name` to provably demonstrate that it is the package in which the external library is defined.

### Custom Targets

A arbitrary target that can be built via `lake build <target-name>`.

**Syntax**

```lean
target «target-name» (pkg : NPackage _package.name) : α :=
  -- a build function that produces a `Job α`
```

The `pkg` parameter and its type specifier are optional and the body should be a term of type `FetchM (Job α)`. The `pkg` parameter is of type `NPackage _package.name` to provably demonstrate that it is the package in which the target is defined.

## Defining New Facets

A Lake package can also define new *facets* for packages, modules, and libraries. Once defined, the new facet (e.g., `facet`) can be built on any current or future object of its type (e.g., through `lake build pkg:facet` for a package facet). Module facets can also be provided to [`LeanLib.nativeFacets`](#lean-libraries) to have Lake build and use them automatically when producing shared libraries.

**Syntax**

```lean
package_facet «facet-name» (pkg : Package) : α :=
  -- a build function that produces a `Job α`

module_facet «facet-name» (mod : Module) : α :=
  -- a build function that produces a `Job α`

library_facet «facet-name» (lib : LeanLib) : α :=
  -- a build function that produces a `Job α`
```

In all of these, the object parameter and its type specifier are optional and the body should be a term of type `FetchM (Job α)`.

## Adding Dependencies

Lake packages can have dependencies. Dependencies are other Lake packages the current package needs in order to function. They can be sourced directly from a local folder (e.g., a subdirectory of the package) or come from remote Git repositories. For example, one can depend on [mathlib](https://reservoir.lean-lang.org/@leanprover-community/mathlib) like so:

```lean
package hello

require "leanprover-community" / "mathlib"
```

The next run of `lake build` (or refreshing dependencies in an editor like VSCode) will clone the mathlib repository and build it. Information on the specific revision cloned will then be saved to `lake-manifest.json` to enable reproducibility (i.e., ensure the same version of mathlib is used by future builds). To update `mathlib` after this, you will need to run `lake update` -- other commands do not update resolved dependencies.

For theorem proving packages which depend on `mathlib`, you can also run `lake new <package-name> math` to generate a package configuration file that already has the `mathlib` dependency (and no binary executable target).

**NOTE:** For mathlib in particular, you should run `lake exe cache get` prior to a `lake build` after adding or updating a mathlib dependency. Otherwise, it will be rebuilt from scratch (which can take hours). For more information, see mathlib's [wiki page](https://github.com/leanprover-community/mathlib4/wiki/Using-mathlib4-as-a-dependency) on using it as a dependency.

### Lean `require`

The `require` command in Lean Lake configuration follows the general syntax:

```lean
require ["<scope>" /] <pkg-name> [@ <version>]
  [from <source>] [with <options>]
```

The `from` clause tells Lake where to locate the dependency.
Without a `from` clause, Lake will lookup the package in the default registry (i.e., [Reservoir](https://reservoir.lean-lang.org)) and use the information there to download the package at the requested `version`. To specify a Git revision, use the syntax `@ git <rev>`.

The `scope` is used to disambiguate between packages in the registry with the same `pkg-name`. In Reservoir, this scope is the package owner (e.g., `leanprover` of [@leanprover/doc-gen4](https://reservoir.lean-lang.org/@leanprover/doc-gen4)).


The `with` clause specifies a `NameMap String` of Lake options used to configure the dependency. This is equivalent to passing `-K` options to the dependency on the command line.

### Supported Sources

Lake supports the following types of dependencies as sources in a `from` clause.

#### Path Dependencies

```
from <path>
```

Lake loads the package located a fixed `path` relative to the requiring package's directory.

#### Git Dependencies

```
from git <url> [@ <rev>] [/ <subDir>]
```

Lake clones the Git repository available at the specified fixed Git `url`, and checks out the specified revision `rev`. The revision can be a commit hash, branch, or tag. If none is provided, Lake defaults to `master`. After checkout, Lake loads the package located in `subDir` (or the repository root if no subdirectory is specified).

### TOML `require`

To `require` a package in a TOML configuration, the parallel syntax for the above examples is:

```toml
# A Reservoir dependency
[[require]]
name = "<pkg-name>"
scope = "<scope>"
version = "<version>"
options = {<options>}

# A Reservoir Git dependency
[[require]]
name = "<pkg-name>"
scope = "<scope>"
rev = "<rev>"

# A path dependency
[[require]]
name = "<pkg-name>"
path = "<path>"

# A Git dependency
[[require]]
name = "<pkg-name>"
git = "<url>"
rev = "<rev>"
subDir = "<subDir>"
```

## GitHub Release Builds

Lake supports uploading and downloading build artifacts (i.e., the archived build directory) to/from the GitHub releases of packages. This enables end users to fetch pre-built artifacts from the cloud without needed to rebuild the package from the source themselves.

### Downloading

To download artifacts, one should configure the package [options](#cloud-releases) `releaseRepo?` and `buildArchive?` as necessary to point to the GitHub repository hosting the release and the correct artifact name within it (if the defaults are not sufficient). Then, set `preferReleaseBuild := true` to tell Lake to fetch and unpack it as an extra package dependency.

Lake will only fetch release builds as part of its standard build process if the package wanting it is a dependency (as the root package is expected to modified and thus not often compatible with this scheme). However, should one wish to fetch a release for a root package (e.g., after cloning the release's source but before editing), one can manually do so via `lake build :release`.

Lake internally uses `curl` to download the release and `tar` to unpack it, so the end user must have both tools installed to use this feature. If Lake fails to fetch a release for any reason, it will move on to building from the source. Also note that this mechanism is not technically limited to GitHub, any Git host that uses the same URL scheme works as well.

### Uploading

To upload a built package as an artifact to a GitHub release, Lake provides the `lake upload <tag>` command as a convenient shorthand. This command uses `tar` to pack the package's build directory into an archive and uses `gh release upload` to attach it to a pre-existing GitHub release for `tag`. Thus, in order to use it, the package uploader (but not the downloader) needs to have `gh`, the [GitHub CLI](https://cli.github.com/), installed and in `PATH`.

## Artifact Cache: One Build per Input

When the artifact cache is writable for a package, Lake processes on one machine that share a cache directory (`LAKE_CACHE_DIR`) build each of its module inputs once, except while a build waits for another build's claim of the input in the remote cache (see below). The cache is writable for a package that sets `enableArtifactCache = true`, or that leaves `enableArtifactCache` unset in a workspace that enables the cache (e.g., with `LAKE_ARTIFACT_CACHE=true`, or with `enableArtifactCache = true` in the root package when the package is a dependency). Before Lake builds a module whose outputs are not in the cache, it takes an exclusive lock on the file `locks/<scope>/<input hash>` in the cache directory, where the input hash is the one that names the module's outputs in the cache. If another Lake process holds that lock, this one waits for it to finish, and then restores that process's outputs from the cache instead of building the module again. Lake releases the lock while it waits for another build's claim of the input in the remote cache (`LAKE_CLAIM_SLOTS`), and takes it again after the wait. Otherwise the lock is held until the outputs are in the cache, or until the build of the module fails. The operating system releases the lock if the process dies.

[Build-service mode](#build-service-mode) takes the same lock when it promotes a module, C object or shared library of such a package (see [Inputs of Service Actions](#inputs-of-service-actions)): the lock of the input whose cache entry the promotion writes. Lake takes it only after it has promoted the inputs of that output, and then looks in the cache again: if another Lake process promoted the output meanwhile, Lake restores that promotion from the cache and sends no request. Lake releases the lock while it builds again an input that the service lost, and takes it again after. So Lake never waits for one lock while it holds another. The job that builds a C object or shared library takes no lock.

A package with `enableArtifactCache = false` takes no lock, nor does one whose cache is only read (the default, when neither the package nor the workspace enables the cache). The lock is also off when `LAKE_NO_BUILD_LOCK` is true (e.g., `LAKE_NO_BUILD_LOCK=1`), and under `lake build --no-build`. If Lake cannot open or lock the file (e.g., the directory is not writable), it builds or promotes without the lock and prints one warning for the process to standard error.

A build never deletes a lock file. Lock files are deleted only together with the whole cache, by `lake cache clean`.

Restores share remote transfers without waiting for the whole import closure. Remote reads of one kind that arrive within 50 ms share a `curl` run: mapping reads share runs with mapping reads, and artifact reads with artifact reads, but a mapping read and an artifact read never share one, because their size limits differ. Each transfer completes independently, and each artifact's SHA-256 and content hash are checked before it is published in the local cache. Each module archive is then unpacked by its own `leantar` process, with that module's destinations and input hash.

## The Build's Commit

A later build reuses a result of a build only when that build checked, after the result was made, that its toolchain is still the one it started with.

When a build starts, Lake admits the toolchain once (`Lean.Toolchain.admitPinned`) and pins what it admitted: the stamp (device, inode, size, modification and status-change times) of each file that `lib/lean/compiler-digest.verified` lists, the manifest included, and the manifest's bytes, which the build's decisions and traces use and never read again. A toolchain that is not admitted turns off every reuse route: each stale module compiles, and the build writes no commit record and publishes nothing, so its results are this build's only. The build does not fail for that.

Each build has an id, 128 random bits that the Lake process makes, and numbered segments. When a result finishes, Lake writes its trace file with the id and the open segment (the key `commit`). Every 60 seconds, and once when the jobs end, a checkpoint takes the publications queued so far, closes the open segment, and compares the toolchain with the pin. When they match, Lake writes the build's commit record, `<Lake cache>/builds/<id>` (the last closed segment), and only then the publications: Lake cache mappings, remote cache queue lines and the start of `lake cache push`, and usage store entries. A result that finishes while a checkpoint runs is in the next segment. When a check fails, the build fails and names the first file that differs; Lake deletes the trace files of the segments that no record covers, writes none of the queued publications, and marks each remote cache claim it holds `failed`.

A trace counts only when the record of its build covers its segment, or when its build is the running one, by the id that this process made. Any other trace, and a trace with no commit (one that a Lake before this change wrote), is missing, and the target builds again. So a build that was killed leaves nothing reusable after its last passing checkpoint. A restore of a Lake cache or remote cache mapping, or of an archive that such a mapping names, writes the trace with the commit `{"restored": true}`, which counts at once: only a build whose check passed publishes a mapping. The records cover only results that were never published, so a copy of a cache without its `builds/` directory restores and reuses as before.

A module's `.ltar` in the build directory has a sidecar, `<module>.ltar.commit`: the commit of the trace that was packed, that trace's input hash, and the archive's hash. Lake unpacks, reuses or caches that archive only when the sidecar names the archive's bytes and the input it is read for, and its commit counts; the unpacked trace takes the sidecar's commit. An archive without a sidecar, and a sidecar without an archive, give no reuse. Lake packs an archive only of a result whose trace counts: the `ltar` facet fails otherwise, and the `-o` file gets no entry for it, with a warning. leantar keeps no commit inside an archive, whose bytes stay the same for the same files.

The toolchain's writers (elan, the `.ltar` unpack, the build service, Lake's own copies) replace a file by a rename and never write one in place. The pin and the checkpoints find a toolchain that was replaced or updated while a build ran. They do not find a swap from one file to another and back within one status-change-time tick on a file system without multigrain timestamps.

Lake reads only mappings that a build with the commit wrote: a Lake cache mapping of format `2026-12-24`, an outputs file (`-o`, `lake cache stage`'s, a downloaded revision) whose first line is `"2026-12-24"`, a remote mapping under the scope `v2/…`, and a usage store entry of version 2. `lake cache add`, `put`, `stage` and `unstage` refuse an older outputs file and name it, a downloaded revision with an older header gives no mappings (with a warning), and an older store entry is refused with the rule `version`. So the first build after this change builds every module and native artifact once.

## What a Compile Is Given

A module's trace, the key of its outputs in its trace file and in the caches, covers everything its compile is given, since code that runs at compile time can read all of it, and a compile whose key misses an input would be kept or restored where a fresh compile gives other outputs. Lake runs `lean` on a module with:

* its arguments: the library's and package's `moreLeanArgs` and `weakLeanArgs`, and its options (`leanOptions`), all part of the trace;
* its source by the path relative to its package's directory with a leading `./` (e.g., `./src/Foo/Bar.lean`), which is part of the trace: the path is `Core.Context.fileName`. The leading dot lets compile-time code derive the package directory by taking parents of the file name. Unlike stock Lake's absolute name, this name has `isAbsolute = false` and is relative to the package's directory, not an arbitrary working directory. The build service gets the source by the same path (see [Build-Service Mode](#build-service-mode));
* the package's directory as its working directory;
* an environment of `LEAN_PATH`, `PATH`, the variables that `LAKE_LEAN_ENV` names, and those of Lean's own runtime and frontend that change what a compile does or writes when they are set (`LEAN_ABORT_ON_PANIC`, `LEAN_ABORT_ON_NONLINEAR`, `LEAN_NAT_MAX_SIZE`, `LEAN_STACK_SIZE_KB`, `LEAN_MAIN_USE_THREAD`, `LEAN_HEARTBEAT_REPORT`, `LEAN_MANUAL_ROOT`, and the usage recorders' test switches), each with its value in the trace (but for `LEAN_USAGE_HEAP_RESERVE_TEST`, which only forces a real reservation failure, an outcome that Lake never keys: the address space is a named boundary), and of nothing else of Lake's environment. `PATH` is the directory of the toolchain's `lean` followed by `/usr/local/bin:/usr/bin:/bin` (so that compile-time code that runs `lean`, e.g., `Lean.findSysroot`, runs the compiling toolchain's), unless `LAKE_LEAN_ENV` names `PATH`. `LAKE_LEAN_ENV` is a list of variable names separated by commas; each variable it names that is set goes to every compile with its value, and the names and values are part of the trace of every module (e.g., `LAKE_LEAN_ENV=MY_LOG MY_LOG=/tmp/log lake build` gives each compile `MY_LOG` and rebuilds each module whose last compile had another value, or none). The build service gets `LEAN_PATH` and the variables of `LAKE_LEAN_ENV`. `LAKE_LEAN_ENV` may not name `LEAN_PATH`. `leanir` runs with `LEAN_PATH` alone. On Windows, where a process needs variables of the system's own, `lean` and `leanir` inherit Lake's environment.

The library that builds a module (the last one declared whose `roots` or `globs` take it) decides its arguments, options and source directory, so a change of library changes the trace too. The absolute path of the workspace is not part of the trace, so outputs move with the workspace and are shared through the caches between workspaces in other directories; compile-time code that reads the working directory or the absolute paths of files can tell such workspaces apart.

Native actions follow the same rule. A C compile, `ar`, a link and the probes of the C compiler's and the linker's identity run with `PATH` set to `/usr/local/bin:/usr/bin:/bin` and the variables that `LAKE_CC_ENV` names (a list of names separated by commas, as `LAKE_LEAN_ENV` is), and nothing else of Lake's environment; `LAKE_CC_ENV` may name `PATH` to replace the default. The names and values of those variables, and every argument of the action, weak ones included, are part of the trace of each object file, static library, shared library and executable. A bare compiler or archiver name (e.g., `LEAN_CC=cc`) is still looked up on Lake's own `PATH`. The compiler's identity is part of the trace of each object: the driver's version text and bytes, and the bytes and the arguments of every program the driver runs for the compile, as its `-###` output prints them, with only the paths of the probe's own temporary files and working directory and the toolchain's directory normalized. That output applies the driver's specs files (`-specs=`), its configuration files (Clang's `--config` and the ones it reads by default), `-B`, a target and every other argument, and runs nothing; a program it names by a bare name is looked up on the action's `PATH`, as the driver looks it up. The trace of a link likewise holds the linker's identity: the driver's version text and bytes, the bytes and arguments of every program the driver runs for the link (with the link's arguments, but its objects and libraries), and for `gcc`'s `collect2` the bytes of every linker `collect2` can run (`--ld-path=`, `real-ld`, `collect-ld`, and the linker that `-fuse-ld=` chooses, else `ld`, where the driver finds it). Each plugin such a program loads (`-plugin`, `-fplugin=`) is part of the identity too. The trace of a static library holds the bytes of the archiver that builds it (`LEAN_AR`, `AR`, or the toolchain's). A driver or program whose file Lake cannot tell (a bare name on Windows, where a process spawn searches other directories before `PATH`, a bare name with no `PATH`, or no such file) fails the build: no trace holds a tool by its name alone. The trace of each native compile, link and static library also holds the exact SHA-256 that the toolchain's manifest lists for the files of the toolchain's native-tool bundle, which `compilerDigest` does not cover: its headers (`include/`), the programs of its `bin/` but Lean's own (a release's bundled `clang`, `ld.lld` and `llvm-ar`), the files of its `libexec/` (the programs those run in turn) and of its `lib/` outside `lib/lean/` (the libraries those programs load, the C runtime), and, for a link, the libraries of `lib/lean/`. The toolchain's admission checks each of these files against the manifest before any reuse. Lake reuses the output of a native step (replays it, or restores it from a cache) only when every tool the step runs, as its identity names them, is a file of that bundle inside the toolchain's directory: Lake cannot key what a tool outside it runs or loads in turn. So a compiler, linker or archiver outside the bundle (`LEAN_CC`, `LEAN_AR`, `AR`, a wrapper, and `buildO`'s default compiler `"cc"`) builds its output on every build, the log names why (`always built: '…' is outside the toolchain's native-tool bundle`), and `--no-build` fails on such a step. No package is exempt: Lean's own stage build, whose C compiler is not in the previous stage's bundle, builds its C objects on every build. A development toolchain can bundle an LLVM installation (CMake's `-DLEAN_LLVM_BUNDLE_ROOT=`, e.g., `/usr/lib/llvm-21`, copies its `clang`, `ld.lld` and `llvm-ar` into the toolchain before its manifest is written), which the Lake tests need. The trace of a module whose code generation is postponed (`compiler.postponeCompile`), and of the `leanir` step that generates its code, holds what runs `leanir`: the exact SHA-256 of `bin/leanir`, of the `LeanIR` modules' files and of the toolchain's shared libraries it loads (but Lake's), and the host runtime that `lean --runtime-digest` measures; the step's trace also holds the toolchain's stamp and the module's options and package. On Windows, native actions inherit Lake's environment. On the build service, a native action runs with the service's own fixed environment (`LAKE_REMOTE_EXEC_PATH`), and its trace holds the service's tools in place of this machine's (see [Build-Service Mode](#build-service-mode)): the toolchain image's digest binds every byte the action runs only when every tool it runs is in that image.

### Files a Compile Reads

Compile-time code can observe the file system beyond what Lake hands the compile (e.g., `include_str`, `IO.FS.readFile`, `System.FilePath.pathExists`, a directory listing, a program it runs), and the header can resolve an import through `LEAN_PATH` to a file Lake does not build. As a C compiler writes a dependency file (`-MD`), `lean --reads=file` writes each observation that code in the compile makes through the runtime's primitives of the file system or the machine's state, one entry per spelling, operation, and device and inode of the object it reached: the operation (`open`, `exists`, `metadata`, `lstat`, `realpath`, `samefile`, `readdir`, `exec`, `mmap`, `digest`, `stamp`, `statfs`, `dlopen`, `create`, `mktemp`, `remove`, `rmdir`, `rename`, `link`, `chmod`, `chdir`, or `system` for a query of the machine's state such as `Std.Internal.UV.System.constrainedMemory`, which no key determines), whether the header's import or compile-time code made it, the object's state, whether the compile allocated the object, and, for the reads through a handle, a digest of the bytes they handed back. Lean's search for a module's package on the search path is not recorded.

Lake keys a compile only when its key determines every observation the compile made (`Lake.ModuleReads`):

* Keyed: an `open`, `mmap`, `digest`, `dlopen` or `exec` of a file whose bytes the key holds, and an `exists` that found one: the handed setup, plugins and dynlibs, the files of the library's `needs` (each `input_file`, and each file of an `input_dir` that its filter takes, as Lake listed them when it took the key: the key holds their raw bytes, also for a file hashed as text), and the header's load of the artifacts of the imports Lake builds; and a failed `exists` or open of a `needs` file that the key holds as absent. A handed file other than the setup that holds other bytes than Lake took for the key, when the compile runs or after it, leaves the compile with no key; so does one on the build service that holds other bytes before the request or after the response. Under the toolchain, only the import loader's own loads (phase `h`) of files that the toolchain's manifest lists are keyed by the toolchain's identity, and the record leaves them out and names the directories it left them out under (`filtered`), so Lake gives no key to a record that left them out under a directory that is not the toolchain Lake runs by its real path (a wrapped `lean`, a toolchain of links whose `bin/lean` runs the real one, keeps its key when its record left them out under the library directory only). Any other observation of a toolchain file by compile-time code (an existence check, an `open`, `digest`, `mmap`, `exec` or `dlopen`, of `bin/lean`, `lib/lean/Lake/**` or any other file) is keyed with a check of what it saw, the file's bytes for a read, which Lake's trace route and the decision make again (`Lake.ReadCheck`; see [`doc/dev/usage-trace.md`](../../doc/dev/usage-trace.md), C1 and C3); a `metadata`, `realPath` or listing under the toolchain gives no key. On the build service the record also leaves out the header's loads of the import artifacts the request hands (`lean --reads-handed`, which Lake passes there; `handed` in `filtered`): the action's input digests hold their bytes, and Lake keys such a load by its name. A local record keeps them, since Lake checks each against the object it hashed, and one that says it left them out gets no key. A listing of exactly an `input_dir` that the library `needs` is keyed when it returned the names of every entry of the directory (not only the files its filter takes), which Lake lists before the compile and puts in the key. An open of an import artifact keys the compile only if it reached the object Lake took the artifact's hash from (its device and inode); an open of a raw file, only if it reached the object at that name after the compile, whose bytes Lake hashes again and compares with the bytes the compile's reads handed back.
* Scratch: an observation of an object the compile allocated in its stage directory (which Lake creates new and empty for each compile), at a random name (`IO.FS.createTempFile`, `withTempFile`, `createTempDir`), or at a fixed name inside such a directory; a failed lookup in such a directory; a listing of one that holds exactly the names the compile created there.
* Anything else leaves the module with no key: a read of an undeclared file, a `metadata`, `realPath` or `symlinkMetadata` of any file, a listing of any other directory, a create at a fixed name in a directory that existed before, whose success observed the name's absence (e.g., the first build of a module with `moreLeanArgs = ["--incr-save=B.snap"]`, whose compile creates `B.snap.deps` in the package's directory; a write to a file that exists observes nothing of it), a file under `/tmp` that the compile did not create, a removal, rename or hard link of a name that the compile did not create (`IO.FS.removeFile`, `removeDir`, `rename`, `hardLink`: whether each succeeds observes what is at the name), an import the header resolved from a directory Lake does not build, or reads through a handle that wrote, rewound or truncated it. An operation that this rule does not know gives no key too. Lake warns, naming the first such observation, and the module compiles on every build: its outputs get no trace a build matches, no store entry and no cache entry, and an older trace or cache entry of the module is not replayed. To key a file that compile-time code reads, declare it in the library's `needs` (an `input_file` target).

`IO.FS.readFile`, `readBinFile`, `lines`, `withFile` and `include_str` observe only the open of the file they read. Some library helpers observe more than the bytes they return, and leave a module that calls them with no key: `System.FilePath.walkDir`, `IO.FS.realPath`, `IO.appDir` (and so `Lean.getBuildDir` and `Lean.getSrcSearchPath`), `IO.FS.createDirAll` and `IO.FS.removeDirAll` outside a scratch directory, `Lean.forEachModuleInDir` and `Lean.SearchPath.findAllWithExt`.

A compile-time read of an import's artifact (e.g., `readModuleData` or `IO.FS.readBinFile` of an import's `.olean`) leaves the module with no key, since the decision holds the import's answers to the compile's questions and not its bytes (see [Keeping a Module's Earlier Outputs](#keeping-a-modules-earlier-outputs)); the header's load of the artifacts stays keyed.

A compile on the build service writes its read record too: Lake passes `--reads=reads.json` on every service compile, and the record is a declared output of the action, whose `cwd` is the action's input root. Lake classifies it by the same rule as a local one (`ModuleReads.ofServiceRecord`): a name the action was handed (its setup and `needs` files, and its import artifacts as for a local compile) is keyed by the action's input digests, its declared outputs are scratch, and any other observation leaves the module with no key. A record that is missing, unreadable or of another version is not known: the module is not kept, a tree in service mode sends its request again (the service's action cache answers when nothing changed), and its outputs get no Lake cache entry.

Every compile writes its verdict, `<module>.reads.json` in the module's build directory (whether its key covers its observations, and the first observation that it does not), which is an output of the module like the others: Lake caches and restores it with them, carries it in the module's archive (`.ltar`), and the module's trace records its hash. A module that has outputs (a trace) and no verdict compiles, as one whose verdict cannot be read or is of another version does.

Stated trusts: Lake publishes artifacts only by a rename under the build lock, never in place, so an object with the device and inode whose hash Lake took holds the bytes it hashed; a toolchain file that the build's admission found unchanged holds the bytes its manifest names (see [`doc/dev/usage-trace.md`](../../doc/dev/usage-trace.md), C3); a cache entry holds the bytes its name records. Builds that write a package's build directory without its workspace build lock (`LAKE_NO_BUILD_LOCK`, or another workspace that builds the package by path, holding only its own lock) are outside the design, e.g., a `.hash` file such a build writes after a newer artifact was published. Not recorded: a raw system call (e.g., in a precompiled extern), the reads of a program that the compile runs past the program's own file, descriptors the compile inherits, and what a plugin does before the record starts. The reuse of an inode within a scratch directory is not detected. Nothing keeps or restores a module whose read record is not known across a changed input: a compile whose record is not known writes no store entry for the decision to keep. A Lake cache entry's key covers every input, so a hit is an exact replay. A service compile whose record is known is cached under the key of its inputs after the request promoted them, which a tree outside service mode computes too when the action had the default timeout (an action's key covers its timeout): such a tree restores another tree's service outputs from the Lake cache or from a `lake build -o` archive, and compiles none of those modules. In service mode, a tree that has no record of a module also looks that key up, after its own. A tree outside service mode restores no entry for a module whose record is not known, and a compile whose record is not known publishes no entry. A tree in service mode restores another tree's service outputs from the Lake cache with no request; a `lake build -o` archive of them keeps no service record, so the module goes to the service, whose action cache answers it, and nothing compiles. A lost record (unreadable, or missing beside a trace) keys the module with a value no other build has, so it compiles until a compile writes a record. On Windows, `lean` inherits Lake's environment (Lake builds machcsl only on Linux).

*Changed contract.* A file that compile-time code reads without a declaration (e.g., `include_str` of a file that no `needs` names) was not traced, so changing it left the module up to date; Lake's own test `inputFile` checked that. Such a read now leaves the module with no key: it compiles on every build, with a warning that names the file. Declaring the file with `needs` keys it, and lets trees that have not built the module find its outputs in the caches.

## Keeping a Module's Earlier Outputs

A module whose trace is stale (its source, its arguments or an import changed) does not compile at once. Lake first asks the decision (`Lake.Usage.decide`) whether an earlier compile of the module still holds: it keeps that compile's outputs exactly when every question the compile asked of its imports still gets the same answer. A question is one lookup that the compile made of data it imported, e.g., "which module provides `Demo.helper`, and what kind of constant is it?", and "absent" is an answer, so a module that later provides the name changes it. Every compile writes its questions and the answers it saw (`<module>.qtrace`) and what its own outputs answer its importers' questions (`<module>.qcontrib`), beside its `.olean`; Lake answers each recorded question again from the `.qcontrib` records of the module's current imports, without loading an `.olean`. The formats and the decision's rules are in [`doc/dev/usage-trace.md`](../../doc/dev/usage-trace.md).

Earlier compiles are found in the store, the directory `usage/v1` in the Lake cache directory that every toolchain shares (the one `LAKE_CACHE_DIR` names, else the user's cache directory, never the toolchain's own cache under elan; see [Artifact Cache: One Build per Input](#artifact-cache-one-build-per-input)), whatever `LAKE_ARTIFACT_CACHE` says. An entry is found by the module's compile identity, a digest of the module's own inputs (its source and source name, options, arguments, header, plugins and loaded libraries, environment, the compiler's and the host runtime's digests) that leaves out every import's contents. A compile whose read record is known (see [Files a Compile Reads](#files-a-compile-reads)) gets an entry: Lake puts its outputs, its records and its log into the store during the build, and writes the entries at the build's end. After each compile, Lake also answers the fresh trace's questions as a later decision would and compares them with the answers the compile saw; a difference warns, is recorded with the rule `selfCheckMiss`, and never causes a keep.

A keep restores every output the entry lists, the `.qtrace` and `.qcontrib`, and the file checks of the entry's read record, replays the entry's log, and writes the module's trace with the field `usageKeep` (the control generation of the store's `ctl/cutoff`). Lake's trace reuse treats such a trace as stale when the generation changed, so turning the cutoff off in the store undoes every keep at once. A keep then publishes its outputs by input hash, as a compile's are: it checks each restored part against the SHA-256 the entry gives it, saves the parts to Lake's cache, and writes the local mapping and the remote write-back queue line (`LAKE_REMOTE_CACHE_QUEUE`), each with the field `usageKeep`; a part that differs publishes nothing for that module, with a verbose line saying why. A mapping or a restored trace whose `usageKeep` generation is not the current one is stale: the module goes to the decision again. Under `--no-build` Lake makes no decision. A module whose trace is up to date makes no decision either.

Before any reuse in a build (trace reuse, a cache restore, the service's action cache or the decision), Lake admits the toolchain, once, when the build starts: each file of the toolchain must still have the stamp (device, inode, size, modification and status-change times) it had when `lean --verify-toolchain` last checked its bytes against the toolchain's manifest. Lake runs that check itself when the toolchain has none newer than its manifest. A file that changed since turns off every reuse route for the build (each stale module compiles with the rule `toolchain-unverified`, naming the file), and the build publishes nothing, no store entry included, until `lean --verify-toolchain` runs again. The build's checkpoints compare the toolchain with what it admitted (see [The Build's Commit](#the-builds-commit)).

With `-v`, `lake build` prints `Kept <module> (<N> questions hold)` or `Compiling <module>: <reason>` for each decision, e.g., `Compiling C: resolve Demo.helper: absent → N (def)`. With `LAKE_USAGE_DECISIONS=<file>`, it appends one JSON line per decision to that file (DECISION.json: `verdict`, `rule`, `question`, `old`, `new`, ...). These commands make the same decision:

* `lake explain <module> [--json]` builds the module's imports as `lake build` would, decides, and prints the verdict line, or with `--json` the DECISION.json line. It writes nothing of the module.
* `lake decide --compile COMPILE.json [--entry ENTRY.json]... [--store DIR] --out DECISION.json` decides for the compile that COMPILE.json describes, against the store `DIR` (by default the store of the workspace in the current directory).
* `lake usage dump FILE` prints a `.qtrace`, a `.qcontrib` or a store entry for people; `lake usage identity --compile COMPILE.json` prints a compile identity.
* `lake usage audit sample --n N [--seed S] [--json]` compiles `N` kept modules again in a scratch directory and compares every output; it exits 1 when one differs, and 2 with `audit: UNKNOWN: no kept module to sample` when the workspace has none.

## Writing and Running Scripts

A configuration file can also contain a number of `scripts` declaration. A script is an arbitrary `(args : List String) → ScriptM UInt32` definition that can be run by `lake script run`. For example, given the following `lakefile.lean`:

```lean
import Lake
open Lake DSL

package scripts

/--
Display a greeting

USAGE:
  lake run greet [name]

Greet the entity with the given name. Otherwise, greet the whole world.
-/
script greet (args) do
  if h : 0 < args.length then
    IO.println s!"Hello, {args[0]'h}!"
  else
    IO.println "Hello, world!"
  return 0
```

The script `greet` can be run like so:

```
$ lake script run greet
Hello, world!
$ lake script run greet me
Hello, me!
```

You can print the docstring of a script with `lake script doc`:

```
$ lake script doc greet
Display a greeting

USAGE:
  lake run greet [name]

Greet the entity with the given name. Otherwise, greet the whole world.
```

## Build-Service Mode

With `LAKE_REMOTE_EXEC` set, Lake can compile Lean modules through `lean-remote bridge`. The service also compiles the C code of the modules and links their shared libraries. By default, Lake writes the outputs of each action into the build directory when the action ends. These variables configure service mode:

| Variable | Value |
| --- | --- |
| `LAKE_REMOTE_EXEC` | The service endpoint, `grpc://host:port` or `grpcs://host:port`. It turns service mode on. |
| `LAKE_REMOTE_EXEC_TOOLCHAIN` | `sha256:<hex>` of the toolchain image. Service mode requires it. |
| `LAKE_REMOTE_EXEC_SYSROOT` | The Lean sysroot inside the image. The default is the real path of the local Lean's sysroot. |
| `LAKE_REMOTE_EXEC_CC` | The C compiler and linker of the native actions on the service. The default is `/usr/bin/cc`. |
| `LAKE_REMOTE_EXEC_PATH` | The `PATH` of the native actions. The default is `/theorem/llvm-bin:/usr/local/bin:/usr/bin:/bin`. |
| `LAKE_REMOTE_EXEC_TIMEOUT` | The longest time that one action can run on the service, in seconds, from 1 to 21600. The default is 3600. |
| `LAKE_REMOTE_EXEC_INSTANCE` | The service instance name. The default is `lean`. |
| `LAKE_REMOTE_EXEC_CLIENT` | The `lean-remote` executable. The default is `lean-remote`. |
| `LAKE_REMOTE_EXEC_SOCKET` | The daemon socket that Lake passes to the bridge. |
| `LAKE_REMOTE_EXEC_REPO` | A repository name. Lake sends it to the service as `repo` in its `hello`. Unset or empty, Lake sends none. |
| `LAKE_REMOTE_EXEC_SKIP_CACHE` | `1`, or unset (the default). With `1`, Lake sends `skipCache` as `true` in its `hello`; with any other value, as `false`. |
| `LAKE_REMOTE_EXEC_LAZY` | A boolean, false by default. Keep module outputs on the service until a reader needs them. |
| `LAKE_REMOTE_EXEC_FALLBACK` | `local` (the default), `wait` or `fail`: what Lake does when the service does not answer. |
| `LAKE_REMOTE_EXEC_LOG` | A file. Lake appends one JSON line to it for each module of the build, and for each C object and shared library of a native action (see [Native Code on the Service](#native-code-on-the-service)). A shared library that stays on this machine, and a C object or shared library whose input failed, write no line (see [The Log](#the-log)). |
| `LEAN_REMOTE_CLIENT_LABEL` | The client label that Lake reports to the service. |

In service mode, Lake queues nothing for `LAKE_REMOTE_CACHE`, and the fallback `local` publishes nothing.

Lake runs at most as many commands at once as Lean's task pool has workers (`LEAN_NUM_THREADS`): each command takes a build slot. Once a build sends a request to the service or reads a remote cache, a job that waits for a slot lends its worker to the task pool, so that the pool can start other jobs meanwhile. `LAKE_MAX_LENT_SLOT_WAITS` sets how many jobs can wait that way at once: a whole number, 1024 by default. A job beyond them waits holding its worker. A value that is not a whole number gives the default.

### Outputs the service holds

With `LAKE_REMOTE_EXEC_LAZY=1`, Lake records the outputs of a service compile in the module's trace without downloading files that no local build step reads. The setting does not change trace hashes or action keys: a request names each file of an import by the digest of the import's service record, with the setting on or off (see [Inputs of Service Actions](#inputs-of-service-actions)), which the service can supply without the file. A C compile takes a module's C source by the digest of the module's record in lazy mode, but by path when the source is on disk with other bytes or another executable bit than that record's; with the setting off it always takes the source by path, and both give the same action when the bytes are the record's. To tell, Lake reads each such C source that is on disk, once per build; it reads no held file. Valid values have no effect outside service mode. Lake rejects invalid values even when no service is configured.

When Lake has no saved hashes for a module's outputs, it asks the service to hash them with a `LakeHash` action (`<module>:hashes`). This action can need uploads even when the module's compile is cached. If it answers `UNAVAILABLE` or `TIMEOUT`, Lake fetches that module's outputs, checks them against the service's digests and hashes them on this machine, as with eager outputs. If fetching succeeds, the module keeps its cached or executed result without a local compile, whatever `LAKE_REMOTE_EXEC_FALLBACK` says. A failed fetch follows the usual fallback policy. Other hash-action errors still fail the build.

When the service cannot give back a lost output of a module's record from the inputs of the module's trace, Lake stops using that record in the workspace, and the module goes to the service at each build. When a run of the module answers with that record again, Lake runs the `<module>:hashes` action over every output of the record past the service's action cache, which reads each blob on the service and sends no bytes to this machine. Lake uses the record again only if that action answers for every output; while the service lacks one of them, the record stays out of use. A reader (see below) never gives a lost output back.

These commands fetch held files they need:

* `lake build` and `lake query` fetch explicitly named module output files (`:olean`, `:olean.server`, `:olean.private`, `:ilean`, `:ir`, `:ir.sig`, `:c`, `:bc`, and `:ltar`). The archive facet fetches the files it packs. A target that returns only build metadata does not fetch those files.
* `lake setup-file` and `lake lean` fetch the file's transitive import artifacts. `lake setup-file` uses the editor's header when supplied. With `--no-build --no-cache`, it can still fetch a held file, but it cannot rebuild one the service lost.
* `lake env lean` fetches the transitive import artifacts of arguments that name existing `.lean` files, also when a wrapper runs Lean (`lake env timeout 600 lean X.lean`): Lake fetches when an argument before the first `.lean` argument names a program called `lean`. `lake env` with another command fetches nothing.
* `lake serve` fetches held `.ilean` files before starting the language server. `lake shake` and builtin `lake lint` fetch the import artifacts they load.
* `lake pack` and `lake upload` fetch held outputs of the package before archiving it. The functions `Package.pack` and `Package.uploadRelease`, which a script can call, archive the build directory as it is and fetch nothing.

`lake env`, `lake serve`, `lake pack`, `lake upload` and `lake shake`, with or without `--force`, are readers: commands that start no build. Plain `lake shake` first checks that the default targets are up to date, as it does with `LAKE_REMOTE_EXEC_LAZY` off; the reader rules apply to the fetch that follows. A reader fetches the held files that it needs by their digests and checks each against its record's digest. It does nothing else that a build does. It compiles nothing on this machine, whatever `LAKE_REMOTE_EXEC_FALLBACK` says. It asks the service for no action: no run of a module's recorded action, no promotion and no `<module>:hashes`. It restores nothing from the Lake cache or a shared cache, and it writes no trace, record, rejection marker or `.nobuild` file. It fetches a held file in the same way whether a compile, a usage keep, a restore or an older Lake wrote the trace that records it.

When the service lost a held file, a reader does not run the file's producer again: it fails, and leaves the record and the trace as they are.

When a fetched file's bytes do not have the digest or the Lake hash that the module's trace records, the command fails with an error that names the module. A build also removes that trace, so that the next build sends the module again and takes the hash of the bytes; a reader and `--no-build` leave it.

A reader that cannot fetch a held file fails, and prints the reader message for each held file that it did not fetch: the module, the file, why, and the build to run next, `lake build +<module>:<facet>` (for example `lake build +T.B:olean`). The `+` names the module even where a library, an executable or a package has the same name. That build puts the file in the build directory: it links the file from the Lake cache when the cache holds it, else it fetches the file, or, if the service lost it, sends the module's action again. The message names the facet because `lake build <module>` finds a module whose trace is up to date, or that the decision kept, and fetches none of its files. For such a module, the action that `lake build +<module>:<facet>` sends uses today's inputs and can give another record: that build then stops using the record and fails with a message that names `lake build <module>`, which sends the module to the service. `lake serve` that cannot fetch a held `.ilean` fails in the same way and does not start the language server. Under `LAKE_REMOTE_EXEC_FALLBACK=fail`, a reader that failed only because the service did not answer exits with code 75.

`lake setup-file`, `lake lean` and builtin `lake lint` are builds: they build the imports that they read. A build that needs a held file missing from the build directory takes it from the Lake cache when the package reads the cache and the cache holds the file's bytes, and sends no action for it; the file must have the record's digest, else Lake fetches it from the service. Under `local`, they compile a held output on this machine when the service cannot supply it, and keep the result only if its hash is the hash of the selected record. Under `fail`, a build's fetch of held files that the service does not answer says `hello` again and, when the service answers, fetches once more, as a service action does; that fetch is no restart of a service action, so the `lake: retries:` line does not count it. A command with `--no-build` is a build that builds nothing: it can fetch a held file, but it neither runs the producer of a lost one nor takes a held file from the Lake cache.

`lake setup-file`, `lake lean`, `lake env`, `lake shake`, builtin `lake lint`, `lake serve`, `lake pack` and `lake upload` collect the missing held files of all the modules they read before fetching them. For workspace imports whose `.olean` files are held, `lake env` and `lake shake` read the source headers to discover the closure without waiting for a fetch at each import level. The files are divided into `min(K, ceil(files / 32))` materialize requests and sent concurrently on one bridge, with further splits and waits to fit the client's `requestMiBInFlight` budget. `K` is a quarter of its `casConcurrency` (at least one); the defaults are 64 requests and 256 MiB of request metadata in flight. Lake reads these limits from `build-remote`'s `config.json` in its usual search order. Each fetched file still gets its digest and Lake hash checked and is saved to a writable artifact cache. In a build, a lost blob replays only its producer's action; the other modules' files stay batched. If an edited header left out imports of its existing `.olean`, Lake uses that file to discover and fetch those imports afterward.

The builds that supply `lake check` and `lake comparator` exports use eager outputs. In their usual sandbox, the build service is unavailable and Lake rebuilds missing files locally. With `--inadvisably-no-sandbox`, the build can fetch a file recorded in a current trace instead of compiling again.

Lake cannot detect arbitrary reads of build paths by programs such as scripts and test drivers. If a program reads files by path outside the commands above, set `LAKE_REMOTE_EXEC_LAZY=0` when building the targets it reads. In service mode, an eager build fetches missing outputs from current traces without running the compile action again, including under `--no-build`. Setting `LAKE_REMOTE_EXEC_LAZY=0` does not restore the old refusal for a deleted file when a current service record still holds that output.

### Native Code on the Service

Besides the action of each Lean module, the service runs three native actions:

* `CCompile` compiles the C file of a module to an object (the facets `c.o.export` and `c.o.noexport`).
* `LinkShared` links the shared library of a module (the facet `dynlib`, which Lean loads as a plugin).
* `LinkSharedLibrary` links the shared library of a library (the facet `shared`).

These actions run `LAKE_REMOTE_EXEC_CC` with `LAKE_REMOTE_EXEC_PATH` as `PATH`, and with the headers and libraries of `LAKE_REMOTE_EXEC_SYSROOT`: a compile searches its `include`, and a link its `lib/lean` and its `lib`, where a standalone toolchain keeps the static C and C++ libraries that Lean's link flags name (`-lc++`, `-lc++abi`, `-luv`, `-lgmp`, ...). Lake starts a local compiler or linker only under the fallback `local` (below), or to identify the compiler or linker for a plain-route lookup key when `LAKE_REMOTE_CACHE` is set. A native artifact that the service builds has the service's tools in its trace: the toolchain image (`LAKE_REMOTE_EXEC_TOOLCHAIN`, whose digest binds every byte the action runs), `LAKE_REMOTE_EXEC_CC`, `LAKE_REMOTE_EXEC_PATH` and `LAKE_REMOTE_EXEC_SYSROOT`. Another image builds the file again under another action key. An artifact that the local fallback builds is keyed by its local compiler or linker identity, which Lake computes before it replays or restores the file.

A C object or shared library whose trace has the service's key and record, and is up to date, is used as it is. Its line has the result `local-cache`. A C object or shared library that a local build made has no record, and its trace has the local key. While that trace is up to date, Lake uses it as it is under `--no-build` and while the build does not use the service (the service does not answer, is refused, or runs another Lean). Its line then has the result `local-cache`, with `action` and `outputs` `null`. Later in the same build, Lake runs its action on the service only when an action on the service takes the file as an input (see [Inputs of Service Actions](#inputs-of-service-actions)). When the build uses the service, the file is not up to date under the service's key: its job sends its action to the service and writes the service's file over the local one, so that the other jobs of the build take the service's file. Its line has the result of that run.

When the trace is not up to date, Lake restores a C object or shared library from the Lake cache only together with the service's record of the file. Otherwise it sends the action to the service; under `--no-build`, the job fails with the code `no-build` unless the file is up to date under its local key. When the fallback `local` applies, Lake builds the file as outside service mode, under the local key: it restores the file from the Lake cache entry of that key, or builds it with the C compiler and linker of this machine. It reads no shared cache service for it.

With `LAKE_REMOTE_CACHE` set, and only then, Lake looks for each C object and shared library that it does not use as it is (above) under the key that a build outside service mode gives it, before it restores the file from the Lake cache under its own key or sends its action to the service: in the trace, in the Lake cache and then in the `LAKE_REMOTE_CACHE` service, with the checks of a build outside service mode. So a build that uses each of them as it is reads nothing from that service. A mapping that holds a service record is a miss. The key of a C object names the C compiler that the configuration of this machine selects (`LEAN_CC`, else the toolchain's own `clang`, else `CC`). Lake runs that compiler only to identify it (its `--version`, `-print-prog-name` and the macros it predefines for the compile's arguments), once per build for the compiler and once for each set of arguments. It does so before the job of any C object of a module starts, whether or not that job then looks the object up: so in every service-mode build with `LAKE_REMOTE_CACHE` set that has a C object of a module, a build that replays every output included. The compiler's process of each such run must exit within 10 seconds of its start; otherwise Lake kills the run's process group (`SIGKILL` on POSIX; on Windows, the compiler's own process) and the identity fails. On POSIX, the run's output goes to files, which Lake reads once the compiler has exited, so a process that the run leaves behind delays neither the build nor Lake's exit. On Windows, the output goes through pipes, and while a process that the run started holds them, Lake does not exit. A compiler that Lake cannot run or identify makes the lookup a miss, so service mode still needs no C compiler on this machine. A compiler that never answers delays each such build by about 10 seconds. The key of a shared library is made from the bytes of the objects and libraries that it links, so Lake looks it up only when each of its objects, and each of its libraries that the build made, came from such a lookup. A file that the lookup restores keeps the bytes, name and mode that a build outside service mode gives it. Its line has the result `bucket` (`local-cache` when the mapping was already in the Lake cache or the trace was up to date), its trace has no service record, and it has the shared-cache mark when its mapping came from the `LAKE_REMOTE_CACHE` service. A later build of the same inputs on the same tree replays it, with the result `local-cache` and no request. Lake never promotes it: a link on the service that takes such an object takes each of its objects by path, and the compile of an importer takes such a shared library by path, so the importers' input hashes are those of a build outside service mode. When the lookup finds nothing, the file goes to the service as without `LAKE_REMOTE_CACHE`. With `LAKE_REMOTE_CACHE` set, Lake records each C object and shared library that service mode builds, on the service or under the fallback `local`, under the service-mode key mixed with a fixed service marker, and replays and restores it under that key. That key never equals the key of the lookup, so a file that service mode built is never taken as the output of a build outside service mode, and the link of restored objects is recorded as any other. The marker makes Lake build once more each C object and shared library that a service-mode build without `LAKE_REMOTE_CACHE` recorded.

A build outside service mode (`LAKE_REMOTE_EXEC` unset) takes no C object or shared library from a Lake cache entry or a saved trace that carries a service record: such an entry or trace is an output of service mode, which an older Lake could record under the key of a build outside service mode. Lake then restores the file from the `LAKE_REMOTE_CACHE` service's entry, where there is one, and otherwise builds it as usual. An entry or trace with no record restores as before.

These targets stay on this machine, as outside service mode, and write no line to `LAKE_REMOTE_EXEC_LOG`:

* executables (`lean_exe`) and static libraries
* `extern_lib` targets, and other targets with build code of their own
* objects of the LLVM backend (`bc.o`), and the shared libraries that link them
* `leanir`, the separate code generation of a module with `postponeCompile`
* the shared library of a module or a library whose link takes a file that a request cannot carry: an object that is no native artifact of the build (a library's `moreLinkObjs`, an LLVM object), or, on Windows, where the link takes its libraries as arguments, any library
* the shared library of a library whose file has no path in the input root (see below)

A file has a path in the input root of an action when it is below its package's `leanLibDir`, its package's build directory or the Lean sysroot, with no `..` component in the rest of its path below that directory: Lake does not resolve `..`, because a directory symlink can make `a/../b` another directory than `b`. No action on the service can take a file that has no path in the input root. So in a build that uses the service, a module fails with the code `request` when its compile loads such a file: for example a plugin or shared library below no package's `leanLibDir` or build directory and outside the Lean sysroot, or the shared library of a library whose `nativeLibDir` is not below the `leanLibDir` and leaves the build directory or has a `..` component, such as `nativeLibDir = "../lib"` or `nativeLibDir = "lib/../lib"`. To build such a module, turn service mode off, or give the package a `nativeLibDir` below its build directory with no `..` component, or one below its `leanLibDir`. A `.` component of a directory is dropped from the names of its files in the input root: with `nativeLibDir = "./lib"`, the shared library of a library is `native/<key>/lib/<file>` there, where `<key>` is the package's name and its index in the workspace, such as `native.0`.

A request whose names in the input root would be absolute or have a `..` component fails with the code `request`. The names of a module's files there follow the module's name and its package's key, for example `lib/<key>/A/B.olean` for the module `A.B`. So this happens for a module whose name has a `..` component, such as `Dot.«..».B`, and for a package whose name makes one, such as `«p/../../../x»`. The `LEAN_PATH` of every module's request names the `lib/<key>` directory of each package of the workspace, so one package whose key makes a `..` component makes every module of the workspace that goes to the service fail this way, those of the root package too.

After a promotion (see [Inputs of Service Actions](#inputs-of-service-actions)) changes the `.olean` of a module with `postponeCompile`, the next build runs the module's `leanir` step again. If that step writes other files, the modules that import it go to the service again.

### Inputs of Service Actions

No file that this machine compiled is an input of an action on the service, with two exceptions: a shared library that stays on this machine and has a path in the input root (see the list above; no action can take one with no path there), and the files that `leanir` writes. A service action also takes the restored files of a module whose trace has the shared-cache mark (below). The files of a module's imports hold the outputs of the service, and Lake sends each of them by the digest and the executable bit that the import's service record holds for it, not as a local file. Lake takes that record only when it describes the import's current outputs: Lake's own hashes of those files must equal the hashes in the import's trace, which is the test by which Lake decides to rebuild. A record that lacks an output that its module's build requires is no record of the module's job: Lake replays the module, and an importer takes the record from the module's trace and sends each file whose output that record lacks by path. Other bytes copied by hand over an output whose `.hash` file stays do not pass the rebuild test, with the artifact cache on or off: Lake reads an output again where its stat is not the one the module's outputs stamp holds, and other bytes than the trace's make the import compile before Lake takes its record. The exception is a cache entry rewritten in place with its size and modification time kept, which a restore links as it is. An import with the shared-cache mark holds the shared cache's files and has no service record, so each of its files goes by path. A C object or shared library that the native lookup restored (see [Native Code on the Service](#native-code-on-the-service)) also goes by path, and so does each other object of a link that takes one. Lake sends each other plugin and shared library of the workspace by the digest and the executable bit of the service's output, not as a local file.

When the service answers that it lacks the blob of an input that Lake sent by digest, Lake runs the action that made a plugin or shared library once more, past the service's cache, or sends the file of an import by path, and then sends the request once more. With `LAKE_REMOTE_EXEC_LAZY=1`, the file of an import stays by digest: Lake runs the import's own action once more, past the service's cache, which puts the blob back (see [Outputs the service holds](#outputs-the-service-holds)).

A module, C object or shared library that this machine built has no service record. The fallback `local`, an earlier build and a build with service mode off all make such outputs. A module whose outputs came from an archive (`.ltar`) has no record either. Before an action on the service takes such an output as an input, Lake promotes it, unless it is a module whose trace has the shared-cache mark (below) or a C object or shared library that the native lookup restored:

1. Lake promotes the inputs of that output first, by the same rule.
2. Where the package writes the artifact cache, Lake takes the lock of the output's input and looks in the Lake cache again (see [Artifact Cache: One Build per Input](#artifact-cache-one-build-per-input)). If another Lake process promoted the output meanwhile, Lake restores that promotion from the cache, and the promotion ends here.
3. Lake runs the output's own action on the service. The service can answer from its cache when another machine ran the same action.
4. Lake writes the service's files over the local files.
5. For outputs that Lake can reuse, it writes the service's record into the trace and, when the package writes the Lake cache, into the cache entry. Lake then releases the lock.

When the source of a module changed after Lake hashed it, the module's promotion writes nothing after step 2, and the action that needed the module fails with the code `request` and the message `source file was modified during the build`. The next build compiles the current source.

One promotion serves every job of the build that needs the output. A promotion writes no line to `LAKE_REMOTE_EXEC_LOG`, and the end-of-build line does not count it. The promoted target keeps the one line that its job wrote, for example `local` or `local-cache`. A C object or shared library with no record whose trace is up to date goes to the service in its own job instead, when the build uses the service, before the other jobs take its file (see [Native Code on the Service](#native-code-on-the-service)).

A module that Lake restored from the `LAKE_REMOTE_CACHE` service has no service record either, but its trace has the shared-cache mark (see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)), and Lake never promotes it. Each action on the service that takes the module as an input takes the restored files by path: an importer's compile takes its `.olean` and the other outputs that the compile reads, and `CCompile` takes its `.c`. So the service gets no `run` request whose target is the module, and the client's daemon uploads only the inputs that the service's content store lacks. This extends the assumption below to the compile that wrote the cache's entry: it wrote the bytes that the service writes. A module whose compile reads something outside its action, such as an environment variable of the client, can break it. Lake still restores the cache's bytes for such a module, and its importers read them, as in a build outside service mode; the service compiles the module only when the cache has no entry of it that passes the checks.

A module's build request settles up to 16 of its imports at once. Shared imports still have one promotion, and another module can use each promotion as soon as it finishes; it does not wait for the rest of that request's imports. A promotion removes the module's old `.ltar` archive instead of repacking it immediately. A build with `-o` still packs its recorded outputs, and an explicit `:ltar` target or a cache push packs an archive when it needs one.

Each build owns a memo of complete imported-module export summaries, beside its promotion state (`moduleBuildState`). A successful service selection seals a module only after its final cancellation check; a summary enters the memo only when every resolved workspace import is also sealed and closed. Retracing snapshots that memo before reading the build's promoted map, then uses the same promoted map throughout the calculation. A build's successful selections remain fixed, so an earlier closed summary is valid in that later map. Pending, failed and canceled selections stay outside the memo. A new build starts with an empty memo and no promotion state, as a new process does. Reuse does not replace output hashing, record validation, source checks or the fresh native-library trace. The sealed selections and the summaries share the memo's 64 MiB accounting allowance. Once it is exhausted, Lake seals no further selections and keeps no further summaries: it computes them locally without retaining them, which costs memo hits but changes no trace.

`LAKE_RETRACE_VERIFY=true` compares successful retraces and reused export summaries with empty-state recursion from the same promoted snapshot, including trace structure, modification times and artifact paths. A mismatch fails the build. With `-v`, `LAKE_RETRACE_TRACE=true` records current-thread CPU time, snapshot and publication overhead, memo hits and retained-state accounting.

A module with no service record goes to the service when the build uses it and Lake would take the module's outputs from a Lake cache archive or they carry the archive mark (see [The Archive Mark](#the-archive-mark)), even if its tree or cache entry is current; this does not apply to a module that Lake restores from the `LAKE_REMOTE_CACHE` service, nor to a current trace with the shared-cache mark, which Lake replays. Before it sends the module, the decision can keep an earlier compile of it instead (see [Keeping a Module's Earlier Outputs](#keeping-a-modules-earlier-outputs)): a kept module sends no request, its line has the result `kept`, and its outputs carry no service record. Under `--no-build`, and while the build does not use the service, Lake can reuse those outputs as it does in a local build.

A service compile passes `--qtrace`, `--qcontrib`, `--qtimes` and `--qtrace-identity` to Lean, with the compile identity of the module's compile on this machine. The three records are declared outputs of the action at fixed names, and a service compile whose read record is known gets a store entry, as a local compile does.

Lake uses a module with no service record and no archive mark as it is, with the result `local-cache`: it replays an up-to-date trace, or else restores the outputs from a Lake cache entry that is no archive. It promotes the module only when a service action takes it as an input, and never when its trace has the shared-cache mark. This relies on one assumption: a local compile of a module with the same toolchain writes the bytes that the service writes. If a toolchain breaks that assumption for unmarked local outputs that Lake later promotes, the modules that hashed those outputs build once more on the service in the next build; no result is wrong. The assumption does not cover C objects and shared libraries: the service builds them with `LAKE_REMOTE_EXEC_CC`, which can write other bytes than the C compiler of this machine (see the next paragraph).

When the service answers again in the middle of a build, each module, C object and shared library that the build compiled, replayed or linked on this machine while the service did not answer, and that took the hash of an output that a later request promoted, goes to the service in the next build, and `lake build --no-build` exits with code 3 until then. A module takes the hashes of the plugins and shared libraries that it loads, and a shared library takes the hashes of the objects and libraries that it links, so this happens when the promoted output is a C object or a shared library.

Lake promotes under every fallback when the service answers. A promotion that gets no answer from the service has the same effect as an unanswered request of the target that needs it: `local` builds that target on this machine, `wait` waits, and `fail` says `hello` again and, when the service answers, starts the target's action again, which promotes the input again; else `fail` fails the target with the code `UNAVAILABLE` (see [When the Service Does Not Answer](#when-the-service-does-not-answer)). A later request that needs the output promotes it again. Under `--no-build`, Lake sends no `run` request and promotes nothing.

The actions of one commit have the same digests on two machines when these values are the same on both: `LAKE_REMOTE_EXEC_SYSROOT` (without it, the real path of the local sysroot), `LAKE_REMOTE_EXEC_TOOLCHAIN`, `LAKE_REMOTE_EXEC_CC`, `LAKE_REMOTE_EXEC_PATH` and `LAKE_REMOTE_EXEC_TIMEOUT`. An action names its files by their paths in its input root, and it does not use the local C compiler or linker. A shared library that stays on this machine and has a path in the input root (see the list in [Native Code on the Service](#native-code-on-the-service)) is an input of a Lean action by its bytes, so that action has the same digest on two machines only when both build the same bytes.

### The Timeout

`LAKE_REMOTE_EXEC_TIMEOUT` sets the longest time that one action can run on the service, in seconds. Lake reads it only when `LAKE_REMOTE_EXEC` is set. Lake removes white space at both ends of the value. The value must then be a whole number from 1 to 21600, written with the digits 0 to 9 only. An unset or empty value gives the default, 3600. Any other value stops Lake with an error when it reads its environment, before it builds anything.

Each request carries the value, so the value is part of the digest of the action. A value other than 3600 is also part of the trace of each module, and of each C object and shared library of a native action. So a change of the value makes each of them out of date, as a change of its source does. With the default, the traces are the same as outside service mode.

### When the Service Does Not Answer

The service does not answer when its `hello` finds it unreachable, or when a request still answers `UNAVAILABLE` after the daemon's own retries. Then `LAKE_REMOTE_EXEC_FALLBACK` decides what happens to the module. C objects and shared libraries follow the same rules.

| Fallback | What Lake does |
| --- | --- |
| `local` (the default) | Lake builds the module on this machine and publishes nothing. Until the service answers again, each later module also builds here, at once and with no request. |
| `wait` | Lake builds nothing on this machine. It asks the service again after 1, 2, 4 … 30 s. When its first new try fails, and then once a minute, it prints `waiting for the build service at <endpoint> since <time>` (in UTC) on standard error. |
| `fail` | Lake builds nothing on this machine. When a request of a module's action is not answered, Lake waits 1 s and says `hello` again on a bridge of its own, so the requests in flight go on. If the service answers, the action starts again from its first request, so a run whose outputs Lake could not materialize runs again. A module that starts after the service did not answer says that `hello` first. Modules that need a `hello` at the same time share one. Each action has two such attempts: the module fails with the code `UNAVAILABLE` when the `hello` finds the service not answering, or when a request of the second attempt is not answered, with no further `hello`. One attempt can send more than one `run`, for example when the service lost an input (see [Inputs of Service Actions](#inputs-of-service-actions)). The build exits with code 75 when each of its failures is of this kind or a toolchain mismatch (below). |

Under `local`, Lake asks the service again with a `hello` on a bridge of its own: 1 s after the failure, then 2, 4, 8 and 16 s after the answer to the one before, and then every 30 s. A module that is ready to build does not wait for these `hello` requests. When the service answers:

* Each module that starts after the answer goes to the service.
* A module that the fallback built, and that one of these modules imports, is promoted first (see [Inputs of Service Actions](#inputs-of-service-actions)).
* If the service runs another Lean, the later modules build on this machine with the result `toolchain-mismatch`, and Lake stops asking.
* If the service refuses, nothing changes, and Lake asks again.

Lake stops asking when the build ends: it waits at most 1 s for a `hello` still in flight, and then goes on, or exits, without its answer. A compile that failed on the service, and the answers `OOM`, `TIMEOUT` and `DISK_LIMIT`, are the result of the module, not a reason to fall back, also for a run of a module's action that Lake sends again for a lost output. The hash action has its own fetch-and-hash fallback, described in [Outputs the service holds](#outputs-the-service-holds).

### Another Lean on the Service

When Lake and the service report different, nonempty Lean githashes, only `LAKE_REMOTE_EXEC_FALLBACK=local` permits local compilation. Lake warns once with both githashes, and each module, and each C object and shared library of a native action, that it then builds on this machine has the result `toolchain-mismatch`. Under `wait` and `fail`, each of these that needs a build fails with the code `toolchain-mismatch`. The build then exits with code 75 when each of its failures is of this kind or `UNAVAILABLE`. Lake does not retry a confirmed mismatch.

Lake refuses a service that does not verify that its toolchain runs this Lake's Lean. It also refuses the service when `LAKE_REMOTE_EXEC_CLIENT` cannot run or when the daemon refuses the protocol. Once Lake has refused the service, each module, and each C object and shared library of a native action, that needs a build fails with the code `toolchain-unverified`, whatever the fallback, and a build with such a failure exits with code 1. Under `local`, a refusal that only the re-probe finds changes nothing (see [When the Service Does Not Answer](#when-the-service-does-not-answer)).

In these cases Lake still runs the build, so that each module writes its line. A module that is up to date writes `local-cache`, and a module whose import failed writes `import-failed`. Under `--no-build`, each of these targets that needs a build fails with the code `no-build` instead, and Lake exits with code 3. Lake prints the message of the service once. When `lake build` finds the refusal at its start, or the mismatch under `wait` or `fail`, it exits with code 1 or 75 also when no module needed a build. A mismatch under `local` only warns.

### The Log

With `LAKE_REMOTE_EXEC_LOG` set, Lake appends one line for each module, and for each C object and shared library of a native action. Lake also writes a line when a job fails. Jobs usually write when they end. With lazy outputs and local fallback, Lake can hold a module's line until the build ends, so it can report a later local compile without writing a second line. Each line is one JSON object with all of the fields below. A field with no value is `null`. Concurrent writes do not mix.

| Field | Value |
| --- | --- |
| `kind` | `lean`, `c` or `shared` |
| `target` | For `lean`, the module name, for example `Foo.Bar`. For `c`, `<module>:c.o.export` or `<module>:c.o.noexport`. For `shared`, `<module>:dynlib` or `<package>/<library>:shared`. |
| `result` | One of the results below |
| `action` | The digest of the service action that produced the outputs, which may be for an older input on a `local-cache` or `stamp` row |
| `outputs` | The digest of each output, by its extension: `olean`, `olean.server`, `olean.private`, `ilean`, `ir.sig`, `ir`, `c` and `bc` for `lean` (also `qtrace`, `qcontrib` and `qtimes` for a service compile), `o` for `c`, and `so` for `shared` |
| `exitCode` | The exit code of the action, or `0` for a local build that succeeded |
| `terminationSignal` | The signal that ended the action, as the service sends it, for example `KILL` |
| `stdoutDigest`, `stderrDigest` | The digest of the standard output and of the standard error of the action. An empty stream has no digest. |
| `code` | For the result `error` only: the cause (below) |
| `limits` | The use of the sandbox's limits, as the service sends it: `oomKills`, `writtenBytes` and `diskLimitExceeded` |
| `wallMs` | The milliseconds from the start of the job's work to the line |
| `startMs` | The start of the job's work, in milliseconds since the Unix epoch |

| Result | Meaning |
| --- | --- |
| `executed` | The service ran the action for this build. A compile that failed there has an `exitCode` other than 0. |
| `cached` | The cache of the service gave the result of the same action. `exitCode` is as for `executed`. |
| `oom` | The service answered `OOM`, or the `limits` of a run result say that the sandbox killed a process for its memory. |
| `disk-limit` | The service answered `DISK_LIMIT`, or the `limits` of a run result say that the action filled its disk. |
| `timeout` | The service answered `TIMEOUT`: the action ran longer than `LAKE_REMOTE_EXEC_TIMEOUT`. |
| `local-cache` | Lake took outputs that no run on the service and no compile made in this build: from an up-to-date trace, the Lake cache or an archive. With `LAKE_REMOTE_CACHE` set, a mapping that is already in the Lake cache can download its artifacts from that service (see `bucket`). Under `local`, this result can follow a request that the service did not answer. `action` and `outputs` give the service's record of the outputs, which may be the record of the compile of an older input, or `null` when Lake holds no record of them: a local build made them, they came from an archive, which keeps no record, or Lake restored them from the `LAKE_REMOTE_CACHE` service. In a build that uses the service, a module with no record goes to the service instead when Lake would take its outputs from an archive in the Lake cache or they carry the archive mark (see [Inputs of Service Actions](#inputs-of-service-actions)). |
| `stamp` | The outputs stamp found the module's outputs up to date. Lake checks it before any other check of service mode (see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)). `action` and `outputs` are as for `local-cache`, and `exitCode` is `null`. |
| `kept` | The decision kept an earlier compile's outputs from the store (see [Keeping a Module's Earlier Outputs](#keeping-a-modules-earlier-outputs)), in service mode or in the fallback's local build. `action` and `outputs` are `null`, and `exitCode` is `null`. |
| `local` | The fallback built the target on this machine. `exitCode` is `0`, or `null` when that build failed. |
| `toolchain-mismatch` | The fallback built the target on this machine, and the service runs another Lean. `exitCode` is as for `local`. |
| `bucket` | Lake read the mapping of the module, C object or shared library from the `LAKE_REMOTE_CACHE` service and restored it, before it asked the service (see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode) and [Native Code on the Service](#native-code-on-the-service)) or under the fallback. A mapping that was already in the Lake cache gives `local-cache`, also when Lake downloads its artifacts from that service. |
| `import-failed` | The job of a direct import of the module failed. Besides `kind`, `target` and `result`, the line sets only `wallMs` and `startMs`; every other field is `null`. |
| `error` | The job failed for the cause in `code`. |

When the `limits` of a run result say both, the result is `oom`. A run result with `limits` still succeeds or fails by its exit code: an action that exits with 0 gives its outputs. An `OOM`, `DISK_LIMIT` or `TIMEOUT` answer takes its result from its code alone, keeps the `limits` that it carries, and fails the target with `exitCode` `null`. The lines `local`, `toolchain-mismatch` and `bucket` have `null` for `action` and `outputs`. An `error` line with the code `undeclared-output`, `materialize` or `source-changed` that follows a run on the service keeps the other fields of that run, but `undeclared-output` has `null` for `outputs`.

The `code` of an `error` line is the code of the service as it sent it (for example `INTERNAL`, `NOT_FOUND`, `INVALID`, `PERMISSION_DENIED`, `UNAUTHENTICATED`, or any other text), or one of these codes:

| Code | Cause |
| --- | --- |
| `UNAVAILABLE` | The service did not answer, and the fallback is `fail`. |
| `toolchain-mismatch` | The service runs another Lean, and the fallback is `wait` or `fail`. |
| `toolchain-unverified` | The service is refused. |
| `undeclared-output` | The service gave an output that the target does not have: for `lean`, a file that is none of the module's outputs (see `outputs` above); for `c` and `shared`, any file but the action's one output. |
| `materialize` | Lake could not write the outputs or the trace into the build directory, could not hash the outputs there, or could not replay or restore them. It is also the code of a module whose fetch of an import's held outputs that its compile reads failed, also when the service did not answer under `fail`. A successful service compile is also an error if an output in the build directory did not have the service's bytes when Lake saved it and Lake could not fetch it again (an integrity error, see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)). For `c` and `shared`, Lake could not save the service's output to the Lake cache (see the same section). |
| `malformed-result` | Lake could not read the result of the `run` request. |
| `request` | Lake could not make the request, for example for a plugin or shared library with no path in the input root, or for a name in the input root that would be absolute or have a `..` component, which a module's or a package's name can make (see [Native Code on the Service](#native-code-on-the-service)), or the promotion of an input failed. |
| `setup` | The setup of the module failed for a cause other than an import: its header, its source, a `needs` target, or a native dependency. |
| `no-build` | The target needs a build, and `--no-build` is set. |
| `canceled` | `--fail-fast` stopped the job. |
| `source-changed` | The source of the module changed during the build. |

These write no line:

* a bad `LAKE_REMOTE_EXEC_TIMEOUT`, which stops Lake before the build
* the file that `lake lean` runs, because it is not a module of the build (its imports write their lines)
* a C object or shared library whose input failed (the job of that input reports the cause: in its line when it writes one, else in its log)
* the targets that stay on this machine (see [Native Code on the Service](#native-code-on-the-service))
* the promotion of an input (the promoted target keeps its one line)
* a run of a module's action that Lake sends again for a lost output from a job other than the module's own (the module keeps its one line; when the module's own job sends it, that line has the run's result)

At the end of the build, unless `-q` (`--quiet`) is set, Lake prints the retry count before the completion or failure report:

```
lake: retries: <r>
```

After that report, Lake prints the summary, two lines:

```
lake: remote: <state>; <c> cached (<m> from manifest), <e> executed, <l> local; other actions: <c> cached, <e> executed, <l> local
lake: usage: <e> executed, <c> cached, <l> local, <k> kept
```

The first counts are for Lean modules. `<m>` is always 0: it stays only to keep the line's format. The other actions are the C objects and shared libraries of native actions. `cached` and `executed` count, once, each target whose action the service answered, from its cache or by running it for this build: a compile that failed there, an `OOM`, `TIMEOUT` or `DISK_LIMIT` answer (as `executed`), and a run whose outputs Lake could not write are included, and so is each run of a module's action that Lake sends again past the service's action cache for a lost output, each time Lake sends it. They do not count another error answer of the service, a run whose output Lake rejected (`undeclared-output`), the run of a promotion, or a run whose outputs the service did not deliver because it stopped answering, when the fallback's build (`local`) or a later run of the same action (`wait`, and `fail` when the action starts again) replaces it: that build or run counts instead. Under `fail`, such a run counts when its undelivered outputs fail the target. `local` counts each target that the fallback built successfully on this machine; in lazy mode, a module whose service run was counted, by its own job or as a run that another job sent again for a lost output, and that the fallback then compiles for an importer that needs one of its held files, counts in both. Lake does not count `local-cache` and `bucket` lines. `<state>` is `ok` (the service is in use), `unreachable`, `off: <reason>` (the service is refused or runs another Lean) or `idle` (the process made no decision on the service). `lake build` decides at its start, so it never ends `idle`. Another command that runs a build, such as `lake lean` or `lake setup-file`, ends `idle` when its only requests were a module job's own fetches of held outputs, hash actions or a lost output's action sent again.

`lake: retries: <r>` counts job restarts of build-service actions after an unavailable-service attempt, for Lean modules and other actions together. One job starting its action three times counts 2. Under `local` the job restarts after a probe found the service again; under `wait` once the service answered again; and under `fail` after the new `hello` found the service (see [When the Service Does Not Answer](#when-the-service-does-not-answer)).

This is not a count of individual requests sent again. Promotions and lost-input recovery (`runRetryingLost`, `rerunLostBlob`) within one attempt do not count as job restarts. A `hello` that only asks whether the service answers does not count either. An attempt after which the job fails or builds on this machine without restarting its service action adds nothing. A build with no job restart prints `lake: retries: 0`.

The retry line precedes the completion or failure report, so it adds no line between that report and the `lake: remote:` line. A program that needs the count reads the `lake: retries:` line from Lake's own output; wrappers can discard it. With `-q`, Lake prints none of these lines, and a missing retry line leaves the count unknown, not 0.

The second line repeats the Lean module counts and adds the number of `kept` module jobs. The first line's format is unchanged.

### Local Cache in Build-Service Mode

With `LAKE_REMOTE_EXEC` set, Lake restores matching outputs from its local artifact cache before it sends a module to the build service. This includes read-only caches. A local restore sends no build request. Its line in `LAKE_REMOTE_EXEC_LOG` has the result `local-cache`, and the end-of-build line does not count it. In a build that uses the service, Lake restores no outputs that [Inputs of Service Actions](#inputs-of-service-actions) sends to the service instead: no archive, and no outputs with the archive mark and no record. A checked entry of the `LAKE_REMOTE_CACHE` service, and a trace with the shared-cache mark, are the exceptions (below).

If the package writes the artifact cache and restores every artifact (`LAKE_ARTIFACT_CACHE`, `LAKE_RESTORE_ARTIFACTS` or the package's settings), Lake first checks the outputs stamp of a module whose trace is current and that it would send to no service: the module has the service's record, or the archive mark does not ask for one, or the build does not use the service. If the module's outputs are those that a build found to be the Lake cache's entries, and they are unchanged since, Lake takes them as they are. The stamp is in the package's `.lake/build/outputs.stamps`. In service mode it also records each output's `.hash` file, which must hold the hash that the trace gives, so the module's importers get the hashes that a replay gives them. The module's line has the result `stamp`, which the end-of-build line does not count. Lake records the stamp after it replays an up-to-date module, and after the service builds a module or answers from its cache. Before it records the stamp in service mode, Lake makes each output that is not the cache's entry a hard link to that entry when both hold the same bytes, as a restore does.

With `LAKE_REMOTE_CACHE` set, a current trace with no service record and no shared-cache mark, the archive mark included, costs one shared mapping read per service-mode build until a checked restore marks it, and so does a Lake cache entry with no service record and neither mark that a build takes instead of the shared entry. This includes outputs of a local fallback compile, even when no importer needs them on the service, and a trace with both marks, which counts as one with the archive mark. A miss leaves their replay and promotion as before; under the fallback `local`, the fallback's own lookup can read the mapping again, as a build outside service mode does. A trace that already has the shared-cache mark or a service record does not need this lookup. The outputs stamp cannot establish shared-cache provenance.

If the package writes the artifact cache, Lake also saves successful service outputs there, with the service's record of the outputs. When a service action's outputs arrive in the build directory, Lake reads each once, checks its bytes against the digest that the service's answer gives, and takes its hash from those bytes. As Lake saves each output that is in the build directory, it checks the output against that hash. It hashes and saves the file that had the output's name when the save started, so a file that another process puts under that name during the save does not reach the cache. It takes that file in one of two ways. For the outputs of the job's own service action (a module's, a C object's or a shared library's), it renames the file to a private name for the save and then links it back: the job's dependents wait for the save, so no other Lake job looks for the file then, but a reader outside Lake that polls the build directory during the build can find the path missing for a few microseconds. For outputs that another Lake job can read during the save (those of a promotion, the outputs that Lake keeps or replays for a module, a replayed C object or shared library, and in lazy mode an output that a later read fetches), it hard-links the file to a private name instead, so the path is never missing, and after the save it checks that the path still names that file or a file with the same bytes. Neither way stops a write into the saved file itself: the file in the build directory and its cache entry are the same file, so a write into it through a handle opened before the save, or through its path after Lake read it, changes both. An output that does not have the service's bytes, or that another file replaced during the save (any other file after a rename, one with other bytes after a hard link), is never saved: Lake tries to move it into the cache's `quarantine` directory, or else to remove it, and its warning says what happened, a failure included; then it fetches the output again from the service by its digest, checks it, writes it into the build directory and saves it. A cleanup that fails never lets the job succeed with the rejected bytes: a module output that the save rejected and that is still at its path fails the module at once, and any other rejected output is checked again after its fetch. If the fetch fails, or the second check or save rejects the output too, the module, or the job of the C object or shared library, fails with an integrity error, after Lake tries to take the file at that output's path out of the build directory. This cleanup acts on the output's path, so it takes for granted that no other process writes the build directory meanwhile: a file that another process put there after the check would be taken out instead. A replayed C object or shared library whose bytes no longer have the hash its trace records is discarded the same way and built again. In lazy mode, a fetched output that does not match fails the command. If artifact insertion is skipped, Lake keeps the build outputs without writing an input-to-output mapping. When Lake cannot write the service outputs of a module there, in its job or in its promotion, it warns and keeps the build outputs, unless the save reported a mismatch before it failed: Lake then fetches that output again, or fails, as for any mismatch. For a C object or shared library, that error fails its job with the code `materialize`, and in its promotion it fails the job that needed the file, with the code `request`.

Lake keeps the service's record in the `remote` field of the trace and local cache mapping. The record holds the action digest and the digest and executable bit of each output. A keep's outputs carry no record.

Without `LAKE_REMOTE_CACHE`, Lake reads no shared cache service before it sends a module to the service: a retained cache mapping that names one does not download its artifacts. With `LAKE_REMOTE_CACHE` set, Lake also looks for the module in that service before it sends the module to the build service, under the module's input hash and with the checks of a build outside service mode: the mapping's input hash, module name and source hash, and the SHA-256 and the Lake hash of each file that it downloads. A module whose entry passes these checks is restored with the result `bucket`, and the service gets no request for it, also in a build that uses the service. A module that the shared cache does not hold, or whose entry fails a check, goes to the service as without `LAKE_REMOTE_CACHE`. The fallback `local` reads the `LAKE_REMOTE_CACHE` service as a build outside service mode does, also with the result `bucket`. A `LAKE_REMOTE_EXEC_TIMEOUT` other than the default is part of each input hash (see [The Timeout](#the-timeout)), so the restore then finds only entries that builds with the same value wrote. Lake looks up a C object or shared library of a native action in that service under the key of a build outside service mode (see [Native Code on the Service](#native-code-on-the-service)). The targets that stay on this machine read it as outside service mode.

In service mode, each restore from the `LAKE_REMOTE_CACHE` service, the fallback's too, writes the module's trace with the field `"fromRemoteCache": true`, the shared-cache mark, in place of the archive mark (see [The Archive Mark](#the-archive-mark)), and with no service record. A later build of the same inputs on the same tree replays that trace, as a build outside service mode does, with the result `local-cache` and no request. An action on the service takes such a module by path, with no promotion (see [Inputs of Service Actions](#inputs-of-service-actions)). Only a trace whose entry the build read from the `LAKE_REMOTE_CACHE` service and checked gets the mark: that service holds only compiles of each entry's own input, while a Lake cache entry can hold outputs that the decision kept for another input. So the Lake cache entry that such a restore writes has neither mark, and a later service-mode build that finds it checks the shared entry first (below). A restore outside service mode that downloads a mapping's files from that service also marks the trace, since it read and checked the entry; one that unpacks an archive writes no mark. When the inputs of a module with the mark change, Lake looks the module up again under its new input hash.

When replay and cache restore cannot supply a current output, the decision runs before Lake sends the action, also when the service is unavailable, but not under `--no-build` (see [Keeping a Module's Earlier Outputs](#keeping-a-modules-earlier-outputs)). A module that the decision kept sends no request. When the fallback `local` builds the module on this machine, the decision runs again there.

### The Archive Mark

An `.ltar` archive does not keep the service's record. So a module that Lake restores from an archive has `null` for `action` and `outputs` in its line. With `LAKE_REMOTE_EXEC` set, whether or not the service answers, an unpack adds the one field `"fromArchive": true`, the archive mark, to the trace file that the archive holds. An unpack of an entry that the build read from the `LAKE_REMOTE_CACHE` service and checked adds the shared-cache mark `"fromRemoteCache": true` instead (see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)). With `LAKE_REMOTE_EXEC` unset, an unpack writes no mark: the trace file stays as leantar wrote it, except that Lake removes a shared-cache mark from it. Lake packs an `.ltar` archive with neither mark, but leantar's unpack writes every field of the trace that an archive holds, so an archive packed outside Lake could bring one. When the outputs that Lake unpacks before it sends a module to the build service do not have the hashes that the archive's trace gives, Lake removes them and that trace, and goes on as if the cache had no entry for the module. `lake pack` and `lake upload` archive the build directory with each trace as it is, a shared-cache mark included; `lake unpack`, and the download of a package's build archive from Reservoir or a GitHub release, remove that mark from each trace that the archive holds, with `LAKE_REMOTE_EXEC` set or unset.

The unpacked trace receives the commit for the archive it restores. A checked cache mapping gives it a restore commit, while a local build-directory archive takes its commit from the sidecar (see [The Build's Commit](#the-builds-commit)).

These writers copy the archive mark, with `LAKE_REMOTE_EXEC` set or unset: the Lake cache entry that an unpack writes, the trace file that a restore of a marked entry writes, and each Lake cache entry that Lake writes from the module's trace file. So outputs that an unpack in service mode gave the archive mark keep it through any number of restores and replays. No writer copies the shared-cache mark into another trace or a Lake cache entry: it stays only on the trace that the restore wrote, through its replays. The archive of `lake pack` and `lake upload` keeps it, and an unpack of that archive removes it (above). A compile, a promotion and a keep write a trace with neither mark.

In a build that uses the service, a module with no service record goes to the service when Lake would take its outputs from an archive in the Lake cache, or from a trace or Lake cache entry with the archive mark, unless the decision keeps an earlier compile of it (see [Keeping a Module's Earlier Outputs](#keeping-a-modules-earlier-outputs)). With `LAKE_REMOTE_CACHE` set, Lake first restores such a module from the shared cache's entry of its input where that entry passes the checks; an archive that the build read from the `LAKE_REMOTE_CACHE` service and checked is no such module (see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)). Its line has the result of that run. The service's cache answers when the service ran the same action before and still keeps its entry, whatever packed the archive; when that entry is gone, the module gets `executed`. Under `--no-build`, and while the build does not use the service, Lake unpacks archives from the Lake cache and uses marked outputs as they are, with the result `local-cache`.

Outputs with no mark, such as those that an unpack with `LAKE_REMOTE_EXEC` unset left, follow the rules of other outputs with no service record (see [Inputs of Service Actions](#inputs-of-service-actions)): Lake replays or restores them as `local-cache` with `null`, as it does a tree that an earlier release wrote, and promotes them when an action of an importer needs them.

Outputs with no shared-cache mark, such as those that an unpack with `LAKE_REMOTE_EXEC` unset left, those with the archive mark, outputs that the decision kept, or the Lake cache entry that a restore from the `LAKE_REMOTE_CACHE` service writes, are not evidence of a checked shared restore. So a service-mode build with `LAKE_REMOTE_CACHE` set first checks the shared entry, with the checks of a build outside service mode, for a current trace with no service record and no shared-cache mark, and for a Lake cache entry with no service record and neither mark. A successful restore writes the shared-cache mark, so an importer takes its files by path without promotion. A missing or invalid shared entry leaves the ordinary replay and promotion rules in place: outputs with neither mark are promoted only when an action needs them; with the archive mark, a build that uses the service sends recordless outputs to the service, unless the decision keeps an earlier compile of the module. Without `LAKE_REMOTE_CACHE`, ordinary replay and local-cache restore send no shared request.

## Building and Running Lake from the Source

If you already have a Lean installation with `lake` packaged with it, you can build a new `lake` by just running `lake build`.

Otherwise, there is a pre-packaged `build.sh` shell script that can be used to build Lake. It passes it arguments down to a `make` command. So, if you have more than one core, you will probably want to use a `-jX` option to specify how many build tasks you want it to run in parallel. For example:

```shell
$ ./build.sh -j4
```

After building, the `lake` binary will be located at `.lake/build/bin/lake` and the library's `.olean` files will be located in `.lake/build/lib`.

### Building with Nix Flakes

Lake is built as part of the main Lean 4 flake at the repository root.

### Augmenting Lake's Search Path

The `lake` executable needs to know where to find the Lean library files (e.g., `.olean`, `.ilean`) for the modules used in the package configuration file (and their source files for go-to-definition support in the editor). Lake will intelligently setup an initial search path based on the location of its own executable and `lean`.

Specifically, if Lake is co-located with `lean` (i.e., there is `lean` executable in the same directory as itself), it will assume it was installed with Lean and that both Lean and Lake are located under their shared sysroot. In particular, their binaries are located in `<sysroot>/bin`, their Lean libraries in `<sysroot>/lib/lean`, Lean's source files in `<sysroot>/src/lean`, and Lake's source files in `<sysroot>/src/lean/lake`. Otherwise, it will run `lean --print-prefix` to find Lean's sysroot and assume that Lean's files are located as aforementioned, but that `lake` is at `<lake-home>/.lake/build/bin/lake` with its Lean libraries at `<lake-home>/.lake/build/lib` and its sources directly in `<lake-home>`.

This search path can be augmented by including other directories of Lean libraries in the `LEAN_PATH` environment variable (and their sources in `LEAN_SRC_PATH`). This can allow the user to correct Lake's search when the files for Lean (or Lake itself) are in non-standard locations. However, such directories will *not* take precedence over the initial search path. This is important during development, as this prevents the Lake version used to build Lake from using the Lake version being built's Lean libraries (instead of its own) to elaborate Lake's `lakefile.lean` (which can lead to all kinds of errors).
