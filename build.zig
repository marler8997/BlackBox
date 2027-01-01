const winsdk_channel = "vs18-stable";
const winsdk_version = "10.0.28000.6";

const nv12_shaders = [_]struct { entry: []const u8, profile: []const u8 }{
    .{ .entry = "triangleVertex", .profile = "vs_5_0" },
    .{ .entry = "lumaPixel", .profile = "ps_5_0" },
    .{ .entry = "chromaPixel", .profile = "ps_5_0" },
};

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    const win32_mod = b.dependency("win32", .{}).module("win32");
    const wintrace_mod = b.dependency("wintrace", .{}).module("wintrace");

    // Zig bindings for the WinRT API (Windows.Graphics.Capture), generated from the .winmd files
    // msvcup installs.
    const winrt_mod = blk: {
        const msvcup = b.addRunArtifact(b.dependency("msvcup", .{
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }).artifact("msvcup"));
        msvcup.addArgs(&.{ "install", "--manifest-update-off", "--channel", winsdk_channel, "--lock-file" });
        msvcup.addFileArg(b.path("tools/winsdk.lock"));
        msvcup.addArg("--add-recipes");
        msvcup.addFileArg(b.path("tools/winsdk.recipes"));
        msvcup.addArg("--no-builtin-recipes");
        const winsdk = msvcup.addOutputDirectoryArg("winsdk");
        msvcup.addArg("winsdk-" ++ winsdk_version);
        // The last number in the version is always 0 in the SDK's directory names.
        const references = winsdk.path(b, "Windows Kits/10/References/10.0.28000.0");
        const winmds: []const std.Build.LazyPath = &.{
            references.path(b, "Windows.Foundation.UniversalApiContract/20.0.0.0/Windows.Foundation.UniversalApiContract.winmd"),
            // These two have types the first one uses.
            references.path(b, "Windows.Foundation.FoundationContract/4.0.0.0/Windows.Foundation.FoundationContract.winmd"),
            references.path(b, "Windows.Networking.Connectivity.WwanContract/3.0.0.0/Windows.Networking.Connectivity.WwanContract.winmd"),
        };
        break :blk b.dependency("winrt", .{ .winmds = winmds }).module("winrt");
    };

    // Screen capture's BGRA-to-NV12 shaders.
    var shaders: [nv12_shaders.len]std.Build.LazyPath = undefined;
    for (nv12_shaders, &shaders) |shader, *cso| {
        const fxc = b.addRunArtifact(b.dependency("fxc", .{
            .channel = winsdk_channel,
            .sdk_version = winsdk_version,
            .lock_file = b.path("tools/fxc.lock"),
        }).artifact("fxc"));
        fxc.addArgs(&.{ "-T", shader.profile, "-E", shader.entry, "-O3", "-WX", "-Fo" });
        cso.* = fxc.addOutputFileArg(b.fmt("{s}.cso", .{shader.entry}));
        fxc.addFileArg(b.path("src/nv12.hlsl"));
    }

    // std patched with staticio: std.Io dispatch is static, so only reachable Io operations
    // are compiled in (see std_options.io_vtable in src/win32.zig).
    const patched_std = b.dependency("patch", .{
        .std_patches = &[_]std.Build.LazyPath{
            b.dependency("staticio", .{}).namedLazyPath("std.patch"),
        },
    }).module("std");

    const dialog_mod = b.createModule(.{
        .root_source_file = b.path("dialog/dialog.zig"),
        .imports = &.{
            .{ .name = "std", .module = patched_std },
            .{ .name = "win32", .module = win32_mod },
        },
    });

    // The icon: a PNG drawn for each size (src/icon), packed into an .ico by appicon and
    // embedded as resource 1 (src/win32.rc).
    const ico = appicon.createWindowsIco(b, b.dependency("appicon", .{}), "blackbox.ico", &.{
        .{ .source = b.path("src/icon/black_box_16.png"), .sizes = &.{16}, .enforce_size = 16 },
        .{ .source = b.path("src/icon/black_box_20.png"), .sizes = &.{20}, .enforce_size = 20 },
        .{ .source = b.path("src/icon/black_box_24.png"), .sizes = &.{24}, .enforce_size = 24 },
        .{ .source = b.path("src/icon/black_box_32.png"), .sizes = &.{32}, .enforce_size = 32 },
        .{ .source = b.path("src/icon/black_box_40.png"), .sizes = &.{40}, .enforce_size = 40 },
        .{ .source = b.path("src/icon/black_box_48.png"), .sizes = &.{48}, .enforce_size = 48 },
        .{ .source = b.path("src/icon/black_box_64.png"), .sizes = &.{64}, .enforce_size = 64 },
        .{ .source = b.path("src/icon/black_box_256.png"), .sizes = &.{256}, .enforce_size = 256 },
    });

    // Every build is for both architectures Windows runs on, each a cross build: for that
    // architecture's baseline CPU, never the build machine's (native), whose instructions a
    // user's CPU might not have. Installed to zig-out/ARCH; install, run and test use the
    // build machine's architecture.
    const host_arch = b.graph.host.result.cpu.arch;
    var host: ?Arch = null;
    var archs: [std.enums.values(payload.Arch).len]Arch = undefined;
    inline for (comptime std.enums.values(payload.Arch), &archs) |a, *arch| {
        const cpu_arch = a.cpu();
        arch.* = addArch(b, cpu_arch, .{
            .optimize = optimize,
            .win32 = win32_mod,
            .winrt = winrt_mod,
            .shaders = shaders,
            .wintrace = wintrace_mod,
            .dialog = dialog_mod,
            .std = patched_std,
            .ico = ico,
        });
        if (cpu_arch == host_arch) host = arch.*;
    }
    const installer_step = b.step("installer", "Build both installers, zig-out/BlackBoxInstaller.exe (x86_64, installs either build) and BlackBoxInstaller-arm64.exe");
    inline for (comptime std.enums.values(payload.Arch)) |a| {
        const installer = addInstaller(b, a, &archs, .{
            .optimize = optimize,
            .win32 = win32_mod,
            .winrt = winrt_mod,
            .shaders = shaders,
            .wintrace = wintrace_mod,
            .dialog = dialog_mod,
            .std = patched_std,
            .ico = ico,
        });
        installer_step.dependOn(installer.install);
        if (a.cpu() == host_arch)
            b.step("run-installer", "Build this machine's installer and run it (-- --uninstall to uninstall)").dependOn(installer.run);
    }
    const release_mod = b.createModule(.{
        .root_source_file = b.path("tools/release.zig"),
        .target = b.graph.host,
    });
    const release_run = b.addRunArtifact(b.addExecutable(.{ .name = "release", .root_module = release_mod }));
    release_run.addDirectoryArg(b.path("."));
    release_run.addPassthruArgs();
    b.step("release", "Release master's head as a draft on GitHub (zig build release -- --dry-run to check only)").dependOn(&release_run.step);
    const release_test = b.addRunArtifact(b.addTest(.{ .root_module = release_mod }));

    const install_step = b.getInstallStep();
    const run_step = b.step("run", "Build and run the GUI for this machine's architecture");
    const cli_step = b.step("cli", "Build and run the command line for this machine's architecture (zig build cli -- ARGS)");
    const test_step = b.step("test", "Run unit tests on this machine's architecture");
    const arch = host orelse {
        const fail = b.addFail(b.fmt("Black Box builds for x86_64 and aarch64, this machine is {t}: use the install-x86_64 or install-aarch64 step", .{host_arch}));
        for ([_]*std.Build.Step{ install_step, run_step, cli_step, test_step }) |s| s.dependOn(&fail.step);
        return;
    };
    install_step.dependOn(arch.install);
    run_step.dependOn(arch.run);
    cli_step.dependOn(arch.cli_run);

    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = arch.gui.root_module })).step);
    // Not dialog_mod: a test's root module needs a target, and the dialog draws the icon.
    const dialog_test_mod = b.createModule(.{
        .root_source_file = b.path("dialog/dialog.zig"),
        .target = arch.target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "std", .module = patched_std },
            .{ .name = "win32", .module = win32_mod },
        },
    });
    dialog_test_mod.addWin32ResourceFile(.{
        .file = b.path("src/win32.rc"),
        .include_paths = &.{ico.dirname()},
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = dialog_test_mod })).step);
    test_step.dependOn(&release_test.step);
    // Drift correction's scenarios: platform-independent, and heavy (minutes of audio through
    // the resampler), so optimized even in a debug build.
    const resample_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/resample_test.zig"),
        .target = arch.target,
        .optimize = .ReleaseSafe,
    }) });
    test_step.dependOn(&b.addRunArtifact(resample_tests).step);

    // The command line as it's used: what it says, and its exit code. (Recovery itself is
    // tested through record.recover, which `blackbox recover` calls.)
    const CliTest = struct {
        args: []const []const u8,
        /// A folder of the repository, after args.
        folder: ?[]const u8 = null,
        code: u8,
        stdout: ?[]const u8 = null,
        stderr: ?[]const u8 = null,
    };
    const cli_tests = [_]CliTest{
        .{ .args = &.{}, .code = 1, .stderr = "usage: blackbox COMMAND" },
        .{ .args = &.{"frobnicate"}, .code = 1, .stderr = "unknown command 'frobnicate'" },
        .{ .args = &.{"recover"}, .code = 1, .stderr = "blackbox recover takes the recording's folder" },
        .{ .args = &.{ "recover", "a", "b" }, .code = 1, .stderr = "takes just the recording's folder" },
        .{ .args = &.{ "recover", "no such recording folder" }, .code = 1, .stderr = "no such recording folder: no such folder" },
        // A folder that isn't an unfinished recording: nothing done, and that's fine.
        .{ .args = &.{"recover"}, .folder = "src/icon", .code = 0, .stdout = "nothing to recover" },
    };
    for (cli_tests) |t| {
        const run = b.addRunArtifact(arch.cli);
        run.addArgs(t.args);
        if (t.folder) |f| run.addDirectoryArg(b.path(f));
        run.expectExitCode(t.code);
        if (t.stdout) |s| run.addCheck(.{ .expect_stdout_match = s });
        if (t.stderr) |s| run.addCheck(.{ .expect_stderr_match = s });
        test_step.dependOn(&run.step);
    }
}

