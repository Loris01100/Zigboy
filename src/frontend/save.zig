//! Fichier de sauvegarde (.sav) d'une cartouche à pile. Sans dépendance à
//! SDL : testé par `zig build test`.
//!
//! Le cœur ne touche pas au disque : il fournit le contenu du fichier
//! (`saveFile`, la RAM suivie de l'horloge pour une cartouche qui en a
//! une), le relit (`loadSave`) et tient un indicateur `ram_dirty`. Ce
//! module fait le reste :
//! - au démarrage, `load` recharge <rom>.sav s'il existe ;
//! - `AutoSave` décide quand réécrire le fichier : environ 2 s après la
//!   dernière écriture du jeu dans la RAM, et à la fermeture ;
//! - `write` écrit de façon atomique : dans <rom>.sav.tmp, puis renommage
//!   en <rom>.sav. Un plantage pendant l'écriture laisse l'ancien fichier
//!   intact.

const std = @import("std");
const gb = @import("gb");

/// Délai entre la dernière écriture du jeu dans la RAM et l'écriture du
/// fichier. Un jeu écrit sa sauvegarde en plusieurs fois : on attend qu'il
/// ait fini plutôt que d'écrire un fichier à moitié à jour.
pub const delay_ns: u64 = 2 * std.time.ns_per_s;

/// Chemin du .sav : celui de la ROM, extension remplacée par `.sav`
/// (roms/pokemon.gb → roms/pokemon.sav). Sans extension, `.sav` est ajouté.
pub fn savePath(allocator: std.mem.Allocator, rom_path: []const u8) ![]u8 {
    return withExtension(allocator, rom_path, ".sav");
}

/// Chemin de la sauvegarde d'état : comme `savePath`, avec `.state`.
pub fn statePath(allocator: std.mem.Allocator, rom_path: []const u8) ![]u8 {
    return withExtension(allocator, rom_path, ".state");
}

fn withExtension(allocator: std.mem.Allocator, rom_path: []const u8, ext: []const u8) ![]u8 {
    const old = std.fs.path.extension(rom_path);
    const stem = rom_path[0 .. rom_path.len - old.len];
    return std.mem.concat(allocator, u8, &.{ stem, ext });
}

pub const LoadError = error{SaveSizeMismatch} || std.Io.Dir.ReadFileAllocError;

/// Recharge la cartouche depuis `path`, à l'heure Unix `now` (l'horloge
/// d'une cartouche qui en a une rattrape le temps écoulé depuis
/// l'écriture du fichier). Renvoie `false` si le fichier n'existe pas
/// (première partie), `true` s'il a été chargé. Un fichier d'une taille
/// inattendue est refusé (`error.SaveSizeMismatch`) : rien ne change.
pub fn load(io: std.Io, dir: std.Io.Dir, path: []const u8, allocator: std.mem.Allocator, cart: *gb.Cartridge, now: i64) LoadError!bool {
    // Une taille de plus que le plus grand fichier possible suffit pour
    // détecter un fichier trop long sans tout lire.
    const bytes = dir.readFileAlloc(io, path, allocator, .limited(cart.saveSize() + 1)) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.StreamTooLong => return error.SaveSizeMismatch,
        else => return err,
    };
    defer allocator.free(bytes);
    try cart.loadSave(bytes, now);
    return true;
}

/// L'heure Unix actuelle, en secondes, pour l'horloge des cartouches.
pub fn unixNow(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
}

/// Écrit `bytes` dans `path` de façon atomique : écriture complète dans
/// `<path>.tmp`, synchronisation sur le disque, puis renommage, qui
/// remplace l'ancien fichier d'un coup.
pub fn write(io: std.Io, dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path});

    {
        var file = try dir.createFile(io, tmp_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        // Sans ça, le renommage pourrait atteindre le disque avant les
        // données : après une coupure de courant, un .sav vide.
        try file.sync(io);
    }
    try std.Io.Dir.rename(dir, tmp_path, dir, path, io);
}

/// Quand écrire le .sav. On lui signale chaque image (`update`) avec
/// l'heure actuelle ; il répond `true` quand il est temps d'écrire.
/// Sans dépendance au temps réel : testable avec des heures inventées.
pub const AutoSave = struct {
    /// Heure (ns) de la dernière écriture du jeu dans la RAM pas encore
    /// enregistrée, ou `null` si le fichier est à jour.
    pending_since: ?u64 = null,

    /// À appeler une fois par image. Lit et remet à zéro `ram_dirty` du
    /// cœur ; renvoie `true` si `delay_ns` se sont écoulées depuis la
    /// dernière écriture dans la RAM. L'appelant écrit alors le fichier et
    /// appelle `saved`.
    pub fn update(self: *AutoSave, cart: *gb.Cartridge, now: u64) bool {
        if (cart.ramDirty()) {
            cart.clearRamDirty();
            self.pending_since = now;
        }
        const since = self.pending_since orelse return false;
        return now - since >= delay_ns;
    }

    /// Des modifications attendent-elles d'être écrites ? Lit aussi
    /// `ram_dirty`, pour une écriture faite depuis le dernier `update`.
    pub fn pending(self: *const AutoSave, cart: *const gb.Cartridge) bool {
        return self.pending_since != null or cart.ramDirty();
    }

    /// Le fichier vient d'être écrit avec la RAM actuelle.
    pub fn saved(self: *AutoSave, cart: *gb.Cartridge) void {
        self.pending_since = null;
        cart.clearRamDirty();
    }
};

