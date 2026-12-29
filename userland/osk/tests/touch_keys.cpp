// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host tests for where the touch keyboard's keys are and what fingers on them send.
#include "../TouchKeys.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <set>
#include <vector>

enum : unsigned { kA = 0x04, kB = 0x05, kShift = 0xe1, kRightShift = 0xe5, kOption = 0xe2, kCommand = 0xe3 };

static unsigned keyOf(unsigned usage) {
    for (unsigned key = 0; key < kTouchKeyCount; ++key)
        if (kTouchKeys[key].usage == usage) return key;
    assert(!"no such key");
    return 0;
}

static void testLayout() {
    unsigned next = 0;
    for (unsigned l = 0; l < kTouchLayoutCount; ++l) {
        const TouchLayout &layout = kTouchLayouts[l];
        // The layouts follow each other in the table.
        assert(layout.first == next && layout.count > 0 && (layout.wide == 0) == (layout.tall == 0));
        next = layout.first + layout.count;
        unsigned row = 0, hide = 0, change = 0, quarters[kTouchRows] = {};
        std::set<unsigned> usages;
        for (unsigned k = layout.first; k < next; ++k) {
            const TouchKey &key = kTouchKeys[k];
            assert(touch_layout_of(k) == l);
            assert(key.row == row || key.row == row + 1);
            row = key.row;
            assert(key.quarters > 0 && usages.insert(key.usage).second);
            assert((key.name == nullptr) == (key.mac != kTouchNoCode));
            hide += key.usage == kTouchHide;
            change += key.usage == kTouchSwitch;
            if (touch_half(k) != 2) quarters[key.row] += key.quarters;
        }
        assert(row + 1 == layout.rows && hide == 1 && change == 1);
        // The wide layout's rows are all as wide in quarters: a key is above the ones a keyboard has it above.
        if (!layout.wide)
            for (unsigned r = 0; r < layout.rows; ++r) assert(quarters[r] == kTouchRowQuarters);

        const std::vector<std::vector<float>> wide = {{1696, 1200}, {1200, 1696}, {3392, 2400}, {2400, 3392}, {1132, 800}, {800, 1132}};
        const std::vector<std::vector<float>> floats = {{275, 165}, {550, 330}};
        for (const auto &screen : layout.wide ? floats : wide) {
            const float w = screen[0], h = layout.wide ? screen[1] : touch_height(w, screen[1]);
            if (!layout.wide) {
                assert(h > 0 && h <= screen[1] * 0.4f);
                // In portrait there is room for square keys.
                if (w < screen[1]) assert(std::fabs(h / kTouchRows - w * 4 / kTouchRowQuarters) < 0.01f);
            }
            double area = 0;
            for (unsigned a = layout.first; a < next; ++a) {
                const TouchRect r = touch_rect(a, w, h);
                assert(r.x >= 0 && r.y >= 0 && r.x + r.w <= w + 0.01f && r.y + r.h <= h + 0.01f);
                area += double(r.w) * r.h;
                assert(touch_hit(l, r.x + r.w / 2, r.y + r.h / 2, w, h) == a);
                for (unsigned b = layout.first; b < a; ++b) {
                    const TouchRect o = touch_rect(b, w, h);
                    assert(r.x + 0.01f >= o.x + o.w || o.x + 0.01f >= r.x + r.w || r.y + 0.01f >= o.y + o.h || o.y + 0.01f >= r.y + r.h);
                }
            }
            // As much as the keyboard and no overlap: no gap either.
            assert(std::fabs(area / (double(w) * h) - 1) < 1e-4);
            assert(touch_hit(l, -1, h / 2, w, h) == kTouchKeyCount && touch_hit(l, w / 2, h, w, h) == kTouchKeyCount);
            // The key that changes the layout: at the pad's top left corner, and on the wide layout left of the one that hides it,
            // which is at the bottom right corner. The wide layout's top left corner is esc, as on a keyboard.
            if (layout.wide) {
                assert(touch_hit(l, 1, 1, w, h) == layout.first && kTouchKeys[layout.first].usage == kTouchSwitch);
            } else {
                assert(kTouchKeys[touch_hit(l, 1, 1, w, h)].usage == 0x29);
                const unsigned corner = touch_hit(l, w - 1, h - 1, w, h);
                assert(kTouchKeys[corner].usage == kTouchHide && kTouchKeys[corner - 1].usage == kTouchSwitch);
                // The arrows as on a notebook: up over down in one column, each half a row, between left and right.
                const unsigned upKey = keyOf(kTouchUp), downKey = keyOf(0x51);
                const TouchRect u = touch_rect(upKey, w, h), d = touch_rect(downKey, w, h);
                const TouchRect left = touch_rect(keyOf(0x50), w, h), right = touch_rect(keyOf(kTouchRight), w, h);
                assert(touch_half(upKey) == 1 && touch_half(downKey) == 2);
                assert(std::fabs(u.x - d.x) < 0.01f && std::fabs(u.w - d.w) < 0.01f && std::fabs(u.h - d.h) < 0.01f);
                assert(std::fabs(u.y + u.h - d.y) < 0.01f && std::fabs(u.h + d.h - left.h) < 0.01f);
                assert(std::fabs(left.x + left.w - u.x) < 0.01f && std::fabs(u.x + u.w - right.x) < 0.01f);
            }
        }
    }
    assert(next == kTouchKeyCount);
    // The pad's keys: a row of five, the layout key first, over two rows of four with the arrows as on a keyboard.
    const TouchLayout &pad = kTouchLayouts[kTouchVibe];
    const uint8_t usages[] = {kTouchSwitch, 0x29, 0x1c, 0x11, 0x2a, kTouchGlobe, kTouchCapsLock, kTouchUp, 0x28, kTouchHide, 0x50, 0x51, kTouchRight};
    assert(pad.count == sizeof(usages));
    for (unsigned i = 0; i < pad.count; ++i) assert(kTouchKeys[pad.first + i].usage == usages[i]);
    const TouchRect up = touch_rect(pad.first + 7, 620, 370), down = touch_rect(pad.first + 11, 620, 370);
    assert(std::fabs(up.x - down.x) < 0.01f && std::fabs(up.w - down.w) < 0.01f);
}

