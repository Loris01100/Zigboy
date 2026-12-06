//! Cartouche : lecture de l'en-tête et accès à la ROM.
//!
//! L'en-tête occupe 0x0100..0x014F. On ne garde que les champs utiles :
//!   0x0134..0x0143  titre (ASCII, complété par des 0)
//!   0x0143          drapeau Game Boy Color (0x80, 0xC0), qui prend alors
//!                   la place du dernier caractère du titre
//!   0x0147          type de cartouche (contrôleur mémoire)
//!   0x0148          taille de la ROM (32 Kio << n)
//!   0x0149          taille de la RAM externe
//!   0x014D          checksum de l'en-tête (0x0134..0x014C)

const std = @import("std");
const state = @import("state.zig");
pub const rtc = @import("rtc.zig");
const Rtc = rtc.Rtc;

pub const Error = error{
    /// Le fichier est trop court pour contenir un en-tête.
    RomTooSmall,
    /// Le checksum en 0x014D ne correspond pas à celui calculé.
    /// La console refuse de démarrer dans ce cas.
    InvalidChecksum,
    /// Type de cartouche (0x0147) non géré pour l'instant.
    UnsupportedCartridge,
};

const title_start = 0x0134;
const title_end = 0x0144; // exclu
const cgb_flag_addr = 0x0143;
const type_addr = 0x0147;
const rom_size_addr = 0x0148;
const ram_size_addr = 0x0149;
const checksum_addr = 0x014D;
const header_end = 0x0150;

/// Logo Nintendo en 0x0104..0x0133, vérifié par la ROM de boot.
const logo_addr = 0x0104;
const logo = [48]u8{
    0xCE, 0xED, 0x66, 0x66, 0xCC, 0x0D, 0x00, 0x0B, 0x03, 0x73, 0x00, 0x83,
    0x00, 0x0C, 0x00, 0x0D, 0x00, 0x08, 0x11, 0x1F, 0x88, 0x89, 0x00, 0x0E,
    0xDC, 0xCC, 0x6E, 0xE6, 0xDD, 0xDD, 0xD9, 0x99, 0xBB, 0xBB, 0x67, 0x63,
    0x6E, 0x0E, 0xEC, 0xCC, 0xDD, 0xDC, 0x99, 0x9F, 0xBB, 0xB9, 0x33, 0x3E,
};

pub const Header = struct {
    /// Titre sans les 0 de remplissage. Pointe dans la ROM.
    title: []const u8,
    /// Octet 0x0143 : bit 7 à 1 pour un jeu qui connaît la Game Boy Color
    /// (voir `Model.detect`). Dans un vieux jeu, c'est une lettre du titre.
    cgb_flag: u8,
    cartridge_type: u8,
    rom_size: usize,
    ram_size: usize,
    checksum: u8,

    pub fn parse(rom: []const u8) Error!Header {
        if (rom.len < header_end) return error.RomTooSmall;

        const cgb_flag = rom[cgb_flag_addr];
        // Avec le drapeau GBC, le titre s'arrête avant lui.
        const end: usize = if (cgb_flag & 0x80 != 0) cgb_flag_addr else title_end;
        const header: Header = .{
            .title = std.mem.sliceTo(rom[title_start..end], 0),
            .cgb_flag = cgb_flag,
            .cartridge_type = rom[type_addr],
            .rom_size = @as(usize, 32 * 1024) << @intCast(@min(rom[rom_size_addr], 8)),
            .ram_size = ramSize(rom[ram_size_addr]),
            .checksum = rom[checksum_addr],
        };
        if (computeChecksum(rom) != header.checksum) return error.InvalidChecksum;
        return header;
    }

    /// Nom lisible du type de cartouche (0x0147).
    pub fn typeName(self: Header) []const u8 {
        return switch (self.cartridge_type) {
            0x00 => "ROM ONLY",
            0x01 => "MBC1",
            0x02 => "MBC1+RAM",
            0x03 => "MBC1+RAM+BATTERY",
            0x05 => "MBC2",
            0x06 => "MBC2+BATTERY",
            0x0F => "MBC3+TIMER+BATTERY",
            0x10 => "MBC3+TIMER+RAM+BATTERY",
            0x11 => "MBC3",
            0x12 => "MBC3+RAM",
            0x13 => "MBC3+RAM+BATTERY",
            0x19 => "MBC5",
            0x1A => "MBC5+RAM",
            0x1B => "MBC5+RAM+BATTERY",
            0x1C => "MBC5+RUMBLE",
            0x1D => "MBC5+RUMBLE+RAM",
            0x1E => "MBC5+RUMBLE+RAM+BATTERY",
            else => "inconnu",
        };
    }
};

/// Algorithme du boot ROM : x = x - rom[i] - 1 sur 0x0134..0x014C.
/// Suppose `rom.len >= 0x014D`.
pub fn computeChecksum(rom: []const u8) u8 {
    var x: u8 = 0;
    for (rom[title_start..checksum_addr]) |byte| x = x -% byte -% 1;
    return x;
}

fn ramSize(code: u8) usize {
    return switch (code) {
        0x02 => 8 * 1024,
        0x03 => 32 * 1024,
        0x04 => 128 * 1024,
        0x05 => 64 * 1024,
        else => 0, // 0x00 : aucune ; 0x01 : non utilisé
    };
}

/// Cartouche sans contrôleur : 32 Kio de ROM mappés en 0x0000..0x7FFF.
pub const RomOnly = struct {
    rom: []const u8,

    pub fn read(self: RomOnly, addr: u16) u8 {
        // 0xA000..0xBFFF (RAM externe) : absente, lue comme 0xFF.
        return if (addr < 0x8000 and addr < self.rom.len) self.rom[addr] else 0xFF;
    }

    pub fn write(self: *RomOnly, addr: u16, value: u8) void {
        // La ROM est en lecture seule : les écritures sont ignorées.
        _ = self;
        _ = addr;
        _ = value;
    }
};

/// Taille d'une banque de ROM : la fenêtre 0x4000..0x7FFF.
const rom_bank_size = 0x4000;
/// Taille d'une banque de RAM externe : la fenêtre 0xA000..0xBFFF.
const ram_bank_size = 0x2000;

/// MBC1 : jusqu'à 2 Mio de ROM (128 banques) et 32 Kio de RAM (4 banques).
///
/// Écritures dans la zone ROM = registres du contrôleur :
///   0x0000..0x1FFF  RAM activée si l'octet de poids faible vaut 0xA
///   0x2000..0x3FFF  bank1 : 5 bits bas du numéro de banque ROM (0 → 1)
///   0x4000..0x5FFF  bank2 : 2 bits, bits 5-6 de la banque ROM ou banque RAM
///   0x6000..0x7FFF  mode : 0 = bank2 ne sert qu'en 0x4000..0x7FFF,
///                   1 = bank2 s'applique aussi à 0x0000..0x3FFF et à la RAM
///
/// MBC1M (cartouches multi-jeux de 1 Mio, voir `isMulticart`) : le bit 4
/// de bank1 n'est pas câblé et bank2 donne les bits 4-5 du numéro de
/// banque. Chaque jeu tient ainsi dans 16 banques, choisies par bank2.
pub const Mbc1 = struct {
    pub const max_ram_size = 4 * ram_bank_size;

    rom: []const u8,
    /// Taille utile de `ram` (0 si la cartouche n'a pas de RAM).
    ram_size: usize,
    ram: [max_ram_size]u8 = @splat(0),
    /// Vrai dès qu'une écriture atteint la RAM : la sauvegarde est à refaire.
    ram_dirty: bool = false,
    ram_enabled: bool = false,
    bank1: u5 = 1,
    bank2: u2 = 0,
    mode: u1 = 0,
    /// Câblage MBC1M. Tiré de la ROM : pas écrit dans les états.
    multicart: bool,

    pub fn init(rom: []const u8, ram_size: usize) Mbc1 {
        return .{
            .rom = rom,
            .ram_size = @min(ram_size, max_ram_size),
            .multicart = isMulticart(rom),
        };
    }

    /// L'en-tête ne distingue pas une MBC1M d'une MBC1. On la reconnaît
    /// comme les autres émulateurs : 1 Mio de ROM, et le logo Nintendo
    /// (0x0104..0x0133) répété au début du deuxième jeu, en banque 0x10.
    pub fn isMulticart(rom: []const u8) bool {
        if (rom.len != 64 * rom_bank_size) return false;
        return std.mem.eql(u8, rom[logo_addr..][0..logo.len], &logo) and
            std.mem.eql(u8, rom[0x10 * rom_bank_size + logo_addr ..][0..logo.len], &logo);
    }

    pub fn read(self: *const Mbc1, addr: u16) u8 {
        return switch (addr) {
            0x0000...0x3FFF => self.readRom(self.lowBank(), addr),
            0x4000...0x7FFF => self.readRom(self.highBank(), addr - 0x4000),
            0xA000...0xBFFF => if (self.ramIndex(addr)) |i| self.ram[i] else 0xFF,
            else => 0xFF,
        };
    }

    pub fn write(self: *Mbc1, addr: u16, value: u8) void {
        switch (addr) {
            0x0000...0x1FFF => self.ram_enabled = (value & 0x0F) == 0x0A,
            0x2000...0x3FFF => {
                // Règle « 0 devient 1 » : elle ne regarde que ces 5 bits,
                // d'où les banques 0x20, 0x40, 0x60 inaccessibles en 0x4000.
                const bank: u5 = @truncate(value);
                self.bank1 = if (bank == 0) 1 else bank;
            },
            0x4000...0x5FFF => self.bank2 = @truncate(value),
            0x6000...0x7FFF => self.mode = @truncate(value),
            0xA000...0xBFFF => if (self.ramIndex(addr)) |i| {
                self.ram[i] = value;
                self.ram_dirty = true;
            },
            else => {},
        }
    }

    /// Banque vue en 0x0000..0x3FFF.
    fn lowBank(self: *const Mbc1) usize {
        return if (self.mode == 0) 0 else self.bank2Bits();
    }

    /// Banque vue en 0x4000..0x7FFF. La règle « 0 devient 1 » a porté sur
    /// les 5 bits : en MBC1M, écrire 0x10 donne la banque 0 du jeu.
    fn highBank(self: *const Mbc1) usize {
        const low: usize = if (self.multicart) self.bank1 & 0x0F else self.bank1;
        return self.bank2Bits() | low;
    }

    /// bank2 à sa place dans le numéro de banque ROM.
    fn bank2Bits(self: *const Mbc1) usize {
        return @as(usize, self.bank2) << if (self.multicart) 4 else 5;
    }

    fn readRom(self: *const Mbc1, bank: usize, offset: u16) u8 {
        return readRomBank(self.rom, bank, offset);
    }

    /// Indice dans `ram` pour une adresse 0xA000..0xBFFF, ou null si la
    /// RAM est désactivée ou absente (lecture 0xFF, écriture ignorée).
    fn ramIndex(self: *const Mbc1, addr: u16) ?usize {
        if (!self.ram_enabled or self.ram_size == 0) return null;
        const bank: usize = if (self.mode == 1) self.bank2 else 0;
        return (bank * ram_bank_size + (addr - 0xA000)) % self.ram_size;
    }
};

