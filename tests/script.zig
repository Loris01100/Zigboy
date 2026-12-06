//! Pilote automatique commun aux tests de jeux (tetris.zig, pokemon.zig,
//! crystal.zig) :
//! rejoue un script de joypad image par image et compare l'écran à des
//! points de contrôle.
//!
//! L'émulation est déterministe : mêmes appuis aux mêmes images, même
//! partie (le hasard des jeux vient en général de DIV, donc du moment des
//! appuis). Chaque point de contrôle compare une empreinte (Wyhash) du
//! framebuffer à la valeur relevée quand l'écran a été vérifié à l'œil.
//! Pas d'image de référence dans le dépôt : les jeux ne sont pas libres,
//! une empreinte de 64 bits ne contient rien d'eux.
//!
//! Le modèle suit l'en-tête de la ROM (`Model.detect`) : un jeu GBC tourne
//! en mode GBC et l'empreinte porte sur `color_framebuffer` (RGB555),
//! un jeu Game Boy sur `framebuffer` (nuances 0 à 3).
//!
//! En cas d'écart, l'image obtenue est écrite dans <nom>-<point>.ppm. Si
//! le changement est voulu (correction du PPU par exemple), vérifier
//! l'image puis remplacer l'empreinte dans le script.
//!
//! Script, une commande par ligne ou séparées par « ; », « # » commente :
//!   wait N          N images
//!   tap BTN         appui de 3 images, relâche, puis 3 images
//!   hold BTN        enfonce (sans faire passer d'image)
//!   rel BTN         relâche
//!   check NOM HASH  compare l'écran à l'empreinte HASH (hexadécimal)
//! Chaque jeu peut ajouter des macros (`Macro`) : un mot qui remplace une
//! suite de commandes.

const std = @import("std");
const gb = @import("gb");

const width = gb.ppu.screen_width;
const height = gb.ppu.screen_height;
const m_cycles_per_frame = gb.ppu.dots_per_frame / 4;

/// Un mot du script remplacé par d'autres commandes (sans macro dedans).
pub const Macro = struct { name: []const u8, body: []const u8 };

/// Charge `rom_path` (test sauté si elle manque, CI comprise : les ROMs
/// de jeux n'y seront jamais), puis exécute `script`. `name` préfixe les
/// messages et les images écrites en cas d'écart. La RAM de la cartouche
/// part de zéro : aucune sauvegarde n'est lue.
pub fn play(name: []const u8, rom_path: []const u8, script: []const u8, macros: []const Macro) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const rom = std.Io.Dir.cwd().readFileAlloc(io, rom_path, allocator, .limited(8 * 1024 * 1024 + 1)) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer allocator.free(rom);

    const gameboy = try allocator.create(gb.GameBoy);
    defer allocator.destroy(gameboy);
    const model = gb.Model.detect((try gb.cartridge.Header.parse(rom)).cgb_flag);
    gameboy.* = gb.GameBoy.initModel(try gb.Cartridge.init(rom), model);

    var player: Player = .{ .gameboy = gameboy, .name = name, .macros = macros };
    try player.run(script, true);
    if (player.mismatches != 0) return error.ScreenMismatch;
}

const Player = struct {
    gameboy: *gb.GameBoy,
    name: []const u8,
    macros: []const Macro,
    frame: u64 = 0,
    mismatches: usize = 0,

    fn run(self: *Player, script: []const u8, allow_macros: bool) !void {
        const gameboy = self.gameboy;
        var lines = std.mem.tokenizeAny(u8, script, "\n;");
        lines: while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " ");
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const cmd = words.next() orelse continue;
            if (allow_macros) {
                for (self.macros) |macro| if (std.mem.eql(u8, cmd, macro.name)) {
                    try self.run(macro.body, false);
                    continue :lines;
                };
            }
            if (std.mem.eql(u8, cmd, "wait")) {
                try self.runFrames(try std.fmt.parseInt(u32, words.next() orelse return error.BadScript, 10));
            } else if (std.mem.eql(u8, cmd, "tap")) {
                const button = try parseButton(words.next());
                gameboy.bus.setButton(button, true);
                try self.runFrames(3);
                gameboy.bus.setButton(button, false);
                try self.runFrames(3);
            } else if (std.mem.eql(u8, cmd, "hold") or std.mem.eql(u8, cmd, "rel")) {
                gameboy.bus.setButton(try parseButton(words.next()), cmd[0] == 'h');
            } else if (std.mem.eql(u8, cmd, "check")) {
                const point = words.next() orelse return error.BadScript;
                const expected = try std.fmt.parseInt(u64, words.next() orelse return error.BadScript, 16);
                try self.check(point, expected);
            } else {
                std.debug.print("commande inconnue : {s}\n", .{line});
                return error.BadScript;
            }
        }
    }

    fn check(self: *Player, point: []const u8, expected: u64) !void {
        const ppu = &self.gameboy.bus.ppu;
        const actual = if (ppu.cgb) colorScreenHash(&ppu.color_framebuffer) else screenHash(&ppu.framebuffer);
        if (actual == expected) return;
        self.mismatches += 1;
        const allocator = std.testing.allocator;
        const path = try std.fmt.allocPrint(allocator, "{s}-{s}.ppm", .{ self.name, point });
        defer allocator.free(path);
        try writeScreen(ppu, path);
        std.debug.print("\n{s}, « {s} » (image {d}) : empreinte {X:0>16}, {X:0>16} attendue, écran écrit dans {s}\n", .{ self.name, point, self.frame, actual, expected, path });
    }

    /// Comme `runFrame` du frontend : jusqu'à la fin de l'image, ou la
    /// durée d'une image si l'écran est éteint (deux fois plus de M-cycles
    /// en double vitesse).
    fn runFrames(self: *Player, n: u32) !void {
        const gameboy = self.gameboy;
        const ppu = &gameboy.bus.ppu;
        for (0..n) |_| {
            ppu.frame_ready = false;
            var cycles: u32 = 0;
            while (!ppu.frame_ready and cycles < m_cycles_per_frame * @as(u32, if (gameboy.bus.double_speed) 2 else 1)) {
                cycles += gameboy.step();
                if (gameboy.cpu.locked) {
                    std.debug.print("PC={X:0>4} : CPU bloqué par un opcode illégal\n", .{gameboy.cpu.pc});
                    return error.CpuLocked;
                }
            }
        }
        self.frame += n;
    }
};

fn parseButton(word: ?[]const u8) !gb.joypad.Button {
    return std.meta.stringToEnum(gb.joypad.Button, word orelse return error.BadScript) orelse error.BadScript;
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

/// Empreinte de l'écran GBC : chaque couleur RGB555 sur deux octets
/// (petit-boutiste), ligne par ligne, pour la même raison.
fn colorScreenHash(framebuffer: *const [height][width]gb.ppu.Rgb555) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (framebuffer) |row| {
        var bytes: [width * 2]u8 = undefined;
        for (row, 0..) |color, x| std.mem.writeInt(u16, bytes[2 * x ..][0..2], color, .little);
        hasher.update(&bytes);
    }
    return hasher.final();
}

fn writeScreen(ppu: *const gb.ppu.Ppu, path: []const u8) !void {
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buf);
    if (ppu.cgb)
        try gb.ppm.writePpmColor(&ppu.color_framebuffer, &file_writer.interface)
    else
        try gb.writePpm(&ppu.framebuffer, &file_writer.interface);
    try file_writer.interface.flush();
}
