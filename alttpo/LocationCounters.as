// Location counters synchronization (VT randomizers), wire-compatible with o2 (see o2's
// games/alttp/synclocationcounters.go).
//
// z3randomizer counts the locations checked: in TotalItemCounter ($7EF423, a word), which AddInventory adds one to for
// every item received from a location and the HUD shows as "24/920" when the seed turns the counter on, and which the
// "collect all items" goal compares with TotalItemCount; and in DungeonLocationsChecked, the locations checked in each
// dungeon, which the HUD shows inside a dungeon: bytes at $7EF4C0 in ALTTPR, words at $7EF4B0 from Door Randomizer 1.3
// on. The locations themselves are synced, so a location one player checked is gone for the others, but nothing added
// it to their total, and the dungeon counters were synced by their highest value: two players who each checked 2
// different chests in a dungeon have checked 4. The same goes for the triforce pieces (GoalCounter $7EF418, a word),
// the keys found in each dungeon's chests (DungeonCollectedKeys $7EF4E0) and the Door Randomizer's keys of all kinds
// per dungeon (DungeonAllCollectedKeys $7EF4F1), which were synced by their highest value or not at all. A triforce
// piece received from another player doesn't finish a hunt by itself: the game checks GoalCounter when a piece is
// picked up or turned in.
//
// So the counters are synced like the progressive items (Progressive.as), as per-player counters of *changes*:
//
//   - Each player tracks `net[k]`: the number counter k went up during this sync session, not counting sync writes.
//   - When a receiver sees a remote player's net[k] go up, it adds the difference to its own counter between frames.
//     The first message from a remote session only establishes a baseline.
//   - A player with no history (fresh session, game reloaded) catches up once by adopting the highest counter of the
//     remote players on the same team.
//
// A write sets UpdateHUDFlag ($7EBE00) so that the HUD draws the new count; z3randomizer only redraws its counters
// when that flag is set (since 2023; older versions draw the HUD every frame and don't use that address).
//
// The counters travel at the end of message 0x26, after the progressive items, which older versions skip by the
// message's length:
//   uint8 count (43), then per counter k: the total, the locations checked in each dungeon from Sewers to Ganon's Tower,
//   the triforce pieces, the chest keys of each dungeon from Sewers to Ganon's Tower, and the keys of all kinds of each
//   dungeon from Hyrule Castle to Ganon's Tower (Door Randomizer only; $FFFF elsewhere):
//     int16  net    cumulative count added by that player this session
//     uint16 value  current count; $FFFF if unknown or not synced

const int location_counter_total = 0;
const int location_counter_dungeons = 1;
// the triforce pieces (GoalCounter), then the chest keys of each dungeon, then the Door Randomizer's keys of all kinds
// of each dungeon from Hyrule Castle on:
const int location_counter_goal = 15;
const int location_counter_chest_keys = 16;
const int location_counter_all_keys = 30;
const int location_counter_count = 43;
// sent as the value of a counter not yet read or not synced:
const uint16 location_counter_unknown = 0xFFFF;
// z3randomizer's UpdateHUDFlag:
const uint32 update_hud_flag = 0x7EBE00;

// LocationCountersRemote is the last location counters state received from a remote player.
class LocationCountersRemote {
  // valid is true for the counters the remote player's session sent:
  array<bool> valid(43);
  array<int16> net(43);
  array<uint16> value(43);
  // applied is the remote player's net[] already accounted for (applied to our counters or taken as a baseline):
  array<int16> applied(43);

  void reset() {
    for (int k = 0; k < location_counter_count; k++) {
      valid[k] = false;
      net[k] = 0;
      value[k] = location_counter_unknown;
      applied[k] = 0;
    }
  }
};

// LocationCountersLocal tracks the local player's location counters.
class LocationCountersLocal {
  bool enabled = false;
  // where each counter is in SRAM, whether it is a word, and its cap:
  array<uint16> offs(43);
  array<bool> wide(43);
  array<uint16> cap(43);
  // present is false for a counter the ROM doesn't have:
  array<bool> present(43);
  // the ROM the layout above is for:
  ROMMapping@ layoutRom = null;