/// Octet `offset` de la banque `bank` de `rom`.
fn readRomBank(rom: []const u8, bank: usize, offset: u16) u8 {
    // Une ROM de n banques ne câble que log2(n) lignes d'adresse : les
    // bits de poids fort du numéro de banque sont simplement ignorés.
    const bank_count = std.math.ceilPowerOfTwoAssert(usize, @max(1, rom.len / rom_bank_size));
    const index = (bank & (bank_count - 1)) * rom_bank_size + offset;
    // Garde-fou pour un fichier dont la taille n'est pas une puissance de 2.
    return if (index < rom.len) rom[index] else 0xFF;
}

/// MBC2 : jusqu'à 256 Kio de ROM (16 banques) et une RAM intégrée au
/// contrôleur de 512 × 4 bits (l'en-tête annonce 0 octet de RAM).
///
/// Écritures dans 0x0000..0x3FFF = registres du contrôleur ; seul le bit 8
/// de l'adresse compte, les autres bits sont ignorés :
///   bit 8 à 0       RAMG : RAM activée si l'octet de poids faible vaut 0xA
///   bit 8 à 1       ROMB : banque ROM sur 4 bits (0 → 1)
/// 0x4000..0x7FFF n'a aucun registre.
///
/// La RAM n'a que 9 lignes d'adresse : ses 512 demi-octets se répètent
/// dans toute la fenêtre 0xA000..0xBFFF. Les 4 bits hauts n'existent pas
/// et se lisent à 1.
pub const Mbc2 = struct {
    pub const max_ram_size = 512;

    rom: []const u8,
    /// Toujours 512 : un champ, comme dans les autres contrôleurs, pour
    /// que `Cartridge` les traite de la même façon.
    ram_size: usize = max_ram_size,
    /// Un demi-octet par case, rangé dans les 4 bits bas. Un .sav venu
    /// d'ailleurs peut avoir les bits hauts remplis : `read` les ignore.
    ram: [max_ram_size]u8 = @splat(0),
    /// Vrai dès qu'une écriture atteint la RAM : la sauvegarde est à refaire.
    ram_dirty: bool = false,
    ram_enabled: bool = false,
    rom_bank: u4 = 1,

    pub fn init(rom: []const u8) Mbc2 {
        return .{ .rom = rom };
    }

    pub fn read(self: *const Mbc2, addr: u16) u8 {
        return switch (addr) {
            0x0000...0x3FFF => readRomBank(self.rom, 0, addr),
            0x4000...0x7FFF => readRomBank(self.rom, self.rom_bank, addr - 0x4000),
            0xA000...0xBFFF => if (self.ram_enabled) 0xF0 | (self.ram[addr & 0x1FF] & 0x0F) else 0xFF,
            else => 0xFF,
        };
    }

    pub fn write(self: *Mbc2, addr: u16, value: u8) void {
        switch (addr) {
            0x0000...0x3FFF => if (addr & 0x0100 == 0) {
                self.ram_enabled = (value & 0x0F) == 0x0A;
            } else {
                const bank: u4 = @truncate(value);
                self.rom_bank = if (bank == 0) 1 else bank;
            },
            0xA000...0xBFFF => if (self.ram_enabled) {
                self.ram[addr & 0x1FF] = value & 0x0F;
                self.ram_dirty = true;
            },
            else => {},
        }
    }
};

/// MBC3 : jusqu'à 2 Mio de ROM (128 banques), 32 Kio de RAM (4 banques)
/// et, pour les types 0x0F et 0x10, une horloge temps réel (voir rtc.zig).
///
/// Écritures dans la zone ROM = registres du contrôleur :
///   0x0000..0x1FFF  RAM et horloge activées si l'octet de poids faible vaut 0xA
///   0x2000..0x3FFF  banque ROM sur 7 bits (0 → 1, la banque 0x20 est accessible)
///   0x4000..0x5FFF  0x00..0x03 : banque RAM ; 0x08..0x0C : registre d'horloge
///   0x6000..0x7FFF  0x00 puis 0x01 fige l'heure lue par le jeu (latch)
pub const Mbc3 = struct {
    pub const max_ram_size = 4 * ram_bank_size;

    rom: []const u8,
    /// Taille utile de `ram` (0 si la cartouche n'a pas de RAM).
    ram_size: usize,
    ram: [max_ram_size]u8 = @splat(0),
    /// Vrai dès qu'une écriture atteint la RAM : la sauvegarde est à refaire.
    ram_dirty: bool = false,
    ram_enabled: bool = false,
    rom_bank: u7 = 1,
    /// Dernière valeur écrite en 0x4000..0x5FFF : banque RAM ou registre RTC.
    ram_select: u8 = 0,
    /// La cartouche a une horloge (types 0x0F et 0x10). Sans elle, ses
    /// registres se lisent 0xFF et les écritures sont perdues.
    has_rtc: bool,
    rtc: Rtc = .{},

    pub fn init(rom: []const u8, ram_size: usize, has_rtc: bool) Mbc3 {
        return .{ .rom = rom, .ram_size = @min(ram_size, max_ram_size), .has_rtc = has_rtc };
    }

    pub fn read(self: *const Mbc3, addr: u16) u8 {
        return switch (addr) {
            0x0000...0x3FFF => readRomBank(self.rom, 0, addr),
            0x4000...0x7FFF => readRomBank(self.rom, self.rom_bank, addr - 0x4000),
            0xA000...0xBFFF => if (!self.ram_enabled) 0xFF else switch (self.ram_select) {
                0x00...0x03 => if (self.ramIndex(addr)) |i| self.ram[i] else 0xFF,
                0x08...0x0C => if (self.has_rtc) self.rtc.read(self.ram_select) else 0xFF,
                else => 0xFF,
            },
            else => 0xFF,
        };
    }

    pub fn write(self: *Mbc3, addr: u16, value: u8) void {
        switch (addr) {
            0x0000...0x1FFF => self.ram_enabled = (value & 0x0F) == 0x0A,
            0x2000...0x3FFF => {
                const bank: u7 = @truncate(value);
                self.rom_bank = if (bank == 0) 1 else bank;
            },
            0x4000...0x5FFF => self.ram_select = value,
            0x6000...0x7FFF => if (self.has_rtc) self.rtc.writeLatch(value),
            0xA000...0xBFFF => if (self.ram_enabled) switch (self.ram_select) {
                0x00...0x03 => if (self.ramIndex(addr)) |i| {
                    self.ram[i] = value;
                    self.ram_dirty = true;
                },
                // Le jeu règle l'horloge : elle part aussi dans le .sav.
                0x08...0x0C => if (self.has_rtc) {
                    self.rtc.write(self.ram_select, value);
                    self.ram_dirty = true;
                },
                else => {},
            },
            else => {},
        }
    }

    /// Indice dans `ram` pour une adresse 0xA000..0xBFFF de la banque
    /// choisie, ou null si la cartouche n'a pas de RAM.
    fn ramIndex(self: *const Mbc3, addr: u16) ?usize {
        if (self.ram_size == 0) return null;
        return (@as(usize, self.ram_select) * ram_bank_size + (addr - 0xA000)) % self.ram_size;
    }
};

