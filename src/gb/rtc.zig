//! Horloge temps réel (RTC) des cartouches MBC3 « TIMER » (types 0x0F et
//! 0x10, dont Pokémon Or, Argent et Cristal).
//!
//! La cartouche contient un quartz à 32 768 Hz et cinq registres :
//!   0x08  secondes  (6 bits, 0..59)
//!   0x09  minutes   (6 bits, 0..59)
//!   0x0A  heures    (5 bits, 0..23)
//!   0x0B  8 bits bas du compteur de jours
//!   0x0C  bit 0 : bit 8 du compteur de jours (0..511)
//!         bit 6 : horloge arrêtée (halt)
//!         bit 7 : retenue, mise à 1 quand le compteur de jours dépasse
//!                 511 ; elle reste à 1 jusqu'à ce que le jeu l'efface
//!
//! Le jeu ne lit pas les registres qui tournent mais une copie figée :
//! écrire 0x00 puis 0x01 en 0x6000..0x7FFF (le « latch ») y recopie
//! l'heure du moment. Écrire dans un registre change l'heure qui tourne.
//!
//! Le cœur n'a pas d'horloge système : l'horloge avance avec le temps
//! émulé (`tick`, appelé par le bus), ce qui garde l'émulation
//! déterministe. Le temps passé console éteinte est rattrapé par
//! `advance`, que le frontend appelle au chargement du .sav avec l'écart
//! entre l'heure enregistrée dans le fichier et l'heure actuelle.

const std = @import("std");

/// Durée d'une seconde en dots (cycles à 4 Mio Hz), qui ne changent pas
/// en double vitesse.
pub const dots_per_second: u32 = 4 * 1024 * 1024;

const seconds_per_day = 24 * 60 * 60;

/// Le contenu des cinq registres.
pub const Registers = struct {
    seconds: u6 = 0,
    minutes: u6 = 0,
    hours: u5 = 0,
    days: u9 = 0,
    halt: bool = false,
    carry: bool = false,

    /// Le registre `reg` (0x08..0x0C), bits inutilisés à 0.
    pub fn get(self: Registers, reg: u8) u8 {
        return switch (reg) {
            0x08 => self.seconds,
            0x09 => self.minutes,
            0x0A => self.hours,
            0x0B => @truncate(self.days),
            0x0C => @as(u8, @intCast(self.days >> 8)) | @as(u8, @intFromBool(self.halt)) << 6 | @as(u8, @intFromBool(self.carry)) << 7,
            else => 0xFF,
        };
    }

    /// Écrit le registre `reg` (0x08..0x0C) ; les bits en trop sont
    /// perdus. Une valeur hors limites (secondes à 61...) est gardée telle
    /// quelle, comme sur la vraie puce.
    pub fn set(self: *Registers, reg: u8, value: u8) void {
        switch (reg) {
            0x08 => self.seconds = @truncate(value),
            0x09 => self.minutes = @truncate(value),
            0x0A => self.hours = @truncate(value),
            0x0B => self.days = (self.days & 0x100) | value,
            0x0C => {
                self.days = @as(u9, value & 1) << 8 | (self.days & 0xFF);
                self.halt = value & 0x40 != 0;
                self.carry = value & 0x80 != 0;
            },
            else => {},
        }
    }

    /// Avance d'une seconde. Un compteur hors limites (secondes à 60..63,
    /// heures à 24..31) va jusqu'au bout de ses bits puis repasse à 0
    /// sans retenue : seul le passage de 59 à 60 (23 à 24 pour les
    /// heures) fait avancer le compteur suivant.
    fn tickSecond(self: *Registers) void {
        self.seconds +%= 1;
        if (self.seconds != 60) return;
        self.seconds = 0;
        self.minutes +%= 1;
        if (self.minutes != 60) return;
        self.minutes = 0;
        self.hours +%= 1;
        if (self.hours != 24) return;
        self.hours = 0;
        if (self.days == 511) self.carry = true;
        self.days +%= 1;
    }

    fn inRange(self: Registers) bool {
        return self.seconds < 60 and self.minutes < 60 and self.hours < 24;
    }
};

