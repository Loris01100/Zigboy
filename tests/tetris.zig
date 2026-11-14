//! Test de non-régression sur Tetris : rejoue des parties au joypad, image
//! par image, et compare l'écran à des points de contrôle.
//!
//! L'émulation est déterministe : mêmes appuis aux mêmes images, même
//! partie (le hasard de Tetris vient de DIV, donc du moment des appuis).
//! Chaque point de contrôle compare une empreinte (Wyhash) du framebuffer
//! à la valeur relevée quand l'écran a été vérifié à l'œil. Pas d'image
//! de référence dans le dépôt : Tetris n'est pas libre, une empreinte de
//! 64 bits ne contient rien du jeu.
//!
//! En cas d'écart, l'image obtenue est écrite dans tetris-<point>.ppm.
//! Si le changement est voulu (correction du PPU par exemple), vérifier
//! l'image puis remplacer l'empreinte dans le script.
//!
//! ROM attendue : roms/tetris.gb (ignoré par git, un dump de ta
//! cartouche). Absente, le test est sauté, y compris en CI : la ROM n'y
//! sera jamais. Les empreintes valent pour la révision utilisée ici
//! (« TETRIS », ROM ONLY) ; une autre révision donnera d'autres écrans.
//!
//! Usage : zig build tetris (ou zig build test, qui l'inclut)
//!
//! Script, une commande par ligne ou séparées par « ; », « # » commente :
//!   wait N          N images
//!   tap BTN         appui de 3 images, relâche, puis 3 images
//!   hold BTN        enfonce (sans faire passer d'image)
//!   rel BTN         relâche
//!   drop            hold down, 70 images, rel down, 20 images : la pièce
//!                   descend vite et se pose, la suivante apparaît
//!   check NOM HASH  compare l'écran à l'empreinte HASH (hexadécimal)

const std = @import("std");
const gb = @import("gb");

const rom_path = "roms/tetris.gb";

const width = gb.ppu.screen_width;
const height = gb.ppu.screen_height;
const m_cycles_per_frame = gb.ppu.dots_per_frame / 4;

/// Du démarrage au niveau 0 d'une partie A-TYPE : copyright, Start
/// (titre), Start (1PLAYER), A (A-TYPE), droite puis A (musique B),
/// Start (niveau 0).
const menu =
    \\wait 400
    \\check copyright 40FF7A0A4ADF0CDB
    \\tap start; wait 30
    \\check titre BF0428004E4E426E
    \\tap start; wait 20
    \\tap a; wait 10; tap right; wait 10; tap a; wait 30
    \\tap start; wait 20
    \\check depart 34FE12E6B95E73F1
;

/// Une pièce par ligne, jusqu'à compléter la rangée du bas : elle
/// disparaît, LINES passe à 1 et le score de 82 à 122 (+40, une ligne au
/// niveau 0).
const line_clear = menu ++
    \\
    \\tap a; tap left; tap left; tap left; drop
    \\tap left; tap left; drop
    \\tap a; tap a; tap right; drop
    \\tap left; tap left; tap left; drop
    \\drop
    \\tap a; tap a; tap right; tap right; tap right; tap right; hold down; wait 70; rel down
    \\wait 90
    \\check ligne 351986D19CC6D607
;

/// Une partie empilée jusqu'au game over, puis Start : tableau des scores
/// (184), Start pour valider le nom, Start : nouvelle partie, terrain vide.
const game_over = menu ++
    \\
    \\wait 30; tap a; wait 2; tap left; tap left; wait 2; hold down; wait 60; rel down; wait 20
    \\tap left; drop
    \\tap a; tap right; tap right; drop
    \\tap a; tap right; tap right; tap right; tap right; drop
    \\drop
    \\tap right; tap right; drop
    \\tap left; tap left; drop
    \\tap right; drop
    \\tap left; tap left; drop
    \\tap a; tap right; tap right; tap right; tap right; tap right; drop
    \\tap right; tap right; tap right; drop
    \\tap right; drop
    \\tap left; tap left; drop
    \\tap left; tap left; drop
    \\tap right; tap right; tap right; tap right; drop
    \\tap right; drop
    \\tap right; tap right; tap right; tap right; drop
    \\tap left; tap left; drop
    \\tap right; tap right; tap right; tap right; drop
    \\tap left; tap left; drop
    \\drop; drop; drop; drop
    \\check gameover ABA5EBC8E0F7D21A
    \\wait 320; tap start; wait 60
    \\check scores FBDF18408045693B
    \\tap start; wait 60; tap start; wait 60
    \\check relance 1989D2455D6B7A4A