/// MBC5 : jusqu'à 8 Mio de ROM (512 banques), 128 Kio de RAM (16 banques).
/// Le plus simple des contrôleurs : pas de règle « 0 devient 1 », pas de
/// mode. Les types 0x1C..0x1E ont un vibreur (rumble), ignoré ici.
///
/// Écritures dans la zone ROM = registres du contrôleur :
///   0x0000..0x1FFF  RAM activée si l'octet entier vaut 0x0A
///   0x2000..0x2FFF  8 bits bas du numéro de banque ROM (0 est permis)
///   0x3000..0x3FFF  bit 8 du numéro de banque ROM
///   0x4000..0x5FFF  banque RAM sur 4 bits (3 avec vibreur : le bit 3
///                   commande le moteur)
///   0x6000..0x7FFF  rien
pub const Mbc5 = struct {
    pub const max_ram_size = 16 * ram_bank_size;

    rom: []const u8,
    /// Taille utile de `ram` (0 si la cartouche n'a pas de RAM).
    ram_size: usize,
    ram: [max_ram_size]u8 = @splat(0),
    /// Vrai dès qu'une écriture atteint la RAM : la sauvegarde est à refaire.
    ram_dirty: bool = false,
    /// Le bit 3 de la banque RAM pilote le vibreur au lieu de la RAM.
    rumble: bool,
    ram_enabled: bool = false,
    rom_bank: u9 = 1,
    ram_bank: u4 = 0,

    pub fn init(rom: []const u8, ram_size: usize, rumble: bool) Mbc5 {
        return .{ .rom = rom, .ram_size = @min(ram_size, max_ram_size), .rumble = rumble };
    }

    pub fn read(self: *const Mbc5, addr: u16) u8 {
        return switch (addr) {
            0x0000...0x3FFF => readRomBank(self.rom, 0, addr),
            0x4000...0x7FFF => readRomBank(self.rom, self.rom_bank, addr - 0x4000),
            0xA000...0xBFFF => if (self.ramIndex(addr)) |i| self.ram[i] else 0xFF,
            else => 0xFF,
        };
    }

    pub fn write(self: *Mbc5, addr: u16, value: u8) void {
        switch (addr) {
            // Contrairement au MBC1, les 8 bits comptent : 0x1A désactive.
            0x0000...0x1FFF => self.ram_enabled = value == 0x0A,
            0x2000...0x2FFF => self.rom_bank = (self.rom_bank & 0x100) | value,
            0x3000...0x3FFF => self.rom_bank = (@as(u9, value & 1) << 8) | (self.rom_bank & 0xFF),
            0x4000...0x5FFF => self.ram_bank = @truncate(if (self.rumble) value & 0x07 else value),
            0xA000...0xBFFF => if (self.ramIndex(addr)) |i| {
                self.ram[i] = value;
                self.ram_dirty = true;
            },
            else => {},
        }
    }

    /// Indice dans `ram` pour une adresse 0xA000..0xBFFF, ou null si la
    /// RAM est désactivée ou absente (lecture 0xFF, écriture ignorée).
    fn ramIndex(self: *const Mbc5, addr: u16) ?usize {
        if (!self.ram_enabled or self.ram_size == 0) return null;
        return (@as(usize, self.ram_bank) * ram_bank_size + (addr - 0xA000)) % self.ram_size;
    }
};

