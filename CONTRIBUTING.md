# Contributing

Use an Apple silicon Mac with Xcode and Swift 6.4 or later. Create a topic branch and open your pull request against `main`. Run the commands below from the repository root unless a command changes directories.

## Select Xcode

CI and DocC use Xcode 27.3. Until all [hosted runners](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md) include it, jobs use 27.2 when 27.3 is absent and log the selected version. To choose an installed version for your shell, set `DEVELOPER_DIR` and confirm the toolchain:

```sh
export DEVELOPER_DIR=/Applications/Xcode_27.3.app/Contents/Developer
xcodebuild -version
xcrun swift --version
```

Adjust the path if your local installation has a different name.

## Format Swift code

Use the formatter included with Xcode. The repository's `.swift-format` configures both formatting and linting with four-space indentation. Multiline argument lists use one argument per line.

```sh
xcrun swift format --in-place path/to/File.swift
xcrun swift format lint --strict path/to/File.swift
```

Format the Swift files you change before submitting a pull request. Unicode identifiers remain allowed for ABI fixtures, and explicit initializers are retained when they define access across module boundaries.

## Test a change

Start with the manifest and whitespace checks:

```sh
xcrun swift package dump-package
git diff --check
```

For code changes, run the package tests and the additional checks relevant to the code you changed. Documentation and workflow changes can use the checks in their respective sections below.

### Package tests

The package has separate schemes for runtime contracts, public API behavior, and local workloads:

```sh
bash scripts/test-package.sh runtime
bash scripts/test-package.sh api
bash scripts/test-package.sh local
```

`runtime` runs `ABIBridgeCoreTests` and `ABIBridgeRuntimeTests` under the `ABIBridgeRuntime` scheme. `api` runs `ABIBridgeTests` under `ABIBridge`. `local` runs hook benchmarks and closure handoff stress tests under `ABIBridgeLocal`. Use `all`, or omit the argument, to run all three schemes sequentially, including local workloads.

Each selection uses its own directory under `.build/package-tests`. Set `ABI_TEST_BUILD_DIR` to reuse another directory across sequential runs; do not share it between simultaneous builds. The script forwards extra arguments to `xcodebuild`.

The Runtime and public API schemes disable parallel tests because fixtures load and unload libraries in the process-wide image catalog. Individual tests still exercise concurrency. A suite's `serialized` trait does not isolate it from unrelated suites; see [Swift Testing parallelization](https://developer.apple.com/documentation/testing/parallelization).

To run the full public API suite in four independent processes:

```sh
ABI_TEST_PARALLEL_API=1 bash scripts/test-package.sh api
```

The helper builds once, then runs four complementary groups with `test-without-building`. Three groups name their suites and the fourth takes every other suite. Tests remain sequential within each process. Every group must finish successfully, and each saves a separate `.xcresult` bundle under the build directory's `Logs/Test`. This mode manages test filters and result paths; use the default mode when passing `-only-testing`, `-skip-testing`, or `-resultBundlePath`.

CI builds this suite optimized in the Debug configuration, because most of its time is symbol lookup in ABIBridge itself:

```sh
ABI_TEST_PARALLEL_API=1 bash scripts/test-package.sh api \
  SWIFT_OPTIMIZATION_LEVEL=-O GCC_OPTIMIZATION_LEVEL=s
```

The settings apply to every target, including the tests. CI's Runtime tests, consumer checks, and Simulator tests still run unoptimized; run this suite without the settings to cover it unoptimized too.

During development, select a single suite:

```sh
bash scripts/test-package.sh api \
  -only-testing:ABIBridgeTests/ManagedSwiftValueTests
```

For changes to value handling, ownership, or calling conventions, also run the affected suites with `-configuration Release ARCHS=arm64 ONLY_ACTIVE_ARCH=YES`. The architecture settings prevent Xcode from also building unsupported x86_64 slices. The focused external consumer check below verifies native C linkage in Release.

### Conformance matrix