// --- Tests ---

const testing = std.testing;

/// ROM minimale : en-tête avec le type de cartouche et la taille de RAM.
fn testRom(cart_type: u8, ram_code: u8) [0x8000]u8 {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x0147] = cart_type;
    rom[0x0149] = ram_code;
    rom[0x014D] = gb.cartridge.computeChecksum(&rom);
    return rom;
}

/// Le jeu active la RAM puis écrit `value` à son début.
fn gameWrite(cart: *gb.Cartridge, value: u8) void {
    cart.write(0x0000, 0x0A);
    cart.write(0xA000, value);
}

test "savePath remplace l'extension" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "roms/pokemon.gb", "roms/pokemon.sav" },
        .{ "roms/pokemon.gbc", "roms/pokemon.sav" },
        .{ "pokemon", "pokemon.sav" },
        .{ "roms/v1.2/jeu.gb", "roms/v1.2/jeu.sav" },
    };
    for (cases) |case| {
        const got = try savePath(a, case[0]);
        defer a.free(got);
        try testing.expectEqualStrings(case[1], got);
    }
    const state = try statePath(a, "roms/pokemon.gb");
    defer a.free(state);
    try testing.expectEqualStrings("roms/pokemon.state", state);
}

test "AutoSave attend 2 s après la dernière écriture dans la RAM" {
    var rom = testRom(0x13, 0x02); // MBC3 + RAM + pile, 8 Kio
    var cart = try gb.Cartridge.init(&rom);
    var auto: AutoSave = .{};

    // Rien d'écrit : jamais d'enregistrement.
    try testing.expect(!auto.update(&cart, 0));
    try testing.expect(!auto.update(&cart, 10 * delay_ns));
    try testing.expect(!auto.pending(&cart));

    const t0 = 100 * delay_ns;
    gameWrite(&cart, 1);
    try testing.expect(auto.pending(&cart));
    try testing.expect(!auto.update(&cart, t0));
    try testing.expect(!cart.ramDirty()); // lu et remis à zéro

    // Une nouvelle écriture repousse l'échéance.
    gameWrite(&cart, 2);
    try testing.expect(!auto.update(&cart, t0 + delay_ns));
    try testing.expect(!auto.update(&cart, t0 + 2 * delay_ns - 1));
    try testing.expect(auto.update(&cart, t0 + 2 * delay_ns));

    auto.saved(&cart);
    try testing.expect(!auto.pending(&cart));
    try testing.expect(!auto.update(&cart, t0 + 10 * delay_ns));
}

test "write puis load : aller-retour, sans fichier .tmp restant" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var rom = testRom(0x03, 0x02); // MBC1 + RAM + pile, 8 Kio
    var cart = try gb.Cartridge.init(&rom);
    gameWrite(&cart, 0x5A);
    try write(io, tmp.dir, "jeu.sav", cart.ram());
    // Réécriture par-dessus un fichier existant.
    gameWrite(&cart, 0xA5);
    try write(io, tmp.dir, "jeu.sav", cart.ram());
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "jeu.sav.tmp", .{}));

    var other = try gb.Cartridge.init(&rom);
    try testing.expect(try load(io, tmp.dir, "jeu.sav", a, &other, 0));
    try testing.expectEqualSlices(u8, cart.ram(), other.ram());
    try testing.expectEqual(0xA5, other.ram()[0]);
}

test "load : fichier absent ou de mauvaise taille" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var rom = testRom(0x03, 0x02);
    var cart = try gb.Cartridge.init(&rom);
    gameWrite(&cart, 0x77);
    cart.clearRamDirty();

    try testing.expect(!try load(io, tmp.dir, "absent.sav", a, &cart, 0));

    // Trop long (horloge de 48 octets, mais la cartouche n'en a pas),
    // trop court : refusés, RAM intacte.
    const long: [0x2000 + 48]u8 = @splat(0xFF);
    try tmp.dir.writeFile(io, .{ .sub_path = "long.sav", .data = &long });
    try testing.expectError(error.SaveSizeMismatch, load(io, tmp.dir, "long.sav", a, &cart, 0));
    try tmp.dir.writeFile(io, .{ .sub_path = "court.sav", .data = long[0..100] });
    try testing.expectError(error.SaveSizeMismatch, load(io, tmp.dir, "court.sav", a, &cart, 0));
    try testing.expectEqual(0x77, cart.ram()[0]);
    try testing.expect(!cart.ramDirty());
}

test "write puis load : cartouche à horloge, le temps écoulé est rattrapé" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var rom = testRom(0x10, 0x02); // MBC3 + horloge + RAM + pile, 8 Kio
    var cart = try gb.Cartridge.init(&rom);
    gameWrite(&cart, 0x42);
    cart.write(0x4000, 0x09);
    cart.write(0xA000, 10); // 10 minutes
    var buf: [0x2000 + 48]u8 = undefined;
    try write(io, tmp.dir, "jeu.sav", cart.saveFile(1000, &buf));

    var other = try gb.Cartridge.init(&rom);
    try testing.expect(try load(io, tmp.dir, "jeu.sav", a, &other, 1000 + 5 * 60));
    try testing.expectEqual(0x42, other.ram()[0]);
    other.write(0x0000, 0x0A);
    other.write(0x6000, 0x00);
    other.write(0x6000, 0x01);
    other.write(0x4000, 0x09);
    try testing.expectEqual(15, other.read(0xA000));
}