pub const Cartridge = union(enum) {
    rom_only: RomOnly,
    mbc1: Mbc1,
    mbc3: Mbc3,
    mbc5: Mbc5,
    // Ajouté après les autres : le numéro de chaque type, écrit dans les
    // fichiers d'état, ne change pas.
    mbc2: Mbc2,

    /// `rom` doit vivre au moins aussi longtemps que la cartouche.
    pub fn init(rom: []const u8) Error!Cartridge {
        const h = try Header.parse(rom);
        return switch (h.cartridge_type) {
            0x00 => .{ .rom_only = .{ .rom = rom } },
            0x01 => .{ .mbc1 = .init(rom, 0) },
            0x02, 0x03 => .{ .mbc1 = .init(rom, h.ram_size) },
            0x05, 0x06 => .{ .mbc2 = .init(rom) },
            // 0x0F (horloge) et 0x11 n'ont pas de RAM.
            0x0F => .{ .mbc3 = .init(rom, 0, true) },
            0x10 => .{ .mbc3 = .init(rom, h.ram_size, true) },
            0x11 => .{ .mbc3 = .init(rom, 0, false) },
            0x12, 0x13 => .{ .mbc3 = .init(rom, h.ram_size, false) },
            0x19 => .{ .mbc5 = .init(rom, 0, false) },
            0x1A, 0x1B => .{ .mbc5 = .init(rom, h.ram_size, false) },
            0x1C => .{ .mbc5 = .init(rom, 0, true) },
            0x1D, 0x1E => .{ .mbc5 = .init(rom, h.ram_size, true) },
            else => error.UnsupportedCartridge,
        };
    }

    pub fn header(self: *const Cartridge) Header {
        // `init` a déjà validé l'en-tête.
        return Header.parse(self.romBytes()) catch unreachable;
    }

    pub fn read(self: *const Cartridge, addr: u16) u8 {
        return switch (self.*) {
            .rom_only => |c| c.read(addr),
            .mbc1 => |*c| c.read(addr),
            .mbc3 => |*c| c.read(addr),
            .mbc5 => |*c| c.read(addr),
            .mbc2 => |*c| c.read(addr),
        };
    }

    pub fn write(self: *Cartridge, addr: u16, value: u8) void {
        switch (self.*) {
            .rom_only => |*c| c.write(addr, value),
            .mbc1 => |*c| c.write(addr, value),
            .mbc3 => |*c| c.write(addr, value),
            .mbc5 => |*c| c.write(addr, value),
            .mbc2 => |*c| c.write(addr, value),
        }
    }

    /// Fait avancer l'horloge de la cartouche, s'il y en a une, de `dots`
    /// dots de temps émulé. Appelée par le bus.
    pub fn tick(self: *Cartridge, dots: u32) void {
        if (self.rtcPtr()) |r| r.tick(dots);
    }

    /// L'horloge de la cartouche, ou null si elle n'en a pas.
    fn rtcPtr(self: *Cartridge) ?*Rtc {
        return switch (self.*) {
            .mbc3 => |*c| if (c.has_rtc) &c.rtc else null,
            else => null,
        };
    }

    // --- Sauvegarde -------------------------------------------------------
    // Le cœur ne touche pas au disque : le frontend demande le contenu du
    // fichier .sav à `saveFile`, et le rend au démarrage à `loadSave`. Le
    // cœur n'a pas non plus d'horloge système : le frontend lui passe
    // l'heure Unix actuelle (`now`, en secondes).

    /// Vrai si la RAM est sur pile, donc à sauvegarder entre deux sessions.
    /// 0x0F (MBC3+TIMER+BATTERY) n'a pas de RAM : `ram()` y est vide, la
    /// pile ne sert qu'à l'horloge.
    pub fn hasBattery(self: *const Cartridge) bool {
        return switch (self.header().cartridge_type) {
            0x03, 0x06, 0x0F, 0x10, 0x13, 0x1B, 0x1E => true,
            else => false,
        };
    }

    /// RAM externe, de la taille annoncée par l'en-tête (vide si absente).
    pub fn ram(self: *const Cartridge) []const u8 {
        return switch (self.*) {
            .rom_only => &.{},
            inline .mbc1, .mbc2, .mbc3, .mbc5 => |*c| c.ram[0..c.ram_size],
        };
    }

    /// Recharge la RAM depuis une sauvegarde, qui doit avoir exactement la
    /// taille de `ram()` : sinon `SaveSizeMismatch` et la RAM reste
    /// inchangée. Remet `ram_dirty` à faux : la RAM égale la sauvegarde.
    pub fn loadRam(self: *Cartridge, bytes: []const u8) error{SaveSizeMismatch}!void {
        if (bytes.len != self.ram().len) return error.SaveSizeMismatch;
        switch (self.*) {
            .rom_only => {},
            inline .mbc1, .mbc2, .mbc3, .mbc5 => |*c| {
                @memcpy(c.ram[0..c.ram_size], bytes);
                c.ram_dirty = false;
            },
        }
    }

    /// Vrai si la cartouche a une horloge, enregistrée à la fin du .sav.
    pub fn hasRtc(self: *const Cartridge) bool {
        return self.* == .mbc3 and self.mbc3.has_rtc;
    }

    /// Taille du .sav : la RAM, plus `rtc.Rtc.footer_size` octets pour
    /// l'horloge.
    pub fn saveSize(self: *const Cartridge) usize {
        return self.ram().len + @as(usize, if (self.hasRtc()) Rtc.footer_size else 0);
    }

    /// Le contenu du .sav (la RAM, puis l'horloge à l'heure Unix `now`),
    /// écrit au début de `out`, qui doit faire au moins `saveSize()` octets.
    pub fn saveFile(self: *const Cartridge, now: i64, out: []u8) []const u8 {
        const ram_bytes = self.ram();
        @memcpy(out[0..ram_bytes.len], ram_bytes);
        if (self.* == .mbc3 and self.mbc3.has_rtc) {
            out[ram_bytes.len..][0..Rtc.footer_size].* = self.mbc3.rtc.footer(now);
        }
        return out[0..self.saveSize()];
    }

    /// Recharge un .sav : la RAM seule (`loadRam`), ou, pour une cartouche
    /// à horloge, la RAM suivie de 44 ou 48 octets d'horloge, qui rattrape
    /// alors le temps écoulé jusqu'à `now`. Un .sav sans horloge (écrit
    /// avant qu'elle existe) garde l'horloge à 0. Toute autre taille donne
    /// `SaveSizeMismatch`, et rien ne change.
    pub fn loadSave(self: *Cartridge, bytes: []const u8, now: i64) error{SaveSizeMismatch}!void {
        const ram_len = self.ram().len;
        if (bytes.len == ram_len) return self.loadRam(bytes);
        const clock = self.rtcPtr() orelse return error.SaveSizeMismatch;
        if (bytes.len < ram_len) return error.SaveSizeMismatch;
        var loaded = clock.*;
        loaded.loadFooter(bytes[ram_len..], now) catch return error.SaveSizeMismatch;
        try self.loadRam(bytes[0..ram_len]);
        clock.* = loaded;
    }

    /// Vrai si la RAM a été écrite depuis le dernier `clearRamDirty`.
    pub fn ramDirty(self: *const Cartridge) bool {
        return switch (self.*) {
            .rom_only => false,
            inline .mbc1, .mbc2, .mbc3, .mbc5 => |*c| c.ram_dirty,
        };
    }

    /// À appeler par le frontend une fois la sauvegarde écrite.
    pub fn clearRamDirty(self: *Cartridge) void {
        switch (self.*) {
            .rom_only => {},
            inline .mbc1, .mbc2, .mbc3, .mbc5 => |*c| c.ram_dirty = false,
        }
    }

    // --- Sauvegarde d'état (voir state.zig) ------------------------------

    const Kind = @typeInfo(Cartridge).@"union".tag_type.?;

    /// Champs du contrôleur jamais écrits tels quels : la ROM (une slice,
    /// et elle ne change pas), la taille de RAM et le rumble (tirés de
    /// l'en-tête, `multicart` de la ROM), la RAM (écrite à part, sur sa taille utile seulement)
    /// et `ram_dirty`, qui concerne le .sav et pas la machine : charger
    /// un état ne réécrit pas le .sav tant que le jeu n'a pas sauvegardé.
    /// `has_rtc` vient aussi de l'en-tête ; `rtc` est écrite à part, en
    /// fin de fichier (`serializeRtc`), pour que les états en version 4
    /// restent lisibles.
    const unsaved: []const []const u8 = &.{ "rom", "ram_size", "ram", "ram_dirty", "rumble", "has_rtc", "rtc", "multicart" };

    /// Le type de contrôleur, ses registres, puis la RAM externe.
    pub fn serialize(self: *const Cartridge, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try state.write(w, &@as(Kind, self.*));
        switch (self.*) {
            .rom_only => {},
            inline .mbc1, .mbc2, .mbc3, .mbc5 => |*c| {
                try state.writeFields(w, c, unsaved);
                try w.writeAll(c.ram[0..c.ram_size]);
            },
        }
    }

    /// Refuse (`InvalidState`) un état écrit pour un autre contrôleur.
    pub fn deserialize(self: *Cartridge, r: *std.Io.Reader) state.ReadError!void {
        var kind: Kind = undefined;
        try state.read(r, &kind);
        if (kind != @as(Kind, self.*)) return error.InvalidState;
        switch (self.*) {
            .rom_only => {},
            inline .mbc1, .mbc2, .mbc3, .mbc5 => |*c| {
                try state.readFields(r, c, unsaved);
                try r.readSliceAll(c.ram[0..c.ram_size]);
            },
        }
    }

    /// L'horloge, s'il y en a une (rien sinon).
    pub fn serializeRtc(self: *const Cartridge, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.hasRtc()) try state.write(w, &self.mbc3.rtc);
    }

    pub fn deserializeRtc(self: *Cartridge, r: *std.Io.Reader) state.ReadError!void {
        const clock = self.rtcPtr() orelse return;
        try state.read(r, clock);
        if (clock.subsecond >= rtc.dots_per_second) return error.InvalidState;
    }

    /// CRC-32 de toute la ROM : un état ne se charge que sur la ROM qui
    /// l'a produit.
    pub fn romCrc(self: *const Cartridge) u32 {
        return std.hash.Crc32.hash(self.romBytes());
    }

    fn romBytes(self: *const Cartridge) []const u8 {
        return switch (self.*) {
            .rom_only => |c| c.rom,
            .mbc1 => |*c| c.rom,
            .mbc3 => |*c| c.rom,
            .mbc5 => |*c| c.rom,
            .mbc2 => |*c| c.rom,
        };
    }
};

// --- Tests -----------------------------------------------------------------

/// Construit une fausse ROM de 32 Kio avec un en-tête valide.
fn fakeRom(buf: *[32 * 1024]u8, title: []const u8, cartridge_type: u8) []u8 {
    @memset(buf, 0);
    @memcpy(buf[title_start..][0..title.len], title);
    buf[type_addr] = cartridge_type;
    buf[rom_size_addr] = 0x00;
    buf[ram_size_addr] = 0x00;
    buf[checksum_addr] = computeChecksum(buf);
    return buf;
}

test "en-tête : champs lus correctement" {
    var buf: [32 * 1024]u8 = undefined;
    const rom = fakeRom(&buf, "TETRIS", 0x00);

    const h = try Header.parse(rom);
    try std.testing.expectEqualStrings("TETRIS", h.title);
    try std.testing.expectEqual(@as(u8, 0x00), h.cartridge_type);
    try std.testing.expectEqualStrings("ROM ONLY", h.typeName());
    try std.testing.expectEqual(@as(usize, 32 * 1024), h.rom_size);
    try std.testing.expectEqual(@as(usize, 0), h.ram_size);
    try std.testing.expectEqual(@as(u8, 0x00), h.cgb_flag);
}

test "en-tête : un titre de 16 lettres garde la dernière, sauf drapeau GBC" {
    var buf: [32 * 1024]u8 = undefined;
    // Vieux jeu : 0x0143 est la 16e lettre du titre.
    var h = try Header.parse(fakeRom(&buf, "ABCDEFGHIJKLMNOP", 0x00));
    try std.testing.expectEqualStrings("ABCDEFGHIJKLMNOP", h.title);

    // Jeu GBC : 0x0143 est le drapeau, le titre s'arrête avant.
    _ = fakeRom(&buf, "POKEMON YELLOW", 0x00);
    buf[cgb_flag_addr] = 0x80;
    buf[checksum_addr] = computeChecksum(&buf);
    h = try Header.parse(&buf);
    try std.testing.expectEqualStrings("POKEMON YELLOW", h.title);
    try std.testing.expectEqual(@as(u8, 0x80), h.cgb_flag);

    _ = fakeRom(&buf, "ABCDEFGHIJKLMNO", 0x00);
    buf[cgb_flag_addr] = 0xC0;
    buf[checksum_addr] = computeChecksum(&buf);
    h = try Header.parse(&buf);
    try std.testing.expectEqualStrings("ABCDEFGHIJKLMNO", h.title);
}

