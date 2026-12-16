"""UI tests using the same pinned Node/npm graph as the production build."""
load("@aspect_rules_js//js:defs.bzl", "js_test")

def ui_verification():
    js_test(name = "bundle_test", entry_point = "check-bundle.mjs", chdir = native.package_name(), data = [":dist"], size = "small")
    js_test(
        name = "typecheck_vite_test",
        entry_point = "check-types.mjs",
        args = ["tsconfig.node.json"],
        chdir = native.package_name(),
        data = [":node_modules", "package.json", "tsconfig.node.json", "vite.config.ts"],
        size = "small",
    )
    # Existing app diagnostics are retained as explicitly runnable checks.
    js_test(
        name = "typecheck_app_test",
        entry_point = "check-types.mjs",
        args = ["tsconfig.app.json"],
        chdir = native.package_name(),
        data = [":node_modules", "package.json", "tsconfig.app.json"] + native.glob(["src/**"]),
        size = "small",
        tags = ["manual"],
    )
    js_test(
        name = "lint_test",
        entry_point = "lint-bazel.mjs",
        chdir = native.package_name(),
        data = [":node_modules", "eslint.config.js", "package.json", "playwright.config.ts", "vite.config.ts"] + native.glob(["e2e/**", "src/**"]),
        size = "small",
        tags = ["manual"],
    )
    js_test(
        name = "e2e_test",
        entry_point = "e2e-bazel.mjs",
        fixed_args = [
            "../$(rootpath //:weaver)",
            "../$(rootpath @ui_chromium_linux_amd64//:chrome-headless-shell)",
        ],
        chdir = native.package_name(),
        # Keep the external Chromium distribution together in runfiles.
        # rules_js cannot copy source files owned by another package to bin.
        no_copy_to_bin = [
            "@ui_chromium_linux_amd64//:chrome-headless-shell",
            "@ui_chromium_linux_amd64//:runtime",
        ],
        data = [
            ":node_modules",
            "//:weaver",
            "@ui_chromium_linux_amd64//:chrome-headless-shell",
            "@ui_chromium_linux_amd64//:runtime",
            "package.json",
            "playwright.config.ts",
        ] + native.glob(["e2e/**"]),
        size = "medium",
        tags = ["manual"],
        target_compatible_with = ["@platforms//os:linux", "@platforms//cpu:x86_64"],
    )
    native.test_suite(name = "verification", tests = [":bundle_test", ":typecheck_vite_test"])