const Shared = struct {
    optimize: std.builtin.OptimizeMode,
    win32: *std.Build.Module,
    winrt: *std.Build.Module,
    /// nv12_shaders, compiled.
    shaders: [nv12_shaders.len]std.Build.LazyPath,
    wintrace: *std.Build.Module,
    dialog: *std.Build.Module,
    std: *std.Build.Module,
    ico: std.Build.LazyPath,
};

const Arch = struct {
    target: std.Build.ResolvedTarget,
    gui: *std.Build.Step.Compile,
    cli: *std.Build.Step.Compile,
    install: *std.Build.Step,
    run: *std.Build.Step,
    cli_run: *std.Build.Step,
};

/// The GUI and the command line for one architecture, installed to zig-out/ARCH/appdata, with
/// install-ARCH, run-ARCH and cli-ARCH steps.
fn addArch(b: *std.Build, cpu_arch: std.Target.Cpu.Arch, shared: Shared) Arch {
    const name = @tagName(cpu_arch);
    const target = b.resolveTargetQuery(.{ .cpu_arch = cpu_arch, .os_tag = .windows });
    const install = b.step(b.fmt("install-{s}", .{name}), b.fmt("Build for {s} into zig-out/{s}", .{ name, name }));

    const gui_mod = b.createModule(.{
        .root_source_file = b.path("src/win32.zig"),
        .target = target,
        .optimize = shared.optimize,
        .imports = &.{
            .{ .name = "std", .module = shared.std },
            .{ .name = "win32", .module = shared.win32 },
            .{ .name = "winrt", .module = shared.winrt },
            .{ .name = "wintrace", .module = shared.wintrace },
            .{ .name = "dialog", .module = shared.dialog },
        },
    });
    for (nv12_shaders, shared.shaders) |shader, cso|
        gui_mod.addAnonymousImport(b.fmt("{s}.cso", .{shader.entry}), .{ .root_source_file = cso });
    gui_mod.addWin32ResourceFile(.{
        .file = b.path("src/win32.rc"),
        .include_paths = &.{shared.ico.dirname()},
    });
    const gui = b.addExecutable(.{
        .name = "BlackBox",
        .root_module = gui_mod,
        .win32_manifest = b.path("src/win32.manifest"),
    });
    gui.subsystem = .windows;
    const gui_install = b.addInstallArtifact(gui, .{
        .dest_dir = .{ .override = .{ .custom = b.fmt("{s}/appdata", .{name}) } },
    });
    install.dependOn(&gui_install.step);
    const run = b.addRunArtifact(gui);
    run.step.dependOn(&gui_install.step);
    run.addPassthruArgs();
    b.step(b.fmt("run-{s}", .{name}), b.fmt("Build and run the GUI for {s}", .{name})).dependOn(&run.step);

    // The command line, in a bin folder beside the GUI: Windows file names ignore case, so
    // blackbox.exe and BlackBox.exe can't share one.
    const cli = b.addExecutable(.{
        .name = "blackbox",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = shared.optimize,
            .imports = &.{
                .{ .name = "win32", .module = shared.win32 },
                .{ .name = "wintrace", .module = shared.wintrace },
            },
        }),
    });
    const cli_install = b.addInstallArtifact(cli, .{
        .dest_dir = .{ .override = .{ .custom = b.fmt("{s}/appdata/bin", .{name}) } },
    });
    install.dependOn(&cli_install.step);
    const cli_run = b.addRunArtifact(cli);
    cli_run.step.dependOn(&cli_install.step);
    cli_run.addPassthruArgs();
    b.step(b.fmt("cli-{s}", .{name}), b.fmt("Build and run the command line for {s} (zig build cli-{s} -- ARGS)", .{ name, name })).dependOn(&cli_run.step);

    return .{ .target = target, .gui = gui, .cli = cli, .install = install, .run = &run.step, .cli_run = &cli_run.step };
}