test "checksum : valeur calculée = valeur en 0x014D" {
    var buf: [32 * 1024]u8 = undefined;
    const rom = fakeRom(&buf, "TETRIS", 0x00);
    try std.testing.expectEqual(rom[checksum_addr], computeChecksum(rom));

    // Valeur de référence calculée à la main pour cet en-tête.
    var sum: u8 = 0;
    for (rom[0x0134..0x014D]) |b| sum = sum -% b -% 1;
    try std.testing.expectEqual(sum, rom[checksum_addr]);
}

test "checksum : en-tête corrompu refusé" {
    var buf: [32 * 1024]u8 = undefined;
    const rom = fakeRom(&buf, "TETRIS", 0x00);
    rom[title_start] ^= 0xFF;
    try std.testing.expectError(error.InvalidChecksum, Header.parse(rom));
}

test "ROM trop courte refusée" {
    const rom: [0x100]u8 = @splat(0);
    try std.testing.expectError(error.RomTooSmall, Header.parse(&rom));
}

test "type inconnu : UnsupportedCartridge" {
    var buf: [32 * 1024]u8 = undefined;
    const rom = fakeRom(&buf, "INCONNU", 0xEE);
    try std.testing.expectError(error.UnsupportedCartridge, Cartridge.init(rom));
}

test "ROM ONLY : lecture et écriture ignorée" {
    var buf: [32 * 1024]u8 = undefined;
    const rom = fakeRom(&buf, "TETRIS", 0x00);
    rom[0x0100] = 0x42;

    // Le checksum ne couvre pas 0x0100 : l'en-tête reste valide.
    var cart = try Cartridge.init(rom);
    try std.testing.expectEqual(@as(u8, 0x42), cart.read(0x0100));
    cart.write(0x0100, 0x99);
    try std.testing.expectEqual(@as(u8, 0x42), cart.read(0x0100));
    try std.testing.expectEqualStrings("TETRIS", cart.header().title);
}

/// Fausse ROM de `bank_count` banques (puissance de 2, >= 2) : chaque
/// banque porte son numéro (8 bits bas) dans son premier et son dernier
/// octet, et le bit 8 dans son deuxième octet (banques MBC5 >= 0x100).
fn fakeBankedRom(allocator: std.mem.Allocator, bank_count: usize, cartridge_type: u8, ram_code: u8) ![]u8 {
    const rom = try allocator.alloc(u8, bank_count * rom_bank_size);
    @memset(rom, 0);
    for (0..bank_count) |bank| {
        rom[bank * rom_bank_size] = @truncate(bank);
        rom[bank * rom_bank_size + 1] = @intCast(bank >> 8);
        rom[bank * rom_bank_size + rom_bank_size - 1] = @truncate(bank);
    }
    @memcpy(rom[title_start..][0..4], "MBC1");
    rom[type_addr] = cartridge_type;
    rom[rom_size_addr] = std.math.log2_int(usize, bank_count / 2);
    rom[ram_size_addr] = ram_code;
    rom[checksum_addr] = computeChecksum(rom);
    return rom;
}

test "MBC1 : types 0x01, 0x02 et 0x03 reconnus" {
    const allocator = std.testing.allocator;
    for ([_]u8{ 0x01, 0x02, 0x03 }) |cartridge_type| {
        const rom = try fakeBankedRom(allocator, 4, cartridge_type, 0x02);
        defer allocator.free(rom);
        const cart = try Cartridge.init(rom);
        try std.testing.expect(cart == .mbc1);
        try std.testing.expectEqual(@as(usize, 4 * rom_bank_size), cart.header().rom_size);
        // Le type 0x01 n'a pas de RAM, même si l'en-tête en annonce.
        const expected_ram: usize = if (cartridge_type == 0x01) 0 else 8 * 1024;
        try std.testing.expectEqual(expected_ram, cart.mbc1.ram_size);
    }
}

test "MBC1 : banques par défaut 0 et 1" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 8, 0x01, 0x00);
    defer allocator.free(rom);
    const cart = try Cartridge.init(rom);
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x0000));
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x3FFF));
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x7FFF));
}

test "MBC1 : changement de banque et règle 0 devient 1" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 32, 0x01, 0x00);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    cart.write(0x2000, 5);
    try std.testing.expectEqual(@as(u8, 5), cart.read(0x4000));
    try std.testing.expectEqual(@as(u8, 5), cart.read(0x7FFF));
    // Toute la plage 0x2000..0x3FFF sélectionne bank1.
    cart.write(0x3FFF, 0x1F);
    try std.testing.expectEqual(@as(u8, 0x1F), cart.read(0x4000));
    // Seuls les 5 bits bas comptent : 0xE3 → 3.
    cart.write(0x2000, 0xE3);
    try std.testing.expectEqual(@as(u8, 3), cart.read(0x4000));
    // 0 devient 1.
    cart.write(0x2000, 0);
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    // 0x20 : les 5 bits bas valent 0, donc 1 aussi.
    cart.write(0x2000, 0x20);
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    // La banque 0 ne bouge pas.
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x0000));
}

test "MBC1 : bank2 et banques 0x20, 0x40, 0x60" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 128, 0x01, 0x00); // 2 Mio
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    cart.write(0x2000, 0x05);
    cart.write(0x4000, 2);
    try std.testing.expectEqual(@as(u8, 0x45), cart.read(0x4000));

    // bank1 = 0 → 1 : on obtient 0x21, 0x41, 0x61, jamais 0x20, 0x40, 0x60.
    cart.write(0x2000, 0);
    for ([_]u8{ 0, 1, 2, 3 }) |b2| {
        cart.write(0x4000, b2);
        try std.testing.expectEqual((b2 << 5) | 1, cart.read(0x4000));
    }

    // Mode 0 : 0x0000..0x3FFF reste sur la banque 0.
    for ([_]u8{ 1, 2, 3 }) |b2| {
        cart.write(0x4000, b2);
        try std.testing.expectEqual(@as(u8, 0), cart.read(0x0000));
    }

    // Mode 1 : 0x0000..0x3FFF montre 0x20, 0x40, 0x60.
    cart.write(0x6000, 1);
    for ([_]u8{ 0, 1, 2, 3 }) |b2| {
        cart.write(0x4000, b2);
        try std.testing.expectEqual(b2 << 5, cart.read(0x0000));
        try std.testing.expectEqual(b2 << 5, cart.read(0x3FFF));
        try std.testing.expectEqual((b2 << 5) | 1, cart.read(0x4000));
    }

    // Retour au mode 0.
    cart.write(0x6000, 0);
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x0000));
}

test "MBC1 : numéro de banque masqué selon la taille de la ROM" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x01, 0x00); // 64 Kio
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    cart.write(0x2000, 5); // 5 & 3 = 1
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    cart.write(0x2000, 0x1F); // 0x1F & 3 = 3
    try std.testing.expectEqual(@as(u8, 3), cart.read(0x7FFF));

    // bank2 tombe hors des lignes d'adresse : sans effet.
    cart.write(0x2000, 2);
    cart.write(0x4000, 3);
    try std.testing.expectEqual(@as(u8, 2), cart.read(0x4000));
    cart.write(0x6000, 1);
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x0000));
}

test "MBC1M : détection par le logo répété en banque 0x10" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 64, 0x01, 0x00); // 1 Mio
    defer allocator.free(rom);
    // Sans logo (ROM remplie de 0) : MBC1 ordinaire.
    try std.testing.expect(!Mbc1.isMulticart(rom));
    @memcpy(rom[logo_addr..][0..logo.len], &logo);
    try std.testing.expect(!Mbc1.isMulticart(rom));
    @memcpy(rom[0x10 * rom_bank_size + logo_addr ..][0..logo.len], &logo);
    try std.testing.expect(Mbc1.isMulticart(rom));
    // Une autre taille n'est jamais une MBC1M.
    try std.testing.expect(!Mbc1.isMulticart(rom[0 .. 32 * rom_bank_size]));
}

test "MBC1M : bank2 donne les bits 4-5, le bit 4 de bank1 est ignoré" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 64, 0x01, 0x00);
    defer allocator.free(rom);
    var mbc = Mbc1.init(rom, 0);
    mbc.multicart = true;

    mbc.write(0x2000, 0x03);
    mbc.write(0x4000, 0x02);
    try std.testing.expectEqual(@as(u8, 0x23), mbc.read(0x4000));
    try std.testing.expectEqual(@as(u8, 0x00), mbc.read(0x0000)); // mode 0
    mbc.write(0x6000, 0x01);
    try std.testing.expectEqual(@as(u8, 0x20), mbc.read(0x0000)); // mode 1

    // 0x10 n'est pas 0 sur 5 bits : pas de « 0 devient 1 », banque 0x20.
    mbc.write(0x2000, 0x10);
    try std.testing.expectEqual(@as(u8, 0x20), mbc.read(0x4000));
    // 0x13 : le bit 4 est perdu, banque 0x23.
    mbc.write(0x2000, 0x13);
    try std.testing.expectEqual(@as(u8, 0x23), mbc.read(0x4000));
}