pub const Rtc = struct {
    /// L'heure qui tourne.
    live: Registers = .{},
    /// La copie lue par le jeu, faite au dernier latch.
    latched: Registers = .{},
    /// Dernière valeur écrite en 0x6000..0x7FFF : le latch a lieu quand
    /// 0x01 suit 0x00.
    latch_last: u8 = 0xFF,
    /// Dots écoulés depuis le début de la seconde en cours.
    subsecond: u32 = 0,

    pub fn read(self: *const Rtc, reg: u8) u8 {
        return self.latched.get(reg);
    }

    pub fn write(self: *Rtc, reg: u8, value: u8) void {
        self.live.set(reg, value);
        // Écrire les secondes remet à zéro le diviseur du quartz.
        if (reg == 0x08) self.subsecond = 0;
    }

    pub fn writeLatch(self: *Rtc, value: u8) void {
        if (self.latch_last == 0x00 and value == 0x01) self.latched = self.live;
        self.latch_last = value;
    }

    /// Fait avancer l'horloge de `dots` dots de temps émulé.
    pub fn tick(self: *Rtc, dots: u32) void {
        if (self.live.halt) return;
        self.subsecond += dots;
        while (self.subsecond >= dots_per_second) {
            self.subsecond -= dots_per_second;
            self.live.tickSecond();
        }
    }

    /// Fait avancer l'horloge de `seconds` secondes d'un coup (temps passé
    /// console éteinte). Sans effet si elle est arrêtée.
    pub fn advance(self: *Rtc, seconds: u64) void {
        if (self.live.halt) return;
        var left = seconds;
        // Des compteurs hors limites ne suivent pas l'arithmétique
        // ordinaire : seconde par seconde jusqu'à ce qu'ils y reviennent
        // (moins de 8 heures).
        while (left > 0 and !self.live.inRange()) : (left -= 1) self.live.tickSecond();
        if (left == 0) return;

        const r = &self.live;
        const time = @as(u64, r.seconds) + @as(u64, r.minutes) * 60 + @as(u64, r.hours) * 3600 + left;
        const in_day = time % seconds_per_day;
        r.seconds = @intCast(in_day % 60);
        r.minutes = @intCast(in_day / 60 % 60);
        r.hours = @intCast(in_day / 3600);
        const days = @as(u64, r.days) + time / seconds_per_day;
        if (days > 511) r.carry = true;
        r.days = @intCast(days % 512);
    }

    // --- Fin du .sav ------------------------------------------------------
    // Le format de VBA-M, BGB, mGBA ou SameBoy, pour échanger les
    // sauvegardes : 48 octets ajoutés après la RAM, en little-endian.
    //   10 × u32 : secondes, minutes, heures, jours bas, jours haut de
    //              l'heure qui tourne, puis les mêmes pour la copie figée
    //   u64      : heure Unix (secondes) de l'écriture du fichier
    // Certains émulateurs écrivent l'heure Unix sur 32 bits : 44 octets.

    pub const footer_size = 48;
    pub const short_footer_size = 44;

    /// La fin de .sav pour l'heure Unix `now`.
    pub fn footer(self: *const Rtc, now: i64) [footer_size]u8 {
        var out: [footer_size]u8 = undefined;
        for ([_]Registers{ self.live, self.latched }, 0..) |regs, half| {
            for (0..5) |i| {
                const value = regs.get(@intCast(0x08 + i));
                std.mem.writeInt(u32, out[(half * 5 + i) * 4 ..][0..4], value, .little);
            }
        }
        std.mem.writeInt(u64, out[40..48], @bitCast(now), .little);
        return out;
    }

    /// Relit une fin de .sav (44 ou 48 octets) et rattrape le temps écoulé
    /// depuis son heure Unix jusqu'à `now`. Une heure dans le futur
    /// (horloge du PC reculée) ne fait pas reculer l'horloge.
    pub fn loadFooter(self: *Rtc, bytes: []const u8, now: i64) error{InvalidRtc}!void {
        const saved_at: i64 = switch (bytes.len) {
            footer_size => @bitCast(std.mem.readInt(u64, bytes[40..48], .little)),
            short_footer_size => std.mem.readInt(u32, bytes[40..44], .little),
            else => return error.InvalidRtc,
        };
        var halves: [2]Registers = .{ .{}, .{} };
        for (&halves, 0..) |*regs, half| {
            for (0..5) |i| {
                const value = std.mem.readInt(u32, bytes[(half * 5 + i) * 4 ..][0..4], .little);
                regs.set(@intCast(0x08 + i), @truncate(value));
            }
        }
        self.* = .{ .live = halves[0], .latched = halves[1] };
        if (now > saved_at) self.advance(@intCast(now - saved_at));
    }
};

// --- Tests -----------------------------------------------------------------

const testing = std.testing;

test "Rtc : le latch fige l'heure lue, 0x00 puis 0x01 seulement" {
    var rtc: Rtc = .{};
    rtc.write(0x08, 30);
    try testing.expectEqual(0, rtc.read(0x08)); // pas encore figée
    rtc.writeLatch(0x01); // sans 0x00 avant : rien
    try testing.expectEqual(0, rtc.read(0x08));
    rtc.writeLatch(0x00);
    rtc.writeLatch(0x01);
    try testing.expectEqual(30, rtc.read(0x08));

    rtc.tick(dots_per_second);
    try testing.expectEqual(30, rtc.read(0x08)); // la copie ne bouge pas
    rtc.writeLatch(0x00);
    rtc.writeLatch(0x01);
    try testing.expectEqual(31, rtc.read(0x08));
}

