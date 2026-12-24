const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "balloon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = false,
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the balloon microVM");
    run_step.dependOn(&run_cmd.step);

    // Optional freestanding x86_64 Zig test guest compiled to ELF64.
    const guest_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
    });
    const guest_exe = b.addExecutable(.{
        .name = "guest-hello.elf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("guest/hello.zig"),
            .target = guest_target,
            .optimize = .ReleaseSmall,
            .code_model = .kernel,
            .red_zone = false,
        }),
    });
    guest_exe.setLinkerScript(b.path("guest/linker.ld"));
    const install_guest = b.addInstallArtifact(guest_exe, .{});
    const guest_step = b.step("guest", "Build the freestanding x86_64 Zig test guest ELF64");
    guest_step.dependOn(&install_guest.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = false,
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit and KVM ABI tests");
    test_step.dependOn(&run_tests.step);
}