test "MBC1 : RAM désactivée par défaut" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x03, 0x03);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    cart.write(0xA000, 0x12); // ignorée
    cart.write(0x0000, 0x0A);
    try std.testing.expectEqual(@as(u8, 0x00), cart.read(0xA000));

    cart.write(0xA000, 0x12);
    cart.write(0xBFFF, 0x34);
    try std.testing.expectEqual(@as(u8, 0x12), cart.read(0xA000));
    try std.testing.expectEqual(@as(u8, 0x34), cart.read(0xBFFF));

    // Seul l'octet de poids faible compte : 0x1A active, 0x0B désactive.
    cart.write(0x1FFF, 0x0B);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    cart.write(0xBFFF, 0x99); // ignorée
    cart.write(0x0000, 0x1A);
    try std.testing.expectEqual(@as(u8, 0x34), cart.read(0xBFFF));
}

test "MBC1 : banques de RAM en mode 1 seulement" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x03, 0x03); // 32 Kio de RAM
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);

    // Mode 1 : bank2 choisit la banque RAM.
    cart.write(0x6000, 1);
    for ([_]u8{ 0, 1, 2, 3 }) |b2| {
        cart.write(0x4000, b2);
        cart.write(0xA000, 0x10 + b2);
    }
    for ([_]u8{ 0, 1, 2, 3 }) |b2| {
        cart.write(0x4000, b2);
        try std.testing.expectEqual(0x10 + b2, cart.read(0xA000));
    }

    // Mode 0 : toujours la banque 0, quel que soit bank2.
    cart.write(0x6000, 0);
    cart.write(0x4000, 3);
    try std.testing.expectEqual(@as(u8, 0x10), cart.read(0xA000));
}

test "MBC1 : 8 Kio de RAM, bank2 sans effet" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x02, 0x02);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);
    cart.write(0x6000, 1);
    cart.write(0xA123, 0x77);
    cart.write(0x4000, 2);
    try std.testing.expectEqual(@as(u8, 0x77), cart.read(0xA123));
}

test "MBC1 sans RAM : 0xFF même activée" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x01, 0x00);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);
    cart.write(0xA000, 0x12);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
}

test "MBC3 : types 0x0F à 0x13 reconnus" {
    const allocator = std.testing.allocator;
    for ([_]u8{ 0x0F, 0x10, 0x11, 0x12, 0x13 }) |cartridge_type| {
        const rom = try fakeBankedRom(allocator, 4, cartridge_type, 0x03);
        defer allocator.free(rom);
        const cart = try Cartridge.init(rom);
        try std.testing.expect(cart == .mbc3);
        // 0x0F et 0x11 n'ont pas de RAM, même si l'en-tête en annonce.
        const expected_ram: usize = if (cartridge_type == 0x0F or cartridge_type == 0x11) 0 else 32 * 1024;
        try std.testing.expectEqual(expected_ram, cart.mbc3.ram_size);
    }
}

test "MBC3 : banque ROM sur 7 bits, 0 devient 1" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 128, 0x11, 0x00); // 2 Mio
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    cart.write(0x2000, 5);
    try std.testing.expectEqual(@as(u8, 5), cart.read(0x4000));
    try std.testing.expectEqual(@as(u8, 5), cart.read(0x7FFF));
    // Contrairement au MBC1, 0x20, 0x40 et 0x60 sont accessibles.
    for ([_]u8{ 0x20, 0x40, 0x60, 0x7F }) |bank| {
        cart.write(0x3FFF, bank);
        try std.testing.expectEqual(bank, cart.read(0x4000));
    }
    // 0 devient 1 ; le bit 7 est ignoré (0x80 → 0 → 1, 0x85 → 5).
    cart.write(0x2000, 0);
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    cart.write(0x2000, 0x80);
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    cart.write(0x2000, 0x85);
    try std.testing.expectEqual(@as(u8, 5), cart.read(0x4000));
    // 0x0000..0x3FFF reste sur la banque 0.
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x0000));
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x3FFF));
}

test "MBC3 : numéro de banque masqué selon la taille de la ROM" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x11, 0x00); // 64 Kio
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x2000, 0x46); // 0x46 & 3 = 2
    try std.testing.expectEqual(@as(u8, 2), cart.read(0x4000));
}

test "MBC3 : RAM désactivée par défaut, 4 banques" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x13, 0x03); // 32 Kio de RAM
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    cart.write(0xA000, 0x12); // ignorée
    cart.write(0x0000, 0x0A);
    try std.testing.expectEqual(@as(u8, 0x00), cart.read(0xA000));

    for ([_]u8{ 0, 1, 2, 3 }) |bank| {
        cart.write(0x4000, bank);
        cart.write(0xA000, 0x10 + bank);
        cart.write(0xBFFF, 0x20 + bank);
    }
    for ([_]u8{ 0, 1, 2, 3 }) |bank| {
        cart.write(0x5FFF, bank);
        try std.testing.expectEqual(0x10 + bank, cart.read(0xA000));
        try std.testing.expectEqual(0x20 + bank, cart.read(0xBFFF));
    }

    // Désactivée : 0xFF, et le contenu est conservé.
    cart.write(0x0000, 0x00);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    cart.write(0x0000, 0x0A);
    try std.testing.expectEqual(@as(u8, 0x13), cart.read(0xA000));
}

test "MBC3 : registres d'horloge, lus après un latch" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x10, 0x03);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    try std.testing.expect(cart.hasRtc());
    cart.write(0x0000, 0x0A);
    cart.write(0x4000, 0);
    cart.write(0xA000, 0x55);

    const values = [_]u8{ 0x3B, 0x3A, 0x17, 0xFE, 0xC1 };
    for (values, 0x08..) |value, reg| {
        cart.write(0x4000, @intCast(reg));
        cart.write(0xA000, value);
        // Pas encore de latch : la copie lue est à 0.
        try std.testing.expectEqual(@as(u8, 0x00), cart.read(0xA000));
    }
    cart.write(0x2000, 3);
    cart.write(0x6000, 0x00);
    cart.write(0x7FFF, 0x01);
    for (values, 0x08..) |value, reg| {
        cart.write(0x4000, @intCast(reg));
        // Toute la zone 0xA000..0xBFFF montre le registre.
        try std.testing.expectEqual(value, cart.read(0xA000));
        try std.testing.expectEqual(value, cart.read(0xBFFF));
    }
    // Le latch ne touche pas à la banque ROM.
    try std.testing.expectEqual(@as(u8, 3), cart.read(0x4000));

    // Retour à la banque RAM 0 : intacte malgré les écritures RTC.
    cart.write(0x4000, 0);
    try std.testing.expectEqual(@as(u8, 0x55), cart.read(0xA000));

    // RAM désactivée : l'horloge non plus n'est pas lisible.
    cart.write(0x4000, 0x08);
    cart.write(0x0000, 0x00);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
}

test "MBC3 sans RAM : 0xFF même activée, horloge lisible" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x0F, 0x00);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);
    cart.write(0xA000, 0x12);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    cart.write(0x4000, 0x08);
    try std.testing.expectEqual(@as(u8, 0x00), cart.read(0xA000));
}

test "MBC5 : types 0x19 à 0x1E reconnus" {
    const allocator = std.testing.allocator;
    for ([_]u8{ 0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E }) |cartridge_type| {
        const rom = try fakeBankedRom(allocator, 4, cartridge_type, 0x04);
        defer allocator.free(rom);
        const cart = try Cartridge.init(rom);
        try std.testing.expect(cart == .mbc5);
        // 0x19 et 0x1C n'ont pas de RAM, même si l'en-tête en annonce.
        const expected_ram: usize = if (cartridge_type == 0x19 or cartridge_type == 0x1C) 0 else 128 * 1024;
        try std.testing.expectEqual(expected_ram, cart.mbc5.ram_size);
        try std.testing.expectEqual(cartridge_type >= 0x1C, cart.mbc5.rumble);
    }
}