;

test "Tetris : menus, pièces, ligne complète" {
    try play(line_clear);
}

test "Tetris : game over puis nouvelle partie" {
    try play(game_over);
}

fn play(script: []const u8) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const rom = std.Io.Dir.cwd().readFileAlloc(io, rom_path, allocator, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer allocator.free(rom);

    const gameboy = try allocator.create(gb.GameBoy);
    defer allocator.destroy(gameboy);
    gameboy.* = gb.GameBoy.init(try gb.Cartridge.init(rom));

    var frame: u64 = 0;
    var mismatches: usize = 0;
    var lines = std.mem.tokenizeAny(u8, script, "\n;");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " ");
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const cmd = words.next() orelse continue;
        if (std.mem.eql(u8, cmd, "wait")) {
            try runFrames(gameboy, try std.fmt.parseInt(u32, words.next() orelse return error.BadScript, 10), &frame);
        } else if (std.mem.eql(u8, cmd, "tap")) {
            const button = try parseButton(words.next());
            gameboy.bus.setButton(button, true);
            try runFrames(gameboy, 3, &frame);
            gameboy.bus.setButton(button, false);
            try runFrames(gameboy, 3, &frame);
        } else if (std.mem.eql(u8, cmd, "hold") or std.mem.eql(u8, cmd, "rel")) {
            gameboy.bus.setButton(try parseButton(words.next()), cmd[0] == 'h');
        } else if (std.mem.eql(u8, cmd, "drop")) {
            gameboy.bus.setButton(.down, true);
            try runFrames(gameboy, 70, &frame);
            gameboy.bus.setButton(.down, false);
            try runFrames(gameboy, 20, &frame);
        } else if (std.mem.eql(u8, cmd, "check")) {
            const name = words.next() orelse return error.BadScript;
            const expected = try std.fmt.parseInt(u64, words.next() orelse return error.BadScript, 16);
            const actual = screenHash(&gameboy.bus.ppu.framebuffer);
            if (actual == expected) continue;
            mismatches += 1;
            const path = try std.fmt.allocPrint(allocator, "tetris-{s}.ppm", .{name});
            defer allocator.free(path);
            try writeScreen(&gameboy.bus.ppu.framebuffer, path);
            std.debug.print("\nTetris, « {s} » (image {d}) : empreinte {X:0>16}, {X:0>16} attendue, écran écrit dans {s}\n", .{ name, frame, actual, expected, path });
        } else {
            std.debug.print("commande inconnue : {s}\n", .{line});
            return error.BadScript;
        }
    }
    if (mismatches != 0) return error.TetrisMismatch;
}

fn parseButton(word: ?[]const u8) !gb.joypad.Button {
    return std.meta.stringToEnum(gb.joypad.Button, word orelse return error.BadScript) orelse error.BadScript;
}

/// Comme `runFrame` du frontend : jusqu'à la fin de l'image, ou la durée
/// d'une image si l'écran est éteint.
fn runFrames(gameboy: *gb.GameBoy, n: u32, frame: *u64) !void {
    const ppu = &gameboy.bus.ppu;
    for (0..n) |_| {
        ppu.frame_ready = false;
        var cycles: u32 = 0;
        while (!ppu.frame_ready and cycles < m_cycles_per_frame) {
            cycles += gameboy.step() catch |err| {
                const cpu = &gameboy.cpu;
                std.debug.print("PC={X:0>4} opcode {X:0>2} : {s}\n", .{ cpu.pc, gameboy.bus.read(cpu.pc), @errorName(err) });
                return err;
            };
        }
    }
    frame.* += n;
}

/// Empreinte de l'écran : les nuances (0 à 3) une par octet, ligne par
/// ligne. On recopie plutôt que de hacher la mémoire du tableau de u2,
/// dont les bits de remplissage ne sont pas garantis.
fn screenHash(framebuffer: *const [height][width]u2) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (framebuffer) |row| {
        var bytes: [width]u8 = undefined;
        for (row, &bytes) |shade, *byte| byte.* = shade;
        hasher.update(&bytes);
    }
    return hasher.final();
}

fn writeScreen(framebuffer: *const [height][width]u2, path: []const u8) !void {
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buf);
    try gb.writePpm(framebuffer, &file_writer.interface);
    try file_writer.interface.flush();
}