  // valid is true when observed holds a value read while in a stable game state:
  array<bool> valid(43);
  // observed is the last known counter, accounting for all local changes and sync writes:
  array<uint16> observed(43);
  // net is the count the local player added during this session:
  array<int16> net(43);
  // caughtUp is true once we adopted the group's counter (or nobody had a higher one):
  array<bool> caughtUp(43);
  // pending is the count added by remote players not yet added to ours:
  array<int> pending(43);

  // last module seen, to detect returning to the title/file select screens:
  uint8 lastModule = 0;

  void init() {
    for (int k = 0; k < location_counter_count; k++) {
      valid[k] = false;
      observed[k] = 0;
      net[k] = 0;
      caughtUp[k] = false;
      pending[k] = 0;
    }
  }

  // layout sets where the ROM's counters are:
  void layout() {
    if (layoutRom is rom) return;
    @layoutRom = rom;

    for (int k = 0; k < location_counter_count; k++) {
      present[k] = true;
      wide[k] = false;
      cap[k] = 255;
    }
    offs[location_counter_total] = 0x423;
    wide[location_counter_total] = true;
    cap[location_counter_total] = 9999;
    offs[location_counter_goal] = 0x418;
    wide[location_counter_goal] = true;
    cap[location_counter_goal] = 9999;

    bool words = false;
    auto @dr = cast<DoorRandomizerMapping>(rom);
    if (dr !is null) words = dr.locationWords;
    for (int d = 0; d < 0xE; d++) {
      int k = location_counter_dungeons + d;
      offs[k] = words ? uint16(0x4B0 + d * 2) : uint16(0x4C0 + d);
      wide[k] = words;
    }
    for (int d = 0; d < 0xE; d++) {
      // DungeonCollectedKeys:
      offs[location_counter_chest_keys + d] = uint16(0x4E0 + d);
    }
    for (int d = 0; d < 0xD; d++) {
      // DungeonAllCollectedKeys, in the Door Randomizer:
      offs[location_counter_all_keys + d] = uint16(0x4F1 + d);
      present[location_counter_all_keys + d] = dr !is null;
    }
  }

  // forget the observed counters so they are re-read without counting any difference as a local change, and catch up
  // to the group's counters again:
  void invalidate() {
    for (int k = 0; k < location_counter_count; k++) {
      valid[k] = false;
      pending[k] = 0;
      caughtUp[k] = false;
    }
  }

  uint16 read(int k) {
    if (wide[k]) return bus::read_u16(0x7EF000 + offs[k]);
    return bus::read_u8(0x7EF000 + offs[k]);
  }

  void write(int k, uint16 v) {
    if (wide[k]) {
      bus::write_u16(0x7EF000 + offs[k], v);
    } else {
      bus::write_u8(0x7EF000 + offs[k], uint8(v));
    }
    // redraw the HUD's counters:
    bus::write_u8(update_hud_flag, 0x01);
  }

  void record_local_change(int k, int delta) {
    if (delta <= 0) return;
    net[k] = int16(net[k] + delta);
    dbgData("location counters: local: " + fmtInt(k) + " +" + fmtInt(delta) + " (net " + fmtInt(net[k]) + ")");
  }