fn addInstaller(b: *std.Build, comptime installer_arch: payload.Arch, archs: []const Arch, shared: Shared) struct { install: *std.Build.Step, run: *std.Build.Step } {
    const compress = b.addExecutable(.{
        .name = "compress",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/compress.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        }),
    });
    const mod = b.createModule(.{
        .root_source_file = b.path("installer/installer.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = installer_arch.cpu(), .os_tag = .windows }),
        .optimize = shared.optimize,
        .imports = &.{
            .{ .name = "std", .module = shared.std },
            .{ .name = "win32", .module = shared.win32 },
            .{ .name = "wintrace", .module = shared.wintrace },
            .{ .name = "dialog", .module = shared.dialog },
        },
    });
    mod.addWin32ResourceFile(.{
        .file = b.path("src/win32.rc"),
        .include_paths = &.{shared.ico.dirname()},
    });
    inline for (comptime installer_arch.installerArches()) |payload_arch| {
        const arch = archs[@intFromEnum(payload_arch)];
        inline for (payload.files, 0..) |file, f| {
            const exe = if (comptime std.mem.startsWith(u8, file, "bin\\")) arch.cli else arch.gui;
            const source = if (comptime std.mem.endsWith(u8, file, ".pdb")) exe.getEmittedPdb() else exe.getEmittedBin();
            const run = b.addRunArtifact(compress);
            run.addFileArg(source);
            const import_name = comptime payload.importName(payload_arch, f);
            mod.addAnonymousImport(import_name, .{ .root_source_file = run.addOutputFileArg(import_name ++ ".zlib") });
        }
    }
    const installer = b.addExecutable(.{
        .name = installer_arch.installerName(),
        .root_module = mod,
        .win32_manifest = b.path("installer/installer.manifest"),
    });
    installer.subsystem = .windows;
    const install = b.addInstallArtifact(installer, .{ .dest_dir = .{ .override = .prefix } });
    b.step("installer-" ++ @tagName(installer_arch), "Build zig-out/" ++ comptime installer_arch.installerName() ++ ".exe").dependOn(&install.step);
    const run = b.addRunArtifact(installer);
    run.addPassthruArgs();
    return .{ .install = &install.step, .run = &run.step };
}

const std = @import("std");
const appicon = @import("appicon");
const payload = @import("installer/payload.zig");