`ConformanceMatrixTests` compiles one provider module per build variant and compares each ABIBridge call with a compiled native call of the same declaration. Variants combine library evolution, optimization, and stripped local symbols, which leave library-evolution class members with only their dispatch thunks and method descriptors. CI runs three variants; run all six locally with:

```sh
TEST_RUNNER_ABI_CONFORMANCE_VARIANTS=all bash scripts/test-package.sh api \
  -only-testing:ABIBridgeTests/ConformanceMatrixTests
```

A cell that does not pass yet is recorded as a known issue that names the issue expected to fix it. When a change makes such a cell pass, the test fails until the expectation is removed. Add a case to `Tests/ABIBridgeTests/Conformance/ConformanceCases.swift` when adding support for a declaration or value kind.

### Native consumers and ABI checks

When changing native headers, symbol lookup, call marshalling, or hooks, run the external consumer suite:

```sh
bash scripts/test-native-consumer.sh
```

This builds C, C++, Objective-C++, and Swift clients of the public product. It also runs the Swift compiler probes, which inspect generated code for argument passing, results, ownership, and pointer authentication across architectures. To run only the probes, use `bash scripts/test-codegen.sh`; it runs all of them and then lists the ones that failed. The tuple-result probe also builds a small consumer, in the directory that `ABI_CONSUMER_BUILD_DIR` selects, to compare ABIBridge's own placement of tuple results with the compiler's.

Inferred struct and enum conventions depend on a checked-in list of the SDK's `@frozen @_addressableForDependencies` declarations. When a new SDK adds one, `scripts/check-inferred-swift-value-codegen.py` fails until you regenerate the list with the SDKs used by CI:

```sh
python3 scripts/generate-swift-self-addressable-types.py \
  --developer-dir /Applications/Xcode_27.3.app/Contents/Developer
```

For the subset used by CI, run `bash scripts/test-native-consumer.sh focused` and `bash scripts/test-codegen.sh`. The focused mode checks external headers, optimized C linkage, and compiler-sensitive Swift entry points. `bash scripts/test-native-consumer.sh swiftui` runs the public SwiftUI consumer and its contract check. Set `ABI_CONSUMER_BUILD_DIR` to choose a separate build directory for another toolchain.

Run the architecture fixtures and the trampoline comparison when changing ABI handling:

```sh
(
  cd Tests/ArchitectureValidation
  xcodebuild test -scheme ArchitectureValidation-Package \
    -destination 'platform=macOS,arch=arm64'
)
python3 scripts/check-architecture-codegen.py
```

The comparison checks arm64 and arm64e by default and writes its output to `.build/architecture-codegen`. With Xcode 27, add `--architectures arm64 arm64e arm64e.x1` to include the newer ABI. Compiler probes check generated code; execution on matching hardware requires a separate device run.

### iOS Simulator and platform builds

Run the lower runtime contracts on an installed iOS Simulator runtime:

```sh
python3 scripts/test-simulators.py --platforms iOS \
  --scheme ABIBridgeRuntime --skip-swiftui-build
```

The helper creates a dedicated device, runs tests without parallel destination clones, and deletes the device afterward. Omitting `--scheme` selects the public `ABIBridge` suite; omitting `--skip-swiftui-build` also builds `ABIBridgeSwiftUI`. It prefers a runtime matching the selected Xcode SDK and saves builds in `.build/simulator-tests` and results in `.build/simulator-results`. Tests that compile temporary libraries on the host run only on macOS.

The helper keeps test logs and `.xcresult` bundles but skips verbose failure diagnostics, such as sysdiagnose, to avoid long delays after a failed test. Add `--collect-test-diagnostics on-failure` when reproducing a failure that needs those diagnostics.

Use `--platforms iOS tvOS` to choose another combination. Omitting `--platforms` runs all four Simulator platforms sequentially; CI selects only iOS.

For SDK or platform changes, build the affected device target:

```sh
xcodebuild build -scheme ABIBridge \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO
```

Replace `iOS` with `visionOS`, `watchOS`, or `tvOS` as needed. For watchOS, add `WATCHOS_DEPLOYMENT_TARGET=27.0` so dependencies use the supported deployment range. Repeat with `-scheme ABIBridgeSwiftUI` when changing the optional SwiftUI product.

### CI and release automation

Check changes to workflows or their Python helpers without creating GitHub resources:

```sh
python3 -m unittest discover -s scripts -p 'test_*.py' -v
actionlint -ignore '^label "xcode-27" is unknown\.'
```

Older `actionlint` versions do not recognize GitHub's [official `xcode-27` runner](https://docs.github.com/en/actions/reference/runners/github-hosted-runners). The command ignores that specific warning and still checks other runner labels.

## What CI runs

[CI](.github/workflows/ci.yml) runs three macOS jobs for every pull request. It adds device SDK builds and iOS Simulator tests according to the targets each job covers. All six jobs run on `xcode-27`.

| Job | Coverage | Checks |
| --- | --- | --- |
| Runtime and compiler codegen | Every PR | macOS Core and Runtime tests and compiler probes for arm64 and arm64e |
| Consumers | Every PR | Focused external consumers and the SwiftUI consumer |
| Public API | Every PR | Manifest and whitespace checks and the public API suite in four processes |
| iOS and tvOS SDKs | Device builds | Both products for iOS and tvOS and a Release build of the arm64 validation app for iOS |
| visionOS and watchOS SDKs | Device builds | Both products for visionOS and watchOS |
| iOS Simulator | Simulator tests | Core and Runtime tests |

The Linux automation job compares the proposed merge with the PR base. [The selection script](scripts/ci_platforms.py) combines the following rules for all changed paths, including both sides of a rename.

- Documentation and host-only tests or tools need only the three macOS jobs.
- Swift sources in the public ABIBridge and ABIBridgeSwiftUI targets add both device build jobs. The Simulator scheme does not link those targets.
- Swift tests in ABIBridgeCoreTests and ABIBridgeRuntimeTests add the Simulator job.
- Core, Runtime, Objective-C++, shared fixtures, package configuration, workflow changes and unclassified paths need all six jobs. A failed comparison also selects all six.

Manual CI runs and release validation always run all six jobs. A push to `main` reuses a successful PR run for the same merge tree and head commit. Without that record, it runs all six jobs.

Timing loops, stress tests, full external consumer combinations, and architecture probes run locally.

The matrix checks metadata, calling conventions, image loading, and compiler workarounds in generic public entry points. The `xcode-27` runner uses macOS 27. Device pointer authentication requires execution on matching hardware.

Independent checks continue after failures. CI keeps failed package and Simulator test logs and `.xcresult` bundles for seven days. All selected jobs must succeed. Closing a pull request cancels its superseded validation. Older release targets without the runtime target use their original package and consumer suites. DocC builds run separately when `main` changes.

See [Runtime boundaries and CI coverage](Docs/RuntimeArchitecture.md) for module responsibilities, ownership, and the test contracts behind this split.

## Find the relevant fixtures

| Location | Purpose |
| --- | --- |
| [Tests/ABIBridgeCoreTests](Tests/ABIBridgeCoreTests) and [Tests/ABIBridgeRuntimeTests](Tests/ABIBridgeRuntimeTests) | Environment-dependent native and Swift runtime contracts |
| [Tests/ABIBridgeLocalTests](Tests/ABIBridgeLocalTests) | Local hook benchmarks and closure stress |
| [Tests/ABIBridgeTests](Tests/ABIBridgeTests) | Package tests organized by API and behavior |
| [Tests/NativeConsumer](Tests/NativeConsumer) | External clients that import and link the public product |
| [Tests/ManagedSwiftFixtures](Tests/ManagedSwiftFixtures) and [Tests/ManagedSwiftAdapters](Tests/ManagedSwiftAdapters) | Separately compiled Swift types and adapters, including library-evolution boundaries |
| [Tests/ArchitectureValidation](Tests/ArchitectureValidation/README.md) | Architecture probes, device modes, and recorded execution results |
| [scripts](scripts) | Compiler probes, build helpers, and automation |

