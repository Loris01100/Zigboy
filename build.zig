const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Cœur de l'émulateur. Aucune dépendance (pas de lib graphique) :
    // ne jamais ajouter d'`imports` ici, le frontend importe `gb`, pas l'inverse.
    const gb = b.addModule("gb", .{
        .root_source_file = b.path("src/gb/gameboy.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Frontend SDL3 (src/frontend) : le seul à importer le paquet `sdl`,
    // compilé depuis les sources C par le paquet castholm/SDL. Les en-têtes
    // sont traduits en Zig par translate-c (module `c`).
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/frontend/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gb", .module = gb },
        },
    });
    const sdl_dep = b.dependency("sdl", .{ .target = target, .optimize = optimize });
    const sdl_lib = sdl_dep.artifact("SDL3");
    exe_mod.linkLibrary(sdl_lib);
    const sdl_c = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("sdl.h",
            \\#define SDL_DISABLE_OLD_NAMES
            \\#include <SDL3/SDL.h>
        ),
        .target = target,
        .optimize = optimize,
    });
    sdl_c.addIncludePath(sdl_lib.getEmittedIncludeTree());
    exe_mod.addImport("c", sdl_c.createModule());
    const exe = b.addExecutable(.{ .name = "Zigboy", .root_module = exe_mod });
    b.installArtifact(exe);

    // zig build run -- <rom>
    const run_step = b.step("run", "Lance l'émulateur");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // zig build test : tests du cœur et de la partie du frontend qui ne
    // touche pas à SDL (palette.zig, keymap.zig, pacing.zig, save.zig,
    // audio.zig). Le
    // paquet SDL est téléchargé (la configuration le déclare) mais rien ici
    // ne le compile : la CI n'a besoin ni de X11 ni de Wayland.
    const test_step = b.step("test", "Lance les tests");
    const gb_tests = b.addTest(.{ .root_module = gb });
    test_step.dependOn(&b.addRunArtifact(gb_tests).step);
    const frontend_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/frontend/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gb", .module = gb }},
    }) });
    test_step.dependOn(&b.addRunArtifact(frontend_tests).step);

    // Harnais Blargg (tests/blargg.zig) et dmg-acid2 + cgb-acid2 (tests/acid2.zig),
    // dans `zig build test` tous les deux. ReleaseSafe : des dizaines de
    // millions d'instructions par ROM, et les dépassements d'entier dans le
    // cœur restent détectés. ROMs dans test-roms/, tests sautés si elles
    // manquent, sauf avec -Drequire-test-roms (utilisé en CI) : une ROM
    // manquante fait alors échouer.
    const require_test_roms = b.option(bool, "require-test-roms", "Échoue si une ROM de test manque") orelse false;
    const test_rom_options = b.addOptions();
    test_rom_options.addOption(bool, "require_test_roms", require_test_roms);
    const safe_optimize: std.builtin.OptimizeMode = .ReleaseSafe;
    const gb_safe = b.createModule(.{
        .root_source_file = b.path("src/gb/gameboy.zig"),
        .target = target,
        .optimize = safe_optimize,
    });

    const blargg_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/blargg.zig"),
            .target = target,
            .optimize = safe_optimize,
            .imports = &.{
                .{ .name = "gb", .module = gb_safe },
                .{ .name = "build_options", .module = test_rom_options.createModule() },
            },
        }),
    });
    const blargg_cmd = b.addRunArtifact(blargg_tests);
    blargg_cmd.setCwd(b.path("."));
    // Les ROMs sont lues à l'exécution, hors du suivi du cache de Zig :
    // sans ça, un résultat en cache masquerait une ROM ajoutée ou retirée.
    blargg_cmd.has_side_effects = true;
    test_step.dependOn(&blargg_cmd.step);
    // zig build blargg : seulement les ROMs de Blargg.
    const blargg_step = b.step("blargg", "Lance les ROMs de test de Blargg (CPU, son, bug de l'OAM)");
    blargg_step.dependOn(&blargg_cmd.step);

    // zig build acid2 : seulement dmg-acid2, cgb-acid2 (et le décodeur PNG).
    const acid2_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/acid2.zig"),
            .target = target,
            .optimize = safe_optimize,
            .imports = &.{
                .{ .name = "gb", .module = gb_safe },
                .{ .name = "build_options", .module = test_rom_options.createModule() },
            },
        }),
    });
    const acid2_cmd = b.addRunArtifact(acid2_tests);
    acid2_cmd.setCwd(b.path("."));
    acid2_cmd.has_side_effects = true;
    test_step.dependOn(&acid2_cmd.step);
    const acid2_step = b.step("acid2", "Compare l'écran de dmg-acid2 et cgb-acid2 aux références");
    acid2_step.dependOn(&acid2_cmd.step);

    // zig build mooneye : ROMs mooneye MBC, timer et quelques autres (tests/mooneye.zig),
    // aussi dans `zig build test`. Mêmes règles que Blargg pour les ROMs.
    const mooneye_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/mooneye.zig"),
            .target = target,
            .optimize = safe_optimize,
            .imports = &.{
                .{ .name = "gb", .module = gb_safe },
                .{ .name = "build_options", .module = test_rom_options.createModule() },
            },
        }),
    });
    const mooneye_cmd = b.addRunArtifact(mooneye_tests);
    mooneye_cmd.setCwd(b.path("."));
    mooneye_cmd.has_side_effects = true;
    test_step.dependOn(&mooneye_cmd.step);
    const mooneye_step = b.step("mooneye", "Lance les ROMs de test mooneye (MBC, timer, STAT)");
    mooneye_step.dependOn(&mooneye_cmd.step);

    // zig build tetris : parties de Tetris rejouées (tests/tetris.zig).
    // ROM dans roms/ (non libre) : test sauté si elle manque, même avec
    // -Drequire-test-roms, puisque la CI ne l'aura jamais.
    const tetris_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/tetris.zig"),
            .target = target,
            .optimize = safe_optimize,
            .imports = &.{.{ .name = "gb", .module = gb_safe }},
        }),
    });
    const tetris_cmd = b.addRunArtifact(tetris_tests);
    tetris_cmd.setCwd(b.path("."));
    tetris_cmd.has_side_effects = true;
    test_step.dependOn(&tetris_cmd.step);
    const tetris_step = b.step("tetris", "Rejoue des parties de Tetris et compare l'écran");
    tetris_step.dependOn(&tetris_cmd.step);

    // zig build pokemon : intro et écran titre de Pokémon Rouge
    // (tests/pokemon.zig). Comme Tetris : sauté si la ROM manque.
    const pokemon_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/pokemon.zig"),
            .target = target,
            .optimize = safe_optimize,
            .imports = &.{.{ .name = "gb", .module = gb_safe }},
        }),
    });
    const pokemon_cmd = b.addRunArtifact(pokemon_tests);
    pokemon_cmd.setCwd(b.path("."));
    pokemon_cmd.has_side_effects = true;
    test_step.dependOn(&pokemon_cmd.step);
    const pokemon_step = b.step("pokemon", "Rejoue l'intro de Pokémon Rouge et compare l'écran");
    pokemon_step.dependOn(&pokemon_cmd.step);

    // zig build crystal : nouvelle partie de Pokémon Cristal, en mode GBC
    // (tests/crystal.zig). Comme Tetris : sauté si la ROM manque.
    const crystal_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/crystal.zig"),
            .target = target,
            .optimize = safe_optimize,
            .imports = &.{.{ .name = "gb", .module = gb_safe }},
        }),
    });
    const crystal_cmd = b.addRunArtifact(crystal_tests);
    crystal_cmd.setCwd(b.path("."));
    crystal_cmd.has_side_effects = true;
    test_step.dependOn(&crystal_cmd.step);
    const crystal_step = b.step("crystal", "Rejoue une nouvelle partie de Pokémon Cristal (GBC) et compare l'écran");
    crystal_step.dependOn(&crystal_cmd.step);

    // zig build sst [-- 27 cb37] : SingleStepTests du CPU.
    // Données à cloner dans test-roms/sm83 (ignoré par git, voir tests/sst.zig).
    // Toujours en ReleaseSafe : 500 000 cas passent vite, et les
    // dépassements d'entier dans le CPU restent détectés.
    const sst = b.addExecutable(.{
        .name = "sst",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sst.zig"),
            .target = target,
            .optimize = safe_optimize,
            .imports = &.{.{ .name = "gb", .module = gb_safe }},
        }),
    });
    const sst_step = b.step("sst", "Lance les SingleStepTests du CPU");
    const sst_cmd = b.addRunArtifact(sst);
    sst_cmd.setCwd(b.path("."));
    sst_cmd.addArg("test-roms/sm83/v1");
    sst_cmd.addPassthruArgs();
    sst_step.dependOn(&sst_cmd.step);

    // zig build doctor -- <rom.gb> <journal.log> : journal pour Gameboy Doctor
    // (voir tests/doctor.zig). ReleaseFast : plusieurs millions de lignes.
    const doctor = b.addExecutable(.{
        .name = "doctor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/doctor.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "gb", .module = b.createModule(.{
                .root_source_file = b.path("src/gb/gameboy.zig"),
                .target = target,
                .optimize = .ReleaseFast,
            }) }},
        }),
    });
    const doctor_step = b.step("doctor", "Écrit le journal Gameboy Doctor d'une ROM");
    const doctor_cmd = b.addRunArtifact(doctor);
    doctor_cmd.setCwd(b.path("."));
    doctor_cmd.addPassthruArgs();
    doctor_step.dependOn(&doctor_cmd.step);
}