// The input bits the descriptor declares, and a usage in them at the place the report has it.
static void testDescriptor() {
    unsigned size = 0, count = 0, input = 0, output = 0;
    for (unsigned i = 0; i < sizeof(kTouchDescriptor);) {
        const uint8_t item = kTouchDescriptor[i], length = item & 3;
        const uint8_t value = length ? kTouchDescriptor[i + 1] : 0;
        if ((item & 0xfc) == 0x74) size = value;
        if ((item & 0xfc) == 0x94) count = value;
        if ((item & 0xfc) == 0x80) input += size * count;
        if ((item & 0xfc) == 0x90) output += size * count;
        i += 1 + length;
    }
    assert(input == 8 * sizeof(TouchReport) && sizeof(TouchReport) == 13 && output == 8);
    for (const TouchKey &key : kTouchKeys)
        assert(key.usage < 8 * sizeof(TouchReport::keys) || (key.usage >= kTouchModifiers && key.usage < kTouchModifiers + 8) ||
               key.usage >= kTouchGlobe);
}

// Fingers on the keys, and the reports they sent.
struct Hands {
    TouchState state = {};
    std::vector<TouchReport> sent;

    void take(TouchReports out) {
        assert(out.count <= 3);
        for (unsigned i = 0; i < out.count; ++i) {
            // A modifier and a key never change together: which came first would be the system's guess.
            const TouchReport before = sent.empty() ? TouchReport{} : sent.back(), &after = out.report[i];
            const bool keys = memcmp(before.keys, after.keys, sizeof(after.keys)) || before.fn != after.fn;
            assert(keys != (before.modifiers != after.modifiers));
            sent.push_back(after);
        }
        assert(sent.empty() || !memcmp(&sent.back(), &state.now, sizeof(state.now)));
    }
    void down(unsigned usage) { take(touch_down(&state, keyOf(usage))); }
    void up(unsigned usage, bool tapped = true) { take(touch_up(&state, keyOf(usage), tapped)); }
    void tap(unsigned usage) { down(usage), up(usage); }
    bool has(unsigned usage) const {
        const TouchReport &r = state.now;
        return usage >= kTouchModifiers ? r.modifiers >> (usage - kTouchModifiers) & 1 : r.keys[usage / 8] >> usage % 8 & 1;
    }
    bool idle() const { return !state.now.modifiers && !state.now.fn && !memcmp(state.now.keys, TouchReport{}.keys, 11); }
};