  // called once per frame from update_wram, between frames, after receiving network updates:
  void update() {
    uint8 module = local.module;
    bool reloaded = module <= 0x05 && lastModule > 0x05;
    lastModule = module;

    // sent along with the progressive items:
    bool on = progressive_sync_enabled();
    if (reloaded || on != enabled) {
      // back at the title, file select or loading screens, where a different game may be loaded, or sync was just
      // turned on or off:
      invalidate();
    }
    enabled = on;
    if (!enabled) return;
    layout();

    // only sample during stable game states:
    if (!(module == 0x07 || module == 0x09 || module == 0x0B) || local.sub_module != 0) {
      return;
    }

    // record the count added by the local player:
    for (int k = 0; k < location_counter_count; k++) {
      if (!present[k]) continue;
      uint16 v = read(k);
      if (!valid[k] || v < observed[k]) {
        // first observation, or the counter went back (a refund, debug, a reload): nothing to attribute:
        valid[k] = true;
        observed[k] = v;
        continue;
      }
      if (v == observed[k]) continue;

      record_local_change(k, int(v) - int(observed[k]));
      observed[k] = v;
    }

    adopt();

    // add the count remote players added; we are between frames so this read-modify-write cannot race with the game:
    for (int k = 0; k < location_counter_count; k++) {
      if (!valid[k] || pending[k] <= 0) continue;

      int delta = pending[k];
      pending[k] = 0;

      int before = observed[k];
      int after = before + delta;
      if (after > int(cap[k])) after = cap[k];
      if (after <= before) continue;

      write(k, uint16(after));
      observed[k] = uint16(after);
      caughtUp[k] = true;

      dbgData("location counters: update: " + fmtInt(k) + " " + fmtInt(before) + " +" + fmtInt(delta) + " -> " + fmtInt(after));
    }
  }

  // adopt makes a player with no history catch up to the group's counters. This only happens once per session (or
  // after the game is reloaded) so that it never discards deltas during normal play.
  void adopt() {
    uint plen = players.length();
    for (int k = 0; k < location_counter_count; k++) {
      if (!valid[k] || caughtUp[k] || !present[k]) continue;

      GameState@ highest = null;
      for (uint i = 0; i < plen; i++) {
        auto @remote = players[i];
        if (remote is null) continue;
        if (remote is local) continue;
        if (remote.ttl <= 0) continue;
        if (remote.team != local.team) continue;

        auto @rc = remote.locationCounters;
        if (!rc.valid[k] || rc.value[k] == location_counter_unknown) continue;
        if (highest is null || rc.value[k] > highest.locationCounters.value[k]) {
          @highest = remote;
        }
      }
      if (highest is null) {
        // no remote players with known counters yet:
        continue;
      }

      caughtUp[k] = true;
      uint16 value = highest.locationCounters.value[k];
      if (value <= observed[k]) continue;

      // replace any pending changes since the adopted value already includes them:
      pending[k] = int(value) - int(observed[k]);
      dbgData("location counters: catch up to " + fmtInt(k) + " " + fmtInt(value) + " from player '" + highest.name + "'");
    }
  }

  // serialize writes the counters at the end of message 0x26:
  void serialize(array<uint8> &r) {
    r.write_u8(uint8(location_counter_count));
    for (int k = 0; k < location_counter_count; k++) {
      r.write_u16(uint16(net[k]));
      if (enabled && valid[k] && present[k]) {
        r.write_u16(observed[k]);
      } else {
        // don't let anyone adopt a value we haven't read yet or don't sync:
        r.write_u16(location_counter_unknown);
      }
    }
  }

  // receive_remote handles the counters of a progressive items message from a remote player; newSession is true when
  // the message is the first of the remote player's session.
  void receive_remote(GameState@ remote, bool newSession, int count, const array<int16> &in rnet, const array<uint16> &in rvalue) {
    auto @rc = remote.locationCounters;
    if (newSession) {
      rc.reset();
    }
    for (int k = 0; k < location_counter_count; k++) {
      if (k >= count) {
        rc.valid[k] = false;
        continue;
      }
      if (!rc.valid[k]) {
        // first counter from this session; only establish a baseline:
        rc.valid[k] = true;
        rc.applied[k] = rnet[k];
      } else {
        int d = int(rnet[k]) - int(rc.applied[k]);
        rc.applied[k] = rnet[k];
        if (d > 0 && progressive_sync_enabled() && present[k] && remote.team == local.team) {
          pending[k] += d;
          dbgData("location counters: remote: player '" + remote.name + "' " + fmtInt(k) + " +" + fmtInt(d));
        }
      }
      rc.net[k] = rnet[k];
      rc.value[k] = rvalue[k];
    }
  }
};

LocationCountersLocal locationCountersSync;