API contracts belong in the [DocC guides](Sources/ABIBridge/ABIBridge.docc/ABIBridge.md), test cases with their fixtures, and device observations in the architecture validation guide.

## Run on a physical device

Open `ABIBridge.xcworkspace`, select `ArchitectureTestHost`, choose your development team and a connected iOS device, then run. The host uses Release by default. Choose a probe in the app, or add `--probe swift-callback` under **Edit Scheme → Run → Arguments** to select one at launch.

For a specific architecture, use the helper so the setting applies to the app and every package dependency:

```sh
bash scripts/build-device-validation.sh arm64e \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID -allowProvisioningUpdates
```

The helper accepts `arm64`, `arm64e`, and `arm64e.x1`, followed by extra `xcodebuild` options. For arm64e.x1, use Xcode 27 or later and consult the [recorded build-service requirements](https://github.com/lynnswap/ABIBridge/issues/103#issuecomment-5846529137). The [iPhone Duo run](Tests/ArchitectureValidation/README.md#iphone-duo-validation) used Xcode 27.3 with Custom Xcode Build Service 0.5.6.

Set `ABI_VALIDATION_CONFIGURATION=Debug` for a diagnostic build. For compilation without signing, pass `CODE_SIGNING_ALLOWED=NO`. Default products are under `.build/device-validation/<architecture>/Build/Products/Release-iphoneos`.

Run probes in separate launches. Each writes `Documents/architecture-<mode>.json`, shareable from the result view. A start marker alone means the probe did not finish. Report protected-memory refusal separately from successful mutation.

The hidden `tamper` probe corrupts a pointer signature. Run it separately after `native` passes with `pacCompiled: true` in the same build, then confirm the expected authentication failure in the crash report. See the [architecture validation guide](Tests/ArchitectureValidation/README.md) for probe details and evidence. Keep credentials, provisioning profiles, and device identifiers out of the repository.

## Update documentation

The public interfaces are the `ABIBridge` Swift module, the consumer headers listed in the native interface guide, and the optional `ABIBridgeSwiftUI` product. `ABIBridge/ABIBridge.h` and `ABIBridge/ABIBridge.hpp` collect the C and C++ interfaces.

Package sources and ABI fixtures use explicit `ABIBridgeCore.Backend` and `ABIBridgeObjCXX.Backend` imports for loader, call-interface, Swift metadata, and replacement transports. Native fixtures include those declarations from the corresponding `Backend/` directories. Keep public value-layout, pointer-authentication schema, and hook-effect types in the consumer headers; public C++ inline wrappers must include their dependencies directly. Run `python3 scripts/check-native-header-contract.py` when changing this boundary; the native consumer script also runs it.

Describe public API contracts in DocC comments and longer guides in the relevant module's DocC catalog. Keep the README focused on installation and quick-start examples. Write prose without manual line wrapping.

Keep module landing pages brief. Place guides and top-level symbols in the feature collections linked from `ABIBridge.md`; Swift values and callbacks belong in `SwiftValues` under `SwiftCalls`. Use `Topics` for the hierarchy and inline or `See Also` links for related features. Preserve article filenames so published URLs remain stable.

Give shared concepts one main explanation and link to it from related guides. Each API comment should still state the conditions needed to use that API directly, including ownership, lifetime, isolation, and failure behavior.

Build the static site locally:

```sh
bash scripts/build-documentation.sh
```

The script merges both module catalogs into `.build/documentation` and treats their DocC warnings as errors; dependency warnings remain separate. Optional arguments select the output directory and hosting base path. Pushes to `main` deploy the site to GitHub Pages. Pull requests do not run a documentation job.

## Measure performance

Run the Release benchmarks without other builds or tests competing for resources:

```sh
bash scripts/benchmark-runtime.sh calls
bash scripts/benchmark-runtime.sh calls 200000
bash scripts/benchmark-runtime.sh search
bash scripts/benchmark-runtime.sh extensions
bash scripts/benchmark-runtime.sh hooks
```

`calls` measures prepared native calls and callbacks, including pointer and runtime-described C arguments, Objective-C structures and objects, and owned Swift strings. Its optional second argument sets the iteration count; fresh-callback creation remains capped at 10,000 iterations. `search` measures lookup, demangling, and pointer discovery over generated fixtures. `extensions` searches all loaded images for Swift extension getters on `NSObject`, measuring a fresh runtime, another member of the same type, and repeated lookup separately. Each sample starts with empty runtime indexes; operating-system caches are not reset. `hooks` measures Objective-C managed hooks and replacement entries through the local test scheme. Record Xcode, machine, configuration, and workload with the results. These benchmarks do not establish application latency or physical-device performance.

## Submit a pull request

Keep each pull request independently buildable and link its issue. Explain the behavior changed, the relevant validation, and any runtime behavior you have not verified. For ABI changes, distinguish compiler-probe results, Simulator tests, and physical-device execution.

## Publish a release

Releases use Git tags and GitHub source archives, without uploaded binary assets. The approved tag is created before the [Release workflow](.github/workflows/release.yml) validates the commit with CI and publishes its draft. Failed or cancelled validation leaves the tag available and the draft unpublished.

### Start an approved release

Review the version, title, notes, full target SHA, and automatic publication plan before running the command. You need Python 3, Git, and an authenticated GitHub CLI with permission to create releases and dispatch workflows. The Release workflow must already exist on `main`.

```sh
python3 scripts/release.py start v0.1.0 \
  --repo lynnswap/ABIBridge \
  --target FULL_40_CHARACTER_COMMIT_SHA \
  --notes-file /path/to/release-notes.md
```

Replace the example values with the approved ones. The title defaults to the version; use `--title` to change it or `--prerelease` for a prerelease.

The command creates or reuses a matching draft and tag, then dispatches validation from `main`. The tag makes the approved version available to package consumers immediately. It reports the draft URL, tag, and dispatch acceptance without waiting for publication. Saving a draft in the GitHub UI does not create a tag or start the workflow.

### While validation runs

Leave the draft, assets, and tag unchanged. Before publication, the workflow rechecks the approved metadata and requires the tag to resolve to the tested SHA. It does not create or move tags. Only the publish job receives publication credentials; it runs the release script from the workflow's `main` commit. Stable releases use GitHub's legacy latest-release selection; prereleases are not marked latest.

### Recover from a failure

| Situation | Next step |
| --- | --- |
| Tag creation failed | Update the caller's GitHub CLI credentials or address the tag rule failure, then repeat the same start command. A matching draft is reused. |
| Dispatch failed or its response is uncertain | Check Actions before repeating the command; GitHub may have accepted it. A repeat reuses a matching draft. |
| Validation failed | Address the failure and use GitHub's re-run controls. A different target SHA needs approval again. |
| Publication failed | Rerun the failed publish job with the same approved SHA; it resumes without moving the tag. |
| Draft content changed | Review the new content and start a matching command. Older runs will not publish it. |
| Publication already succeeded | A retry is a no-op. |

Tag creation uses the caller's authenticated GitHub CLI credentials. For historical commits whose workflow files differ from current branch tips, these credentials need **Contents: write** and **Workflows: write**, or the classic `repo` and `workflow` scopes. Update those credentials and repeat the same start command if GitHub rejects tag creation. Repository tag rules still apply. The publish job uses `GITHUB_TOKEN` or the configured `RELEASE_TOKEN` to publish the existing draft. See [GitHub's reference-creation permissions](https://docs.github.com/en/rest/git/refs#create-a-reference).