test "MBC5 : banque ROM sur 9 bits, 0 permis" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 512, 0x19, 0x00); // 8 Mio
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    // Contrairement aux MBC1 et MBC3, 0 sélectionne bien la banque 0.
    cart.write(0x2000, 0);
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x4000));
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x4001));
    // Huit bits bas, toute la plage 0x2000..0x2FFF.
    cart.write(0x2FFF, 0xA5);
    try std.testing.expectEqual(@as(u8, 0xA5), cart.read(0x4000));
    try std.testing.expectEqual(@as(u8, 0xA5), cart.read(0x7FFF));
    // Bit 8 en 0x3000..0x3FFF, les autres bits ignorés ; les 8 bits bas
    // sont conservés.
    cart.write(0x3000, 0xFF);
    try std.testing.expectEqual(@as(u8, 0xA5), cart.read(0x4000));
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4001));
    cart.write(0x2000, 0x00); // banque 0x100
    try std.testing.expectEqual(@as(u8, 0x00), cart.read(0x4000));
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4001));
    cart.write(0x3FFF, 0x00); // banque 0
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x4001));
    // 0x0000..0x3FFF reste sur la banque 0 ; 0x6000..0x7FFF sans effet.
    cart.write(0x6000, 1);
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x0000));
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x3FFF));
}

test "MBC5 : numéro de banque masqué selon la taille de la ROM" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 64, 0x19, 0x00); // 1 Mio
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x2000, 0x45); // 0x45 & 0x3F = 5
    cart.write(0x3000, 1); // bit 8 hors des lignes d'adresse
    try std.testing.expectEqual(@as(u8, 5), cart.read(0x4000));
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x4001));
}

test "MBC5 : RAM activée par 0x0A exactement, 16 banques" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x1B, 0x04); // 128 Kio de RAM
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    cart.write(0xA000, 0x12); // ignorée
    // Les 8 bits comptent : 0x1A n'active pas (le MBC1 l'accepterait).
    cart.write(0x0000, 0x1A);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    cart.write(0x1FFF, 0x0A);
    try std.testing.expectEqual(@as(u8, 0x00), cart.read(0xA000));

    for (0..16) |bank| {
        cart.write(0x4000, @intCast(bank));
        cart.write(0xA000, @intCast(0x10 + bank));
        cart.write(0xBFFF, @intCast(0x40 + bank));
    }
    for (0..16) |bank| {
        cart.write(0x5FFF, @intCast(bank));
        try std.testing.expectEqual(0x10 + bank, cart.read(0xA000));
        try std.testing.expectEqual(0x40 + bank, cart.read(0xBFFF));
    }
    // Seuls les 4 bits bas choisissent la banque : 0x12 → 2.
    cart.write(0x4000, 0x12);
    try std.testing.expectEqual(@as(u8, 0x12), cart.read(0xA000));

    // Désactivée : 0xFF, et le contenu est conservé.
    cart.write(0x0000, 0x00);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    cart.write(0x0000, 0x0A);
    try std.testing.expectEqual(@as(u8, 0x12), cart.read(0xA000));
}

test "MBC5 : 32 Kio de RAM, banques repliées" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x1B, 0x03); // 4 banques
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);
    cart.write(0x4000, 1);
    cart.write(0xA000, 0x77);
    cart.write(0x4000, 5); // 5 % 4 = 1
    try std.testing.expectEqual(@as(u8, 0x77), cart.read(0xA000));
    try std.testing.expectEqual(@as(u8, 0x77), cart.ram()[ram_bank_size]);
}

test "MBC5 avec vibreur : le bit 3 ne choisit pas la banque RAM" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x1E, 0x04); // 128 Kio de RAM
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);
    cart.write(0x4000, 0x02);
    cart.write(0xA000, 0x33);
    // Moteur allumé (bit 3) : toujours la banque 2.
    cart.write(0x4000, 0x0A);
    try std.testing.expectEqual(@as(u8, 0x33), cart.read(0xA000));
    try std.testing.expectEqual(@as(u8, 0), cart.ram()[10 * ram_bank_size]);
}

test "MBC5 sans RAM : 0xFF même activée" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x19, 0x03);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);
    cart.write(0xA000, 0x12);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    try std.testing.expect(!cart.ramDirty());
}

test "MBC2 : types 0x05 et 0x06 reconnus, 512 demi-octets de RAM" {
    const allocator = std.testing.allocator;
    for ([_]u8{ 0x05, 0x06 }) |cartridge_type| {
        // L'en-tête d'une cartouche MBC2 annonce 0 octet de RAM.
        const rom = try fakeBankedRom(allocator, 16, cartridge_type, 0x00);
        defer allocator.free(rom);
        const cart = try Cartridge.init(rom);
        try std.testing.expect(cart == .mbc2);
        try std.testing.expectEqual(512, cart.ram().len);
        try std.testing.expectEqual(cartridge_type == 0x06, cart.hasBattery());
        try std.testing.expectEqual(512, cart.saveSize());
    }
}

test "MBC2 : le bit 8 de l'adresse choisit RAMG ou ROMB" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 16, 0x05, 0x00);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));

    // Bit 8 à 1 : ROMB, n'importe où dans 0x0000..0x3FFF.
    cart.write(0x0100, 0x05);
    try std.testing.expectEqual(@as(u8, 5), cart.read(0x4000));
    cart.write(0x3FFF, 0x0F);
    try std.testing.expectEqual(@as(u8, 15), cart.read(0x7FFF));
    // 4 bits seulement, et 0 devient 1.
    cart.write(0x2100, 0x13);
    try std.testing.expectEqual(@as(u8, 3), cart.read(0x4000));
    cart.write(0x2100, 0x10);
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    // La banque 0 reste en 0x0000..0x3FFF.
    try std.testing.expectEqual(@as(u8, 0), cart.read(0x0000));

    // Bit 8 à 0 : RAMG, la banque ROM ne bouge pas.
    cart.write(0x3EFF, 0x0A);
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    cart.write(0xA000, 0x07);
    try std.testing.expectEqual(@as(u8, 0xF7), cart.read(0xA000));
    // 0x4000..0x7FFF n'a pas de registre.
    cart.write(0x4100, 0x02);
    cart.write(0x6000, 0x00);
    try std.testing.expectEqual(@as(u8, 1), cart.read(0x4000));
    try std.testing.expectEqual(@as(u8, 0xF7), cart.read(0xA000));
    // Seuls les 4 bits bas de RAMG comptent.
    cart.write(0x0000, 0x1A);
    try std.testing.expectEqual(@as(u8, 0xF7), cart.read(0xA000));
    cart.write(0x0000, 0x00);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
}

test "MBC2 : numéro de banque masqué selon la taille de la ROM" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x05, 0x00);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0100, 0x06); // 6 & 3 = 2
    try std.testing.expectEqual(@as(u8, 2), cart.read(0x4000));
}

test "MBC2 : RAM de 4 bits répétée dans 0xA000..0xBFFF" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x06, 0x00);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    // Désactivée : 0xFF, écriture perdue.
    cart.write(0xA000, 0x05);
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA000));
    try std.testing.expect(!cart.ramDirty());

    cart.write(0x0000, 0x0A);
    cart.write(0xA123, 0xAB);
    try std.testing.expect(cart.ramDirty());
    // Les 4 bits hauts se lisent à 1, la case se répète tous les 512 octets.
    try std.testing.expectEqual(@as(u8, 0xFB), cart.read(0xA123));
    try std.testing.expectEqual(@as(u8, 0xFB), cart.read(0xA323));
    try std.testing.expectEqual(@as(u8, 0xFB), cart.read(0xBF23));
    try std.testing.expectEqual(@as(u8, 0x0B), cart.ram()[0x123]);

    // Un .sav venu d'ailleurs, bits hauts remplis : ignorés à la lecture.
    var file: [512]u8 = @splat(0xFF);
    file[0] = 0x34;
    try cart.loadSave(&file, 0);
    try std.testing.expect(!cart.ramDirty());
    try std.testing.expectEqual(@as(u8, 0xF4), cart.read(0xA000));
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA001));
    try std.testing.expectError(error.SaveSizeMismatch, cart.loadSave(file[0..256], 0));
}

test "sauvegarde : hasBattery pour 0x03, 0x06, 0x0F, 0x10, 0x13, 0x1B et 0x1E" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { u8, bool }{
        .{ 0x00, false }, .{ 0x01, false }, .{ 0x02, false }, .{ 0x03, true },
        .{ 0x05, false }, .{ 0x06, true },  .{ 0x0F, true },  .{ 0x10, true },
        .{ 0x11, false }, .{ 0x12, false }, .{ 0x13, true },  .{ 0x19, false },
        .{ 0x1A, false }, .{ 0x1B, true },  .{ 0x1C, false }, .{ 0x1D, false },
        .{ 0x1E, true },
    };
    for (cases) |case| {
        const rom = try fakeBankedRom(allocator, 4, case[0], 0x02);
        defer allocator.free(rom);
        const cart = try Cartridge.init(rom);
        try std.testing.expectEqual(case[1], cart.hasBattery());
    }
}

