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
* [What a Compile Is Given](#what-a-compile-is-given)
* [Writing and Running Scripts](#writing-and-running-scripts)
* [Build-Service Mode](#build-service-mode)
  + [Native Code on the Service](#native-code-on-the-service)
  + [Inputs of Service Actions](#inputs-of-service-actions)
  + [Outputs the Service Holds](#outputs-the-service-holds)
  + [Promoting Local Outputs](#promoting-local-outputs)
  + [The Timeout](#the-timeout)
  + [When the Service Does Not Answer](#when-the-service-does-not-answer)
  + [Another Lean on the Service](#another-lean-on-the-service)
  + [The Log](#the-log)
  + [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)
  + [The Archive Mark](#the-archive-mark)
  + [Testing the Reclient Route](#testing-the-reclient-route)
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

## What a Compile Is Given

A module's trace, the key of its outputs in its trace file and in the caches, covers everything its compile is given, since code that runs at compile time can read all of it, and a compile whose key misses an input would be kept or restored where a fresh compile gives other outputs. Lake runs `lean` on a module with:

* its arguments: the library's and package's `moreLeanArgs` and `weakLeanArgs`, and its options (`leanOptions`), all part of the trace;
* its source by the path relative to its package's directory with a leading `./` (e.g., `./src/Foo/Bar.lean`), which is part of the trace: the path is `Core.Context.fileName`. The leading dot lets compile-time code derive the package directory by taking parents of the file name. Unlike stock Lake's absolute name, this name has `isAbsolute = false` and is relative to the package's directory, not an arbitrary working directory. The build service gets the source by the same path (see [Build-Service Mode](#build-service-mode));
* the package's directory as its working directory;
* an environment of `LEAN_PATH`, `PATH` and the variables that `LAKE_LEAN_ENV` names, and of nothing else of Lake's environment. `PATH` is the directory of the toolchain's `lean` followed by `/usr/local/bin:/usr/bin:/bin` (so that compile-time code that runs `lean`, e.g., `Lean.findSysroot`, runs the compiling toolchain's), unless `LAKE_LEAN_ENV` names `PATH`. `LAKE_LEAN_ENV` is a list of variable names separated by commas; each variable it names that is set goes to every compile with its value, and the names and values are part of the trace of every module (e.g., `LAKE_LEAN_ENV=MY_LOG MY_LOG=/tmp/log lake build` gives each compile `MY_LOG` and rebuilds each module whose last compile had another value, or none). The build service gets `LEAN_PATH` and the variables of `LAKE_LEAN_ENV`. `LAKE_LEAN_ENV` may not name `LEAN_PATH`. `leanir` runs with `LEAN_PATH` alone. On Windows, where a process needs variables of the system's own, `lean` and `leanir` inherit Lake's environment.

The library that builds a module (the last one declared whose `roots` or `globs` take it) decides its arguments, options and source directory, so a change of library changes the trace too. The absolute path of the workspace is not part of the trace, so outputs move with the workspace and are shared through the caches between workspaces in other directories; compile-time code that reads the working directory or the absolute paths of files can tell such workspaces apart.

Native actions follow the same rule. A C compile, `ar`, a link and the probe of the C compiler's identity run with `PATH` set to `/usr/local/bin:/usr/bin:/bin` and the variables that `LAKE_CC_ENV` names (a list of names separated by commas, as `LAKE_LEAN_ENV` is), and nothing else of Lake's environment; `LAKE_CC_ENV` may name `PATH` to replace the default. The names and values of those variables, and every argument of the action, weak ones included, are part of the trace of each object file, static library, shared library and executable. A bare compiler name (e.g., `LEAN_CC=cc`) is still looked up on Lake's own `PATH`, and the compiler's identity is part of the trace. On Windows, native actions inherit Lake's environment. On the build service, a native action runs with the service's own fixed environment (`LAKE_REMOTE_EXEC_PATH`).

### Files a Compile Reads

Compile-time code can observe the file system beyond what Lake hands the compile (e.g., `include_str`, `IO.FS.readFile`, `System.FilePath.pathExists`, a directory listing, a program it runs), and the header can resolve an import through `LEAN_PATH` to a file Lake does not build. As a C compiler writes a dependency file (`-MD`), `lean --reads=file` writes each observation that code in the compile makes through the runtime's file primitives, one entry per spelling, operation, and device and inode of the object it reached: the operation (`open`, `exists`, `metadata`, `lstat`, `realpath`, `samefile`, `readdir`, `exec`, `mmap`, `digest`, `stamp`, `statfs`, `dlopen`, `create`, `mktemp`, `remove`, `rmdir`, `rename`, `link`), whether the header's import or compile-time code made it, the object's state, whether the compile allocated the object, and, for the reads through a handle, a digest of the bytes they handed back. Lean's search for a module's package on the search path is not recorded.

Lake keys a compile only when its key determines every observation the compile made (`Lake.ModuleReads`):

* Keyed: an `open`, `mmap`, `digest`, `dlopen` or `exec` of a file whose bytes the key holds, and an `exists` of one: the handed setup, plugins and dynlibs, the `input_file`s that the library `needs` (the key holds their raw bytes, also for a file hashed as text), and the artifacts of the imports Lake builds (with the usage cutoff on, only the header's load of them: the key holds each import's usage, not its bytes). An existence check, `open`, `mmap`, `digest`, `dlopen` or `exec` under the toolchain, which the key holds by its identity: the record (format version 6) leaves out all of these but `digest` and names the directories it left them out under (`filtered`), so Lake gives no key to a record that left them out under a directory that is not the toolchain Lake runs by its real path (a wrapped `lean`, a toolchain of links whose `bin/lean` runs the real one, keeps its key when its record left them out under the library directory only). A `metadata`, `realPath` or listing under the toolchain stays in the record and gives no key: a toolchain install's modification times, real paths and listings differ between machines with the same toolchain. On the build service the record also leaves out the header's loads of the import artifacts the request hands (`lean --reads-handed`, which Lake passes there; `handed` in `filtered`): the action's input digests hold their bytes, and Lake keys such a load by its name. A local record keeps them, since Lake checks each against the object it hashed, and one that says it left them out gets no key. A listing of exactly an `input_dir` that the library `needs` is keyed when it returned the names of every entry of the directory (not only the files its filter takes), which Lake lists before the compile and puts in the key. An open of an import artifact keys the compile only if it reached the object Lake took the artifact's hash from (its device and inode); an open of a raw file, only if it reached the object at that name after the compile, whose bytes Lake hashes again and compares with the bytes the compile's reads handed back.
* Scratch: an observation of an object the compile allocated in its stage directory (which Lake creates new and empty for each compile), at a random name (`IO.FS.createTempFile`, `withTempFile`, `createTempDir`), or at a fixed name inside such a directory; a failed lookup in such a directory; a listing of one that holds exactly the names the compile created there.
* Anything else leaves the module with no key: a read of an undeclared file, a `metadata`, `realPath` or `symlinkMetadata` of any file, a listing of any other directory, a create at a fixed name in a directory that existed before, whose success observed the name's absence (e.g., the first build of a module with `moreLeanArgs = ["--incr-save=B.snap"]`, whose compile creates `B.snap.deps` in the package's directory; a write to a file that exists observes nothing of it), a file under `/tmp` that the compile did not create, a removal, rename or hard link of a name that the compile did not create (`IO.FS.removeFile`, `removeDir`, `rename`, `hardLink`: whether each succeeds observes what is at the name), an import the header resolved from a directory Lake does not build, or reads through a handle that wrote, rewound or truncated it. An operation that this rule does not know gives no key too. Lake warns, naming the first such observation, and the module compiles on every build: its outputs get no trace a build matches, no usage key, no cache entry and no usage-index entry, and an older key or cache entry of the module is not replayed. To key a file that compile-time code reads, declare it in the library's `needs` (an `input_file` target).

`IO.FS.readFile`, `readBinFile`, `lines`, `withFile` and `include_str` observe only the open of the file they read. Some library helpers observe more than the bytes they return, and leave a module that calls them with no key: `System.FilePath.walkDir`, `IO.FS.realPath`, `IO.appDir` (and so `Lean.getBuildDir` and `Lean.getSrcSearchPath`), `IO.FS.createDirAll` and `IO.FS.removeDirAll` outside a scratch directory, `Lean.forEachModuleInDir` and `Lean.SearchPath.findAllWithExt`.

With the usage cutoff on, a compile-time read of an import's artifact (e.g., `readModuleData` or `IO.FS.readBinFile` of an import's `.olean`) leaves the module with no key, since the key holds the import's usage and not its bytes; the header's load of the artifacts stays keyed. With the cutoff off, the key holds the artifacts' bytes, and such a read is keyed.

With the paired compiler, Lake passes `--reads=reads.json` on service compiles and declares the record as an
action output. Lake classifies it by the same rule as a local record (`ModuleReads.ofServiceRecord`): the action's
input digests key its setup, `needs` files and import artifacts under the rules above, and declared outputs are
scratch. Any other observation leaves the module with no key. A missing, unreadable or unsupported record cannot
justify a keep or a Lake cache entry. The service can still answer the next request from its action cache.

Every compile writes its verdict, `<module>.reads.json` in the module's build directory (whether its key covers its observations, and the first observation that it does not), which is an output of the module like the others: Lake caches and restores it with them, carries it in the module's archive (`.ltar`), and the module's trace records its hash. A module that has outputs (a trace) and no verdict compiles, as one whose verdict cannot be read or is of another version does.

Stated trusts: Lake publishes artifacts only by a rename under the build lock, never in place, so an object with the device and inode whose hash Lake took holds the bytes it hashed; the toolchain's files are immutable for its identity; a cache entry holds the bytes its name records. Builds that write a package's build directory without its workspace build lock (`LAKE_NO_BUILD_LOCK`, or another workspace that builds the package by path, holding only its own lock) are outside the design, e.g., a `.hash` file such a build writes after a newer artifact was published. Not recorded: a raw system call (e.g., in a precompiled extern), the reads of a program that the compile runs past the program's own file, descriptors the compile inherits, and what a plugin does before the record starts. The reuse of an inode within a scratch directory is not detected. A compile on the build service runs in an input root that holds only the handed inputs, and its reads are not recorded (the service returns no read record yet): its outputs carry the marker of a compile whose reads were not recorded (`"known":false, "recorded":false`), never a known empty record. The module's key with the marker is stable, so an exact replay with every input unchanged stays up to date, but nothing keeps or restores a module whose record is not known across a changed input: not the usage cutoff, not the kept-module checker, not the usage index. A Lake cache entry's key covers every input, so a hit is an exact replay: in service mode, a tree that has no record of a module also looks up the key of a service compile of its inputs, the same service action that another tree's build ran. A tree outside service mode never computes that key, and restores no entry for a module whose record is not known, so it never receives the outputs of a compile whose reads were not recorded. Until the service returns a read record, a tree outside service mode therefore compiles each module that another tree built on the service, also when the Lake cache or a `lake build -o` archive holds the service's outputs of the same inputs. A tree in service mode restores another tree's service outputs from the Lake cache with no request; a `lake build -o` archive of them keeps no service record, so the module goes to the service, whose action cache answers it, and nothing compiles. A lost record (unreadable, or missing beside a trace) keys the module with a value no other build has, so it compiles until a compile writes a record. On Windows, `lean` inherits Lake's environment (Lake builds machcsl only on Linux).

*Changed contract.* A file that compile-time code reads without a declaration (e.g., `include_str` of a file that no `needs` names) was not traced, so changing it left the module up to date; Lake's own test `inputFile` checked that. Such a read now leaves the module with no key: it compiles on every build, with a warning that names the file. Declaring the file with `needs` keys it, and lets trees that have not built the module find its outputs in the caches.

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

Set `LAKE_REMOTE_EXEC` to send Lean module compiles to a Remote Execution API service. Lake starts
one `reproxy` for the build, sends actions through `rewrapper` with no local fallback, and stops the
proxy when the command ends. It verifies the worker's Lean revision before accepting its outputs.
The dependency scanner uses the proxy's private temporary directory, even if the calling shell
sets `GOMA_TMP_DIR`. The directory is local to the client and does not affect the action key.
The reclient subprocesses do not hold the workspace build lock: only Lake publishes the outputs
they return, so an interrupted command does not leave its checkout locked by a service subprocess.

Lake selects the worker pool before the compile, using the project's list of large-memory modules
if configured. It reports a killed compiler's exit code and diagnostics without retrying on a
different pool.

| Variable | Value |
| --- | --- |
| `LAKE_REMOTE_EXEC` | Service endpoint, `grpc://host:port` or `grpcs://host:port`. An unset value leaves the build local. |
| `LAKE_REMOTE_EXEC_TOOLCHAIN` | Required `sha256:<hex>` worker toolchain property. |
| `LAKE_REMOTE_EXEC_SYSROOT` | Lean sysroot on the worker. Defaults to the resolved local sysroot path. |
| `LAKE_REMOTE_EXEC_INSTANCE` | Remote service instance. Defaults to `lean`. |
| `LAKE_REMOTE_EXEC_RECLIENT_DIR` | Directory containing `bootstrap`, `reproxy`, `rewrapper` and `remotetool`. Defaults to `/usr/local/lib/reclient`. The wrapper must support `--virtual_inputs_list_paths`. |
| `LAKE_REMOTE_EXEC_CREDENTIALS_HELPER` | Executable that supplies the service's identity token for TLS connections. |
| `LAKE_REMOTE_EXEC_CA_CERT` | Optional PEM file containing the service's TLS certificate authority. |
| `LAKE_REMOTE_EXEC_LAUNCHER` | Shared `lean_messages.py` file. Defaults to that file in the reclient directory. |
| `LAKE_REMOTE_EXEC_LARGE_MODULES` | Project file with one module name per line. Listed modules request the large-memory pool; all others request the standard pool. |
| `LAKE_REMOTE_EXEC_TIMEOUT` | Action timeout in seconds, from 1 to 21600. Defaults to 3600. |
| `LAKE_REMOTE_EXEC_SKIP_CACHE` | `1` skips the service's action-cache lookup. |
| `LAKE_REMOTE_EXEC_FALLBACK` | `fail` (default) or `wait` for an unavailable service. Neither runs a local compile. |
| `LAKE_REMOTE_EXEC_CC` | Worker C compiler and linker. Defaults to `/usr/bin/cc`. |
| `LAKE_REMOTE_EXEC_PATH` | Worker search path for native actions. Defaults to `/theorem/llvm-bin:/usr/local/bin:/usr/bin:/bin`. |
| `LEAN_REMOTE_CLIENT_LABEL` | Optional per-action caller label in Remote Execution request metadata. It does not affect action cache keys. |
| `LAKE_REMOTE_EXEC_LOG` | File for Lake's module and native action results. |
| `LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR` | Directory for each build's reclient logs. Lake also reports the wrapper path and SHA-256 before each action and the size of each fetched file. |
| `LAKE_REMOTE_EXEC_LAZY` | Unset or `1` leaves outputs on the service until a reader needs them. `0` fetches every output and is useful for checking download behavior. |

### Native Code on the Service

The service also compiles generated C to objects (`c.o.export`, `c.o.noexport`) and links supported
module and library shared targets (`dynlib` and `shared`). These actions use the worker C toolchain.
Executables, static libraries, custom build targets, LLVM backend object compiles, and `leanir` for
modules with `postponeCompile` run locally.

Lake can send workspace inputs below a package's Lean library or build directory, or inputs below
the toolchain's sysroot. A Lean compile that needs a plugin outside those locations fails with
`request`. A relative input path in the action cannot contain a `..` component.

### Inputs of Service Actions

Each compile runs in `w` in a private action root. Source files use `src/<module>.lean`. Setup files
use `setup/<module>.json`; outputs and imported artifacts use `lib/<package>/` and `ir/<package>/`.
With a compiler that records reads, Lake also stages the same source at its package-relative
path and passes that path to Lean, so diagnostics use the same file name as a local compile.
Lake sends a current service-built import by its recorded digest and executable bit, without
downloading it. It checks that the import's current hashes still match its trace before taking
that record. An import output the record lacks goes by path, as do local files written by `leanir`
and shared libraries that stay local and have a path in the input root.
The library's `needs` can declare files and directories through `input_file` and `input_dir`. Lake
stages the selected entries below the package root at the same relative paths.

### Outputs the Service Holds

Naming a module in `lake build` does not download its outputs. Naming a file facet such as `:olean`
requests that file. Local readers, including `lake setup-file`, `lake lean`, and `lake env lean FILE.lean`,
fetch the imports they use. A launcher for direct `lean FILE.lean` calls can run
`lake fetch-imports FILE.lean` before it starts the real compiler.

Set `LAKE_ARTIFACT_CACHE=1` and `LAKE_RESTORE_ARTIFACTS=1` and share a `LAKE_CACHE_DIR` across
checkouts on one filesystem. Lake checks a cached output against its service digest before linking
it into a checkout. It downloads a file only when the checkout and the shared cache cannot supply it.
If the cache entry disappears during restore, Lake treats it as a miss and fetches or builds the
output again. Other restore errors still fail the build.

### Promoting Local Outputs

Before a service action uses a locally built input that must come from the service, Lake runs the
action that produced that input on the service. This is a promotion:

1. Lake promotes the inputs of that output first.
2. If the package writes the artifact cache, Lake locks the input and checks the cache again. If
   another build already promoted the output, Lake restores that promotion instead.
3. Lake sends the action to the service, which can answer from its action cache.
4. Lake publishes the service's outputs and records their digests in the trace and, when enabled,
   in the artifact cache.

When the source of a module changed after Lake hashed it, the module's promotion writes nothing after step 2, and the action that needed the module fails with the code `request` and the message `source file was modified during the build`. The next build compiles the current source.

Jobs that need the same output share one promotion. A promotion does not add a log row or increment
the build's counters. A C object or shared library that Lake normally builds on the service goes
there in its own job if it has an up-to-date trace but no service record.

With `LAKE_USAGE_CUTOFF` on, a module whose outputs came from a service compile keeps that compile's service record when the cutoff skips the module. Its importers can use those outputs without promotion. A module with no service record still goes to the service when the service is in use, even if its tree or cache entry is current. Whatever the cutoff setting, that rule also applies to outputs from a Lake cache archive or with the archive mark (see [The Archive Mark](#the-archive-mark)). With the cutoff on, when such a module's trace is stale, the usage index can restore a service compile of it instead (see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)). Under `--no-build`, and while the build does not use the service, Lake can reuse those outputs as it does in a local build.

Service compiles and promotions with the cutoff on pass `--usage` to Lean. Lake stores the
`.usage` and `.resolved` with the usage key, when it can verify the key, in a
[`.usepack`](../../doc/dev/usepack.md) beside the `.olean`. The pack can name these records by
their service digests instead of storing their bytes. Lake can make the key from Lean's
[`usekey.part`](../../doc/dev/usekey-part.md) (format 6) without fetching `.usage`, reading the
usage rows only if it cannot check them by digest. Lake also keeps version 28
[importer views](../../doc/dev/usekey.md) by their service digest unless the module already had
outputs in this tree and its importers are about to be checked. Lake fetches the key part and
any needed views separately from ordinary outputs. A missing or short key-part read leaves the
ordinary outputs and trace standing but publishes no usage key. Views that could not be read
remain named by their digest. If a later decision cannot fetch a record, it treats the record
as absent and compiles the module.

The usage key binds the exact `.olean` and `.usage` bytes returned by the service. Lake omits the key if those bytes do not match the service's digests, if the source's file identity changed during compilation, or, on Unix, if the source path ends in a symbolic link. The file identity can only disqualify a key; it cannot justify keeping a module.

With the cutoff off, Lake uses a module with no service record and no archive mark as it is, with the result `local-cache`: it replays an up-to-date trace, or else restores the outputs from a Lake cache entry that is no archive. It promotes the module only when a service action takes it as an input. This relies on one assumption: a local compile of a module with the same toolchain writes the bytes that the service writes. If a toolchain breaks it, the modules that hashed the local outputs build once more on the service in the next build; no result is wrong. The assumption does not cover C objects and shared libraries: the service builds them with `LAKE_REMOTE_EXEC_CC`, which can write other bytes than the C compiler of this machine (see the next paragraph).

A promotion that cannot reach the service follows the retry policy of the action that needs it.
Under `--no-build`, Lake sends no compile or promotion.

The actions of one commit have the same digests on two machines when these values are the same on both: `LAKE_REMOTE_EXEC_SYSROOT` (without it, the real path of the local sysroot), `LAKE_REMOTE_EXEC_TOOLCHAIN`, `LAKE_REMOTE_EXEC_CC`, `LAKE_REMOTE_EXEC_PATH` and `LAKE_REMOTE_EXEC_TIMEOUT`. An action names its files by their paths in its input root, and it does not use the local C compiler or linker. A shared library that stays on this machine and has a path in the input root (see the list in [Native Code on the Service](#native-code-on-the-service)) is an input of a Lean action by its bytes, so that action has the same digest on two machines only when both build the same bytes.

### The Timeout

`LAKE_REMOTE_EXEC_TIMEOUT` sets the longest time that one action can run on the service, in seconds. Lake reads it only when `LAKE_REMOTE_EXEC` is set. Lake removes white space at both ends of the value. The value must then be a whole number from 1 to 21600, written with the digits 0 to 9 only. An unset or empty value gives the default, 3600. Any other value stops Lake with an error when it reads its environment, before it builds anything.

Each request carries the value, so the value is part of the digest of the action. A value other than 3600 is also part of the trace of each module, and of each C object and shared library of a native action. So a change of the value makes each of them out of date, as a change of its source does. With the default, the traces are the same as outside service mode.

### When the Service Does Not Answer

`LAKE_REMOTE_EXEC_FALLBACK` controls how Lake handles an unavailable service for modules, C objects
and shared libraries. Neither setting compiles these actions locally.

| Fallback | What Lake does |
| --- | --- |
| `fail` (default) | Lake probes again after one second. If the service answers, Lake retries the action once. |
| `wait` | Lake probes again after 1, 2, 4 … 30 seconds, then every 30 seconds until the service answers. |

A failed compile is not a service outage. Lake reports that result without switching to a local
compile.

### Another Lean on the Service

Lake refuses to build if it cannot start `reproxy` or establish that the worker runs the expected
Lean revision. A confirmed revision mismatch is not retried. Lake exits with code 75 when all
failures are confirmed mismatches or service outages.

### The Log

Lake appends the target, action digest, output digests and result to `LAKE_REMOTE_EXEC_LOG`. The
reclient action log records execution and download details. Service mode does not queue writes to
`LAKE_REMOTE_CACHE`. An unavailable service or a verified compiler mismatch can exit with code 75;
a compile rejected by the service is a build failure.

| Field | Value |
| --- | --- |
| `kind` | `lean`, `c` or `shared` |
| `target` | For `lean`, the module name, for example `Foo.Bar`. For `c`, `<module>:c.o.export` or `<module>:c.o.noexport`. For `shared`, `<module>:dynlib` or `<package>/<library>:shared`. |
| `result` | One of the results below |
| `action` | The digest of the service action that produced the outputs, which may be for an older input on a `local-cache`, `stamp` or `kept` row |
| `outputs` | The digest of each output, by its extension: `olean`, `olean.server`, `olean.private`, `ilean`, `ir.sig`, `ir`, `c` and `bc` for `lean` (also `usage` and `resolved` for a service compile with the cutoff on), `o` for `c`, and `so` for `shared` |
| `exitCode` | The exit code of the action, or `0` for a local build that succeeded |
| `terminationSignal` | Reserved field; `null` on the reclient route. |
| `stdoutDigest`, `stderrDigest` | The digest of the standard output and of the standard error of the action. An empty stream has no digest. |
| `code` | For the result `error` only: the cause (below) |
| `limits` | Reserved field; `null` on the reclient route. |
| `wallMs` | The milliseconds from the start of the job's work to the line |
| `startMs` | The start of the job's work, in milliseconds since the Unix epoch |

| Result | Meaning |
| --- | --- |
| `executed` | The service ran the action for this build. A compile that failed there has an `exitCode` other than 0. |
| `cached` | The cache of the service gave the result of the same action. `exitCode` is as for `executed`. |
| `timeout` | The service answered `TIMEOUT`: the action ran longer than `LAKE_REMOTE_EXEC_TIMEOUT`. |
| `local-cache` | Lake reuses outputs from an up-to-date trace, the Lake cache or an archive. `action` and `outputs` are `null` if Lake has no service record. |
| `stamp` | The outputs stamp found the module's outputs up to date. Lake checks it before any other check of service mode (see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)). `action` and `outputs` are as for `local-cache`, and `exitCode` is `null`. |
| `kept` | The usage cutoff skipped the compile or restored it from the usage index. `action` and `outputs` are as for `local-cache`, and `exitCode` is `null`. |
| `import-failed` | The job of a direct import of the module failed. Besides `kind`, `target` and `result`, the line sets only `wallMs` and `startMs`; every other field is `null`. |
| `error` | The job failed for the cause in `code`. |

`toolchain-mismatch` and `toolchain-unverified` are error codes, not local compilation results.

The `code` of an `error` line is the code of the service as it sent it (for example `INTERNAL`, `NOT_FOUND`, `INVALID`, `PERMISSION_DENIED`, `UNAUTHENTICATED`, or any other text), or one of these codes:

| Code | Cause |
| --- | --- |
| `UNAVAILABLE` | The service did not answer, and the fallback is `fail`. |
| `toolchain-mismatch` | The service runs another Lean, and the fallback is `wait` or `fail`. |
| `toolchain-unverified` | The service is refused. |
| `undeclared-output` | The service gave an output that the target does not have: for `lean`, a file that is none of the module's outputs (see `outputs` above); for `c` and `shared`, any file but the action's one output. |
| `materialize` | Lake could not write the outputs or the trace into the build directory, could not hash the outputs there, or could not replay or restore them. A successful service compile is also an error if it did not return a declared `.usage` or `.resolved` file. For `c` and `shared`, Lake could not save the service's output to the Lake cache (see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)). |
| `malformed-result` | Lake could not read the result of the `run` request. |
| `request` | Lake could not make the request, for example for a plugin or shared library with no path in the input root, or for a name in the input root that would be absolute or have a `..` component, which a module's or a package's name can make (see [Native Code on the Service](#native-code-on-the-service)), or the promotion of an input failed. |
| `setup` | The setup of the module failed for a cause other than an import: its header, its source, a `needs` target, or a native dependency. |
| `no-build` | The target needs a build, and `--no-build` is set. |
| `canceled` | `--fail-fast` stopped the job. |
| `source-changed` | The source of the module changed during the build. |

These write no line:

* a bad `LAKE_REMOTE_EXEC_TIMEOUT` or `LAKE_USAGE_CUTOFF_KEEP`, which stops Lake before the build
* the file that `lake lean` runs, because it is not a module of the build (its imports write their lines)
* a C object or shared library whose input failed (the job of that input reports the cause: in its line when it writes one, else in its log)
* the targets that stay on this machine (see [Native Code on the Service](#native-code-on-the-service))
* the promotion of an input (the promoted target keeps its one line)

At the end of the build, unless `-q` (`--quiet`) is set, Lake prints the retry count before the completion or failure report:

```
lake: retries: <r>
```

After that report, Lake prints the summary, two lines:

```
lake: remote: <state>; <c> cached (<m> from manifest), <e> executed, <l> local; other actions: <c> cached, <e> executed, <l> local
lake: usage cutoff: <on|off>, keep <on|off>; <e> executed, <c> cached, <l> local, <k> kept
```

The first counts are for Lean modules; other actions are C objects and shared libraries. Each
target counts once if the service returned an accepted action result, including a compile failure.
Promotions do not count. The manifest count and local fallback counts are retained in the line's
format.

`lake: retries: <r>` counts job restarts after a service outage, for modules and native actions
together (see [When the Service Does Not Answer](#when-the-service-does-not-answer)).

Promotions and lost-input recovery within one attempt do not count as job restarts. A probe does
not count either. A build with no job restart prints `lake: retries: 0`.

The retry line precedes the completion or failure report, so it adds no line between that report and the `lake: remote:` line. A program that needs the count reads the `lake: retries:` line from Lake's own output; wrappers can discard it. With `-q`, Lake prints none of these lines, and a missing retry line leaves the count unknown, not 0.

The second line repeats the Lean module counts and adds the number of `kept` module jobs. Its two flags report `LAKE_USAGE_CUTOFF` and `LAKE_USAGE_CUTOFF_KEEP`. The first line's format is unchanged.

### Local Cache in Build-Service Mode

With `LAKE_REMOTE_EXEC` set, Lake restores matching outputs from its local artifact cache before it sends a module to the build service. This includes read-only caches. A local restore sends no build request. Its line in `LAKE_REMOTE_EXEC_LOG` has the result `local-cache`, and the end-of-build line does not count it. In a build that uses the service, Lake restores no outputs that [Inputs of Service Actions](#inputs-of-service-actions) sends to the service instead: no archive, no outputs with the archive mark and no record, and with `LAKE_USAGE_CUTOFF` on, no outputs with no record.

If the package writes the artifact cache and restores every artifact (`LAKE_ARTIFACT_CACHE`, `LAKE_RESTORE_ARTIFACTS` or the package's settings), Lake first checks the outputs stamp of a module whose trace is current and that it would send to no service: the module has the service's record, or neither the archive mark nor the usage cutoff asks for one, or the build does not use the service. If the module's outputs are those that a build found to be the Lake cache's entries, and they are unchanged since, Lake takes them as they are. The stamp is in the package's `.lake/build/outputs.stamps`. In service mode it also records each output's `.hash` file, which must hold the hash that the trace gives, so the module's importers get the hashes that a replay gives them. The module's line has the result `stamp`, which the end-of-build line does not count. Lake records the stamp after it replays an up-to-date module, and after the service builds a module or answers from its cache. Before it records the stamp in service mode, Lake makes each output that is not the cache's entry a hard link to that entry when both hold the same bytes, as a restore does.

If the package writes the artifact cache, Lake also saves successful service outputs there, with the service's record of the outputs. If artifact insertion is skipped, Lake keeps the build outputs without writing an input-to-output mapping. When Lake cannot write the service outputs of a module there, in its job or in its promotion, it warns and keeps the build outputs. For a C object or shared library, that error fails its job with the code `materialize`, and in its promotion it fails the job that needed the file, with the code `request`.

Lake keeps the service record in the trace, the local cache mapping and the usage-index entry when
indexed. The record holds the action digest and the digest and executable bit of each output. A
usage keep preserves the record of the outputs it reused. In service mode the usage index considers
only candidates with a service record.

Service actions do not restore their inputs from the shared artifact-cache service
(`LAKE_REMOTE_CACHE`) through Lake. Targets that stay on this machine can read it as outside service
mode.

When the cutoff is on and the trace and cache cannot supply a current output, Lake checks for a
usage keep before sending the action, including under `--no-build`. In service mode, an out-of-date
trace with no service record or with the archive mark cannot keep its outputs. Lake checks the usage
index for a matching service compile and sends the action if none matches.

Set `LAKE_USAGE_CUTOFF_KEEP=false` to record usage without skipping any compile through the cutoff, the usage index or shared-cache aliases. The switch is on by default and does not change action digests. Valid values do not change builds with the cutoff off. Lake accepts case-insensitive boolean values (`y`, `yes`, `t`, `true`, `on`, `1`, `n`, `no`, `f`, `false`, `off`, `0`) and rejects invalid values even with the cutoff off.

To prime the cache in record-only mode, start with a fresh build tree and an artifact cache that keep-on builds have not populated. Lake still replays current traces and restores cache entries by input hash. Either can reuse outputs that a keep-on build kept for those inputs instead of compiling them and recording fresh usage.

### The Archive Mark

An `.ltar` archive does not keep the service's record. So a module that Lake restores from an archive has `null` for `action` and `outputs` in its line. With `LAKE_REMOTE_EXEC` set, whether or not the service answers, an unpack adds the one field `"fromArchive": true`, the archive mark, to the trace file that the archive holds. With `LAKE_REMOTE_EXEC` unset, an unpack writes no mark: the trace file stays as leantar wrote it.

These writers copy the mark, with `LAKE_REMOTE_EXEC` set or unset: the Lake cache entry that an unpack writes, the trace file that a restore of a marked entry writes, and each Lake cache entry that Lake writes from the module's trace file. So outputs that an unpack in service mode wrote keep the mark through any number of restores and replays. A compile and a promotion write a trace with no mark, and so do a usage skip and a restore from the usage index, which run only with `LAKE_USAGE_CUTOFF` on. Under `--no-build`, a usage skip writes no trace: an existing trace, and its mark, stay as they are.

In a build that uses the service, a module with no service record goes to the service, whatever the cutoff, when Lake would take its outputs from an archive in the Lake cache, or from a trace or Lake cache entry with the mark. With the cutoff on, when the module's trace is stale, the usage index can restore a service compile of it instead (see [Local Cache in Build-Service Mode](#local-cache-in-build-service-mode)). Its line has the result of that run. The service's cache answers when the service ran the same action before and still keeps its entry, whatever packed the archive; when that entry is gone, the module gets `executed`. Under `--no-build`, and while the build does not use the service, Lake unpacks archives from the Lake cache and uses marked outputs as they are, with the result `local-cache`.

Outputs with no mark, such as those that an unpack with `LAKE_REMOTE_EXEC` unset left, follow the rules of other outputs with no service record (see [Inputs of Service Actions](#inputs-of-service-actions)). With the cutoff off, Lake replays or restores them as `local-cache` with `null`, as it does a tree that an earlier release wrote, and promotes them when an action of an importer needs them. With the cutoff on, a build that uses the service sends them to the service, unless their trace is stale and the usage index restores a service compile of the module.

### Testing the Reclient Route

To test this route, set `RECLIENT_REPROXY_SHA256` to the release's expected reproxy SHA-256
and run `tests/lake/reclient/run.sh COMPILE_FIXTURE RECLIENT_BIN` from the repository root.
Use the paired compiler's `build-service/conformance/testdata/compile` fixture. The tests use real
reclient binaries against a local recorder and check the running proxy against the release pin.

To test the Lake executable from a toolchain archive, put that toolchain's `bin` on `PATH`, set
`LEAN_BIN` to its paired Lean executable, and set `LAKE_RECLIENT_TEST_LAKE` to the absolute path
of its executable `lake` file. The runner builds a helper-only project and links its test
drivers against the packaged Lake and Lean libraries. It does not build another Lake or use the
source-build `LAKE_HOME`. `LAKE_RECLIENT_TEST_BIN_DIR` instead supplies already-built helpers.
For an independently linked local Lake, `LAKE_HOME` points to its source build directory
holding `.lake/build/lib`; the runner defaults it to `tests/lake`.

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