test "Rtc : secondes, minutes, heures, jours et retenue" {
    var rtc: Rtc = .{};
    rtc.write(0x08, 59);
    rtc.write(0x09, 59);
    rtc.write(0x0A, 23);
    rtc.write(0x0B, 0xFF);
    rtc.write(0x0C, 0x01); // jour 511
    // Une demi-seconde, puis l'autre moitié.
    rtc.tick(dots_per_second / 2);
    try testing.expectEqual(59, rtc.live.seconds);
    rtc.tick(dots_per_second / 2);
    const r = rtc.live;
    try testing.expectEqual(0, r.seconds);
    try testing.expectEqual(0, r.minutes);
    try testing.expectEqual(0, r.hours);
    try testing.expectEqual(0, r.days);
    try testing.expect(r.carry);
    try testing.expectEqual(0x80, r.get(0x0C));

    // La retenue reste jusqu'à ce que le jeu l'efface.
    rtc.tick(dots_per_second);
    try testing.expect(rtc.live.carry);
    rtc.write(0x0C, 0x00);
    try testing.expect(!rtc.live.carry);
}

test "Rtc : halt arrête l'horloge, écrire les secondes remet le diviseur à 0" {
    var rtc: Rtc = .{};
    rtc.write(0x0C, 0x40);
    rtc.tick(10 * dots_per_second);
    rtc.advance(1000);
    try testing.expectEqual(0, rtc.live.seconds);
    try testing.expectEqual(0x40, rtc.live.get(0x0C));

    rtc.write(0x0C, 0x00);
    rtc.tick(dots_per_second - 1);
    rtc.write(0x08, 10);
    rtc.tick(dots_per_second - 1);
    try testing.expectEqual(10, rtc.live.seconds);
    rtc.tick(1);
    try testing.expectEqual(11, rtc.live.seconds);
}

test "Rtc : valeurs hors limites, bits en trop" {
    var rtc: Rtc = .{};
    rtc.write(0x08, 0xFF); // 6 bits : 63
    try testing.expectEqual(63, rtc.live.seconds);
    rtc.tick(dots_per_second);
    // 63 → 0 sans faire avancer les minutes.
    try testing.expectEqual(0, rtc.live.seconds);
    try testing.expectEqual(0, rtc.live.minutes);

    rtc.write(0x0A, 0xFF); // 5 bits : 31
    try testing.expectEqual(0x1F, rtc.live.get(0x0A));
    try testing.expectEqual(0x00, rtc.live.get(0x0C) & 0x3E);
}

test "Rtc : advance d'un coup = seconde par seconde" {
    const starts = [_]Registers{
        .{},
        .{ .seconds = 58, .minutes = 59, .hours = 23, .days = 510 },
        .{ .seconds = 62, .minutes = 61, .hours = 30, .days = 3 },
    };
    for (starts) |start| {
        for ([_]u64{ 1, 59, 61, 3599, 86_400, 200_000 }) |n| {
            var fast: Rtc = .{ .live = start };
            var slow: Rtc = .{ .live = start };
            fast.advance(n);
            for (0..n) |_| slow.live.tickSecond();
            try testing.expectEqual(slow.live, fast.live);
        }
    }

    // Deux ans : le compteur de jours fait le tour, retenue à 1.
    var rtc: Rtc = .{};
    rtc.advance(2 * 365 * seconds_per_day + 3 * 3600 + 5);
    try testing.expectEqual(Registers{ .seconds = 5, .hours = 3, .days = 730 - 512, .carry = true }, rtc.live);
}

test "Rtc : fin de .sav, aller-retour et temps écoulé" {
    var rtc: Rtc = .{};
    rtc.write(0x08, 12);
    rtc.write(0x09, 34);
    rtc.write(0x0A, 5);
    rtc.write(0x0B, 0x2C);
    rtc.write(0x0C, 0x81); // jour 300, retenue
    rtc.writeLatch(0x00);
    rtc.writeLatch(0x01);
    rtc.write(0x08, 13);

    const now: i64 = 1_800_000_000;
    const bytes = rtc.footer(now);
    try testing.expectEqual(13, std.mem.readInt(u32, bytes[0..4], .little));
    try testing.expectEqual(0x81, std.mem.readInt(u32, bytes[16..20], .little));
    try testing.expectEqual(12, std.mem.readInt(u32, bytes[20..24], .little));

    // Relu à la même heure : identique.
    var same: Rtc = .{};
    try same.loadFooter(&bytes, now);
    try testing.expectEqual(rtc.live, same.live);
    try testing.expectEqual(rtc.latched, same.latched);

    // Relu 1 h 01 min plus tard : l'heure qui tourne a avancé, pas la copie.
    var later: Rtc = .{};
    try later.loadFooter(&bytes, now + 3660);
    try testing.expectEqual(Registers{ .seconds = 13, .minutes = 35, .hours = 6, .days = 300, .carry = true }, later.live);
    try testing.expectEqual(rtc.latched, later.latched);

    // Horloge du PC reculée : pas de retour en arrière.
    var earlier: Rtc = .{};
    try earlier.loadFooter(&bytes, now - 3600);
    try testing.expectEqual(rtc.live, earlier.live);

    // Variante de 44 octets (heure sur 32 bits).
    var from_short: Rtc = .{};
    try from_short.loadFooter(bytes[0..Rtc.short_footer_size], now + 1);
    try testing.expectEqual(14, from_short.live.seconds);
    try testing.expectError(error.InvalidRtc, from_short.loadFooter(bytes[0..40], now));
}