test "sauvegarde : ram() a la taille annoncée par l'en-tête" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { u8, u8, usize }{
        .{ 0x00, 0x00, 0 },
        .{ 0x03, 0x02, 8 * 1024 },
        .{ 0x03, 0x03, 32 * 1024 },
        .{ 0x13, 0x02, 8 * 1024 },
        .{ 0x10, 0x03, 32 * 1024 },
        .{ 0x0F, 0x03, 0 }, // pile pour l'horloge seulement
        .{ 0x1B, 0x03, 32 * 1024 },
        .{ 0x1B, 0x04, 128 * 1024 },
    };
    for (cases) |case| {
        const rom = try fakeBankedRom(allocator, 4, case[0], case[1]);
        defer allocator.free(rom);
        const cart = try Cartridge.init(rom);
        try std.testing.expectEqual(case[2], cart.ram().len);
    }
}

test "sauvegarde : ram() reflète les écritures du jeu" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x13, 0x03);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);
    cart.write(0x4000, 2);
    cart.write(0xA010, 0x5A);
    try std.testing.expectEqual(@as(u8, 0x5A), cart.ram()[2 * ram_bank_size + 0x10]);
}

test "sauvegarde : ram_dirty suit les écritures dans la RAM" {
    const allocator = std.testing.allocator;
    for ([_]u8{ 0x03, 0x13, 0x1B }) |cartridge_type| {
        const rom = try fakeBankedRom(allocator, 4, cartridge_type, 0x03);
        defer allocator.free(rom);
        var cart = try Cartridge.init(rom);
        try std.testing.expect(!cart.ramDirty());

        // RAM désactivée : l'écriture est perdue, rien à sauvegarder.
        cart.write(0xA000, 0x12);
        try std.testing.expect(!cart.ramDirty());
        // Registres du contrôleur et lectures : pas la RAM.
        cart.write(0x0000, 0x0A);
        cart.write(0x2000, 2);
        cart.write(0x4000, 1);
        _ = cart.read(0xA000);
        try std.testing.expect(!cart.ramDirty());

        cart.write(0xA000, 0x12);
        try std.testing.expect(cart.ramDirty());
        cart.clearRamDirty();
        try std.testing.expect(!cart.ramDirty());
        // Même valeur réécrite : chaque écriture compte.
        cart.write(0xA000, 0x12);
        try std.testing.expect(cart.ramDirty());
    }
}

test "sauvegarde : ram_dirty suit le réglage de l'horloge, pas l'absence de RAM" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x10, 0x03);
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);
    cart.write(0x4000, 0x08);
    cart.write(0xA000, 0x12);
    try std.testing.expect(cart.ramDirty()); // l'horloge va dans le .sav

    // Sans horloge (0x13), l'écriture est perdue.
    const rom_no_rtc = try fakeBankedRom(allocator, 4, 0x13, 0x03);
    defer allocator.free(rom_no_rtc);
    var cart_no_rtc = try Cartridge.init(rom_no_rtc);
    cart_no_rtc.write(0x0000, 0x0A);
    cart_no_rtc.write(0x4000, 0x08);
    cart_no_rtc.write(0xA000, 0x12);
    try std.testing.expect(!cart_no_rtc.ramDirty());
    try std.testing.expectEqual(0xFF, cart_no_rtc.read(0xA000));

    const rom_no_ram = try fakeBankedRom(allocator, 4, 0x0F, 0x00);
    defer allocator.free(rom_no_ram);
    var cart_no_ram = try Cartridge.init(rom_no_ram);
    cart_no_ram.write(0x0000, 0x0A);
    cart_no_ram.write(0xA000, 0x12);
    try std.testing.expect(!cart_no_ram.ramDirty());
}

test "sauvegarde : .sav avec horloge, aller-retour et anciens formats" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x10, 0x02); // 8 Kio
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    try std.testing.expectEqual(8 * 1024 + 48, cart.saveSize());
    cart.write(0x0000, 0x0A);
    cart.write(0xA000, 0x5A);
    cart.write(0x4000, 0x0A);
    cart.write(0xA000, 5); // 5 h

    const now: i64 = 1_800_000_000;
    var out: [8 * 1024 + 48]u8 = undefined;
    const file = cart.saveFile(now, &out);
    try std.testing.expectEqual(out.len, file.len);
    try std.testing.expectEqual(0x5A, file[0]);

    // Rechargé 2 h plus tard : la RAM, et l'horloge a avancé.
    var other = try Cartridge.init(rom);
    try other.loadSave(file, now + 2 * 3600);
    try std.testing.expectEqualSlices(u8, cart.ram(), other.ram());
    try std.testing.expectEqual(7, other.mbc3.rtc.live.hours);

    // Un .sav sans horloge (d'avant l'étape 10) : la RAM, horloge à 0.
    var plain = try Cartridge.init(rom);
    try plain.loadSave(file[0 .. 8 * 1024], now);
    try std.testing.expectEqual(0x5A, plain.ram()[0]);
    try std.testing.expectEqual(0, plain.mbc3.rtc.live.hours);

    // Variante de 44 octets acceptée, autres tailles refusées sans rien changer.
    try plain.loadSave(file[0 .. file.len - 4], now);
    try std.testing.expectEqual(5, plain.mbc3.rtc.live.hours);
    plain.mbc3.rtc.live.hours = 1;
    try std.testing.expectError(error.SaveSizeMismatch, plain.loadSave(file[0 .. file.len - 1], now));
    try std.testing.expectError(error.SaveSizeMismatch, plain.loadSave(file[0..100], now));
    try std.testing.expectEqual(1, plain.mbc3.rtc.live.hours);

    // Sans horloge (MBC1), 48 octets de plus sont refusés.
    const rom_mbc1 = try fakeBankedRom(allocator, 4, 0x03, 0x02);
    defer allocator.free(rom_mbc1);
    var mbc1 = try Cartridge.init(rom_mbc1);
    try std.testing.expect(!mbc1.hasRtc());
    try std.testing.expectEqual(8 * 1024, mbc1.saveSize());
    try std.testing.expectError(error.SaveSizeMismatch, mbc1.loadSave(file, now));
}

test "sauvegarde : loadRam recharge la RAM" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x03, 0x02); // 8 Kio
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);
    cart.write(0x0000, 0x0A);
    cart.write(0xA000, 0x77);
    try std.testing.expect(cart.ramDirty());

    var save: [8 * 1024]u8 = undefined;
    for (&save, 0..) |*b, i| b.* = @truncate(i);
    try cart.loadRam(&save);
    try std.testing.expectEqualSlices(u8, &save, cart.ram());
    try std.testing.expect(!cart.ramDirty());
    // Visible par le jeu.
    try std.testing.expectEqual(@as(u8, 0x00), cart.read(0xA000));
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xA0FF));
    try std.testing.expectEqual(@as(u8, 0xFF), cart.read(0xBFFF));
}

test "sauvegarde : loadRam refuse une taille différente de la RAM" {
    const allocator = std.testing.allocator;
    const rom = try fakeBankedRom(allocator, 4, 0x13, 0x02); // 8 Kio
    defer allocator.free(rom);
    var cart = try Cartridge.init(rom);

    const save: [8 * 1024]u8 = @splat(0xAB);
    try cart.loadRam(&save);
    cart.write(0x0000, 0x0A);
    cart.write(0xA000, 0x01);
    try std.testing.expect(cart.ramDirty());

    // Trop long (8 Kio + 48 octets d'horloge d'un autre émulateur) ou trop
    // court : erreur, RAM et ram_dirty inchangés.
    const too_long: [8 * 1024 + 48]u8 = @splat(0x22);
    const too_short: [100]u8 = @splat(0x11);
    try std.testing.expectError(error.SaveSizeMismatch, cart.loadRam(&too_long));
    try std.testing.expectError(error.SaveSizeMismatch, cart.loadRam(&too_short));
    try std.testing.expectError(error.SaveSizeMismatch, cart.loadRam(&.{}));
    try std.testing.expectEqual(@as(u8, 0x01), cart.ram()[0]);
    try std.testing.expectEqual(@as(u8, 0xAB), cart.ram()[8 * 1024 - 1]);
    try std.testing.expect(cart.ramDirty());

    // Sans RAM : seule une sauvegarde vide est acceptée.
    const rom_only_buf = try allocator.create([32 * 1024]u8);
    defer allocator.destroy(rom_only_buf);
    var rom_only = try Cartridge.init(fakeRom(rom_only_buf, "TETRIS", 0x00));
    try rom_only.loadRam(&.{});
    try std.testing.expectError(error.SaveSizeMismatch, rom_only.loadRam(&too_short));

    const rom_no_ram = try fakeBankedRom(allocator, 4, 0x0F, 0x03);
    defer allocator.free(rom_no_ram);
    var cart_no_ram = try Cartridge.init(rom_no_ram);
    try cart_no_ram.loadRam(&.{});
    try std.testing.expectError(error.SaveSizeMismatch, cart_no_ram.loadRam(&save));
}