static void testKeys() {
    Hands h;
    // The second key goes down before the first lifts, as in fast typing.
    h.down(kA), h.down(kB);
    assert(h.has(kA) && h.has(kB));
    h.up(kA);
    assert(!h.has(kA) && h.has(kB));
    h.up(kB);
    assert(h.idle() && h.sent.size() == 4);

    // A second finger on a key that is down types it again, and the key is up when both have lifted.
    h.sent.clear();
    h.down(kA), h.down(kA);
    assert(h.sent.size() == 3 && h.has(kA));
    h.up(kA);
    assert(h.has(kA));
    h.up(kA);
    assert(h.idle());

    h.down(kTouchGlobe);
    assert(h.state.now.fn == 1);
    h.up(kTouchGlobe);
    assert(h.idle());
}

static void testTappedModifiers() {
    Hands h;
    // For one key, up to its lift.
    h.tap(kShift);
    assert(h.has(kShift));
    h.down(kA);
    assert(h.has(kShift));
    h.up(kA);
    assert(h.idle());

    // The next key goes down first: without the shift.
    h.tap(kShift), h.down(kA), h.down(kB);
    assert(!h.has(kShift) && h.has(kA) && h.has(kB));
    h.up(kA), h.up(kB);
    assert(h.idle());

    // Two of them for the same key.
    h.tap(kCommand), h.tap(kShift);
    assert(h.has(kCommand) && h.has(kShift));
    h.tap(kA);
    assert(h.idle());

    // Tapped again: not for the next key.
    h.tap(kShift), h.tap(kShift);
    assert(h.idle());
    // A tapped one that is then held belongs to the finger.
    h.tap(kShift), h.down(kShift), h.tap(kA), h.tap(kB);
    assert(h.has(kShift));
    h.up(kShift);
    assert(h.idle());

    // The Globe key and caps lock are not the next key.
    h.tap(kShift), h.tap(kTouchGlobe), h.tap(kTouchCapsLock);
    assert(h.has(kShift));
    h.tap(kA);
    assert(h.idle());
}

static void testHeldModifiers() {
    Hands h;
    h.down(kShift), h.tap(kA), h.tap(kB);
    assert(h.has(kShift));
    h.up(kShift);  // short, but a key went down with it
    assert(h.idle());

    h.down(kShift), h.up(kShift, false);
    assert(h.idle());

    // Each shift is its own.
    h.down(kShift), h.down(kRightShift), h.up(kShift, false);
    assert(!h.has(kShift) && h.has(kRightShift));
    h.up(kRightShift, false);
    assert(h.idle());

    // One held, one tapped: the tapped one goes with the key, the held one stays.
    h.down(kOption), h.tap(kShift), h.tap(kA);
    assert(h.has(kOption) && !h.has(kShift));
    h.up(kOption);
    assert(h.idle());
}

static void testRelease() {
    Hands h;
    h.down(kShift), h.down(kA);
    const TouchReport none = {};
    TouchReports out = touch_release(&h.state);
    assert(out.count == 1 && !memcmp(&out.report[0], &none, sizeof(none)) && h.idle());
    // Nothing more to say, also when the fingers that were on the keys lift.
    assert(touch_release(&h.state).count == 0);
    assert(touch_up(&h.state, keyOf(kA), true).count == 0 && touch_up(&h.state, keyOf(kShift), true).count == 0 && h.idle());
}

int main() {
    testLayout();
    testDescriptor();
    testKeys();
    testTappedModifiers();
    testHeldModifiers();
    testRelease();
    std::puts("touch keys PASS");
    return 0;
}
